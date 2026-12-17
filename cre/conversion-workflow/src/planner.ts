import {
  encodeAbiParameters,
  encodePacked,
  parseAbiParameters,
  type Address,
  type Hex,
} from "viem";

export const SCALE = 10n ** 18n;
export const planTuple =
  "(uint256 contributionId,uint256 amountIn,uint256 deadline,uint256 minimumUSDC,(uint8 backend,bytes data) primary,(uint8 backend,bytes data) fallbackRoute)" as const;
export const reportTypes = parseAbiParameters(
  `uint256,address,uint256,${planTuple}`,
);
export type Path = { tokens: Address[]; fees: number[] };
export type Quote = { path: Path; output: bigint; gas: bigint };
export type Route = { backend: number; data: Hex };
export type Plan = {
  contributionId: bigint;
  amountIn: bigint;
  deadline: bigint;
  minimumUSDC: bigint;
  primary: Route;
  fallbackRoute: Route;
};

export function candidates(
  asset: Address,
  usdc: Address,
  weth: Address,
  fees: number[],
  bridges: number[][],
): Path[] {
  const paths = fees.map((fee) => ({ tokens: [asset, usdc], fees: [fee] }));
  if (asset !== weth && weth !== usdc) {
    for (const pair of bridges)
      paths.push({ tokens: [asset, weth, usdc], fees: pair });
  }
  return [...new Map(paths.map((path) => [packed(path), path])).values()];
}

export function packed({ tokens, fees }: Path) {
  return fees.length === 1
    ? encodePacked(
        ["address", "uint24", "address"],
        [tokens[0], fees[0], tokens[1]],
      )
    : encodePacked(
        ["address", "uint24", "address", "uint24", "address"],
        [tokens[0], fees[0], tokens[1], fees[1], tokens[2]],
      );
}

function route(path?: Path): Route {
  return path
    ? {
        backend: 2,
        data: encodeAbiParameters(
          parseAbiParameters("(address[] tokens,uint24[] fees)"),
          [path],
        ),
      }
    : { backend: 0, data: "0x" };
}

export function rank(quotes: Quote[], gasWei: bigint, usdcPerEth: bigint) {
  const net = (q: Quote) => q.output - (q.gas * gasWei * usdcPerEth) / SCALE;
  return quotes
    .filter((q) => q.output > 0n)
    .sort((a, b) => {
      const diff = net(b) - net(a) || b.output - a.output;
      return diff > 0n ? 1 : diff < 0n ? -1 : 0;
    });
}

export function makePlan(
  id: bigint,
  amount: bigint,
  deadline: bigint,
  slippage: bigint,
  ranked: Quote[],
): Plan | null {
  if (!ranked.length || amount <= 0n || slippage < 0n || slippage >= SCALE)
    return null;
  const minimumUSDC = (ranked[0].output * (SCALE - slippage)) / SCALE;
  if (!minimumUSDC) return null;
  const fallback = ranked
    .slice(1)
    .find(
      (q) =>
        q.output >= minimumUSDC && packed(q.path) !== packed(ranked[0].path),
    );
  return {
    contributionId: id,
    amountIn: amount,
    deadline,
    minimumUSDC,
    primary: route(ranked[0].path),
    fallbackRoute: route(fallback?.path),
  };
}
