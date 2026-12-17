# Pending conversion workflow

Every five minutes, the TypeScript workflow queries the subgraph for pending contribution IDs. The subgraph is a discovery index. The receiver and treasury determine whether a conversion is authorized. No operator private key is needed.

## Run locally

Use npm, Bun, Foundry and the CRE CLI. The tested versions were Bun 1.4.3, CRE CLI 1.32.0, SDK 1.21.1 and Solidity 0.8.27. From the repository root, install the root dependencies and initialize the repository submodules if missing. Then run

```sh
cd cre/conversion-workflow
npm ci
npm run typecheck
npm test
npm run build
npm run simulate
cd ../..
forge test --contracts cre/contracts --match-test testCRE_ -vv
```

The SDK simulation uses Chainlink's TestRuntime, HttpActionsMock and EvmMock. The fixture rejects a full 1,000-unit conversion and accepts a 500-unit portion. The SDK and Foundry tests verify the same ABI payload digest. Foundry delivers the corresponding report to a receiver using a test forwarder and the real treasury implementation with mock tokens and V3 endpoints. It checks for 495 USDC base units and 500 input units still pending.

For CLI simulation, sign in with `cre login` and run `./cre/simulate.sh` from the repository root. The script starts loopback GraphQL and EVM fixtures on ports 18080 and 18545, runs one cron trigger without broadcasting and exits. The simulator may require access to Chainlink authentication services. The local target uses dummy addresses. Never broadcast that target. Neither test verifies live DON delivery.

## Configuration and deployment

1. Select `staging` for Sepolia or `production` for Ethereum. Update the matching workflow JSON. The staging treasury comes from the repository's Sepolia network file. Verify that it runs the V3-only implementation, has approved reference and swap pools, and matches the subgraph. Production and receiver addresses are intentionally unset. Use the GraphQL query URL for the correct chain and proxy. Replace the example URL. Verify the configured RPCs, Universal Router, V3 factory, QuoterV2 and Multicall3 deployment before enabling writes.
2. For a private endpoint, set `apiKeySecret` to the CRE secret ID for a read-only bearer token and provision the secret through CRE. For CLI simulation, configure the target's `secrets-path` to point to a local secret-name mapping. Keep credentials out of source control, URLs and logs. The regular HTTP capability sends the bearer token to the configured HTTPS service.
3. Reserve the receiver's deployment address before finalizing the workflow configuration. For example, use a dedicated deployer with a known CREATE nonce. Register the workflow with that receiver address and obtain the deployed workflow ID and owner. Keep automated execution disabled during setup. The receiver pins the exact ID, so finalize the configuration before obtaining it.
4. Deploy `cre/contracts/TreasuryCREReceiver.sol` with the treasury proxy, official KeystoneForwarder for this chain and environment, workflow owner, and workflow ID in that order. Confirm the deployed address matches the configured address. Verify all four immutable getters. The receiver checks the forwarder, owner and ID, chain, receiver address, expiry, expected remaining balance and report digest. It can call only the treasury conversion entry point. See [Chainlink consumer contracts](https://docs.chain.link/cre/guides/workflow/using-evm-client/onchain-write/building-consumer-contracts).
5. Have the Foundation Safe call `setConversionOperator(receiver, true)` on the proxy. Never authorize the shared forwarder. Simulate against the intended network without broadcasting, check the report gas budget against real quotes, and enable the workflow after review. Revoke via `setConversionOperator(receiver, false)`. A changed workflow ID, owner, treasury or forwarder requires a replacement receiver and rotation of permissions.
6. Monitor `ConversionReported`, `RouteSettled`, `ContributionConverted` and `ConversionFailed`. Successful report delivery alone does not prove settlement. A false treasury result consumes that report and keeps the retry cooldown. A reverted transaction rolls back report consumption. The next scheduled run queries current eligibility again.

## Selection and limits

- Query up to ten IDs per page, using a rotating contribution cursor and wrapping around the end. Rotate the page order and check actual balances, status, asset permissions and cooldowns on-chain. A paused treasury or revoked receiver stops execution.
- Quote the configured direct fee tiers and two-hop paths via WETH. Verify intermediate and per-pool permissions on the selected factory. Rank eligible quotes by estimated USDC after QuoterV2 gas, base fee and configured priority fee. If an approved WETH/USDC valuation is unavailable, rank by gross output. This is the best of the configured candidates, not a global search.
- Simulate the treasury call from the receiver. Try up to two ranked primaries per amount and halve the portion after unsuccessful attempts, up to three sizes. A fallback must meet the primary minimum. The treasury still enforces its independent TWAP, liquidity, price impact, slippage and settlement checks.
- EVM reads use Multicall3 for batching, with a 15-read cap and one report per trigger. Check `cre workflow limits export` for environment limits. Leave gas headroom for the forwarder, receiver and treasury validation in addition to the per-route execution reserves. The report deadline is capped by the on-chain maximum. If the network cannot deliver before expiry, the treasury will not execute it.
