# Foundation Grant Treasury subgraph

This project indexes the treasury proxy and exposes the onchain UI data through GraphQL. All 16 events in the current treasury ABI have a handler and one immutable `Operation` containing its event type, transaction hash, metadata, and complete event payload. Mutable entities reconstruct accounting, contribution state, conversion attempts, grant tickets, and governance settings.

## Setup and network configuration

Use Node.js 22.18 or newer. Run these commands inside `subgraph`:

```sh
npm ci --ignore-scripts
npm run check
npm test
```

Deployment follows the template-based process in `evolvenp-smart-contracts`:

- `subgraph.template.yaml` is the shared manifest and event-handler source.
- `networks/sepolia.json` and `networks/mainnet.json` hold independent deployment settings.
- `subgraph.yaml` is generated and ignored by Git. Edit the template and network configs instead.

Fill in the selected network config using this shape:

```json
{
  "network": "sepolia",
  "subgraphName": "your-foundation-treasury-sepolia",
  "Treasury": {
    "address": "0xYOUR_TREASURY_PROXY",
    "startBlock": 123456
  }
}
```

`Treasury.address` must be the nonzero ERC-1967 treasury proxy, not its implementation. `Treasury.startBlock` must be the actual proxy creation block, including atomic initialization. `subgraphName` is the existing Graph Studio subgraph slug for that network. The checked-in address, block and slug are `null` because no confirmed mainnet or Sepolia deployment values are available in this repository. Replace them with your own confirmed values. The renderer rejects missing/zero addresses, missing/negative/non-integer blocks, mismatched networks and unresolved template fields before replacing the manifest. A start block of zero is accepted only when explicitly supplied.

### Prepare, generate and build

```sh
npm run prepare:sepolia
npm run codegen:sepolia
npm run build:sepolia

npm run prepare:mainnet
npm run codegen:mainnet
npm run build:mainnet
```

`codegen:<network>` prepares the manifest first. `build:<network>` prepares it, generates bindings, checks event coverage and compiles the mappings. Default `npm run codegen`, `npm run build` and `npm run deploy` select Sepolia. Preparation uses network-suffixed commands to avoid npm's automatic `prepare` installation hook. `npm run configure -- --network=mainnet` is an equivalent explicit preparation command. The previous `--address`/`--start-block` configuration flags and `subgraph.deployment.yaml` workflow are replaced by network files.

### Deploy to Graph Studio

Create a subgraph in Graph Studio for each network and set each config's `subgraphName` to its deployment slug. Export `DEPLOY_KEY` through your shell or secret manager, then run:

```sh
npm run deploy:sepolia
# Or:
npm run deploy:mainnet
```

Each command rebuilds for its selected network before invoking the local Graph CLI. The deployment wrapper requires a valid deployment slug and nonempty `DEPLOY_KEY`, and rejects a manifest/build for a different network. No key is stored in network files or package scripts. Follow the Graph CLI prompt for the version label. These commands publish only when you explicitly run them; this repository has no configured live endpoint.

### Local Graph Node

After preparing and building the desired network, use your local Graph Node/IPFS endpoints. Its Ethereum network configuration must match the selected Graph network name:

```sh
npx graph create foundation/treasury --node http://localhost:8020
npx graph deploy foundation/treasury subgraph.yaml --node http://localhost:8020 --ipfs http://localhost:5001 --version-label v1
```

To add another network, add `networks/<network>.json` with the same structure and matching `prepare`, `codegen`, `build` and `deploy` scripts. Preparation resolves paths relative to the subgraph project and writes the manifest atomically. Run network builds sequentially: they share the generated manifest, bindings and build directory.

Index from the proxy deployment block. The constructor initializes the proxy atomically. The first handler reads only its fixed `foundationAddress()`, `usdc()`, and `weth()` getters at that historical block. All subsequent accounting is derived from event arguments in log order. Use an RPC/indexer capable of historical contract calls at that block. Starting partway through history cannot reconstruct the ledger and may fail explicitly on missing contribution or ticket creation records.

The ABI is included at `abis/FoundationGrantTreasury.json`, so installation, code generation, compilation, and queries work independently of the parent repository. When upgrading contract behavior, update this ABI, mappings, and schema together and reindex if replay semantics change. Compare the ABI with a fresh contract artifact when changing the contracts. The current project handles upgrade events, while new implementation events or accounting changes require corresponding mapping changes.

