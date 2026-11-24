# Routed conversion: 1inch with independent Uniswap fallback

## Implemented stages

1. `PriceReference` provides automatic V3 TWAP reference discovery independently of execution venues.
2. `OneInchConversion` decodes and validates full-fill Classic Swap generic calldata; configured endpoints are pinned by runtime hash.
3. `RoutedConversion` supports bounded direct/multi-hop Uniswap V3 paths across factory fee tiers without per-pool board approval.
4. `attemptRoutedConversion` provides a separately gas-bounded primary and optional Uniswap fallback, with atomic rollback and a common minimum.
5. Typed V2 and V4 paths are implemented. V4 supports initialized ERC-20-denominated pools, with no hook or a separately reviewed, code-pinned hook.
6. The Node planner prefers 1inch with an eligible V3 fallback, validates and simulates plans, and can run a bounded persistent polling worker.

Contribution intake, ticket payment, and contribution accounting remain at the treasury address. No deployment, live worker startup, API-key use, or mainnet transaction broadcast is performed by adding this code.

## Deployment and upgrades

The treasury uses OpenZeppelin UUPS behind OpenZeppelin’s `ERC1967Proxy`. The proxy constructor initializes the Foundation, USDC and WETH addresses, safeguards, routing integrations, conversion operators and routing permissions in the deployment transaction. Conversions start paused. The implementation locks its own initializer.

The Solidity Foundry script `script/DeployTreasury.s.sol:DeployTreasury` validates configuration, deploys the implementation and initialized proxy, and verifies their initial state. Foundry automatically deploys and links `RoutedConversion` as the first deployment transaction. Run from the repository root with the default Foundry profile.

Install dependencies and prepare configuration.

```sh
npm ci --ignore-scripts
cp config/deployment.example.json config/deployment.local.json
forge build --sizes
```

Fill in the config's chain ID, deployer, Foundation Safe, token addresses, and all seven routing endpoints. Replace every zero-address placeholder. Integer settings are decimal strings. Percentage fractions use `1e18 = 100%`; the sample's 1% slippage and 2% impact/deviation values are illustrative settings requiring deployment-specific review. The sample time windows, retry delay, gas budget, and liquidity threshold also require review. Use verified USDC/WETH endpoints for the selected network.

`operators` is an address array. `permissions` is an array of `{ "kind": 0, "target": "0x..." }` for approved intermediate tokens, or kind `2` for V4 hooks. Empty arrays are valid. Up to four distinct intermediate tokens are supported. This configuration controls initial contract settings. The 1inch-first/V3-fallback preference belongs to the separate routing planner.

Set `RPC_URL`, `DEPLOYER_ADDRESS`, and `DEPLOYER_ACCOUNT` in your shell. `DEPLOYER_ADDRESS` must match the config and the selected Foundry keystore account. The Foundation address must expose a valid Safe owner set and threshold. Before creating the treasury, the script checks the chain, deployed token/endpoint code, safeguard ranges, V3 factory compatibility, matching V4 PoolManager addresses, operators, and routing permissions. Endpoint identity and supported router ABI versions require deployment review.

Simulate the full deployment on the RPC-backed EVM fork.

```sh
forge script script/DeployTreasury.s.sol:DeployTreasury \
  --sig 'run(string)' config/deployment.local.json \
  --rpc-url "$RPC_URL" --sender "$DEPLOYER_ADDRESS"
```

Broadcast using the matching keystore account.

```sh
forge script script/DeployTreasury.s.sol:DeployTreasury \
  --sig 'run(string)' config/deployment.local.json \
  --rpc-url "$RPC_URL" --sender "$DEPLOYER_ADDRESS" \
  --account "$DEPLOYER_ACCOUNT" --broadcast --slow
```

Foundry prompts for the keystore password. An optional `--password-file` supplies it from a local protected file. The deployer needs ETH for all three contract creations. Foundry reports estimated gas before submission. Preserve the config, source revision, compiler settings, and Foundry-generated `broadcast/` and `cache/` deployment records until completion. The script returns and logs the library, implementation, and proxy addresses and their runtime code hashes. Only the proxy is used for contributions, approvals, routing requests, and grant payments.

If broadcasting fails or times out, resume the same deployment using its saved transaction sequence.

```sh
forge script script/DeployTreasury.s.sol:DeployTreasury \
  --sig 'run(string)' config/deployment.local.json \
  --rpc-url "$RPC_URL" --sender "$DEPLOYER_ADDRESS" \
  --account "$DEPLOYER_ACCOUNT" --broadcast --resume --slow
```

