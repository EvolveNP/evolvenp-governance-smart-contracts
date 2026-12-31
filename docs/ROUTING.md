# Uniswap V3 routing

The treasury converts contributions into USDC through a typed V3 path and an optional alternative V3 path. Both share the exact input amount and minimum output.

The linked `RoutedConversion` library resolves every token pair and fee through the configured factory. It checks permission and active liquidity before quoting or transferring input to the Universal Router. `PriceReference` independently filters factory results through the same pool permissions before reading prices or observations.

Use backend 2 for V3 and 0 to disable fallback. Backend 1 is reserved and rejected.

## Pool permissions and compatibility

While paused, the Foundation Safe calls `setRoutingPermission(1, pool, true)` for each reviewed pool address. The contract reads token0, token1 and fee and verifies the exact factory registration. Approval covers both directions of this pair at that fee. Other fee tiers require separate approvals. Revoke with `false`. Check `routingPermission(1, pool)` for the current factory. Changing factories selects a separate permission set. Returning to a previous factory restores its permissions.

The integration tuple is `(universalRouter, v3Quoter, v3Factory)`. Update clients and subgraph event bindings. The previous four-address layout’s first slot now anchors a mapping. Its stored address is ignored and subsequent storage slots retain their offsets. Verify the exact deployed layout before any upgrade.

Pause before upgrading. Register and verify both execution and reference pools before resuming. Empty permissions leave conversions unable to settle. No approved reference means retries revert before execution. An unapproved execution hop fails that candidate and permits an independently approved fallback.

## Deployment and upgrades

The treasury uses OpenZeppelin UUPS behind OpenZeppelin’s `ERC1967Proxy`. The proxy constructor initializes the Foundation, USDC and WETH addresses, safeguards, routing integrations, conversion operators and routing permissions in the deployment transaction. Conversions start paused. The implementation locks its own initializer.

The Solidity Foundry script `script/DeployTreasury.s.sol:DeployTreasury` validates configuration, deploys the implementation and initialized proxy, and verifies their initial state. Foundry automatically deploys and links `RoutedConversion` as the first deployment transaction. Run from the repository root with the default Foundry profile.

Install dependencies and prepare configuration.

```sh
npm ci --ignore-scripts
cp config/deployment.example.json config/deployment.local.json
forge build --sizes
```

Fill in the config's chain ID, deployer, Foundation Safe, token addresses, and the V3 endpoints (`universalRouter`, `v3Quoter`, and `v3Factory`). Replace every zero-address placeholder. Integer settings are decimal strings. Percentage fractions use `1e18 = 100%`; the sample's 1% slippage and 2% impact/deviation values are illustrative settings requiring deployment-specific review. The sample time windows, retry delay, gas budget, and liquidity threshold also require review. Use verified USDC/WETH endpoints for the selected network.

`operators` is an address array. In `permissions`, use `{ "kind": 0, "target": "0x..." }` for each intermediate token (up to four) and `{ "kind": 1, "target": "0x..." }` for each pool. Both lists can start empty.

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

The initializer installs the conversion safeguards, router/quoter/factory, operators, and pool and intermediate-token permissions. The Foundation Safe manages these settings.

- `setRoutingIntegration` requires paused conversions. Populate `universalRouter`, `v3Quoter`, and `v3Factory`. Each active endpoint must contain code. QuoterV2 must report the configured V3 factory. Runtime hashes are pinned and rechecked during execution/reference discovery.
- `setRoutingPermission(0, token, allowed)` manages up to four approved intermediate tokens while paused.
- `setConversionOperator` manages authorized retry submitters. The Foundation retains operator authority.
- `setSafeguards` configures slippage, fee-inclusive impact shortfall, reference deviation, TWAP duration, deadline bound, retry delay, execution gas and minimum liquidity.
- `setAssetAllowed` manages intake and conversion eligibility. Enable WETH for ETH intake. `setConversionPaused` stops conversions while eligible contributions and settled-USDC grant payments remain available.

Use a reviewed Universal Router compatible with its V3 exact-input command and the configured V3 factory. Factory authenticity and the router's internal configuration require deployment review. A code hash pins runtime code; endpoints behind independently upgradeable proxies require review of their own upgrade governance.

Reference discovery considers approved direct asset/USDC V3 pools at fee tiers 100, 500, 3000, and 10000, requiring current liquidity, sufficient observations, and harmonic-mean liquidity. It chooses the deepest eligible direct reference, favoring lower fees on ties. If necessary, it checks approved intermediate tokens in registry order for a complete two-hop reference. Locked pools, missing references, excessive spot-to-TWAP deviation, and unsuitable liquidity block conversion before execution. Reference routes and execution paths are independent.

## Planner-backed conversion at intake

Use `prepareContribution(input, context)` from `script/routing/cli.mjs` to prepare an unsigned wallet transaction. It returns `{ transaction, plan, mode, reason }`. Show the contributor whether the transaction attempts a swap (`swap`) or only records the deposit (`deposit`). The helper never broadcasts. The receipt determines actual settlement.

