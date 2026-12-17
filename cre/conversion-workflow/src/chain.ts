import {
  decodeFunctionResult,
  encodeFunctionData,
  parseAbi,
  zeroAddress,
  type Address,
  type Hex,
} from "viem";
import {
  makePlan,
  rank,
  planTuple,
  candidates,
  packed,
  SCALE,
  type Path,
  type Quote,
} from "./planner.ts";

export const multicall = "0xca11bde05977b3631167028862be2a173976ca11" as const;
export const abi = parseAbi([
  "function aggregate3((address target,bool allowFailure,bytes callData)[] calls) payable returns ((bool success,bytes returnData)[] results)",
  "function getBasefee() view returns (uint256)",
  "function treasury() view returns (address)",
  "function conversionPaused() view returns (bool)",
  "function conversionOperators(address) view returns (bool)",
  "function contributionCount() view returns (uint256)",
  "function usdc() view returns (address)",
  "function weth() view returns (address)",
  "function safeguards() view returns (uint256,uint256,uint256,uint32,uint32,uint32,uint32,uint128)",
  "function getRoutingIntegration() view returns ((address universalRouter,address v3Quoter,address v3Factory))",
  "function contributions(uint256) view returns (uint256,address,address,uint256,uint256,uint256,uint256,uint256,uint8)",
  "function assetAllowed(address) view returns (bool)",
  "function routingPermission(uint8,address) view returns (bytes32)",
  "function getPool(address,address,uint24) view returns (address)",
  "function quoteExactInput(bytes,uint256) returns (uint256,uint160[],uint32[],uint256)",
  `function attemptRoutedConversion(${planTuple} plan) returns (bool)`,
]);
export type Reader = (target: Address, data: Hex) => Hex;
type Call = { target: Address; callData: Hex; allowFailure: boolean };
function batch(read: Reader, calls: Call[]) {
  const data = read(
    multicall,
    encodeFunctionData({ abi, functionName: "aggregate3", args: [calls] }),
  );
  const result = decodeFunctionResult({
    abi,
    functionName: "aggregate3",
    data,
  });
  if (result.length !== calls.length) throw new Error("Incomplete batch");
  return result.map((r, i) => {
    if (!r.success && !calls[i].allowFailure)
      throw new Error("Required state read failed");
    return r.success ? r.returnData : undefined;
  });
}
const call = (target: Address, callData: Hex, allowFailure = false): Call => ({
  target,
  callData,
  allowFailure,
});
export function state(read: Reader, t: Address, receiver: Address) {
  const [
    binding,
    paused,
    allowed,
    count,
    stable,
    wrapped,
    limits,
    endpoints,
    base,
  ] = batch(read, [
    call(receiver, encodeFunctionData({ abi, functionName: "treasury" })),
    call(t, encodeFunctionData({ abi, functionName: "conversionPaused" })),
    call(
      t,
      encodeFunctionData({
        abi,
        functionName: "conversionOperators",
        args: [receiver],
      }),
    ),
    call(t, encodeFunctionData({ abi, functionName: "contributionCount" })),
    call(t, encodeFunctionData({ abi, functionName: "usdc" })),
    call(t, encodeFunctionData({ abi, functionName: "weth" })),
    call(t, encodeFunctionData({ abi, functionName: "safeguards" })),
    call(t, encodeFunctionData({ abi, functionName: "getRoutingIntegration" })),
    call(multicall, encodeFunctionData({ abi, functionName: "getBasefee" })),
  ]);
  if (
    decodeFunctionResult({
      abi,
      functionName: "treasury",
      data: binding!,
    }).toLowerCase() !== t.toLowerCase()
  )
    throw new Error("Wrong receiver treasury");
  if (
    decodeFunctionResult({
      abi,
      functionName: "conversionPaused",
      data: paused!,
    }) ||
    !decodeFunctionResult({
      abi,
      functionName: "conversionOperators",
      data: allowed!,
    })
  )
    return null;
  const [slippage, , , , maxDeadlineDelay, , executionGas] =
    decodeFunctionResult({ abi, functionName: "safeguards", data: limits! });
  return {
    t,
    slippage,
    maxDeadlineDelay,
    executionGas,
    count: decodeFunctionResult({
      abi,
      functionName: "contributionCount",
      data: count!,
    }),
    usdc: decodeFunctionResult({ abi, functionName: "usdc", data: stable! }),
    weth: decodeFunctionResult({ abi, functionName: "weth", data: wrapped! }),
    base: decodeFunctionResult({
      abi,
      functionName: "getBasefee",
      data: base!,
    }),
    ...decodeFunctionResult({
      abi,
      functionName: "getRoutingIntegration",
      data: endpoints!,
    }),
  };
}
type State = NonNullable<ReturnType<typeof state>>;