Foundry's `--resume` submits saved transactions without running the script again and requires the recorded nonces to remain valid. Retain the original config/build and resolve competing deployer transactions before resuming. A fresh deployment invocation constructs a new sequence; recovery uses `--resume`. After completion or recovery, verify the actual chain state and save a deployment report. Set `ROUTED_CONVERSION`, `IMPLEMENTATION`, and `TREASURY_PROXY` to the addresses in the confirmed broadcast output.

```sh
forge script script/DeployTreasury.s.sol:DeployTreasury \
  --sig 'verifyAndRecord(string,address,address,address)' \
  config/deployment.local.json "$ROUTED_CONVERSION" "$IMPLEMENTATION" "$TREASURY_PROXY" \
  --libraries "src/libraries/RoutedConversion.sol:RoutedConversion:$ROUTED_CONVERSION" \
  --rpc-url "$RPC_URL"
```

This read-only chain verification writes `deployments/treasury-<chainId>.json` locally. It reads confirmed receipts from `broadcast/DeployTreasury.s.sol/<chainId>/run-latest.json` and records each address, transaction hash, creation block, runtime code hash, configuration hash, compiler metadata, and verification block. Library CREATE2 transactions are matched through Foundry metadata to their receipts by hash. A prelinked/reused library without a creation transaction in this sequence is recorded with `libraryDeploymentRecorded = false`; its original transaction and block remain absent from this report. Generate the report before starting another deployment under the same script/chain, which changes `run-latest.json`. The report's `proxyDeploymentBlock` is the subgraph start block. Archive the report and config together. Local config and reports are gitignored.

Conversions start paused and all contribution assets start disabled. After verification, the Foundation Safe enables reviewed assets with `setAssetAllowed`, including USDC and WETH when those intake paths are needed, and resumes conversions with `setConversionPaused(false)`. The report verifies the initial empty accounting state, so generate it before enabling assets, accepting contributions, or changing configuration. The deployment script performs contract creation and initialization; the planner worker and subgraph use their own startup/deployment workflows.

Run the focused Solidity deployment tests with `forge test --offline --match-contract DeployTreasuryTest -vv`.

To upgrade, deploy a compatible UUPS implementation linked to the intended routing library. Compare the new storage layout against the deployed version, including nested structs such as `RoutedConversion.Policy`, and keep the Foundation authorization in the new implementation. Then have the Foundation Safe call `upgradeToAndCall(newImplementation, data)` on the proxy with zero ETH. Use `0x` for `data` when no migration is required. A new implementation can change treasury behavior, so the Safe must review its code and linked library before approving the upgrade. Existing standalone deployments require a separate migration.

Operator retries enter through `attemptRoutedConversion`. A standalone Uniswap swap uses Uniswap as its primary backend and sets the fallback backend to `None`. Both candidates run through the self-only `executeRoutedSwap` helper.

## Safe configuration

The initializer installs the conversion settings. The Foundation can update them after deployment:

1. Configure shared safeguards with `setSafeguards`. Percentages remain `uint256` fractions scaled to `1e18 = 100%`; token amounts remain token base units.
2. Call `setRoutingIntegration` with `(oneInchRouter, universalRouter, v2Factory, v4StateView, v4Quoter, v3Quoter, v3Factory)`. All endpoints must contain code. The V3 quoter must report the configured V3 factory. Router/lens/quoter must report the same nonzero deployed V4 PoolManager. Runtime hashes are recorded and verified when each endpoint is used.
3. Call `setRoutingPermission(kind, target, allowed)`. Kinds are `Intermediate = 0` and `V4Hook = 2`. ID 1 is reserved. The Foundation can approve up to four intermediate tokens for route validation and reference discovery. Hook permissions pin current runtime hashes. No hook is allowed by default except the no-hook address. Permission changes require pause.
4. Use `setConversionOperator` to grant or revoke operator access. Enable input assets through `setAssetAllowed`, review the configuration, and unpause.

`getRoutingIntegration` and `routingPermission` support verification/discovery. Endpoints must match the Universal Router's deployed immutable V2/V3 factory settings: those internal immutables have no public factory getter, so verify deployment source/metadata as part of endpoint review. Matching V4 manager getters alone does not establish endpoint authenticity. Runtime hashes do not detect implementation changes behind a proxy; use reviewed immutable endpoints/hooks or explicitly account for their upgrade governance.

