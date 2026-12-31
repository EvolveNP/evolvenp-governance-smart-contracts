# Foundation Grant Treasury

ERC-20 and native ETH contribution intake are implemented in `src/FoundationGrantTreasury.sol`.

- Deploy with the Solidity Foundry script `script/DeployTreasury.s.sol`. It deploys a linked implementation and atomically initializes an ERC-1967 proxy with the Foundation Safe, fixed USDC/WETH endpoints, and conversion configuration. See [deployment instructions](docs/ROUTING.md#deployment-and-upgrades).
- The Foundation Safe enables each supported token with `setAssetAllowed(token, true)`, including USDC.
- Contributors approve the treasury, then call `contribute(asset, amount, plan, authorization)` in token base units. The function returns a contribution ID starting at 1 and a flag indicating whether a swap settled. It emits `ContributionReceived`.
- USDC contributions increase `availableUSDC` immediately. Other assets stay pending unless a supplied plan settles in the same transaction.
- For native ETH, enable WETH on the allowlist and call `contributeETH{value: amount}(plan, authorization)`. No ERC-20 approval is needed. ETH is wrapped into WETH, recorded under the WETH asset address, and can be converted using a conversion plan.
- Plain ETH transfers are rejected. Forced ETH and direct token transfers are excluded from official accounting. Fee-on-transfer and rebasing tokens remain unsupported.
- Pass a conversion plan for a Uniswap V3 swap with an optional alternative V3 path. Use an empty plan to contribute without swapping. [Planner-backed intake](docs/ROUTING.md#planner-backed-conversion-at-intake)

Both swap execution and TWAP discovery require Foundation-approved V3 pools for every hop. See [routing setup](docs/ROUTING.md) for governance permissions and the quote planner.

Onchain tickets use Safe-only `createTicket(recipient, amount, applicationHash)`, `createTickets(tickets)`, `payGrant(ticketId)`, and `cancelTicket(ticketId)`. Tickets store immutable details without reserving funds. See [TICKETS.md](docs/TICKETS.md).

The pool allowlist starts empty unless populated at initialization. Review the network endpoints, pool addresses and safeguards before enabling conversions.

Run Solidity tests with `forge test --offline -vv`. Install the pinned planner dependency using `npm ci --ignore-scripts`, then run `npm run test:routing`. Solidity production coverage is enforced at 100% for lines, statements, branches and functions.

## Screening and management fees

For a fresh proxy, set these deployment JSON fields before running the [deployment script](docs/ROUTING.md#deployment-and-upgrades).

- `screeningAdmin` must be a deployed EvolveNP multisig separate from the Board Safe. Verify its owners and threshold before deployment. Only it can call `setScreeningSigner` and `revokeScreeningSigner`.
- `screeningSigner` is the backend signing address. Zero disables new contributions until the multisig registers a signer. Never use the Foundry fixture key in a deployment.
- `managementFeeRecipient` is the EvolveNP USDC wallet. Only the Board Safe can change it via `setManagementFeeRecipient`. Settlement uses the recipient active at that time.

After wallet, name and geographic checks pass, the backend signs the following exact EIP-712 type. Use domain name `FoundationGrantTreasury`, version `1`, the current chain ID and the proxy as verifying contract.

```text
ScreeningAuthorization(address contributor,address asset,uint256 amount,uint256 nonce,uint256 deadline,uint256 signerVersion)
```

Bind the contributor to the sending wallet. Use the token address for ERC-20 deposits and the zero address for native ETH. Use base units, a unique nonce per wallet, a Unix deadline in seconds and the current `signerVersion()`. Each signer update increments the version, including revocation. Pass `authorization = { nonce, deadline, signature }` to the planner and treasury with the 65-byte backend signature. No additional contributor signature is needed. A successful pending deposit consumes its nonce. Retries do not recheck screening.

The treasury transfers 2.5% (`25e15 / 1e18`) of actual USDC receipts to the fee wallet. Each settlement charges the increase in the rounded-down cumulative fee for that contribution. Gross proceeds remain in `cumulativeUSDC`. Only the net increases `availableUSDC`. Failed swaps generate no fee. A failed fee transfer rolls back the settlement. Unsolicited balances are excluded.

Update the subgraph network file with the new proxy and deployment block before indexing. The existing Sepolia address belongs to an earlier deployment.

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
