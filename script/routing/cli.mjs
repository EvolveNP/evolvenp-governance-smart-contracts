import { readFile, writeFile, rename } from "node:fs/promises";
import { pathToFileURL } from "node:url";
import {
  Contract,
  JsonRpcProvider,
  Wallet,
  getAddress,
} from "ethers";
import {
  BACKEND,
  SCALE,
  discoverPaths,
  packedV3,
  selectCandidates,
  buildPlan,
} from "./planner.mjs";

const V3 = [
  "function quoteExactInput(bytes,uint256) returns(uint256,uint160[],uint32[],uint256)",
  "function quoteExactInputSingle((address tokenIn,address tokenOut,uint256 amountIn,uint24 fee,uint160 sqrtPriceLimitX96)) returns(uint256,uint160,uint32,uint256)",
];
const json = (value) =>
  JSON.stringify(
    value,
    (_, item) => (typeof item === "bigint" ? item.toString() : item),
    2,
  );

/** Quote a direct V3 alternative, subject to treasury simulation and onchain validation. */
async function nativeQuote(candidate, amount, context) {
  const result = await context.v3.quoteExactInput.staticCall(
    packedV3(candidate.path),
    amount,
  );
  return {
    ...candidate,
    expectedOut: result[0],
    estimatedGas: result[3] + 160000n,
  };
}

/** Builds and simulates one portion. Returns no plan if markets, references, or route policy block it. */
export async function planContribution(id, context) {
  const { treasury, provider, operator } = context;
  const [contribution, paused, limits, block] = await Promise.all([
    treasury.contributions(id),
    treasury.conversionPaused(),
    treasury.safeguards(),
    provider.getBlock("latest"),
  ]);
  if (
    paused ||
    contribution.id === 0n ||
    contribution.status !== 0n ||
    contribution.nextAttemptAt > BigInt(block.timestamp) ||
    !(await treasury.assetAllowed(contribution.asset))
  )
    return null;
  return findPlan(
    contribution,
    context,
    limits,
    async (plan, gasLimit) =>
      (await treasury.attemptRoutedConversion.staticCall(plan, {
        from: operator,
        gasLimit,
      }))
        ? { plan, gasLimit }
        : null,
  );
}

/** Prepare a wallet transaction without signing or broadcasting it. */
export async function prepareContribution(input, context) {
  const { treasury } = context;
  const contributor = getAddress(input.contributor);
  const amount = BigInt(input.amount);
  if (amount <= 0n) throw new Error("Contribution amount must be positive");
  const { authorization } = input;
  if (!authorization) throw new Error("Screening authorization required");
  const nativeETH = input.nativeETH ?? false;
  const asset = nativeETH ? undefined : getAddress(input.asset);
  let routed;
  let reason = "no-route";
  try {
    routed = await planIntake({ contributor, amount, asset, nativeETH, authorization }, context);
  } catch {
    // Routing services are optional. Deposit errors must still reach the caller.
    reason = "planning-unavailable";
  }

  const plan = routed?.plan ?? {
    contributionId: 0n,
    amountIn: 0n,
    deadline: 0n,
    minimumUSDC: 0n,
    primary: { backend: BACKEND.NONE, data: "0x" },
    fallbackRoute: { backend: BACKEND.NONE, data: "0x" },
  };
  const options = { from: contributor };
  if (nativeETH) options.value = amount;
  if (routed) options.gasLimit = routed.gasLimit;
  const method = nativeETH ? treasury.contributeETH : treasury.contribute;
  const args = nativeETH ? [plan, authorization, options] : [asset, amount, plan, authorization, options];
  // planIntake already simulated a routed call with these arguments.
  if (!routed) await method.staticCall(...args);
  const transaction = await method.populateTransaction(...args);
  return { transaction, plan, mode: routed ? "swap" : "deposit", reason: routed ? null : reason };
}

/** Simulate intake from the contributor account before an ID exists. */
export async function planIntake(
  { contributor, asset, amount, authorization, nativeETH = false },
  context,
) {
  const { treasury } = context;
  const [paused, limits, usdc] = await Promise.all([
    treasury.conversionPaused(),
    treasury.safeguards(),
    treasury.usdc(),
  ]);
  contributor = getAddress(contributor);
  asset = nativeETH ? getAddress(await treasury.weth()) : getAddress(asset);
  amount = BigInt(amount);
  if (
    paused ||
    amount <= 0n ||
    asset === getAddress(usdc) ||
    !(await treasury.assetAllowed(asset))
  )
    return null;
  return findPlan(
    { id: 0n, asset, remainingInput: amount },
    context,
    limits,
    async (plan, routeGas) => {
      const gasLimit = routeGas + 700000n;
      const options = { from: contributor, gasLimit };
      const [, converted] = nativeETH
        ? await treasury.contributeETH.staticCall(plan, authorization, {
            ...options,
            value: amount,
          })
        : await treasury.contribute.staticCall(asset, amount, plan, authorization, options);
      return converted ? { plan, gasLimit } : null;
    },
  );
}