If routing is unavailable or no candidate settles in simulation, the helper simulates an empty plan and prepares the deposit using the original amount. Deposit errors such as missing allowance still propagate. A working treasury RPC connection is required. Direct USDC deposits are credited immediately. Other deposits remain pending until a successful conversion.

For route-only planning, call `planIntake({ contributor, asset, amount, nativeETH, authorization }, context)` from `script/routing/cli.mjs`. It ranks approved paths by estimated output after gas and simulates the transaction from the contributor account. It returns `{ plan, gasLimit }` or `null` if no candidate settles. ERC-20 simulation requires a sufficient balance and allowance for the treasury proxy. For ETH, set `nativeETH: true` to plan a WETH conversion.

Submit `contribute(asset, amount, plan, authorization)` or `contributeETH(plan, authorization)` from that account with the returned gas limit and, for ETH, the planned value. The transaction authorizes the plan directly. Pass the [backend screening authorization](../README.md#screening-and-management-fees) separately in both the planner input and the transaction. The signature covers intake even when no route is available.

Set `contributionId` to zero. The treasury assigns the new deposit ID internally. A plan can be reused before its deadline only with another contribution, subject to the same input, pool, TWAP and settlement checks. A nonzero ID, expired plan or failed validation leaves the deposit pending. If all attempted swaps fail, the usual retry delay applies. Both methods return the new ID and whether a swap settled. USDC is credited directly.

To skip automatic conversion, pass an empty plan.

```js
const emptyPlan = {
  contributionId: 0n,
  amountIn: 0n,
  deadline: 0n,
  minimumUSDC: 0n,
  primary: { backend: 0, data: '0x' },
  fallbackRoute: { backend: 0, data: '0x' },
};
```

## Plan encoding and execution

Backend data is `abi.encode(Path(tokens, fees))`. A V3 path has two to four distinct deployed token addresses, starts with the contribution asset, ends with USDC, has one uint24 fee per hop. Intermediate tokens require governance approval. Payload size is limited to 8192 bytes. ETH is wrapped into WETH before planning and execution.

A retry plan contains `(contributionId, amountIn, deadline, minimumUSDC, primary, fallbackRoute)`. Input portions must be positive, within the pending balance, and at most `uint128.max`. The deadline must be within `maxDeadlineDelay`. A fallback is either `None` with empty data or a typed V3 route. The planner selects distinct paths and ranks alternatives by estimated net USDC.

The treasury takes the strongest applicable plan/TWAP/impact floor. Each V3 candidate also enforces its quote-derived slippage floor. Percentage settings use `1e18 = 100%`; amounts use their token's base units. Every successful candidate must consume exactly its input portion and increase treasury USDC by the measured proceeds. Existing USDC balances cannot satisfy a candidate's output floor. Router input dust causes failure.

Both candidates are validated before execution. A failed primary self-call rolls back its transfers and state before the separately gas-bounded alternative starts. Primary success completes the attempt. Overall execution failure leaves funds pending and records one cooldown. Successful partial settlement leaves its remainder eligible immediately. Invalid plans or references revert before swapping and can leave no recorded cooldown. A whole-transaction revert persists no bookkeeping.

`RouteAttemptFailed` identifies a failed candidate. `RouteSettled` identifies backend 2 and whether fallback was used. `ContributionConverted` records actual input/output and remaining input. `ConversionFailed` records the next retry time. Decode these events and reconcile state when determining settlement; a successful outer receipt may contain an unsuccessful conversion attempt.

## Quote planner and polling worker

Install the pinned dependencies with `npm ci --ignore-scripts`. Copy `config/routing.example.json` into a deployment-specific config and fill in the proxy and operator addresses. Configure `MAINNET_RPC_URL`; the planner currently requires Ethereum mainnet. A broadcasting worker additionally uses `CONVERSION_PRIVATE_KEY` in its server environment.

```sh
npm run routing:plan -- --config=config/routing.local.json --contribution=1
```

Planning is read-only by default. `--broadcast` sends the simulated operator transaction. `--watch` runs bounded round-robin polling instead of `--contribution`. The worker persists an atomic cursor, rereads contribution state, and checks at most `batchSize` contributions per cycle. Keep one active signer worker per deployment/state file or supply external nonce coordination.

Discovery considers configured V3 fee tiers and approved intermediate tokens, bounded by `maxCandidates`. Portions are capped at `uint128.max` and reduced with fresh quotes when simulation rejects a larger portion, up to `maxPortionChecks`. Gas is valued through a WETH/USDC quote. V3 quotes are obtained from the configured quoter. The worker filters paths by onchain pool permissions and simulates the complete transaction before submission.

The worker submits `attemptRoutedConversion` from an authorized operator and checks settlement events after confirmation. Quotes, references and fees can change before inclusion, so the contract validates again. Service hosting, signer funding, monitoring, applications, and Safe proposal collection use their own infrastructure.

## Verification

```sh
forge fmt --check
forge test --offline --no-match-contract '.*Fork.*' -vv
npm run test:routing
```

Optional real-contract V3 fork tests require `MAINNET_RPC_URL` and an archive RPC supporting `MAINNET_FORK_BLOCK`. They exercise direct ETH/ERC-20 intake through approved V3 pools and partial conversion followed by a V3 retry.
