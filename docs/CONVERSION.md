# Asset conversion to USDC (legacy single-pool mode)

The current multi-venue implementation is documented in [ROUTING.md](ROUTING.md). This page describes legacy compatibility before routed endpoints are configured. Configuring routed mode disables the legacy attempt entry point to prevent bypassing its independent oracle policy. The original internally inlined library remains for that mode; routed execution uses a statically linked library.

## Implemented scope

`FoundationGrantTreasury` imports the internal `AssetConversion` library. Its functions compile into the treasury; no separately deployed library or exchange adapter is required. Supported swaps are direct, exact-input Uniswap V3 pools from a contributed token (including WETH) to the fixed USDC token. Multi-hop paths, Universal Router commands, cross-chain routes, and signed-order execution are not supported.

This implementation uses the **original V3 SwapRouter** `exactInputSingle` ABI, including its deadline field, and **QuoterV2**. SwapRouter02 and Universal Router have different ABIs and must not be substituted. Minimal interfaces are in `src/interfaces/IUniswapV3.sol`. Reference documentation: [SwapRouter interface](https://github.com/Uniswap/v3-periphery/blob/main/contracts/interfaces/ISwapRouter.sol), [QuoterV2 interface](https://github.com/Uniswap/v3-periphery/blob/main/contracts/interfaces/IQuoterV2.sol), and [Uniswap Ethereum deployments](https://developers.uniswap.org/docs/protocols/v3/deployments/v3-ethereum-deployments).

Contribution intake does not initiate a swap. A separate authorized transaction selects a pending contribution, an approved pool, a portion, and a deadline:

```solidity
bool success = treasury.attemptConversion(contributionId, pool, amountIn, deadline);
```

The Foundation Safe or an operator appointed by the Safe may call this function. Operators have no configuration or withdrawal permissions. Pool/portion selection and transaction submission are offchain work; no scheduler, route-discovery service, or Chainlink Automation integration is implemented here.

## Foundation Safe setup

Conversions start paused, with no endpoints, limits, pools, or operators enabled. The constructor remains `(foundationSafe, usdc, weth)`.

Execute these configuration calls through the Foundation Safe:

1. `setConversionIntegration(AssetConversion.Integration(router, quoter, factory))`. All endpoints must have code; router/quoter must report the configured factory. Review and verify the actual endpoint code separately; matching getters alone do not establish authenticity.
2. `setSafeguards(limits)` using the struct below. Production values require approval; the constructor installs no numeric defaults.
3. `setAssetAllowed(asset, true)` for each accepted input token.
4. `setConversionPool(asset, pool, true)`. The pool must contain precisely that input asset and USDC and match the configured factory's `getPool` for its fee tier. WETH-to-USDC requires a WETH pool.
5. `setConversionOperator(serviceWallet, true)` if an automated submitting service will be used. The Safe itself may execute conversions without being appointed.
6. `setConversionPaused(false)` only after configuration review and integrated testing.

Endpoint changes require `setConversionPaused(true)` first. The Safe can then install compatible endpoints, review/revoke existing pool approvals, and unpause. Pool/asset approvals and pending records are preserved across a pause. This is a single-integration pause/configuration mechanism; the spec's richer integration registry and explicit `beginRepair`/`completeRepair` workflow remain future work.

## Shared safeguards

Percentages use an 18-decimal fraction with `BPS = 1e18` representing 100%. For example, `1e16` is 1%, `5e15` is 0.5%, and `1e14` is one basis point. `slippage`, `maxPriceImpact`, and `maxDeviation` are `uint256` fields. This changes the safeguards ABI and replaces the former `*Bps` field names; callers must supply the scaled values. Token amounts remain in their original base units.

```solidity
AssetConversion.Safeguards({
    slippage: /* approved quote slippage, 0 <= value < 1e18 */,
    maxPriceImpact: /* approved fee-inclusive price impact, 0 <= value < 1e18 */,
    maxDeviation: /* approved deviation from pool TWAP, 0 <= value < 1e18 */,
    twapWindow: /* nonzero lookback in seconds */,
    maxDeadlineDelay: /* nonzero maximum seconds ahead of execution */,
    retryDelay: /* nonzero cooldown after a recorded failed attempt */,
    executionGasLimit: /* 100_000..5_000_000 gas for the atomic helper */,
    minLiquidity: /* nonzero V3 liquidity units, not token value or USD TVL */
})
```

These placeholders are a schema, not a copy-and-run Solidity configuration. Test settings are examples for verification only, not recommended production thresholds.

Every conversion enforces:

- Existing pending contribution, positive portion within its remaining balance, current asset approval, eligible retry time, approved pool, and enabled integration.
- Fixed input token, USDC output, treasury recipient, and configured router. Callers supply no exchange calldata or alternate destination.
- Deadline not in the past and no further ahead than the shared limit. Operators must set a short explicit deadline; transaction submission delays cannot extend it.
- Minimum current active liquidity and harmonic mean liquidity over the TWAP window. These are V3 liquidity units. They are not a substitute for checking the actual portion's price impact.
- Pool oracle observations covering `[now - twapWindow, now]`. Insufficient history or invalid observations block execution. The oracle extrapolates to the current block using V3 observation semantics, so no offchain quote timestamp is trusted.
- Spot output and independently obtained QuoterV2 output both within the configured TWAP deviation.
- Quote output no worse than the shared price-impact bound relative to current marginal pool price. Impact is conservatively **fee-inclusive**, so a fee tier alone can exceed an overly tight bound.
- Minimum output is the maximum of the quote slippage floor, spot impact floor, and TWAP deviation floor. Actual settlement must independently meet that minimum, even if the router returns success.
- Router approval restricted to this portion, followed by clearing residual approval. USDC is never an input or approved to the router.
- Exact input balance decrease, actual USDC balance increase, and equality between reported and measured proceeds. Pre-existing USDC or unsolicited balances are excluded from settlement accounting.
- Reentrancy protection around the outer transaction and a self-only swap helper.

TWAP/reference math and pool prices operate in token base units, including unequal input/output decimals. No assumed 18-decimal scaling is applied to USDC. Tick math and full-precision multiplication use the vendored Uniswap math subset documented in `lib/uniswap-math/README.md`. TWAP logic follows [Uniswap's oracle methodology](https://github.com/Uniswap/v3-periphery/blob/main/contracts/libraries/OracleLibrary.sol), including negative tick rounding and cumulative wraparound.

The reference is the approved pool's own TWAP, not an external USD oracle. Long-duration manipulation of the same pool can affect both execution and reference. Board review must assess the pool, observation history, lookback, liquidity, limits, and economic manipulation cost. Tokens without a suitable direct USDC pool and reference remain pending. External reference sources and multi-hop support require further implementation.

QuoterV2 is executed onchain here to avoid trusting service quotes. It simulates the selected portion and can be expensive; its published interface cautions against onchain use for gas efficiency. The explicit execution gas budget bounds this cost, but operators must simulate realistic transactions and choose appropriate gas. A future validated quoting mechanism could reduce this cost without weakening the onchain checks.

## Settlement and failures

On success, the selected input portion is deducted from its contribution and aggregate pending balance, actual proceeds are added to `cumulativeUSDC` and `availableUSDC`, and `ContributionConverted` is emitted. The contribution completes only at zero remaining input. A successful partial conversion leaves its remainder immediately eligible for another independently checked attempt.

Invalid authorization, ID, amount, route, deadline, paused state, or cooldown reverts before swapping and creates no new retry delay. Market checks and exchange execution occur inside a gas-bounded self-call. A caught inner failure rolls back its transfers and approvals, increments `failedAttempts`, advances `nextAttemptAt` by the shared retry delay, emits `ConversionFailed`, and returns `false`. Prior settled portions remain intact.

The outer function reserves gas for failure bookkeeping. If the entire transaction reverts, no new cooldown or event persists. Failure events intentionally omit external revert bytes to avoid copying unbounded data; operators can simulate/debug transactions to diagnose the failing check. Receipt transaction success alone does not prove conversion success: inspect the returned result during simulation and the conversion/failure event after execution.

Authorized operators can trigger failed attempts and cooldowns; therefore they remain an operational liveness trust boundary. Revoke a faulty operator through Safe. No safeguard weakens with repeated failures or waiting time. There is no global queue scan: one blocked contribution cannot prevent another from being submitted.

## Verification

Local checks:

```sh
forge fmt --check
forge build --offline --sizes
forge test --offline -vv
```

Tests cover full/partial conversions, WETH, decimals and token ordering, TWAP rounding, market limits, actual output floors, incorrect input spending, false router reports, cooldowns, inner out-of-gas, reentrancy, blocked contributions, permissions, endpoint/pool restrictions, and existing intake behavior.

The optional real-contract test uses `MAINNET_RPC_URL` and defaults to mainnet block `21_000_000` (archive RPC required). It skips when the variable is absent. It performs only local fork transactions and never broadcasts:

```sh
MAINNET_RPC_URL='<your archive RPC URL>' forge test --offline --match-contract AssetConversionForkTest -vv
```

`MAINNET_FORK_BLOCK` can override the pinned block when using a recent-state public endpoint. Record the chosen block with test results. Production release still requires approved configuration, end-to-end automation testing, and security review.

The 18-decimal safeguard implementation passed 80 local tests and the real V3 WETH/USDC fork test at Ethereum block `26_341_493` (81 total). Tests include sub-basis-point slippage precision and percentage bounds. Formatting and optimized contract-size checks passed; treasury runtime size is 14,361 bytes with Solidity 0.8.27 and optimizer runs 200.
