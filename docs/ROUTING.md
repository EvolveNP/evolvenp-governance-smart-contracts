# Routed conversion with 1inch and Uniswap V3 fallback

The current implementation supports full-fill 1inch Classic Swap and direct Uniswap V3 conversions into USDC. The planner prefers 1inch and uses V3 for an eligible fallback or standalone execution when aggregation is unavailable. Contributions, accounting, operators, signed intake quotes, ticket payments, independent TWAP safeguards, partial settlement, and failure cooldowns use the treasury proxy.

`RoutedConversion` is a statically linked execution library. It validates typed token/fee paths, checks code-pinned endpoints and pool liquidity, obtains a QuoterV2 quote, and constructs the Universal Router V3 command. `PriceReference` independently discovers eligible V3 TWAP pools. A plan can contain a primary 1inch route or V3 path and one alternative V3 path with the same input portion and minimum-output protections.

The route ABI keeps a backend ID and opaque backend data. IDs remain `None = 0`, `OneInch = 1`, `UniswapV2 = 2`, `UniswapV3 = 3`, and `UniswapV4 = 4`. IDs 1 and 3 are executable primary routes; ID 0 disables fallback. Fallback accepts V3 only. Direct V2/V4 IDs 2 and 4 remain reserved and are rejected in signed intake and retry plans. Incompatible intake quotes preserve an accepted contribution as pending.

## Future protocol support and compatibility

Future protocols can add validation and execution branches in a reviewed version of the routing library. Deploy that library and a storage-compatible treasury implementation linked to it, then have the Foundation Safe authorize the UUPS upgrade. New protocols must preserve the independent price floor, bounded execution, exact-input consumption, measured output accounting, and atomic failure rollback. Add new backend IDs at the end of the enum and version any new payload format. Keep existing inline `Integration` and `Policy` sizes fixed; growing them would shift later treasury storage. Store additional protocol configuration in new appended treasury fields or a separate ERC-7201 namespace. The current release exposes no arbitrary router/executor registration mechanism.

Existing enum values, `Policy` field order, `Integration`, `Path`, `Route`, and `Plan` layouts remain stable. The integration ABI continues to contain `(oneInchRouter, universalRouter, v2Factory, v4StateView, v4Quoter, v3Quoter, v3Factory)`. New configuration calls require the three inactive endpoints to be zero and validate/pin the 1inch and V3 endpoints. A new deployment config can omit inactive fields. An existing proxy upgraded from the older multi-protocol implementation uses the 1inch/V3 execution policy. While paused, governance can replace its integration tuple with zero inactive endpoints. Historical hook permission storage is retained and can be revoked; new hook grants are rejected. Storage compatibility must still be checked against the actual deployed implementation before any production upgrade.

For a proxy currently running the V3-only implementation, deploy the restored routing library and a compatible treasury implementation, then have the Foundation Safe approve the UUPS upgrade. While paused, configure `oneInchRouter` together with the three V3 endpoints and resume conversions after verification. The planner additionally needs `ONE_INCH_API_KEY` and a nonempty `oneInchProtocols` list to obtain aggregation quotes.

## Deployment and upgrades

The treasury uses OpenZeppelin UUPS behind OpenZeppelin’s `ERC1967Proxy`. The proxy constructor initializes the Foundation, USDC and WETH addresses, safeguards, routing integrations, conversion operators and routing permissions in the deployment transaction. Conversions start paused. The implementation locks its own initializer.

The Solidity Foundry script `script/DeployTreasury.s.sol:DeployTreasury` validates configuration, deploys the implementation and initialized proxy, and verifies their initial state. Foundry automatically deploys and links `RoutedConversion` as the first deployment transaction. Run from the repository root with the default Foundry profile.

Install dependencies and prepare configuration.

```sh
npm ci --ignore-scripts
cp config/deployment.example.json config/deployment.local.json
forge build --sizes
```

Fill in the config's chain ID, deployer, Foundation Safe, token addresses, and the 1inch and V3 endpoints (`oneInchRouter`, `universalRouter`, `v3Quoter`, and `v3Factory`). Replace every zero-address placeholder. Integer settings are decimal strings. Percentage fractions use `1e18 = 100%`; the sample's 1% slippage and 2% impact/deviation values are illustrative settings requiring deployment-specific review. The sample time windows, retry delay, gas budget, and liquidity threshold also require review. Use verified USDC/WETH endpoints for the selected network.

