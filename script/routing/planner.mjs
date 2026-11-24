import { AbiCoder, getAddress, solidityPacked } from 'ethers';

export const BACKEND = Object.freeze({ NONE: 0, ONE_INCH: 1, V2: 2, V3: 3, V4: 4 });
export const SCALE = 10n ** 18n;
export const PATH_TYPE = 'tuple(address[] tokens,uint24[] fees,int24[] tickSpacings,address[] hooks,bytes[] hookData)';
const coder = AbiCoder.defaultAbiCoder();
/** Encode only structured paths; Universal Router command bytes are constructed by Solidity. */
export function encodePath(path) {
  return coder.encode([PATH_TYPE], [{ tickSpacings: [], hooks: [], hookData: [], fees: [], ...path }]);
}

/** Rank executable V3 alternatives by estimated net USDC and then gross output. */
export function selectCandidates(candidates, gasPrice, usdcPerETH, slippage) {
  if (slippage < 0n || slippage >= SCALE) throw new Error('Invalid slippage fraction');
  const ranked = candidates.filter(candidate => candidate.expectedOut > 0n
    && candidate.backend === BACKEND.V3).map(candidate => ({
    ...candidate,
    netOut: candidate.expectedOut - candidate.estimatedGas * gasPrice * usdcPerETH / SCALE,
  })).sort((first, second) => first.netOut === second.netOut
    ? (first.expectedOut > second.expectedOut ? -1 : first.expectedOut < second.expectedOut ? 1 : 0)
    : first.netOut > second.netOut ? -1 : 1);
  if (!ranked.length) throw new Error('No eligible route quotes');
  const primary = ranked[0];
  const minimum = primary.expectedOut * (SCALE - slippage) / SCALE;
  if (minimum === 0n) throw new Error('Portion rounds to zero minimum');
  const fallback = ranked.find(candidate => candidate.backend === BACKEND.V3
    && candidate !== primary && candidate.data !== primary.data && candidate.expectedOut >= minimum);
  return { primary, fallback, minimum };
}

/** Generate bounded V3 paths across configured fee tiers and approved intermediate tokens. */
export function discoverPaths(asset, usdc, intermediates, feeTiers, maxCandidates = 32) {
  if (!Number.isInteger(maxCandidates) || maxCandidates < 1 || maxCandidates > 128
      || intermediates.length > 8 || !feeTiers.length || feeTiers.length > 16) {
    throw new Error('Invalid bounded discovery configuration');
  }
  const input = getAddress(asset), output = getAddress(usdc);
  const bridges = [...new Set(intermediates.map(getAddress))].filter(token => token !== input && token !== output);
  const tokenPaths = [[input, output], ...bridges.map(token => [input, token, output])];
  for (const first of bridges) for (const second of bridges) {
    if (first !== second) tokenPaths.push([input, first, second, output]);
  }
  const candidates = [];
  function add(path, backend) {
    if (candidates.length < maxCandidates) candidates.push({ path, backend, data: encodePath(path) });
  }
  function addFees(tokens, fees = []) {
    if (candidates.length >= maxCandidates) return;
    if (fees.length === tokens.length - 1) return add({ tokens, fees }, BACKEND.V3);
    for (const fee of feeTiers) addFees(tokens, [...fees, fee]);
  }
  for (const tokens of tokenPaths) {
    addFees(tokens);
    if (candidates.length >= maxCandidates) break;
  }
  return candidates;
}

/** Encode the V3 QuoterV2 exact-input path. */
export function packedV3(path) {
  const types = ['address'], values = [path.tokens[0]];
  for (let index = 0; index < path.fees.length; index++) {
    types.push('uint24', 'address'); values.push(path.fees[index], path.tokens[index + 1]);
  }
  return solidityPacked(types, values);
}

/** Construct a request with one common minimum; disabled fallback never contains executable data. */
export function buildPlan(id, amount, deadline, selected) {
  if (selected.primary.backend !== BACKEND.V3 || (selected.fallback && selected.fallback.backend !== BACKEND.V3)) {
    throw new Error('Only Uniswap V3 plans are supported');
  }
  return {
    contributionId: id, amountIn: amount, deadline, minimumUSDC: selected.minimum,
    primary: { backend: selected.primary.backend, data: selected.primary.data },
    fallbackRoute: selected.fallback ? { backend: selected.fallback.backend, data: selected.fallback.data }
      : { backend: BACKEND.NONE, data: '0x' },
  };
}
