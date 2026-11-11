# Routed conversion: 1inch with independent Uniswap fallback

## Implemented stages

1. `PriceReference` provides Foundation-selected V3 TWAP reference paths independently of execution venues.
2. `OneInchConversion` decodes and validates full-fill Classic Swap generic calldata; reviewed executors and endpoints are pinned by runtime hash.
3. `RoutedConversion` supports bounded direct/multi-hop Uniswap V3 paths across factory fee tiers without per-pool board approval.
4. `attemptRoutedConversion` provides a separately gas-bounded primary and optional Uniswap fallback, with atomic rollback and a common minimum.
5. Typed V2 and V4 paths are implemented. V4 supports initialized ERC-20-denominated pools, with no hook or a separately reviewed, code-pinned hook.
6. The Node planner compares estimated net USDC quotes, validates and simulates plans, and can run a bounded persistent polling worker.

Contribution intake, ticket payment, and contribution accounting remain at the treasury address. No deployment, live worker startup, API-key use, or mainnet transaction broadcast is performed by adding this code.

## Deployment architecture and compatibility

The expanded implementation cannot fit in one internally inlined application: the initial unlinked build exceeded EIP-170's 24,576-byte runtime limit. `RoutedConversion` therefore uses **statically linked public Solidity library functions**, while `PriceReference` and `OneInchConversion` are internal libraries. This explicitly extends the original single-deployment design. Deploy and review the linked library before linking/deploying the treasury. The compiled link address is immutable; neither operators nor governance can replace it in an existing treasury. Library functions execute against treasury storage through compiler-generated delegatecalls; the treasury still holds all funds and enforces authorization/reentrancy checks. There is no arbitrary delegatecall entry point or developer withdrawal role.

The optimized treasury runtime is 22,348 bytes and the linked library runtime is 19,391 bytes with Solidity 0.8.27, optimizer runs 200. Record the library address, code hash, treasury link references, compiler settings, endpoint addresses and network in the deployment manifest. A changed library requires a newly linked treasury deployment, not an operator configuration update.

The new mode is opt-in through `setRoutingIntegration`. Before configuration, the original `attemptConversion` remains compatible. Once routed mode is configured, the legacy attempt entry point is disabled to prevent selecting an execution pool as a weaker replacement oracle. `executeSwap` remains self-only. The constructor and ticket APIs are unchanged. This is not an upgrade/migration mechanism for an already deployed immutable treasury.

## Safe configuration

Perform these calls through the fixed Foundation governance address while conversions are paused:

1. Configure existing `setConversionIntegration` with the reviewed original V3 SwapRouter, QuoterV2 and canonical V3 factory. Routed execution uses that factory/quoter; legacy execution uses its original router only before routed mode is enabled.
2. Configure shared safeguards with `setSafeguards`. Percentages remain `uint256` fractions scaled to `1e18 = 100%`; token amounts remain token base units.
3. Call `setRoutingIntegration` with `(oneInchRouter, universalRouter, v2Factory, v4StateView, v4Quoter)`. All endpoints must contain code. Router/lens/quoter must report the same nonzero deployed V4 PoolManager. Runtime hashes are recorded and verified when each endpoint is used.
4. Call `setRoutingPermission(kind, target, allowed)`. Kinds are `Intermediate = 0`, `OneInchExecutor = 1`, `V4Hook = 2`. Intermediates permit token paths; executor/hook permissions pin current runtime hashes. No hook is allowed by default except the no-hook address. Permission changes require pause.
5. For every accepted non-USDC asset, call `setPriceReference(asset, Path(tokens, fees))`. References must start with that asset, end with fixed USDC, contain no repeated tokens, and use one to three canonical V3 pools. This reference is chosen by governance, not supplied by the operator's execution plan. Unconfigured or invalid references block all venues.
6. Enable input assets and the submitting operator through existing setters, review the configuration, and unpause.

`getRoutingIntegration`, `getPriceReference`, and `routingPermission` support verification/discovery. Individual `conversionPools` approvals apply only to legacy execution, not factory-validated routed paths. Endpoints must match the Universal Router's deployed immutable V2/V3 factory settings: those internal immutables have no public factory getter, so verify deployment source/metadata as part of endpoint review. Matching V4 manager getters alone does not establish endpoint authenticity. Runtime hashes do not detect implementation changes behind a proxy; use reviewed immutable endpoints/executors/hooks or explicitly account for their upgrade governance.

ABI support is deliberately versioned:

- AggregationRouterV6 **generic** `swap(address,(address,address,address,address,uint256,uint256,uint256),bytes)` only. Optimized `unoswap*`, permits, order filling and other top-level selectors are rejected.
- Universal Router **2.0.0** command encoding. V4 exact-input structs use the original ABI without the newer `minHopPriceX36` fields. Do not substitute Universal Router 2.1.x simply because it exposes the same `execute` signature.
- V4 quoter uses the standard `QuoteExactParams(address,PathKey[],uint128)` ABI. Quoter/lens endpoints are configured and code-pinned separately.