`operators` is an address array. `permissions` is an array of `{ "kind": 0, "target": "0x..." }` for approved intermediate tokens. Empty arrays are valid. Up to four distinct intermediate tokens are supported. This configuration controls initial contract settings. The planner prefers 1inch with an optional V3 fallback.

Set `RPC_URL`, `DEPLOYER_ADDRESS`, and `DEPLOYER_ACCOUNT` in your shell. `DEPLOYER_ADDRESS` must match the config and the selected Foundry keystore account. The Foundation address must expose a valid Safe owner set and threshold. Before creating the treasury, the script checks the chain, deployed token/endpoint code, safeguard ranges, V3 factory compatibility, operators, and routing permissions. Endpoint identity and supported router ABI versions require deployment review.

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

## Safe configuration and price references

The initializer installs the conversion safeguards, router/quoter/factory, operators, and intermediate-token permissions. The Foundation Safe manages these settings.

- `setRoutingIntegration` requires paused conversions. Populate `oneInchRouter`, `universalRouter`, `v3Quoter`, and `v3Factory`; set the three inactive protocol endpoints to zero. Each active endpoint must contain code. QuoterV2 must report the configured V3 factory. Runtime hashes are pinned and rechecked during execution/reference discovery.
- `setRoutingPermission(0, token, allowed)` manages up to four intermediate tokens while paused. Permission ID 1 is reserved. ID 2 supports revocation of historical hook permissions only.
- `setConversionOperator` manages authorized retry submitters and intake quote signers. The Foundation retains operator authority.
- `setSafeguards` configures slippage, fee-inclusive impact shortfall, reference deviation, TWAP duration, deadline bound, retry delay, execution gas and minimum liquidity.
- `setAssetAllowed` manages intake and conversion eligibility. Enable WETH for ETH intake. `setConversionPaused` stops conversions while eligible contributions and settled-USDC grant payments remain available.

Use a reviewed Universal Router compatible with its V3 exact-input command and the configured V3 factory. Factory authenticity and the router's internal configuration require deployment review. A code hash pins runtime code; endpoints behind independently upgradeable proxies require review of their own upgrade governance.

Reference discovery considers direct asset/USDC V3 pools at fee tiers 100, 500, 3000, and 10000, requiring current liquidity, sufficient observations, and harmonic-mean liquidity. It chooses the deepest eligible direct reference, favoring lower fees on ties. If necessary, it checks approved intermediate tokens in registry order for a complete two-hop reference. Locked pools, missing references, excessive spot-to-TWAP deviation, and unsuitable liquidity block conversion before execution. Reference routes and execution paths are independent.

## Planner-backed conversion at intake

For 1inch-first execution with optional Uniswap V3 fallback, call `planIntake({ contributor, asset, amount, nativeETH }, context, signer)` from `script/routing/cli.mjs`. The service prefers a valid 1inch quote and attaches a V3 fallback when its quote meets the shared minimum. If aggregation is unavailable or returns incompatible calldata, the service selects V3 directly. V3 alternatives are ranked by estimated output after gas. It signs the selected plan with a currently authorized conversion operator and simulates the donor transaction before returning `{ quote, gasLimit }`. ERC-20 simulation requires the donor to have the tokens and to have approved the treasury proxy. For native ETH, set `nativeETH: true` and the planner quotes WETH.

Submit the result from the donor account using `contribute(asset, amount, quote)` or `contributeETH(quote)` with the quoted ETH value and gas limit. The EIP-712 signature binds the quote to the chain, proxy, signer, donor, asset, amount, and complete route plan. The quote includes a unique salt and a deadline. The treasury enforces the same TWAP floor, route checks, and settlement checks as operator retries. Stale, invalid, and reused quotes leave accepted funds pending. If the primary swap fails, the signed plan can specify an alternative V3 path. If both fail, the normal retry delay applies. Both methods return the contribution ID and whether the quoted portion settled. USDC contributions are credited directly.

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

## Plan encoding and execution

Backend data is `abi.encode(Path(tokens, fees, tickSpacings, hooks, hookData))`. A V3 path has two to four distinct deployed token addresses, starts with the contribution asset, ends with USDC, has one uint24 fee per hop, and has empty tick-spacing/hook/hook-data arrays. Intermediate tokens require governance approval. Payload size is limited to 8192 bytes. ETH is wrapped into WETH before planning and execution.

