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
forge test --match-test testCRE_ -vv
```

The SDK simulation uses Chainlink's TestRuntime, HttpActionsMock and EvmMock. The fixture rejects a full 1,000-unit conversion and accepts a 500-unit portion. The SDK and Foundry tests verify the same ABI payload digest. Foundry delivers the corresponding report to a receiver using a test forwarder and the real treasury implementation with mock tokens and V3 endpoints. It checks for 495 USDC base units and 500 input units still pending.

For CLI simulation, sign in with `cre login` and run `./cre/simulate.sh` from the repository root. The script starts loopback GraphQL and EVM fixtures on ports 18080 and 18545, runs one cron trigger without broadcasting and exits. The simulator may require access to Chainlink authentication services. The local target uses dummy addresses. Never broadcast that target. Neither test verifies live DON delivery.

## Configuration and deployment

1. Select `staging` for Sepolia or `production` for Ethereum. Update the matching workflow JSON. The staging treasury comes from the repository's Sepolia network file. Verify that it runs the V3-only implementation, has approved reference and swap pools, and matches the subgraph. Production and receiver addresses are intentionally unset. Use the GraphQL query URL for the correct chain and proxy. Replace the example URL. Verify the configured RPCs, Universal Router, V3 factory, QuoterV2 and Multicall3 deployment before enabling writes.
2. For a private endpoint, set `apiKeySecret` to the CRE secret ID for a read-only bearer token and provision the secret through CRE. For CLI simulation, configure the target's `secrets-path` to point to a local secret-name mapping. Keep credentials out of source control, URLs and logs. The regular HTTP capability sends the bearer token to the configured HTTPS service.
3. Deploy the receiver with the treasury proxy and the verified Chainlink KeystoneForwarder address for the selected network, in that order. The initial workflow owner is the deployer and the reserved workflow ID is `bytes32(uint256(1))`. Reports are disabled until the Safe sets a real ID.
4. Put the deployed address in the workflow JSON and register the workflow. The Foundation Safe calls `setWorkflowOwner(address)` if the registered owner differs from the deployer and `setWorkflowId(bytes32)` with the registered ID. Use `setForwarder(address)` for later rotations. Check all three getters. Workflow ownership alone grants no administrative rights. See [Chainlink consumer contracts](https://docs.chain.link/cre/guides/workflow/using-evm-client/onchain-write/building-consumer-contracts).
5. Have the Safe call `setConversionOperator(receiver, true)` on the treasury proxy. Never authorize the shared forwarder. Simulate before enabling automation. For later rotations, batch the receiver setters in one Safe transaction or revoke operator access while changing them. Only the treasury proxy address is immutable. Replay history survives configuration changes.
6. Monitor `ConversionReported`, `RouteSettled`, `ContributionConverted` and `ConversionFailed`. Successful report delivery alone does not prove settlement. A false treasury result consumes that report and keeps the retry cooldown. A reverted transaction rolls back report consumption. The next scheduled run queries current eligibility again.

## Selection and limits

- Query up to ten IDs per page, using a rotating contribution cursor and wrapping around the end. Rotate the page order and check actual balances, status, asset permissions and cooldowns on-chain. A paused treasury or revoked receiver stops execution.
- Quote the configured direct fee tiers and two-hop paths via WETH. Verify intermediate and per-pool permissions on the selected factory. Rank eligible quotes by estimated USDC after QuoterV2 gas, base fee and configured priority fee. If an approved WETH/USDC valuation is unavailable, rank by gross output. This is the best of the configured candidates, not a global search.
- Simulate the treasury call from the receiver. Try up to two ranked primaries per amount and halve the portion after unsuccessful attempts, up to three sizes. A fallback must meet the primary minimum. The treasury still enforces its independent TWAP, liquidity, price impact, slippage and settlement checks.
- EVM reads use Multicall3 for batching, with a 15-read cap and one report per trigger. Check `cre workflow limits export` for environment limits. Leave gas headroom for the forwarder, receiver and treasury validation in addition to the per-route execution reserves. The workflow reads the block timestamp in the same Multicall3 batch as the treasury safeguards. It uses that timestamp for pending queries, cooldowns and report deadlines. Staging requests 90 seconds, capped by the on-chain maximum. The workflow skips expired plans and logs route and simulation failures by contribution ID. If the network cannot deliver before expiry, the treasury will not execute it.

## Deploy the receiver with Foundry

From the repository root, use a dedicated deployment account with no pending transactions. Set the RPC URL in your shell or local `.env`. The Foundry script selects the staging workflow JSON on Sepolia and the production JSON on Ethereum mainnet. It reads the treasury and expected receiver from that file.

```bash
source .env
export DEPLOYER_ADDRESS=0xB3FFde53f0076295f2C183f13b4A07dE288Df61D
forge script script/DeployCREReceiver.s.sol:DeployCREReceiver \
  --sig 'predict()' --rpc-url "$SEPOLIA_RPC_URL" --sender "$DEPLOYER_ADDRESS"
```

Prediction is optional. Leave the JSON receiver address at zero to deploy before workflow registration. A nonzero address must match the predicted address. Set `CRE_FORWARDER` in the root `.env` or export it in your shell before simulation and deployment. Foundry passes it as the second constructor argument. Verify the address against Chainlink’s deployment records. The contract checks for deployed code but cannot authenticate its provenance. Simulate with the intended sender.

```bash
forge script script/DeployCREReceiver.s.sol:DeployCREReceiver \
  --rpc-url "$SEPOLIA_RPC_URL" --sender "$DEPLOYER_ADDRESS" -vvv
```

Review the predicted address, chain and estimated cost. Set `DEPLOYER_ACCOUNT` to the matching Foundry keystore name. If the local Forge version underestimates Sepolia deployment gas, add `--gas-estimate-multiplier 1000` to both commands and simulate again. Only the following command broadcasts.

```bash
forge script script/DeployCREReceiver.s.sol:DeployCREReceiver \
  --rpc-url "$SEPOLIA_RPC_URL" --sender "$DEPLOYER_ADDRESS" \
  --account "$DEPLOYER_ACCOUNT" --broadcast --slow -vvv
```

After confirmation, save the deployed address in the workflow JSON. The script prints the encoded Safe calldata for granting conversion rights. Configure the receiver before submitting that grant. Run the read-only check below to verify the treasury binding, inspect the current forwarder, owner and workflow ID, and confirm the operator status.

```bash
forge script script/DeployCREReceiver.s.sol:DeployCREReceiver \
  --sig 'verify()' --rpc-url "$SEPOLIA_RPC_URL"
```