The current contract supports primary backend 1 (1inch) or 3 (Uniswap V3) and optional V3 fallback. Backend IDs 2 and 4 and their inactive integration fields remain available for decoding historical records. New configurations require the 1inch router and V3 router/quoter/factory; inactive V2/V4 endpoints are zero.

## Entities used by the UI

| Entity | UI use |
| --- | --- |
| `Treasury` | Fixed addresses, pause state, available USDC, cumulative direct/converted/paid USDC, pending ticket obligations, counts, current implementation, latest safeguards and integration event references |
| `Asset` | Asset allowlist, token name/symbol/decimals, total contributed and pending input in each token's base units |
| `Contribution` | Contributor history, original amount, pending input, cumulative USDC, retry timestamp, status and failure counts |
| `ConversionAttempt` | Per-contribution execution sequence, failed venue logs, settled backend, fallback use, input/output amounts, overall failure/cooldown |
| `Ticket` | Recipient grants, immutable award details, pending/paid/cancelled status and creation/payment/cancellation transactions |
| `Operator` | Latest conversion operator permission |
| `RoutingPermission` | Latest intermediate-token or hook permission and its kind |
| `Operation` | Unified event history with an `OperationType` enum, transaction hash, block/log ordering, complete event payload and contribution/ticket/attempt relationships |

Contributions have `PENDING` and `CONVERTED` states. Tickets have `PENDING`, `PAID`, and `CANCELLED` states. Derive partial conversion from positive cumulative USDC and remaining input. Derive cooldown eligibility using block time and `nextAttemptAt`. A transaction sender may be a Safe executor or relayer; use `Contribution.contributor` and `Ticket.recipient` for identity filters.

Pending tickets reserve no money. `availableUSDC = totalDirectUSDC + totalConvertedUSDC - totalPaidUSDC`. `pendingTicketUSDC` is the sum of pending ticket amounts and can exceed available USDC. Asset pending balances are kept in each asset's units. Grant payment events update funding independently of conversion pause and intake allowlist status.

A conversion attempt finishes with `RouteSettled` or `ConversionFailed`. `RouteAttemptFailed` only records a failed venue within an attempt. Successful execution emits `ContributionConverted` before `RouteSettled`; amounts are recorded once and the latter event completes the attempt. Attempt IDs use a per-contribution sequence, so multiple attempts for one contribution in the same transaction remain distinct. A validation revert emits no persisted conversion event and contributes no indexed failure count. A whole-transaction revert persists no events.

## Complete event coverage

| Solidity events | State projections |
| --- | --- |
| `ContributionReceived`, `ContributionConverted` | Contributions, asset pending balances, treasury totals |
| `RouteAttemptFailed`, `RouteSettled`, `ConversionFailed` | Conversion attempts, venue failures, settlement, retry cooldown |
| `TicketCreated`, `GrantPaid`, `TicketCancelled` | Tickets, pending obligations and paid/available USDC |
| `AssetAllowlistUpdated`, `ConversionOperatorUpdated` | Asset and operator permissions |
| `ConversionPauseUpdated` | Pause state |
| `SafeguardsUpdated`, `RoutingIntegrationUpdated` | Latest full tuple and configuration operation history |
| `RoutingPermissionUpdated` | Permission state and operation history |
| `Initialized`, `Upgraded` | Initializer version and implementation history |

Safeguard and integration event tuples are flattened into typed GraphQL fields. For example, query `Treasury.safeguards.safeguardsSlippage` or `Treasury.integration.integrationV3Factory`. Each configuration change is retained as an operation. `Treasury.safeguards` and `Treasury.integration` reference the latest operations of their respective types.

## Querying from the UI

This schema replaces the previous per-event and activity collections with `Operation`. Regenerate client query types and reindex any existing subgraph deployment when adopting it.

Use the operations in `queries.graphql`. Obtain a GraphQL endpoint from your deployed subgraph and configure it in the UI. Entity IDs for treasury are the lowercase proxy address. Contributions and tickets use `<proxy>-<decimal ID>`, assets/operators use `<proxy>-<lowercase token/operator address>`, and permissions use `<proxy>-<kind>-<lowercase target>`. Attempt IDs append their sequence to the contribution entity ID. The endpoint identifies the indexed chain; configure endpoints per chain and include chain ID in frontend cache keys.