For 1inch, backend data is the complete generic `swap(address executor,(address srcToken,address dstToken,address srcReceiver,address dstReceiver,uint256 amount,uint256 minReturnAmount,uint256 flags),bytes)` calldata. The configured router is code-pinned. Source token, USDC output, exact input portion, source receiver equal to executor, treasury destination, zero flags, and a minimum at least equal to the common floor are enforced. Partial fills, extra ETH, Permit2, and optimized `unoswap` selectors are unsupported. Only the selected input portion is approved, approval is cleared after success, and reported spend/output must match measured settlement. Internal executor programs are opaque; protocol filters apply offchain. The example protocol filter allows Uniswap V2/V3/V4 liquidity through 1inch while direct typed execution remains V3-only.

A retry plan contains `(contributionId, amountIn, deadline, minimumUSDC, primary, fallbackRoute)`. Input portions must be positive, within the pending balance, and at most `uint128.max`. The deadline must be within `maxDeadlineDelay`. A fallback is either `None` with empty data or a typed V3 route. The planner selects distinct paths and ranks alternatives by estimated net USDC.

The treasury takes the strongest applicable plan/TWAP/impact floor. Each V3 candidate also enforces its quote-derived slippage floor. Percentage settings use `1e18 = 100%`; amounts use their token's base units. Every successful candidate must consume exactly its input portion and increase treasury USDC by the measured proceeds. Existing USDC balances cannot satisfy a candidate's output floor. Router input dust causes failure.

Both candidates are validated before execution. A failed 1inch self-call rolls back approval and asset changes before V3 starts. A failed primary self-call rolls back its transfers and state before the separately gas-bounded alternative starts. Primary success completes the attempt. Overall execution failure leaves funds pending and records one cooldown. Successful partial settlement leaves its remainder eligible immediately. Invalid plans or references revert before swapping and can leave no recorded cooldown. A whole-transaction revert persists no bookkeeping.

`RouteAttemptFailed` identifies a failed candidate. `RouteSettled` identifies backend 1 or 3 and whether fallback was used. `ContributionConverted` records actual input/output and remaining input. `ConversionFailed` records the next retry time. Decode these events and reconcile state when determining settlement; a successful outer receipt may contain an unsuccessful conversion attempt.

## Quote planner and polling worker

Install the pinned dependencies with `npm ci --ignore-scripts`. Copy `config/routing.example.json` into a deployment-specific config and fill in the proxy and operator addresses. Configure `MAINNET_RPC_URL`; the planner currently requires Ethereum mainnet. Set `ONE_INCH_API_KEY` for Classic Swap quotes and configure `oneInchProtocols` in the worker config. A broadcasting worker additionally uses `CONVERSION_PRIVATE_KEY` in its server environment. Intake quote signing uses an authorized service-side signer supplied to `planIntake`.

```sh
npm run routing:plan -- --config=config/routing.local.json --contribution=1
```

Planning is read-only by default. `--broadcast` sends the simulated operator transaction. `--watch` runs bounded round-robin polling instead of `--contribution`. The worker persists an atomic cursor, rereads contribution state, and checks at most `batchSize` contributions per cycle. Keep one active signer worker per deployment/state file or supply external nonce coordination.

Discovery considers configured V3 fee tiers and approved intermediate tokens, bounded by `maxCandidates`. Portions are capped at `uint128.max` and reduced with fresh quotes when simulation rejects a larger portion, up to `maxPortionChecks`. Gas is valued through a WETH/USDC quote. V3 quotes are obtained from the configured quoter. The service calls the authenticated 1inch Classic Swap v6.1 quote/swap endpoints server-side, validates returned calldata, and simulates the full transaction. API failures or unsupported optimized selectors leave direct V3 discovery available. Keep API credentials in the server environment.

The worker submits `attemptRoutedConversion` from an authorized operator and checks settlement events after confirmation. Quotes, references and fees can change before inclusion, so the contract validates again. Service hosting, signer funding, monitoring, applications, and Safe proposal collection use their own infrastructure.

## Verification

```sh
forge fmt --check
forge test --offline --no-match-contract '.*Fork.*' -vv
npm run test:routing
```

Optional real-contract V3 fork tests require `MAINNET_RPC_URL` and an archive RPC supporting `MAINNET_FORK_BLOCK`. They exercise signed ETH/ERC-20 intake through 1inch and V3, plus partial conversion followed by V3 retry through the configured Universal Router. The 1inch fork cases use the deployed generic router with a test-only executor routing through real V3; commercial API route programs still require a live credential check. The test file pins its deployments and block; choose compatible reviewed endpoints for production.
