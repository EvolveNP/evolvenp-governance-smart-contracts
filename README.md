# Foundation Grant Treasury

ERC-20 and native ETH contribution intake are implemented in `src/FoundationGrantTreasury.sol`.

- Deploy with the Solidity Foundry script `script/DeployTreasury.s.sol`. It deploys a linked implementation and atomically initializes an ERC-1967 proxy with the Foundation Safe, fixed USDC/WETH endpoints, and conversion configuration. See [deployment instructions](docs/ROUTING.md#deployment-and-upgrades).
- The Foundation Safe enables each supported token with `setAssetAllowed(token, true)`, including USDC.
- Contributors approve the treasury, then call `contribute(asset, amount, quote)` in token base units. The function returns a contribution ID starting at 1 and a flag indicating whether a swap settled. It emits `ContributionReceived`.
- USDC contributions increase `availableUSDC` immediately. Other assets stay pending unless a supplied quote settles in the same transaction.
- For native ETH, enable WETH on the allowlist and call `contributeETH{value: amount}(quote)`. No ERC-20 approval is needed. ETH is wrapped into WETH, recorded under the WETH asset address, and can be converted using a signed quote.
- Plain ETH transfers are rejected. Forced ETH and direct token transfers are excluded from official accounting. Fee-on-transfer and rebasing tokens remain unsupported.
- Pass a signed quote for planner-selected 1inch or Uniswap execution. Use a zero signer to contribute without swapping. [Planner-backed intake](docs/ROUTING.md#planner-backed-conversion-at-intake)

Routed conversion supports constrained 1inch Classic Swap and typed Uniswap V2/V3/V4 paths, automatically discovered V3 TWAP references, and gas-bounded Uniswap fallback. A statically linked `RoutedConversion` library keeps treasury and library bytecode within Ethereum's deployment limits. See [ROUTING.md](docs/ROUTING.md) for setup, executor/hook trust boundaries, supported ABI versions, and the read-only quote planner / opt-in worker.

Onchain tickets use Safe-only `createTicket(recipient, amount, applicationHash)`, `createTickets(tickets)`, `payGrant(ticketId)`, and `cancelTicket(ticketId)`. Tickets store immutable details without reserving funds. See [TICKETS.md](docs/TICKETS.md).

The generic 1inch backend accepts quote-supplied executors and validates the outer swap parameters and settlement. The executor program and its underlying venues are opaque to the treasury. V4 supports bounded ERC-20 paths and reviewed/no hooks, not native-currency-zero paths or unrestricted commands. No contracts or workers are deployed by this repository change. Production configuration, live API credential checks, monitoring and independent security review remain necessary. The full repair registry is still pending. See [SPEC.md](docs/SPEC.md) for the implementation plan.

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