See [1inch API parameters](https://business.1inch.com/portal/documentation/apis/swap/classic-swap/methods/v6.1/chainId/swap/method/get), [Uniswap V4 deployments](https://developers.uniswap.org/docs/protocols/v4/deployments), and the checked-in minimal interfaces in `src/interfaces/IRouting.sol`. The fork tests pin the original Universal Router at `0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af`, not a newer router with different V4 structs.

## Route request and settlement

```solidity
RoutedConversion.Plan({
    contributionId: contributionId,
    amountIn: portion,
    deadline: deadline,
    minimumUSDC: approvedMinimum,
    primary: primaryRoute,
    fallbackRoute: fallbackRoute
})
```

Backend IDs: `None = 0`, `OneInch = 1`, `UniswapV2 = 2`, `UniswapV3 = 3`, `UniswapV4 = 4`. A primary must be enabled; fallback is None or a Uniswap backend, never another aggregation call. Portions must be positive, within the contribution balance and at most `uint128.max`. Larger contributions are accepted at intake and converted in smaller portions.

For 1inch, route data is the API transaction's complete generic calldata. The treasury rejects a wrong selector, input/output token, input amount, source receiver, destination receiver, flags, minimum return, or executor. Source receiver must be the reviewed executor; destination must be the treasury. Flags must be zero: no partial fill, extra ETH, or Permit2. Only the pending input portion is approved; approval is cleared after success. Measured input spend, measured USDC proceeds and router reports must agree.

For Uniswap, data is `abi.encode(Path(tokens, fees, tickSpacings, hooks, hookData))`. A path contains two to four distinct tokens. Intermediate tokens require governance permission. V2 paths have no fees/hook arrays. V3 paths have one fee per hop and no hook arrays. V4 paths have a fee, positive tick spacing, approved/no hook and bounded hook data per hop. Native currency zero, interleaved V2/V3/V4 paths, split native paths and arbitrary command streams are unsupported. ETH contributions are wrapped into WETH before routing. V4 native-ETH pools are therefore outside this initial fallback subset; WETH or other ERC-20 pools are supported.

V2 pairs are factory-resolved and checked for token ordering and usable reserves; quotes use the standard 0.3% fee. V3 pools are factory-resolved across supplied fee tiers, checked for active liquidity, and independently quoted through QuoterV2. V4 PoolKeys are resolved through the configured manager/lens, checked for initialization and active liquidity, and quoted through the V4 quoter. V4 hook data is limited to 256 bytes per hop; each complete route payload is bounded to 8,192 bytes.

The treasury constructs only V2/V3 exact-input commands, or V4 SWAP_EXACT_IN + SETTLE from router balance + TAKE_ALL to the treasury. It transfers only the selected input portion to Universal Router, creates no Permit2 or standing router allowance, and requires the router input balance to return to its pre-attempt level. Every venue is checked using actual treasury balance deltas; old USDC cannot satisfy a new swap's minimum.

## Price and trust policy

Every reference hop must have sufficient current and harmonic mean liquidity and a valid observation window. Spot/reference deviation is checked per reference hop. A missing, illiquid, locked, malformed or excessively deviating reference blocks both primary and fallback before swapping, without a new cooldown.

The common minimum is the greatest of:

- TWAP output minus the shared maximum reference deviation;
- TWAP output minus `maxPriceImpact`;
- the plan's `minimumUSDC`.

For routed execution, `maxPriceImpact` conservatively bounds **fee-inclusive shortfall against the independent TWAP reference**, rather than claiming to measure every underlying aggregator pool's marginal price impact. Direct Uniswap quotes add their own quote-slippage floor. 1inch calldata must carry at least the common floor, and the submitting service requests a quote-derived minimum from the API. The API percentage format is not used: `minReturn` is supplied in output base units, avoiding confusion with 18-decimal contract fractions.

Favorable execution above the TWAP is allowed; actual output has a lower bound, not an upper-price rejection. Both candidates retain the same common minimum. Fallback does not widen slippage or ignore reference checks just because primary execution failed. It may fail when its available price is below the common approved minimum.

**Explicit aggregation trust boundary:** generic 1inch executor programs are opaque to this contract. Pinning an executor and validating its outer description plus final balances does not prove every internal hop, hook, intermediate asset, fee recipient or order type. Enabling aggregation is a governance-approved change from the original spec's per-underlying-route validation requirement. The service restricts API protocol IDs to its reviewed AMM list; this is an offchain constraint, not an onchain proof about an arbitrary executor program. If strict onchain enforcement of every underlying venue or exclusion of every embedded signed order is required, leave aggregation executors disabled until a dedicated route-program decoder is implemented and reviewed. No unchecked API payload is forwarded to an arbitrary target.

The TWAP sources also need economic review: a reference pool's prolonged manipulation can affect its own TWAP. The contract does not prove that an API found the globally best price. The service compares available quotes and gas estimates; onchain enforcement protects authorized input, minimum output, accounting and custody.

## Failure behavior

API failures occur offchain: the service can select a native route directly. Invalid authorization, request shape, references or payload policy reverts before execution; suspicious data is not hidden by fallback. A route execution revert, bad settlement, or inner out-of-gas rolls back that self-call's approvals and asset movement before the second candidate starts. Separate gas budgets and an outer reserve protect fallback and bookkeeping. Primary success prevents any fallback execution. If both execution candidates fail, one overall failed attempt/cooldown is recorded and all input stays pending. A whole-transaction revert cannot persist a cooldown.

`RouteAttemptFailed` identifies a failed venue, `RouteSettled` identifies the successful venue and whether fallback was used, and the existing contribution events continue to drive receipts. Decode events to determine settlement; a successful outer transaction can legitimately contain an overall failed attempt. Grant tickets and payments are unchanged.

## Offchain planner and worker

Install the pinned dependency with `npm ci --ignore-scripts` and build the Solidity artifacts. Copy `config/routing.example.json` to a deployment-specific file and supply the real treasury/operator addresses. The example is not deployment authorization or approved market configuration.

Environment variables:

- `MAINNET_RPC_URL`: Ethereum mainnet RPC; chain ID is checked.
- `ONE_INCH_API_KEY`: optional Classic Swap credential. If missing/unavailable, native discovery remains usable.
- `CONVERSION_PRIVATE_KEY`: required only with explicit `--broadcast`. Never put this value in a config file or source control.

Read-only planning/simulation:

```sh
npm run routing:plan -- --config=config/deployment.json --contribution=1
```

The output contains the exact treasury transaction and structured plan. It does not send it. Operator submission requires explicitly adding `--broadcast`; continuous bounded polling requires `--watch` instead of `--contribution`. The worker stores an atomic round-robin cursor and rereads authoritative contribution state after restart, so missed events do not lose contributions. It checks at most `batchSize` IDs per cycle and skips terminal, paused, disabled or cooldown entries. It is a polling worker, not a hosted service or managed keeper deployment.

Discovery considers configured fee tiers, approved configured intermediate tokens, and one-to-three-hop V2/V3 candidates within `maxCandidates`. V4 candidates are explicit/indexed PoolKeys in `v4Paths` (tokens, fees, tickSpacings, hooks, hookData); discovery cannot enumerate the entire PoolManager onchain. Configure/index any additional factory fee tiers and eligible PoolKeys as the universe grows. This searches a bounded eligible universe, not literally every pool or every possible split. V4 registry candidates are separately limited to 16. Portion search is bounded and obtains fresh quotes after each reduction.

The planner compares output net of estimated gas valued through a WETH/USDC quote, requests aggregation calldata with treasury as caller/receiver, checks its envelope and supported generic selector, checks executor permission, and simulates `attemptRoutedConversion` from the authorized operator before submission. Unsupported optimized selectors, API errors and invalid programs are dropped; a native candidate can still be selected. No API key or signed response is stored in an onchain quote. Broadcasting waits for confirmations and checks the settlement event rather than assuming receipt success means conversion success.

RPC snapshots, gas estimates and the market can change before inclusion; the contract always revalidates. The service needs operator ETH, a valid API plan if aggregation is used, reviewed executor/protocol configuration and operational monitoring. Keep one active signer worker per deployment/state file; external nonce coordination is required for multiple concurrent submitting processes. Persistent queues, private transaction delivery and alert infrastructure can be extended separately.

## Verification

```sh
forge fmt --check
forge build --offline --sizes
forge test --offline
npm run test:routing
mkdir -p .coverage
forge coverage --offline --exclude-tests --report summary --report lcov --report-file .coverage/lcov.info | tee .coverage/summary.txt
python3 script/check_coverage.py .coverage/summary.txt
```

Optional real-contract fork tests use `MAINNET_RPC_URL` and `MAINNET_FORK_BLOCK`. At block `26_384_001`, tests passed against deployed 1inch V6, original Universal Router, V2/V3 pools and hookless V4 USDT/USDC liquidity. The 1inch fork test uses a test-only reviewed executor that routes through real V3; this verifies the real generic router ABI and settlement, not a live commercial-API route program. API envelopes, unavailable providers, unsupported selectors, gas-adjusted selection and portion reduction have isolated Node tests. Live API route validation still requires your credential and selected reviewed executors.

Verified result: **154 Solidity tests passed** with the four mainnet-fork tests enabled, plus **13 Node tests passed**. The deterministic local coverage run (without RPC) reports **100% lines, statements, branches and functions across all five production source files**: 500/500 lines, 805/805 statements, 144/144 branches, 54/54 functions. `forge fmt --check`, optimized runtime-size checks, the coverage gate and local Markdown link checks passed. The local coverage run skips the optional RPC-backed suites; the separate full fork run passed at block `26_384_001`.
