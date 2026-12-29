import assert from "node:assert/strict";
import { test } from "@chainlink/cre-sdk/test";
import { decodeAbiParameters, parseAbiParameters } from "viem";
import { candidates, makePlan, rank, SCALE } from "../src/planner.ts";
import { configSchema } from "../src/workflow.ts";
import { address } from "./fixture.ts";
import config from "../config.local.json";

const [direct, other, bridge] = candidates(
  address(11),
  address(12),
  address(13),
  [500, 3000],
  [[500, 3000]],
);
test("gas-adjusted ranking picks a cheaper swap and preserves the common floor", () => {
  const ranked = rank(
    [
      { path: direct, output: 1000n, gas: 2n },
      { path: other, output: 1005n, gas: 10n },
    ],
    1n,
    SCALE,
  );
  assert.equal(ranked[0].path, direct);
  const plan = makePlan(3n, 100n, 200n, SCALE / 100n, ranked)!;
  assert.equal(plan.minimumUSDC, 990n);
  assert.equal(plan.fallbackRoute.backend, 2);
  assert.equal(
    makePlan(3n, 100n, 200n, 0n, [ranked[0], { ...ranked[1], output: 999n }])!
      .fallbackRoute.backend,
    0,
  );
});
test("encodes a typed two-hop path and avoids duplicate WETH on direct swaps", () => {
  const plan = makePlan(1n, 10n, 300n, 0n, [
    { path: bridge, output: 10n, gas: 0n },
  ])!;
  const [path] = decodeAbiParameters(
    parseAbiParameters("(address[] tokens,uint24[] fees)"),
    plan.primary.data,
  );
  assert.deepEqual(path.fees, [500, 3000]);
  assert.equal(path.tokens.length, 3);
  assert.equal(
    candidates(address(13), address(12), address(13), [500, 500], [[500, 500]])
      .length,
    1,
  );
});
test("rejects dust, unconfigured receivers and excessive execution budgets", () => {
  assert.equal(
    makePlan(1n, 10n, 300n, 1n, [{ path: direct, output: 1n, gas: 0n }]),
    null,
  );
  assert.throws(() => configSchema.parse({ ...config, receiver: address(0) }));
  assert.throws(() => configSchema.parse({ ...config, writeGas: 10000001 }));
  assert.throws(() => configSchema.parse({ ...config, portionChecks: 4 }));
});

test("subgraph validation works without the browser URL constructor", () => {
  const original = globalThis.URL;
  try {
    Reflect.set(globalThis, "URL", undefined);
    for (const subgraph of [
      config.subgraph,
      "https://api.studio.thegraph.com/query/45704/foundation-grant-treasury/version/latest",
    ]) {
      assert.equal(
        configSchema.safeParse({ ...config, subgraph }).success,
        true,
      );
    }
    for (const subgraph of [
      "https://",
      "https://bad host/path",
      "https://user@example.com",
      "http://example.com/graphql",
      "http://127.0.0.1:8000@example.com",
      "https://host:65536",
      "https://example..com",
      "https://host\\path",
    ]) {
      assert.equal(
        configSchema.safeParse({ ...config, subgraph }).success,
        false,
      );
    }
  } finally {
    globalThis.URL = original;
  }
});