export function eligible(read: Reader, s: State, ids: bigint[], now: bigint) {
  const rows = batch(
    read,
    ids.map((id) =>
      call(
        s.t,
        encodeFunctionData({ abi, functionName: "contributions", args: [id] }),
      ),
    ),
  );
  const pending = rows.flatMap((data, i) => {
    const [id, , asset, , , remaining, , next, status] = decodeFunctionResult({
      abi,
      functionName: "contributions",
      data: data!,
    });
    return id === ids[i] &&
      status === 0 &&
      remaining > 0n &&
      next <= now &&
      asset !== s.usdc
      ? [{ id, asset, remaining }]
      : [];
  });
  if (!pending.length) return [];
  const allowed = batch(
    read,
    pending.map(({ asset }) =>
      call(
        s.t,
        encodeFunctionData({
          abi,
          functionName: "assetAllowed",
          args: [asset],
        }),
      ),
    ),
  );
  return pending.filter((_, i) =>
    decodeFunctionResult({
      abi,
      functionName: "assetAllowed",
      data: allowed[i]!,
    }),
  );
}

function approved(read: Reader, s: State, paths: Path[]) {
  const hops = paths.flatMap((p) =>
    p.fees.map((fee, i) =>
      call(
        s.v3Factory,
        encodeFunctionData({
          abi,
          functionName: "getPool",
          args: [p.tokens[i], p.tokens[i + 1], fee],
        }),
      ),
    ),
  );
  const pools = batch(read, hops).map((data) =>
    decodeFunctionResult({ abi, functionName: "getPool", data: data! }),
  );
  const permission = (kind: number, target: Address) =>
    call(
      s.t,
      encodeFunctionData({
        abi,
        functionName: "routingPermission",
        args: [kind, target],
      }),
    );
  const [bridge, ...ok] = batch(read, [
    permission(0, s.weth),
    ...pools.map((pool) => permission(1, pool)),
  ]).map(
    (data) =>
      BigInt(
        decodeFunctionResult({
          abi,
          functionName: "routingPermission",
          data: data!,
        }),
      ) === 1n,
  );
  let at = 0;
  return paths.filter((path) => {
    const start = at;
    at += path.fees.length;
    return (
      (path.fees.length === 1 || bridge) &&
      path.fees.every(
        (_, i) => pools[start + i] !== zeroAddress && ok[start + i],
      )
    );
  });
}

export type Settings = {
  fees: number[];
  bridgeFees: number[][];
  gasFee: number;
  priorityFeeWei: string;
  portionChecks: number;
  deadlineSeconds: number;
};
export function select(
  read: Reader,
  s: State,
  row: { asset: Address; id: bigint; remaining: bigint },
  now: bigint,
  c: Settings,
  readsLeft: () => number,
) {
  const gasPath = { tokens: [s.weth, s.usdc], fees: [c.gasFee] };
  const paths = approved(read, s, [
    ...candidates(row.asset, s.usdc, s.weth, c.fees, c.bridgeFees),
    gasPath,
  ]);
  const priceAvailable = paths.includes(gasPath);
  const routes = paths.filter((p) => p !== gasPath);
  if (!routes.length) return null;
  const quote = (p: Path, n: bigint) =>
    call(
      s.v3Quoter,
      encodeFunctionData({
        abi,
        functionName: "quoteExactInput",
        args: [packed(p), n],
      }),
      true,
    );
  const deadline =
    now + BigInt(Math.min(s.maxDeadlineDelay, c.deadlineSeconds));
  let amount = row.remaining < 1n << 128n ? row.remaining : (1n << 128n) - 1n;
  for (
    let step = 0;
    step < c.portionChecks && amount > 0n;
    step++, amount /= 2n
  ) {
    if (readsLeft() < 2) break;
    const calls = routes.map((path) => quote(path, amount));
    if (priceAvailable) calls.push(quote(gasPath, SCALE));
    const values = batch(read, calls).map((data) =>
      data
        ? decodeFunctionResult({ abi, functionName: "quoteExactInput", data })
        : undefined,
    );
    const price = priceAvailable ? (values.pop()?.[0] ?? 0n) : 0n;
    const quotes: Quote[] = values.flatMap((v, i) =>
      v ? [{ path: routes[i], output: v[0], gas: v[3] }] : [],
    );
    const ranked = rank(quotes, s.base + BigInt(c.priorityFeeWei), price);
    for (
      let attempt = 0;
      attempt < 2 && ranked.length;
      attempt++, ranked.shift()
    ) {
      if (readsLeft() < 1) return null;
      const plan = makePlan(row.id, amount, deadline, s.slippage, ranked);
      if (!plan) break;
      try {
        const data = read(
          s.t,
          encodeFunctionData({
            abi,
            functionName: "attemptRoutedConversion",
            args: [plan],
          }),
        );
        if (
          decodeFunctionResult({
            abi,
            functionName: "attemptRoutedConversion",
            data,
          })
        )
          return plan;
      } catch {
        /* A stale route or price can revert the simulation. */
      }
    }
  }
  return null;
}
