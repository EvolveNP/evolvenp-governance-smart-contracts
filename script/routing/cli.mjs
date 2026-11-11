import { readFile, writeFile, rename } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';
import { Contract, JsonRpcProvider, Wallet, getAddress, ZeroAddress } from 'ethers';
import { BACKEND, SCALE, discoverPaths, encodePath, packedV3, oneInchRequest, validateAggregationResponse, selectCandidates, buildPlan } from './planner.mjs';

const V3 = ['function quoteExactInput(bytes,uint256) returns(uint256,uint160[],uint32[],uint256)',
  'function quoteExactInputSingle((address tokenIn,address tokenOut,uint256 amountIn,uint24 fee,uint160 sqrtPriceLimitX96)) returns(uint256,uint160,uint32,uint256)'];
const V2_FACTORY = ['function getPair(address,address) view returns(address)'];
const V2_PAIR = ['function getReserves() view returns(uint112,uint112,uint32)', 'function token0() view returns(address)'];
const V4_QUOTER = ['function quoteExactInput((address exactCurrency,(address intermediateCurrency,uint24 fee,int24 tickSpacing,address hooks,bytes hookData)[] path,uint128 exactAmount)) returns(uint256,uint256)'];
const json = value => JSON.stringify(value, (_, item) => typeof item === 'bigint' ? item.toString() : item, 2);

/** Quotes a typed native path; all quotes remain subject to treasury simulation and onchain validation. */
async function nativeQuote(candidate, amount, context) {
  if (candidate.backend === BACKEND.V3) {
    const result = await context.v3.quoteExactInput.staticCall(packedV3(candidate.path), amount);
    return { ...candidate, expectedOut: result[0], estimatedGas: result[3] + 160000n };
  }
  if (candidate.backend === BACKEND.V4) {
    const path = candidate.path;
    const keys = path.fees.map((fee, index) => ({ intermediateCurrency: path.tokens[index + 1], fee,
      tickSpacing: path.tickSpacings[index], hooks: path.hooks[index], hookData: path.hookData[index] }));
    const result = await context.v4.quoteExactInput.staticCall({ exactCurrency: path.tokens[0], path: keys, exactAmount: amount });
    return { ...candidate, expectedOut: result[0], estimatedGas: result[1] + 180000n };
  }
  let expectedOut = amount;
  for (let index = 0; index + 1 < candidate.path.tokens.length; index++) {
    const input = candidate.path.tokens[index], output = candidate.path.tokens[index + 1];
    const pairAddress = await context.v2.getPair(input, output);
    if (pairAddress === ZeroAddress) throw new Error('Missing V2 pair');
    const pair = context.contractFactory ? context.contractFactory(pairAddress, V2_PAIR) : new Contract(pairAddress, V2_PAIR, context.provider);
    const [reserves, token0] = await Promise.all([pair.getReserves(), pair.token0()]);
    const [inputReserve, outputReserve] = getAddress(input) === getAddress(token0) ? reserves : [reserves[1], reserves[0]];
    if (!inputReserve || !outputReserve) throw new Error('Empty V2 pair');
    const withFee = expectedOut * 997n;
    expectedOut = withFee * outputReserve / (inputReserve * 1000n + withFee);
  }
  return { ...candidate, expectedOut, estimatedGas: 180000n + BigInt(candidate.path.tokens.length - 2) * 80000n };
}