async function findPlan(contribution, context, limits, acceptPlan) {
  const { treasury, provider, config, integration } = context;
  const contractFactory =
    context.contractFactory ??
    ((target, abi) => new Contract(target, abi, provider));
  context.v3 = contractFactory(integration.v3Quoter, V3);
  const usdc = await treasury.usdc(),
    weth = await treasury.weth();
  const feeData = await provider.getFeeData();
  const gasPrice = feeData.maxFeePerGas ?? feeData.gasPrice;
  if (gasPrice == null) throw new Error("Missing gas-price estimate");
  const gasQuote = await context.v3.quoteExactInputSingle.staticCall({
    tokenIn: weth,
    tokenOut: usdc,
    amountIn: SCALE,
    fee: config.gasPriceFeeTier ?? 500,
    sqrtPriceLimitX96: 0,
  });
  if (gasQuote[0] <= 0n) throw new Error("Missing ETH/USDC gas valuation");
  const intermediates = [];
  for (const token of config.intermediates ?? []) {
    if ((await treasury.routingPermission(0, token)) !== "0x" + "00".repeat(32))
      intermediates.push(token);
  }
  const paths = discoverPaths(
    contribution.asset,
    usdc,
    intermediates,
    config.feeTiers ?? [100, 500, 3000, 10000],
    config.maxCandidates ?? 32,
  );
  const factory = contractFactory(integration.v3Factory, [
    "function getPool(address,address,uint24) view returns (address)",
  ]);
  const native = [];
  const approvals = new Map();
  for (const candidate of paths) {
    const { tokens, fees } = candidate.path;
    let approved = true;
    for (let i = 0; i < fees.length; i++) {
      const key = [tokens[i], tokens[i + 1]].sort().join(":") + ":" + fees[i];
      if (!approvals.has(key)) {
        const pool = await factory.getPool(tokens[i], tokens[i + 1], fees[i]);
        approvals.set(key, BigInt(await treasury.routingPermission(1, pool)) === 1n);
      }
      if (!approvals.get(key)) {
        approved = false;
        break;
      }
    }
    if (approved) native.push(candidate);
  }
  if (!native.length) return null;
  let amount =
    contribution.remainingInput < 1n << 128n
      ? contribution.remainingInput
      : (1n << 128n) - 1n;
  const maxSearch = config.maxPortionChecks ?? 8;
  if (!Number.isInteger(maxSearch) || maxSearch < 1 || maxSearch > 16)
    throw new Error("Invalid portion search bound");
  for (let check = 0; check < maxSearch && amount > 0n; check++, amount /= 2n) {
    // Sequential RPC work keeps per-cycle load bounded. An unavailable source cannot stop other quotes.
    const candidates = [];
    for (const candidate of native) {
      try {
        candidates.push(await nativeQuote(candidate, amount, context));
      } catch {
        /* unavailable pool */
      }
    }
    while (candidates.length) {
      let selected;
      try {
        selected = selectCandidates(
          candidates,
          gasPrice,
          gasQuote[0],
          limits.slippage,
        );
      } catch {
        break;
      }
      const latest = await provider.getBlock("latest");
      const ttl = Math.min(
        Number(limits.maxDeadlineDelay),
        config.deadlineSeconds ?? 60,
      );
      if (ttl < 1) throw new Error("Invalid execution deadline");
      const deadline = BigInt(latest.timestamp + ttl);
      const plan = buildPlan(
        contribution.id,
        amount,
        deadline,
        selected,
      );
      // Reference discovery can inspect up to 36 V3 pools before the gas-bounded swaps.
      const gasLimit =
        2n *
          (limits.executionGasLimit + limits.executionGasLimit / 63n + 30000n) +
        2500000n;
      try {
        const accepted = await acceptPlan(plan, gasLimit);
        if (accepted) return accepted;
      } catch {
        /* route/policy/reference may have changed; try another candidate */
      }
      // selectCandidates clones entries; remove by the stable backend/data identity.
      const index = candidates.findIndex(
        (candidate) =>
          candidate.backend === selected.primary.backend &&
          candidate.data === selected.primary.data,
      );
      candidates.splice(index, 1);
    }
  }
  return null;
}