Operation IDs are bytes formed by proxy address + transaction hash + four-byte little-endian log index. `Operation.sequence` is `(blockNumber << 32) + logIndex`, allowing deterministic cursor pagination within one block. One operation represents one emitted event. Multiple events in one transaction have separate IDs and share `transactionHash`. `Operation.type` uses an enum value corresponding to the Solidity event, such as `CONTRIBUTION_RECEIVED`, `ROUTE_SETTLED`, or `GRANT_PAID`. Query `operations` and filter by `type` for a specific event history, or by `transactionHash` for all operations in a transaction. Query `operation(id: ...)` for full details.

Event-specific payload fields are nullable in the shared schema and populated for the relevant operation type. Fields common to several events, such as `amount`, `recipient`, or `backend`, retain their event-specific meaning. `contribution`, `ticket`, and `attempt` provide domain links, while `contributionId` and `ticketId` preserve the original event arguments. All conversion-related operations link to their attempt. Filter `ConversionAttempt.operations` by `ROUTE_ATTEMPT_FAILED` to retrieve failed venues.

Paginate each governance collection with its own independent ID cursor. Record lists use numeric contribution/ticket cursors instead of lexicographic ID sorting. On an initial descending page, choose a cursor larger than the current contribution/ticket count, or derive the operation cursor from the latest indexed block. On ascending pages, start numeric cursors at zero and string cursors at the empty string.

Check `_meta.hasIndexingErrors` and `_meta.block.number` before displaying freshness. Use Graph Node's canonical indexed chain and its reorg handling. Refetch affected pages after reorgs and avoid treating the newest indexed block as finalized. For related dashboard queries requiring one consistent snapshot, pin their GraphQL `block` arguments to a common indexed block hash or number. Check live RPC state and simulate transactions before execution when indexing may lag.

Single-entity query arguments use `ID!`, including hex-encoded byte IDs. String-entity cursor filters use `String!`. See the [GraphQL API reference](https://thegraph.com/docs/en/subgraphs/querying/graphql-api/) for filtering and pagination.

All amounts and counters are GraphQL `BigInt` values serialized as decimal strings. Use bigint or a decimal library in the UI and read token decimals by address. GraphQL byte values use hexadecimal strings.

## Data supplied by other integrations

Read actual ERC-20 balances and allowances, ETH balances, token metadata, hook runtime-code hashes, and current contract preflight state through RPC. The treasury events provide permission booleans; they do not emit the pinned hook hash. Unsigned estimates, quote expiry, reference validation errors, Safe owners/threshold/signature collection/proposals, transaction failures without treasury logs, and service-worker health come from their own RPC or backend adapters. Applications and review decisions come from the application backend. The subgraph indexes the treasury proxy's logs, so external Safe and token events are outside this data source. Native ETH is recorded as WETH by the contribution event; inspect the intake transaction or application submission record to label its original form.

## Validation

`npm run check` verifies all ABI event signatures against the shared manifest template and handler/operation-type coverage. `npm test` executes the actual mapping source with an in-memory Graph host adapter, covering partial conversion, repeated same-transaction attempts, aggregate accounting, ticket payment/cancellation, governance updates, large integers, proxy-scoped IDs, complete operation payloads and transaction hashes, and deployment validation. `npm run codegen` checks schema and ABI binding generation, and `npm run build` compiles the real AssemblyScript mappings to WebAssembly. Configuration tests also verify network switching, invalid settings, atomic generation and deployment argument validation without publishing. The host-adapter tests complement compilation; a deployed Graph Node sync is a separate integration check.

The validated toolchain pins Graph CLI 0.98.1 and graph-ts 0.38.2. Its upstream dependencies currently produce 26 npm audit advisories, including one critical archive-extraction advisory in `decompress`. These dependencies are local generation/build/deployment tooling. Dependency audit findings remain open.

## Asset metadata

Whenever `AssetAllowlistUpdated(token, true)` is indexed, the handler reads the token's `name()`, `symbol()` and `decimals()` at that event's block and stores them as `Asset.name`, `Asset.symbol` and `Asset.decimals`. Each call uses a non-reverting `try_` binding independently. Unavailable or incompatible metadata (including legacy bytes32 name/symbol returns) stays null if never fetched; previously fetched values survive later call failures. Decimals are never assumed to be 18, and zero decimals are supported. Disabling an asset retains its metadata without making new token calls. Re-enabling refreshes successful reads.

Query these fields with the asset in contribution history, conversion queues and governance. Amounts remain in raw token base units; the UI must handle null metadata or use RPC as a fallback. Metadata changes without an allowlist event are not tracked. Deploy a new subgraph version and reindex from the proxy deployment block to populate metadata for existing allowlisted assets.