/** Builds and simulates one portion. Returns no plan if markets, references, or route policy block it. */
export async function planContribution(id, context) {
  const { treasury, provider, config, integration, operator, apiKey } = context;
  const [contribution, paused, limits, block] = await Promise.all([
    treasury.contributions(id), treasury.conversionPaused(), treasury.safeguards(), provider.getBlock('latest'),
  ]);
  if (paused || contribution.id === 0n || contribution.status !== 0n
      || contribution.nextAttemptAt > BigInt(block.timestamp) || !await treasury.assetAllowed(contribution.asset)) return null;
  const v3Integration = await treasury.conversionIntegration();
  const contractFactory = context.contractFactory ?? ((target, abi) => new Contract(target, abi, provider));
  context.v3 = contractFactory(v3Integration.quoter, V3);
  context.v2 = contractFactory(integration.v2Factory, V2_FACTORY);
  context.v4 = contractFactory(integration.v4Quoter, V4_QUOTER);
  const usdc = await treasury.usdc(), weth = await treasury.weth();
  const feeData = await provider.getFeeData();
  const gasPrice = feeData.maxFeePerGas ?? feeData.gasPrice;
  if (gasPrice == null) throw new Error('Missing gas-price estimate');
  const gasQuote = await context.v3.quoteExactInputSingle.staticCall({ tokenIn: weth, tokenOut: usdc,
    amountIn: SCALE, fee: config.gasPriceFeeTier ?? 500, sqrtPriceLimitX96: 0 });
  if (gasQuote[0] <= 0n) throw new Error('Missing ETH/USDC gas valuation');
  const intermediates = [];
  for (const token of config.intermediates ?? []) {
    if (await treasury.routingPermission(0, token) !== '0x' + '00'.repeat(32)) intermediates.push(token);
  }
  const native = discoverPaths(contribution.asset, usdc, intermediates,
    config.feeTiers ?? [100, 500, 3000, 10000], config.maxCandidates ?? 32);
  const v4Paths = (config.v4Paths ?? []).filter(path => getAddress(path.tokens[0]) === getAddress(contribution.asset)
    && getAddress(path.tokens.at(-1)) === getAddress(usdc));
  for (const path of v4Paths.slice(0, 16)) native.push({ backend: BACKEND.V4, path, data: encodePath(path) });
  let amount = contribution.remainingInput < (1n << 128n) ? contribution.remainingInput : (1n << 128n) - 1n;
  const maxSearch = config.maxPortionChecks ?? 8;
  if (!Number.isInteger(maxSearch) || maxSearch < 1 || maxSearch > 16) throw new Error('Invalid portion search bound');
  for (let check = 0; check < maxSearch && amount > 0n; check++, amount /= 2n) {
    // Sequential RPC work keeps per-cycle load bounded. An unavailable source cannot stop other quotes.
    const candidates = [];
    for (const candidate of native) {
      try { candidates.push(await nativeQuote(candidate, amount, context)); } catch { /* unavailable pool */ }
    }
    if (apiKey && Array.isArray(config.oneInchProtocols) && config.oneInchProtocols.length) {
      try {
        const quote = await oneInchRequest('quote', { src: contribution.asset, dst: usdc, amount,
          protocols: config.oneInchProtocols.join(','), includeGas: true }, apiKey, context.fetcher);
        candidates.push({ backend: BACKEND.ONE_INCH, data: '1inch', expectedOut: BigInt(quote.dstAmount),
          estimatedGas: BigInt(quote.gas ?? 350000) + 180000n });
      } catch { /* independent native discovery remains available */ }
    }
    while (candidates.length) {
      let selected;
      try { selected = selectCandidates(candidates, gasPrice, gasQuote[0], limits.slippage); }
      catch { break; }
      let aggregationRoute;
      if (selected.primary.backend === BACKEND.ONE_INCH) {
        try {
          const response = await oneInchRequest('swap', { src: contribution.asset, dst: usdc, amount,
            from: context.address, origin: operator, receiver: context.address, minReturn: selected.minimum,
            protocols: config.oneInchProtocols.join(','), allowPartialFill: false, usePermit2: false,
            disableEstimate: true }, apiKey, context.fetcher);
          aggregationRoute = validateAggregationResponse(response, { router: integration.oneInchRouter,
            asset: contribution.asset, usdc, treasury: context.address, amount, minimum: selected.minimum });
          if (await treasury.routingPermission(1, aggregationRoute.executor) === '0x' + '00'.repeat(32)) throw new Error('Unapproved executor');
        } catch {
          const failedIndex = candidates.findIndex(candidate => candidate.backend === selected.primary.backend && candidate.data === selected.primary.data);
          candidates.splice(failedIndex, 1); continue;
        }
      }
      const latest = await provider.getBlock('latest');
      const ttl = Math.min(Number(limits.maxDeadlineDelay), config.deadlineSeconds ?? 60);
      if (ttl < 1) throw new Error('Invalid execution deadline');
      const deadline = BigInt(latest.timestamp + ttl);
      const plan = buildPlan(id, amount, deadline, selected, aggregationRoute);
      const gasLimit = 2n * (limits.executionGasLimit + limits.executionGasLimit / 63n + 30000n) + 800000n;
      try {
        if (await treasury.attemptRoutedConversion.staticCall(plan, { from: operator, gasLimit })) return { plan, gasLimit };
      } catch { /* route/policy/reference may have changed; try another candidate */ }
      // selectCandidates clones entries; remove by the stable backend/data identity.
      const index = candidates.findIndex(candidate => candidate.backend === selected.primary.backend && candidate.data === selected.primary.data);
      candidates.splice(index, 1);
    }
  }
  return null;
}

