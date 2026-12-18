# Foundation Grant Treasury

ERC-20 and native ETH contribution intake are implemented in `src/FoundationGrantTreasury.sol`.

- Deploy with the Solidity Foundry script `script/DeployTreasury.s.sol`. It deploys a linked implementation and atomically initializes an ERC-1967 proxy with the Foundation Safe, fixed USDC/WETH endpoints, and conversion configuration. See [deployment instructions](docs/ROUTING.md#deployment-and-upgrades).
- The Foundation Safe enables each supported token with `setAssetAllowed(token, true)`, including USDC.
- Contributors approve the treasury, then call `contribute(asset, amount, plan)` in token base units. The function returns a contribution ID starting at 1 and a flag indicating whether a swap settled. It emits `ContributionReceived`.
- USDC contributions increase `availableUSDC` immediately. Other assets stay pending unless a supplied plan settles in the same transaction.
- For native ETH, enable WETH on the allowlist and call `contributeETH{value: amount}(plan)`. No ERC-20 approval is needed. ETH is wrapped into WETH, recorded under the WETH asset address, and can be converted using a conversion plan.
- Plain ETH transfers are rejected. Forced ETH and direct token transfers are excluded from official accounting. Fee-on-transfer and rebasing tokens remain unsupported.
- Pass a conversion plan for a Uniswap V3 swap with an optional alternative V3 path. Use an empty plan to contribute without swapping. [Planner-backed intake](docs/ROUTING.md#planner-backed-conversion-at-intake)

Both swap execution and TWAP discovery require Foundation-approved V3 pools for every hop. See [routing setup](docs/ROUTING.md) for governance permissions and the quote planner.

Onchain tickets use Safe-only `createTicket(recipient, amount, applicationHash)`, `createTickets(tickets)`, `payGrant(ticketId)`, and `cancelTicket(ticketId)`. Tickets store immutable details without reserving funds. See [TICKETS.md](docs/TICKETS.md).

The pool allowlist starts empty unless populated at initialization. Review the network endpoints, pool addresses and safeguards before enabling conversions.

Run Solidity tests with `forge test --offline -vv`. Install the pinned planner dependency using `npm ci --ignore-scripts`, then run `npm run test:routing`. Solidity production coverage is enforced at 100% for lines, statements, branches and functions.

## Deploy the treasury to Sepolia

Run these steps from the repository root with Foundry and Node.js installed. This creates a new treasury proxy. For an existing proxy, follow the [upgrade instructions](docs/ROUTING.md#deployment-and-upgrades).

### 1. Prepare the deployment

Review [the Sepolia configuration](config/deployment.sepolia.json), especially the Foundation Safe, deployer, USDC, WETH, V3 endpoints and operators. Fund the configured deployer with Sepolia ETH. Set `SEPOLIA_RPC_URL`, `PRIVATE_KEY` and `ETHERSCAN_API_KEY` in your local, gitignored `.env`. Use a dedicated testnet key and keep it out of version control.

```bash
git submodule update --init --recursive
npm ci --ignore-scripts
source .env
DEPLOYER_ADDRESS=0xB3FFde53f0076295f2C183f13b4A07dE288Df61D
cast chain-id --rpc-url "$SEPOLIA_RPC_URL"
cast wallet address --private-key "$PRIVATE_KEY"
```

Confirm the chain ID is `11155111` and the wallet address matches both `DEPLOYER_ADDRESS` and the config's `deployer`. If you change the deployer, update both values.

### 2. Simulate without broadcasting

```bash
forge script script/DeployTreasury.s.sol:DeployTreasury \
  --sig 'run(string)' config/deployment.sepolia.json \
  --rpc-url "$SEPOLIA_RPC_URL" \
  --sender "$DEPLOYER_ADDRESS" \
  -vvvv
```

Check that the simulation succeeds and the deployer can cover the estimated gas cost.

### 3. Broadcast and verify on Etherscan

Run this in the same shell. It spends Sepolia ETH to deploy the routing library, treasury implementation and initialized ERC-1967 proxy.

```bash
forge script script/DeployTreasury.s.sol:DeployTreasury \
  --sig 'run(string)' config/deployment.sepolia.json \
  --rpc-url "$SEPOLIA_RPC_URL" \
  --private-key "$PRIVATE_KEY" \
  --gas-estimate-multiplier 1000 \
  --broadcast \
  --slow \
  --verify \
  --etherscan-api-key "$ETHERSCAN_API_KEY" \
  -vvvv
```

The private-key flags can expose the key in process arguments. For a keystore-based deployment, follow the [Foundry account instructions](docs/ROUTING.md#deployment-and-upgrades).

### 4. Verify and enable the treasury

1. Save the library, implementation and proxy addresses. Follow [verifyAndRecord](docs/ROUTING.md#deployment-and-upgrades) before changing any settings or starting another deployment. If broadcasting was interrupted, check receipts and follow the resume instructions there.
2. Use the **proxy address** for approvals, contributions and CRE. Set the subgraph's address and start block from the deployment report.
3. Conversions start paused and assets start disabled. The Foundation Safe must enable supported assets with `setAssetAllowed(token, true)`, including USDC and WETH as needed.
4. The Sepolia config starts with no routing permissions. Approve intermediate tokens with `setRoutingPermission(0, token, true)` and every swap and TWAP pool with `setRoutingPermission(1, pool, true)`. Verify the permissions before calling `setConversionPaused(false)`. For automated retries, follow the [CRE receiver setup](cre/README.md).

## Automate pending conversions with Chainlink CRE

Every five minutes, the [TypeScript workflow](cre/conversion-workflow/src/workflow.ts) queries the subgraph for pending deposits, checks eligibility on-chain and ranks approved Uniswap V3 routes. It can retry a smaller amount if the full amount fails simulation. The treasury enforces its TWAP, liquidity, slippage and deadline checks on execution.

### Prepare and test locally

Install Node.js with npm, Bun, Foundry and the CRE CLI. Start each command block below from the repository root. Sign in with `cre login`. Keep `CRE_ETH_PRIVATE_KEY` in the ignored root `.env` file. The CLI uses this key for signing. The treasury grants conversion rights to the receiver contract.

```bash
cd cre/conversion-workflow
npm ci
npm run typecheck
npm test
npm run build
```

Run one cron trigger against local RPC and subgraph fixtures without spending gas. Never broadcast the local target.

```bash
./cre/simulate.sh
```

### Configure and simulate on Sepolia

1. Follow the [receiver deployment instructions](cre/README.md). In [the staging configuration](cre/conversion-workflow/config.staging.json), verify the treasury proxy, receiver, subgraph query URL and fee tiers. The subgraph must index the same proxy.
2. Check [the RPC configuration](cre/project.yaml). Staging uses Sepolia for conversions. The CRE CLI also requires an Ethereum mainnet RPC for workflow registration. With `sepoliaPreflight` enabled, the workflow sends a read-only treasury call to Sepolia PublicNode using the receiver as sender and `writeGas` as the gas limit.
3. For planning against live data, the treasury must be unpaused and the receiver must already be an approved conversion operator. For a new deployment, complete the authorization steps below before expecting a report.

Run one trigger against live Sepolia data without broadcasting. The explicit environment path loads the repository's root `.env`.

```bash
cd cre
cre workflow simulate ./conversion-workflow \
  --target staging --env ../.env --non-interactive --trigger-index 0
```

### Register and authorize the workflow

Registration uploads the workflow and can incur mainnet fees. Review the network, signer and transaction before confirming. Use `supported-chains` to distinguish the registered workflow's forwarder from the mock forwarder.

```bash
cd cre
cre workflow supported-chains --target staging --env ../.env
cre workflow deploy ./conversion-workflow --target staging --env ../.env
```

1. Have the Foundation Safe verify the receiver's `forwarder()`, `workflowOwner()` and `workflowId()` against the registered workflow. Use `setForwarder(address)` and `setWorkflowOwner(address)` if needed. Call `setWorkflowId(bytes32)` with the registered ID. The initial ID `bytes32(uint256(1))` disables reports.
2. Verify `receiver.treasury()` matches the proxy. Have the Safe call `setConversionOperator(receiver, true)` on that proxy. Never grant operator access to the shared forwarder.
3. Run the [read-only receiver verification](cre/README.md), repeat the Sepolia simulation and check deployment health with `cre workflow get ./conversion-workflow --target staging --env ../.env` from the `cre` directory. Activate the registered workflow if it is paused and ready to run.

### Broadcast a test conversion on Sepolia

**Use an isolated test treasury and receiver with test funds only.** The CLI simulator uses a mock forwarder and simulated workflow metadata. A receiver configured for a registered workflow will reject them with `UnauthorizedReport()`. Never replace a live receiver's trusted identity with mock values or disable its authorization checks.

Before running this command, point staging at the isolated deployment, verify its mock forwarder and simulation identity, and fund the CLI signer with Sepolia ETH. This command can spend gas and execute a real swap.

```bash
cd cre
cre workflow simulate ./conversion-workflow \
  --target staging --env ../.env --non-interactive --trigger-index 0 --broadcast
```

### Verify settlement and troubleshoot

| Result | What to check |
| --- | --- |
| `Inactive or empty treasury` | Check the proxy address, pause flag, contribution count and receiver's operator permission. |
| `No eligible conversion` | Review contribution logs, remaining input, cooldown, asset permissions, approved pools and quotes. |
| Successful transaction with `ReportProcessed(..., false)` | The forwarder transaction succeeded but receiver delivery failed. Compare the actual forwarder, workflow ID and owner with the receiver's settings. Check the deadline and remaining balance too. |
| `ConversionReported(..., false)` | The treasury recorded a failed attempt. Check `ConversionFailed` and wait for the retry cooldown. |
| `ConversionReported(..., true)` | Confirm `RouteSettled` and `ContributionConverted` on the treasury proxy. Check the USDC received and remaining input because a partial conversion can leave a pending balance. |

## Foundry

**Foundry is a blazing fast, portable and modular toolkit for Ethereum application development written in Rust.**

Foundry consists of:

- **Forge**: Ethereum testing framework (like Truffle, Hardhat and DappTools).
- **Cast**: Swiss army knife for interacting with EVM smart contracts, sending transactions and getting chain data.
- **Anvil**: Local Ethereum node, akin to Ganache, Hardhat Network.
- **Chisel**: Fast, utilitarian, and verbose solidity REPL.

## Documentation

https://book.getfoundry.sh/

## Usage

### Build

```shell
$ npm ci --ignore-scripts
$ forge build
```

### Test

```shell
$ forge test
```

### Format

```shell
$ forge fmt
```

### Gas Snapshots

```shell
$ forge snapshot
```

### Anvil

```shell
$ anvil
```

### Deploy

Deploy the linked implementation and initialize an OpenZeppelin ERC-1967 proxy in its constructor. Use the proxy address for contributions, approvals, routing and grant payments. The Foundation Safe is the only caller authorized to upgrade the proxy. See [Deployment and upgrades](docs/ROUTING.md#deployment-and-upgrades).

### Cast

```shell
$ cast <subcommand>
```

### Help

```shell
$ forge --help
$ anvil --help
$ cast --help
```

Backend 2 selects Uniswap V3. Backend 0 disables fallback and ID 1 is reserved. Update clients and the subgraph for the three-address integration tuple.