The treasury checks the configured V3 factory for a direct asset/USDC reference at fee tiers 100, 500, 3000, and 10000. It skips pools without enough current liquidity, TWAP history, or harmonic liquidity and picks the highest harmonic liquidity for each pair. Ties favor the lower fee tier. If no direct pool qualifies, the treasury tries approved intermediate tokens in registry order and uses the first with both V3 hops available. Revoking an intermediate can change registry order. The chosen pools must then pass the spot-to-TWAP deviation check. A failed deviation check or a missing reference blocks execution before either swap route runs.

ABI support is deliberately versioned:

- AggregationRouterV6 **generic** `swap(address,(address,address,address,address,uint256,uint256,uint256),bytes)` only. Optimized `unoswap*`, permits, order filling and other top-level selectors are rejected.
- Universal Router **2.0.0** command encoding. V4 exact-input structs use the original ABI without the newer `minHopPriceX36` fields. Do not substitute Universal Router 2.1.x simply because it exposes the same `execute` signature.
- V4 quoter uses the standard `QuoteExactParams(address,PathKey[],uint128)` ABI. Quoter/lens endpoints are configured and code-pinned separately.

See [1inch API parameters](https://business.1inch.com/portal/documentation/apis/swap/classic-swap/methods/v6.1/chainId/swap/method/get), [Uniswap V4 deployments](https://developers.uniswap.org/docs/protocols/v4/deployments), and the checked-in minimal interfaces in `src/interfaces/IRouting.sol`. The fork tests pin the original Universal Router at `0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af`, not a newer router with different V4 structs.

## Planner-backed conversion at intake

For 1inch-first execution with a direct Uniswap V3 fallback, call `planIntake({ contributor, asset, amount, nativeETH }, context, signer)` from `script/routing/cli.mjs`. The service prefers a valid 1inch quote and selects an eligible Uniswap V3 fallback that meets the same minimum output. If 1inch is unavailable or its calldata is incompatible, it selects V3 directly. V3 alternatives are ranked by output after estimated gas. It signs the selected plan with a currently authorized conversion operator and simulates the donor transaction before returning `{ quote, gasLimit }`. ERC-20 simulation requires the donor to have the tokens and to have approved the treasury proxy. For native ETH, set `nativeETH: true` and the planner quotes WETH.

Submit the result from the donor account using `contribute(asset, amount, quote)` or `contributeETH(quote)` with the quoted ETH value and gas limit. The EIP-712 signature binds the quote to the chain, proxy, signer, donor, asset, amount, and complete route plan. The quote includes a unique salt and a deadline. The treasury enforces the same TWAP floor, route checks, and settlement checks as operator retries. Stale, invalid, and reused quotes leave accepted funds pending. If the primary swap fails, the signed plan can specify a Uniswap fallback. If both fail, the normal retry delay applies. Both methods return the contribution ID and whether the quoted portion settled. USDC contributions are credited directly.

When a quote is unavailable, pass this empty quote. The treasury records the contribution and skips the swap.

```js
const emptyQuote = {
  signer: ZeroAddress,
  salt: ZeroHash,
  plan: {
    contributionId: 0n,
    amountIn: 0n,
    deadline: 0n,
    minimumUSDC: 0n,
    primary: { backend: 0, data: '0x' },
    fallbackRoute: { backend: 0, data: '0x' },
  },
  signature: '0x',
};
```

`ZeroAddress` and `ZeroHash` are ethers constants. Clients upgrading from the previous intake ABI must include the quote argument.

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

For 1inch, route data is the API transaction's complete generic calldata. The treasury rejects a wrong selector, input/output token, input amount, source receiver, destination receiver, flags, or minimum return. Source receiver must match the executor supplied in the calldata; destination must be the treasury. Flags must be zero: no partial fill, extra ETH, or Permit2. Only the pending input portion is approved; approval is cleared after success. Measured input spend, measured USDC proceeds and router reports must agree.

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

The authorized conversion operator can submit a generic 1inch route with any executor address. The treasury checks the configured router, outer swap parameters, and final balances. Executor programs are opaque, and the planner’s AMM protocol filter applies off-chain. Internal hops, hooks, fee recipients, and embedded order types remain outside on-chain validation. This differs from the original spec’s per-route validation requirement. The intermediate-token and hook permissions apply to typed Uniswap routes.

The TWAP sources also need economic review: a reference pool's prolonged manipulation can affect its own TWAP. The contract does not prove that an API found the globally best price. The service prioritizes 1inch and ranks eligible V3 alternatives using quotes and gas estimates; onchain enforcement protects authorized input, minimum output, accounting and custody.

## Failure behavior

API failures occur offchain: the service can select a native route directly. Invalid authorization, request shape, references or payload policy reverts before execution; suspicious data is not hidden by fallback. A route execution revert, bad settlement, or inner out-of-gas rolls back that self-call's approvals and asset movement before the second candidate starts. Separate gas budgets and an outer reserve protect fallback and bookkeeping. Primary success prevents any fallback execution. If both execution candidates fail, one overall failed attempt/cooldown is recorded and all input stays pending. A whole-transaction revert cannot persist a cooldown.

`RouteAttemptFailed` identifies a failed venue, `RouteSettled` identifies the successful venue and whether fallback was used, and the existing contribution events continue to drive receipts. Decode events to determine settlement; a successful outer transaction can legitimately contain an overall failed attempt. Grant tickets and payments are unchanged.

## Offchain planner and worker

Install the pinned dependencies with `npm ci --ignore-scripts` and build the Solidity artifacts. Copy `config/routing.example.json` to a deployment-specific file and supply the real treasury/operator addresses. The example is not deployment authorization or approved market configuration.

Environment variables:

- `MAINNET_RPC_URL`: Ethereum mainnet RPC; chain ID is checked.
- `ONE_INCH_API_KEY`: optional Classic Swap credential. If missing/unavailable, direct V3 discovery remains usable.
- `CONVERSION_PRIVATE_KEY`: required only with explicit `--broadcast`. Never put this value in a config file or source control.

Read-only planning/simulation:

```sh
npm run routing:plan -- --config=config/deployment.json --contribution=1
```

The output contains the exact treasury transaction and structured plan. It does not send it. Operator submission requires explicitly adding `--broadcast`; continuous bounded polling requires `--watch` instead of `--contribution`. The worker stores an atomic round-robin cursor and rereads authoritative contribution state after restart, so missed events do not lose contributions. It checks at most `batchSize` IDs per cycle and skips terminal, paused, disabled or cooldown entries. It is a polling worker, not a hosted service or managed keeper deployment.

Discovery considers configured fee tiers, approved configured intermediate tokens, and one-to-three-hop V3 candidates within `maxCandidates`. Portion search is bounded and obtains fresh quotes after each reduction. The example config allows 1inch to source Uniswap V2, V3 and V4 liquidity through `oneInchProtocols`; direct planner alternatives use V3 only. The contracts continue to support manually supplied typed V2/V3/V4 routes.

The planner prefers 1inch, requests aggregation calldata with treasury as caller/receiver, checks its envelope and supported generic selector, and simulates `attemptRoutedConversion` from the authorized operator before submission. Its V3 fallback must meet the common minimum derived from the primary quote. If no V3 quote meets that floor, the plan has no fallback. Unsupported optimized selectors, API errors and invalid programs are dropped; a V3 candidate can still be selected. Gas estimates for ranking V3 alternatives are valued through a WETH/USDC quote. No API key or signed response is stored in an onchain quote. Broadcasting waits for confirmations and checks the settlement event rather than assuming receipt success means conversion success.

RPC snapshots, gas estimates and the market can change before inclusion; the contract always revalidates. The service needs operator ETH, a valid API plan if aggregation is used, reviewed protocol configuration and operational monitoring. Keep one active signer worker per deployment/state file; external nonce coordination is required for multiple concurrent submitting processes. Persistent queues, private transaction delivery and alert infrastructure can be extended separately.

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

Optional real-contract fork tests use `MAINNET_RPC_URL` and `MAINNET_FORK_BLOCK`. At block `26_384_001`, tests passed against deployed 1inch V6, original Universal Router, V2/V3 pools and hookless V4 USDT/USDC liquidity. The 1inch fork test uses a test-only executor that routes through real V3; this verifies the real generic router ABI and settlement, not a live commercial-API route program. API envelopes, unavailable providers, unsupported selectors, 1inch priority, V3 fallback selection and portion reduction have isolated Node tests. Live API route validation still requires your credential.

Local verification passed 102 Solidity tests and 13 Node tests. Foundry measured 100% production coverage across all five source files, including 114/114 branches. Formatting and optimized runtime-size checks passed. The optional mainnet fork suite was skipped in this run.


The signed intake fork cases cover ETH and USDT through each of 1inch and Uniswap V2, V3, and V4. The ETH V4 case seeds a hookless WETH/USDC pool on the fork's deployed PoolManager. The 1inch cases use the deployed router and a test executor. Run the eight intake cases with an archive RPC:

```sh
MAINNET_RPC_URL="$RPC_URL" forge test --match-contract '^RoutedConversionForkTest$' --match-test '^testFork_Automatic' -vvv
```
