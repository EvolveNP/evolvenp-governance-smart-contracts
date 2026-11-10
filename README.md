# Foundation Grant Treasury

ERC-20 and native ETH contribution intake are implemented in `src/FoundationGrantTreasury.sol`.

- Deploy with `constructor(address foundationSafe, address usdc, address weth)`; addresses are fixed, and USDC/WETH must be distinct deployed token contracts. Deployment must use the verified WETH endpoint for the target network.
- The Foundation Safe enables each supported token with `setAssetAllowed(token, true)`, including USDC.
- Contributors approve the treasury, then call `contribute(asset, amount)` in token base units. The function returns a contribution ID starting at 1 and emits `ContributionReceived`.
- USDC contributions increase `availableUSDC` immediately. Other assets remain pending, eligible for subsequent conversion.
- For native ETH, enable WETH on the allowlist and call `contributeETH{value: amount}()`. No ERC-20 approval is needed. ETH is wrapped into WETH, recorded as pending under the WETH asset address, and emits the same `ContributionReceived` event.
- Plain ETH transfers are rejected. Forced ETH and direct token transfers are excluded from official accounting. Fee-on-transfer and rebasing tokens remain unsupported.

Direct Uniswap V3 conversion to USDC is implemented through the imported internal `AssetConversion` library, with partial settlement, market safeguards, bounded allowances, and failed-attempt cooldowns. Conversion starts paused and requires Foundation Safe configuration. See [CONVERSION.md](docs/CONVERSION.md) for setup, supported interfaces, and test commands.

Onchain tickets are implemented with Safe-only `createTicket(recipient, amount, applicationHash)`, `payGrant(ticketId)`, and `cancelTicket(ticketId)`. Tickets store immutable payment details and do not reserve funds. See [TICKETS.md](docs/TICKETS.md) for lifecycle, events, and the 100% production coverage check.

Multi-hop routing, offchain automation, and the full repair workflow are still pending. See [SPEC.md](docs/SPEC.md) for the full implementation plan. The vendored OpenZeppelin dependency subset and provenance are documented in `lib/openzeppelin-contracts/README.md`.

Run intake tests with `forge test --offline -vv` when all compiler dependencies are already cached.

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

A treasury deployment script will be added during implementation. See [SPEC.md](docs/SPEC.md) for the implementation plan.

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