/** Runs a read-only planner by default; broadcasting requires both --broadcast and the dedicated signer variable. */
export async function main(argumentsList = process.argv.slice(2)) {
  const configPath = argumentsList.find(argument => argument.startsWith('--config='))?.slice(9);
  if (!configPath) throw new Error('Usage: --config=deployment.json --contribution=ID [--broadcast] [--watch]');
  const config = JSON.parse(await readFile(configPath, 'utf8'));
  const provider = new JsonRpcProvider(process.env.MAINNET_RPC_URL);
  if (!process.env.MAINNET_RPC_URL || (await provider.getNetwork()).chainId !== 1n) throw new Error('Ethereum mainnet RPC required');
  const broadcast = argumentsList.includes('--broadcast'), watch = argumentsList.includes('--watch');
  const wallet = broadcast ? new Wallet(process.env.CONVERSION_PRIVATE_KEY, provider) : undefined;
  const operator = getAddress(wallet?.address ?? config.operator);
  const artifact = JSON.parse(await readFile(new URL('../../out/FoundationGrantTreasury.sol/FoundationGrantTreasury.json', import.meta.url), 'utf8'));
  const address = getAddress(config.treasury);
  const treasury = new Contract(address, artifact.abi, provider);
  if (operator !== getAddress(await treasury.foundationAddress()) && !await treasury.conversionOperators(operator)) throw new Error('Operator is not authorized');
  const integration = await treasury.getRoutingIntegration();
  const context = { treasury, provider, config, integration, operator, address, apiKey: process.env.ONE_INCH_API_KEY };
  const requested = argumentsList.find(argument => argument.startsWith('--contribution='))?.slice(15);
  if (!watch && !requested) throw new Error('Supply --contribution=ID or --watch');
  if (watch && requested) throw new Error('--watch cannot be combined with --contribution');
  const statePath = config.stateFile ?? '.routing-state.json';
  let cursor = 1n;
  if (watch) {
    try { cursor = BigInt(JSON.parse(await readFile(statePath, 'utf8')).cursor); }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
  }
  do {
    const count = await treasury.contributionCount();
    const batchSize = config.batchSize ?? 8;
    if (!Number.isInteger(batchSize) || batchSize < 1 || batchSize > 64) throw new Error('Invalid batch size');
    for (let index = 0; index < (watch ? batchSize : 1) && count > 0n; index++) {
      if (cursor < 1n || cursor > count) cursor = 1n;
      const id = requested ? BigInt(requested) : cursor;
      const prepared = await planContribution(id, context);
      if (prepared) {
        if (broadcast) {
          const transaction = await treasury.connect(wallet).attemptRoutedConversion(prepared.plan, { gasLimit: prepared.gasLimit });
          const receipt = await transaction.wait(config.confirmations ?? 2);
          const settled = receipt.logs.some(log => { try { return getAddress(log.address) === address && treasury.interface.parseLog(log)?.name === 'RouteSettled'; } catch { return false; } });
          console.log(json({ contributionId: id, transactionHash: receipt.hash, settled }));
        } else console.log(json({ contributionId: id, plan: prepared.plan, gasLimit: prepared.gasLimit,
          to: address, value: '0', data: treasury.interface.encodeFunctionData('attemptRoutedConversion', [prepared.plan]) }));
      }
      cursor = id + 1n;
      if (watch) { await writeFile(statePath + '.tmp', json({ cursor })); await rename(statePath + '.tmp', statePath); }
    }
    if (!watch) break;
    if (requested) throw new Error('--watch cannot be combined with --contribution');
    const pollMs = config.pollMs ?? 30000;
    if (!Number.isInteger(pollMs) || pollMs < 1000) throw new Error('Invalid poll interval');
    await new Promise(resolve => setTimeout(resolve, pollMs));
    context.integration = await treasury.getRoutingIntegration();
  } while (true);
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  main().catch(() => { console.error('Routing stopped: check configuration, RPC/API availability, and operator funding.'); process.exitCode = 1; });
}
