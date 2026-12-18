import assert from "node:assert/strict";
import { getNetwork } from "@chainlink/cre-sdk";
import {
  test,
  EvmMock,
  HttpActionsMock,
  newTestRuntime,
  REPORT_METADATA_HEADER_LENGTH,
} from "@chainlink/cre-sdk/test";
import { decodeAbiParameters, toHex, keccak256 } from "viem";
import { run, configSchema } from "../src/workflow.ts";
import { reportTypes } from "../src/planner.ts";
import { respond, receiver, type Scenario } from "./fixture.ts";
import { simulationError } from "../src/chain.ts";
import local from "../config.local.json";

function simulate(scenario: Scenario = {}, graphError = false, rpc = false) {
  const config = configSchema.parse({ ...local, sepoliaPreflight: rpc });
  const runtime = newTestRuntime(
    null,
    { timeProvider: () => 1700000011000 },
    config,
  );
  const evm = EvmMock.testInstance(
    getNetwork({ chainFamily: "evm", chainSelectorName: config.network })!
      .chainSelector.selector,
  );
  let reads = 0,
    writes = 0;
  const http = HttpActionsMock.testInstance();
  http.sendRequest = (req) => {
    const payload = JSON.parse(Buffer.from(req.body).toString());
    if (payload.method === "eth_call") {
      const [call, block] = payload.params;
      assert.equal(call.from, receiver);
      assert.equal(call.to, config.treasury);
      assert.equal(call.gas, toHex(config.writeGas));
      assert.equal(block, "latest");
      const reply = scenario.reject
        ? { error: { data: "0x769d11e4" } }
        : { result: respond(call.data, scenario) };
      return {
        statusCode: 200,
        body: Buffer.from(
          JSON.stringify({ id: 1, jsonrpc: "2.0", ...reply }),
        ).toString("base64"),
      };
    }
    const { variables } = payload;
    assert.equal(variables.now, String(scenario.timestamp ?? 1700000000n));
    assert.equal(variables.treasury, config.treasury);
    const response = graphError
      ? { errors: [{ message: "indexing failed" }] }
      : { data: { contributions: [{ contributionId: "1" }] } };
    return {
      statusCode: 200,
      body: Buffer.from(JSON.stringify(response)).toString("base64"),
    };
  };
  evm.callContract = (req) => {
    reads++;
    assert.equal(toHex(req.call!.from), receiver);
    const data = respond(toHex(req.call!.data), scenario);
    return { data: Buffer.from(data.slice(2), "hex").toString("base64") };
  };
  evm.writeReport = (req) => {
    writes++;
    assert.equal(toHex(req.receiver), receiver);
    const payload = toHex(
      req.report!.rawReport.slice(REPORT_METADATA_HEADER_LENGTH),
    );
    assert.equal(
      keccak256(payload),
      "0x56f827ab79e6f6994ed122aabb1b4b3858766cab42a9caefe4b484b171ec4750",
    );
    const [chain, target, remaining, plan] = decodeAbiParameters(
      reportTypes,
      payload,
    ) as readonly [bigint, string, bigint, import("../src/planner.ts").Plan];
    assert.equal(chain, 11155111n);
    assert.equal(target, receiver);
    assert.equal(remaining, 1000n);
    assert.equal(plan.contributionId, 1n);
    assert.equal(plan.deadline, 1700000110n);
    assert.equal(plan.amountIn, 500n);
    assert.equal(plan.minimumUSDC, 495n);
    assert.equal(plan.primary.backend, 2);
    assert.equal(plan.fallbackRoute.backend, 2);
    assert.notEqual(plan.primary.data, plan.fallbackRoute.data);
    return {
      txStatus: "TX_STATUS_SUCCESS",
      receiverContractExecutionStatus:
        "RECEIVER_CONTRACT_EXECUTION_STATUS_SUCCESS",
    };
  };
  const message = run(runtime);
  assert.ok(reads <= 15);
  return { message, reads, writes, logs: runtime.getLogs() };
}

test("CRE simulation: subgraph to partial conversion report and simulated delivery", () => {
  const result = simulate();
  assert.equal(result.writes, 1);
  console.log("Simulated delivery", result);
});
test("CRE simulation: skip paused, revoked, stale, cooling down, unapproved and failed routes", () => {
  for (const s of [
    { paused: true },
    { blocked: true },
    { remaining: 0n },
    { readyAt: 1800000000n },
    { unapproved: true },
    { reject: true },
  ]) {
    assert.equal(simulate(s).writes, 0);
  }
});
test("CRE simulation: reject GraphQL errors", () => {
  assert.throws(() => simulate({}, true));
});
test("CRE uses chain time for cooldown and skips expired reports", () => {
  assert.equal(simulate({ readyAt: 1700000005n }).writes, 0);
  const stale = simulate({ timestamp: 1699999900n });
  assert.equal(stale.writes, 0);
  assert.match(stale.message, /expired/);
});
test("CRE distinguishes missing routes, false simulations and custom errors", () => {
  assert.match(
    simulate({ unapproved: true }).logs.join(" "),
    /No approved route/,
  );
  assert.match(
    simulate({ reject: true }).logs.join(" "),
    /Simulation returned false/,
  );
  assert.equal(
    simulationError({ cause: { data: "0x769d11e4" } }),
    "InvalidDeadline",
  );
  assert.equal(
    simulationError(new Error("private RPC URL")),
    "no revert selector available",
  );
});
test("CRE distinguishes empty treasury replies from reverts and transport errors", () => {
  const result = simulate({ emptyResponse: true });
  assert.equal(result.writes, 0);
  assert.match(result.logs.join(" "), /decoding treasury response \(0 bytes\)/);
  assert.equal(
    simulationError(new Error("execution reverted")),
    "execution reverted without selector",
  );
  assert.equal(
    simulationError(new Error("RPC timeout https://example.com/private")),
    "RPC timeout",
  );
  assert.equal(simulationError({ data: "0x769d11e40000" }), "InvalidDeadline");
});

test("Sepolia preflight uses receiver and explicit gas and fails closed on revert", () => {
  assert.equal(simulate({}, false, true).writes, 1);
  const result = simulate({ reject: true }, false, true);
  assert.equal(result.writes, 0);
  assert.match(result.logs.join(" "), /InvalidDeadline/);
});
