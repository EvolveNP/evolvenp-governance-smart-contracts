import {
  cre,
  EVMClient,
  HTTPClient,
  consensusIdenticalAggregation,
  encodeCallMsg,
  getNetwork,
  LATEST_BLOCK_NUMBER,
  prepareReportRequest,
  TxStatus,
  type HTTPSendRequester,
  type Runtime,
} from "@chainlink/cre-sdk";
import { encodeAbiParameters, getAddress, toHex, zeroAddress } from "viem";
import { Buffer } from "buffer";
import { z } from "zod";
import {
  state,
  eligible,
  select,
  simulationError,
  type Reader,
} from "./chain.ts";
import { reportTypes } from "./planner.ts";

const fee = z.number().int().positive().lt(1_000_000);
const address = z
  .string()
  .regex(/^0x[a-fA-F0-9]{40}$/)
  .refine((v) => v !== zeroAddress);
// Zod's .url() calls the browser URL constructor, which Javy may not provide.
function isSubgraphEndpoint(value: string): boolean {
  if (/[\s\\#\x00-\x1f\x7f]/.test(value)) return false;
  const parts = /^(https?):\/\/([^/:?]+)(?::(\d{1,5}))?(?:[/?].*)?$/.exec(
    value,
  );
  if (!parts) return false;
  const [, scheme, host, port] = parts;
  if (port && (Number(port) < 1 || Number(port) > 65535)) return false;
  if (scheme === "http") return host === "127.0.0.1" && !!port;
  return (
    host.length <= 253 &&
    host
      .split(".")
      .every((label) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(label))
  );
}

export const configSchema = z.object({
  network: z.enum(["ethereum-testnet-sepolia", "ethereum-mainnet"]),
  sepoliaPreflight: z.boolean().optional(),
  treasury: address,
  receiver: address,
  subgraph: z
    .string()
    .refine(
      isSubgraphEndpoint,
      "Expected an HTTPS subgraph URL or local fixture URL",
    ),
  apiKeySecret: z.string().optional(),
  fees: z.array(fee).min(1).max(4),
  bridgeFees: z.array(z.tuple([fee, fee])).max(2),
  gasFee: fee,
  priorityFeeWei: z.string().regex(/^\d+$/),
  portionChecks: z.number().int().min(1).max(3),
  deadlineSeconds: z.number().int().min(1).max(300),
  batch: z.number().int().min(1).max(10),
  writeGas: z.number().int().positive().max(10_000_000),
});
export type Config = z.infer<typeof configSchema>;
export const schedule = "0 */5 * * * *";
const query = `query Pending($treasury:String!,$now:BigInt!,$after:BigInt!,$first:Int!){
  contributions(first:$first,orderBy:contributionId,orderDirection:asc,
    where:{treasury:$treasury,status:PENDING,remainingInput_gt:"0",nextAttemptAt_lte:$now,contributionId_gt:$after}){
    contributionId
  }
}`;
type Page = {
  url: string;
  token: string;
  treasury: string;
  now: string;
  after: string;
  first: number;
};
export function fetchPage(requester: HTTPSendRequester, p: Page): string {
  const { url, token, ...variables } = p;
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
  };
  if (token) headers.Authorization = "Bearer " + token;
  const response = requester
    .sendRequest({
      method: "POST",
      url,
      headers,
      body: Buffer.from(JSON.stringify({ query, variables })).toString(
        "base64",
      ),
    })
    .result();
  if (response.statusCode !== 200)
    throw new Error("Subgraph HTTP " + response.statusCode);
  const result = JSON.parse(Buffer.from(response.body).toString("utf8"));
  if (
    result.errors?.length ||
    !Array.isArray(result.data?.contributions) ||
    result.data.contributions.length > p.first
  )
    throw new Error("Invalid subgraph response");
  let previous = BigInt(p.after);
  const ids: string[] = result.data.contributions.map(
    (row: { contributionId: string }) => {
      const id = row.contributionId;
      if (
        typeof id !== "string" ||
        !/^\d{1,78}$/.test(id) ||
        BigInt(id) <= previous ||
        BigInt(id) >= 1n << 256n
      )
        throw new Error("Invalid contribution ID");
      previous = BigInt(id);
      return id;
    },
  );
  return JSON.stringify(ids);
}

// The SDK CallMsg has no gas field. Use an explicit read-only RPC call for
// Sepolia staging so the treasury sees the intended sender and gas budget.
export function preflight(requester: HTTPSendRequester, body: string): string {
  const response = requester
    .sendRequest({
      method: "POST",
      url: "https://ethereum-sepolia-rpc.publicnode.com",
      headers: { "Content-Type": "application/json" },
      body: Buffer.from(body).toString("base64"),
    })
    .result();
  if (response.statusCode !== 200)
    throw new Error("Preflight HTTP " + response.statusCode);
  const reply = JSON.parse(Buffer.from(response.body).toString("utf8"));
  if (reply.id !== 1 || reply.jsonrpc !== "2.0")
    throw new Error("Invalid preflight response");
  if (reply.error) return "error:" + simulationError(reply.error);
  if (typeof reply.result !== "string" || !/^0x0{63}[01]$/.test(reply.result))
    throw new Error("Invalid preflight result");
  return reply.result;
}

export function run(runtime: Runtime<Config>): string {
  const c = runtime.config;
  const network = getNetwork({
    chainFamily: "evm",
    chainSelectorName: c.network,
  });
  if (!network) throw new Error("Unsupported chain");
  const client = new EVMClient(network.chainSelector.selector);
  const receiver = getAddress(c.receiver),
    treasury = getAddress(c.treasury);
  if (c.sepoliaPreflight && c.network !== "ethereum-testnet-sepolia")
    throw new Error("Sepolia preflight requires Sepolia");
  const http = new HTTPClient();
  let reads = 0;
  const read: Reader = (to, data) => {
    if (++reads > 15) throw new Error("Read budget exhausted");
    if (c.sepoliaPreflight && to === treasury) {
      const body = JSON.stringify({
        jsonrpc: "2.0",
        id: 1,
        method: "eth_call",
        params: [
          { from: receiver, to, data, gas: toHex(c.writeGas) },
          "latest",
        ],
      });
      const result = http
        .sendRequest(runtime, preflight, consensusIdenticalAggregation<string>())(
          body,
        )
        .result();
      if (result.startsWith("error:")) {
        runtime.log("Sepolia preflight reverted or failed: " + result.slice(6));
        throw new Error("Sepolia preflight failed");
      }
      return result as `0x${string}`;
    }
    return toHex(
      client
        .callContract(runtime, {
          call: encodeCallMsg({ from: receiver, to, data }),
          blockNumber: LATEST_BLOCK_NUMBER,
        })
        .result().data,
    );
  };
  const s = state(read, treasury, receiver);
  if (!s || !s.count) return "Inactive or empty treasury";
  if (c.apiKeySecret && !c.subgraph.startsWith("https://"))
    throw new Error("Subgraph authentication requires HTTPS");
  const token = c.apiKeySecret
    ? runtime.getSecret({ id: c.apiKeySecret }).result().value
    : "";
  const page = (after: bigint): bigint[] => {
    const body = http
      .sendRequest(
        runtime,
        fetchPage,
        consensusIdenticalAggregation<string>(),
      )({
        url: c.subgraph,
        treasury: treasury.toLowerCase(),
        token,
        first: c.batch,
        now: String(s.timestamp),
        after: String(after),
      })
      .result();
    return (JSON.parse(body) as string[])
      .map((id) => BigInt(id))
      .filter((id) => id <= s.count);
  };
  // A rotating cursor avoids persisting mutable state across DON nodes.
  const tick = s.timestamp / 300n;
  const cursor = tick % s.count;
  let ids = page(cursor);
  if (!ids.length && cursor) ids = page(0n);
  if (!ids.length) return "No pending contributions";
  const offset = Number(tick % BigInt(ids.length));
  const rows = eligible(read, s, [
    ...ids.slice(offset),
    ...ids.slice(0, offset),
  ]);
  if (!rows.length)
    return "No eligible conversion: check on-chain status, remaining input, cooldown and asset approval";
  for (const row of rows) {
    if (15 - reads < 4) return "No eligible conversion: read budget exhausted";
    const plan = select(
      read,
      s,
      row,
      c,
      () => 15 - reads,
      (message) => runtime.log(message),
    );
    if (!plan) continue;
    if (plan.deadline <= BigInt(Math.floor(runtime.now().getTime() / 1000)))
      return "Skipped expired plan: check RPC block timestamp";
    const attempts = plan.fallbackRoute.backend === 0 ? 1 : 2;
    const budget =
      attempts * (s.executionGas + Math.floor(s.executionGas / 63) + 30000) +
      150000;
    if (c.writeGas <= budget)
      throw new Error("Insufficient report gas for treasury reserves");
    const chainId = c.network === "ethereum-mainnet" ? 1n : 11155111n;
    const payload = encodeAbiParameters(reportTypes, [
      chainId,
      receiver,
      row.remaining,
      plan,
    ]);
    const report = runtime.report(prepareReportRequest(payload)).result();
    const result = client
      .writeReport(runtime, {
        receiver,
        report,
        gasConfig: { gasLimit: String(c.writeGas) },
      })
      .result();
    if (
      result.txStatus !== TxStatus.SUCCESS ||
      result.receiverContractExecutionStatus === 1
    )
      throw new Error(
        "Receiver delivery failed: " + (result.errorMessage || result.txStatus),
      );
    return (
      "Report delivered for contribution " +
      row.id +
      " amount " +
      plan.amountIn +
      (result.txHash?.length ? " tx " + toHex(result.txHash) : "")
    );
  }
  return "No eligible conversion";
}
export function initWorkflow() {
  return [
    cre.handler(
      new cre.capabilities.CronCapability().trigger({ schedule }),
      run,
    ),
  ];
}
