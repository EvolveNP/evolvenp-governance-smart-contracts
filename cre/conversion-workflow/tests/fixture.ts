import {
  decodeFunctionData,
  encodeFunctionResult,
  toHex,
  type Hex,
  type Address,
} from "viem";
import { abi } from "../src/chain.ts";

export const address = (n: number) => toHex(n, { size: 20 }) as Address;
export const localTreasury = "0x1111111111111111111111111111111111111111";
export const receiver = "0x2222222222222222222222222222222222222222";
export type Scenario = {
  timestamp?: bigint;
  paused?: boolean;
  remaining?: bigint;
  blocked?: boolean;
  reject?: boolean;
  emptyResponse?: boolean;
  reads?: number;
  unapproved?: boolean;
  readyAt?: bigint;
};
export function respond(data: Hex, scenario: Scenario): Hex {
  const { functionName, args } = decodeFunctionData({ abi, data });
  function result(value: unknown): Hex {
    return encodeFunctionResult({
      abi,
      functionName,
      result: value,
    } as Parameters<typeof encodeFunctionResult>[0]);
  }
  switch (functionName) {
    case "aggregate3":
      return result(
        args[0].map((x) => ({
          success: true,
          returnData: respond(x.callData, scenario),
        })),
      );
    case "treasury":
      return result(localTreasury);
    case "conversionPaused":
      return result(!!scenario.paused);
    case "conversionOperators":
      return result(!scenario.blocked);
    case "contributionCount":
      return result(1n);
    case "usdc":
      return result(address(10003));
    case "weth":
      return result(address(4));
    case "safeguards":
      return result([
        10n ** 16n,
        2n * 10n ** 16n,
        5n * 10n ** 16n,
        1800,
        120,
        3600,
        1500000,
        1n,
      ]);
    case "getRoutingIntegration":
      return result({
        universalRouter: address(5),
        v3Quoter: address(6),
        v3Factory: address(7),
      });
    case "getCurrentBlockTimestamp":
      return result(scenario.timestamp ?? 1700000000n);
    case "getBasefee":
      return result(1000000000n);
    case "contributions":
      return result([
        1n,
        address(1),
        address(10002),
        1000n,
        1n,
        scenario.remaining ?? 1000n,
        0n,
        scenario.readyAt ?? 0n,
        0,
      ]);
    case "assetAllowed":
      return result(true);
    case "getPool":
      return result(address(args[2]));
    case "routingPermission":
      return result(toHex(scenario.unapproved ? 0 : 1, { size: 32 }));
    case "quoteExactInput": {
      const fee = parseInt(args[0].slice(42, 48), 16);
      const output =
        args[1] === 10n ** 18n
          ? 3000000000n
          : fee === 500 && args[0].length === 88
            ? args[1]
            : (args[1] * 995n) / 1000n;
      return result([output, [], [], 100000n]);
    }
    case "attemptRoutedConversion":
      if (scenario.emptyResponse) return "0x";
      return result(!scenario.reject && args[0].amountIn <= 500n);
  }
}
