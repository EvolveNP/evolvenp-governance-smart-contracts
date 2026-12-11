# Foundation Grant Treasury

ERC-20 and native ETH contribution intake are implemented in `src/FoundationGrantTreasury.sol`.

- Deploy with the Solidity Foundry script `script/DeployTreasury.s.sol`. It deploys a linked implementation and atomically initializes an ERC-1967 proxy with the Foundation Safe, fixed USDC/WETH endpoints, and conversion configuration. See [deployment instructions](docs/ROUTING.md#deployment-and-upgrades).
- The Foundation Safe enables each supported token with `setAssetAllowed(token, true)`, including USDC.
- Contributors approve the treasury, then call `contribute(asset, amount, quote)` in token base units. The function returns a contribution ID starting at 1 and a flag indicating whether a swap settled. It emits `ContributionReceived`.
- USDC contributions increase `availableUSDC` immediately. Other assets stay pending unless a supplied quote settles in the same transaction.
- For native ETH, enable WETH on the allowlist and call `contributeETH{value: amount}(quote)`. No ERC-20 approval is needed. ETH is wrapped into WETH, recorded under the WETH asset address, and can be converted using a signed quote.
- Plain ETH transfers are rejected. Forced ETH and direct token transfers are excluded from official accounting. Fee-on-transfer and rebasing tokens remain unsupported.
- Pass a signed quote for planner-selected 1inch execution with Uniswap V3 fallback. Use a zero signer to contribute without swapping. [Planner-backed intake](docs/ROUTING.md#planner-backed-conversion-at-intake)

Routed conversion supports full-fill 1inch Classic Swap execution, independent V3 TWAP references, and a gas-bounded Uniswap V3 fallback. A statically linked `RoutedConversion` library keeps execution separate from treasury accounting. The route format, backend IDs, and storage layout support future reviewed protocol additions through the Foundation Safe's UUPS upgrade process. See [ROUTING.md](docs/ROUTING.md) for setup and the quote planner / opt-in worker.

Onchain tickets use Safe-only `createTicket(recipient, amount, applicationHash)`, `createTickets(tickets)`, `payGrant(ticketId)`, and `cancelTicket(ticketId)`. Tickets store immutable details without reserving funds. See [TICKETS.md](docs/TICKETS.md).

1inch is the planner's primary route. V3 can execute directly when aggregation is unavailable. The fresh-deployment ABI contains only aggregation and V3 fields. Production endpoints and safeguard values require deployment-specific review. See [SPEC.md](docs/SPEC.md) for the implementation plan.

Run Solidity tests with `forge test --offline -vv`. Install the pinned planner dependency using `npm ci --ignore-scripts`, then run `npm run test:routing`. Solidity production coverage is enforced at 100% for lines, statements, branches and functions.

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

Routing cleanup uses a fresh-deployment storage layout and ABI. Deploy a new proxy, configure a new subgraph data source from its deployment block, and update clients; do not upgrade an existing proxy to this layout. Backend IDs are None=0, 1inch=1, Uniswap V3=2.