/** Runs a read-only planner by default; broadcasting requires both --broadcast and the dedicated signer variable. */
export async function main(argumentsList = process.argv.slice(2)) {
  const configPath = argumentsList
    .find((argument) => argument.startsWith("--config="))
    ?.slice(9);
  if (!configPath)
    throw new Error(
      "Usage: --config=deployment.json --contribution=ID [--broadcast] [--watch]",
    );
  const config = JSON.parse(await readFile(configPath, "utf8"));
  const provider = new JsonRpcProvider(process.env.MAINNET_RPC_URL);
  if (
    !process.env.MAINNET_RPC_URL ||
    (await provider.getNetwork()).chainId !== 1n
  )
    throw new Error("Ethereum mainnet RPC required");
  const broadcast = argumentsList.includes("--broadcast"),
    watch = argumentsList.includes("--watch");
  const wallet = broadcast
    ? new Wallet(process.env.CONVERSION_PRIVATE_KEY, provider)
    : undefined;
  const operator = getAddress(wallet?.address ?? config.operator);
  const artifact = JSON.parse(
    await readFile(
      new URL(
        "../../out/FoundationGrantTreasury.sol/FoundationGrantTreasury.json",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const address = getAddress(config.treasury);
  const treasury = new Contract(address, artifact.abi, provider);
  if (
    operator !== getAddress(await treasury.foundationAddress()) &&
    !(await treasury.conversionOperators(operator))
  )
    throw new Error("Operator is not authorized");
  const integration = await treasury.getRoutingIntegration();
  const context = {
    treasury,
    provider,
    config,
    integration,
    operator,
    address,
  };
  const requested = argumentsList
    .find((argument) => argument.startsWith("--contribution="))
    ?.slice(15);
  if (!watch && !requested)
    throw new Error("Supply --contribution=ID or --watch");
  if (watch && requested)
    throw new Error("--watch cannot be combined with --contribution");
  const statePath = config.stateFile ?? ".routing-state.json";
  let cursor = 1n;
  if (watch) {
    try {
      cursor = BigInt(JSON.parse(await readFile(statePath, "utf8")).cursor);
    } catch (error) {
      if (error.code !== "ENOENT") throw error;
    }
  }
  do {
    const count = await treasury.contributionCount();
    const batchSize = config.batchSize ?? 8;
    if (!Number.isInteger(batchSize) || batchSize < 1 || batchSize > 64)
      throw new Error("Invalid batch size");
    for (
      let index = 0;
      index < (watch ? batchSize : 1) && count > 0n;
      index++
    ) {
      if (cursor < 1n || cursor > count) cursor = 1n;
      const id = requested ? BigInt(requested) : cursor;
      const prepared = await planContribution(id, context);
      if (prepared) {
        if (broadcast) {
          const transaction = await treasury
            .connect(wallet)
            .attemptRoutedConversion(prepared.plan, {
              gasLimit: prepared.gasLimit,
            });
          const receipt = await transaction.wait(config.confirmations ?? 2);
          const settled = receipt.logs.some((log) => {
            try {
              return (
                getAddress(log.address) === address &&
                treasury.interface.parseLog(log)?.name === "RouteSettled"
              );
            } catch {
              return false;
            }
          });
          console.log(
            json({
              contributionId: id,
              transactionHash: receipt.hash,
              settled,
            }),
          );
        } else
          console.log(
            json({
              contributionId: id,
              plan: prepared.plan,
              gasLimit: prepared.gasLimit,
              to: address,
              value: "0",
              data: treasury.interface.encodeFunctionData(
                "attemptRoutedConversion",
                [prepared.plan],
              ),
            }),
          );
      }
      cursor = id + 1n;
      if (watch) {
        await writeFile(statePath + ".tmp", json({ cursor }));
        await rename(statePath + ".tmp", statePath);
      }
    }
    if (!watch) break;
    if (requested)
      throw new Error("--watch cannot be combined with --contribution");
    const pollMs = config.pollMs ?? 30000;
    if (!Number.isInteger(pollMs) || pollMs < 1000)
      throw new Error("Invalid poll interval");
    await new Promise((resolve) => setTimeout(resolve, pollMs));
    context.integration = await treasury.getRoutingIntegration();
  } while (true);
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  main().catch(() => {
    console.error(
      "Routing stopped: check configuration, RPC availability, and operator funding.",
    );
    process.exitCode = 1;
  });
}
