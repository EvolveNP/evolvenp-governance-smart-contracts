# Foundation Grant Treasury subgraph

This project indexes the treasury proxy and exposes the onchain UI data through GraphQL. All 16 events in the current treasury ABI have a handler and one immutable `Operation` containing its event type, transaction hash, metadata, and complete event payload. Mutable entities reconstruct accounting, contribution state, conversion attempts, grant tickets, and governance settings.

## Setup and configuration

Use Node.js 22.18 or newer. Run these commands inside `subgraph`.

```sh
npm ci --ignore-scripts
npm run check
npm run codegen
npm test
npm run build
npm run configure -- --address=YOUR_TREASURY_PROXY --start-block=PROXY_DEPLOYMENT_BLOCK --network=mainnet
npx graph build subgraph.deployment.yaml
```

Replace both uppercase placeholders. `--address` must be the nonzero ERC-1967 treasury proxy and `--start-block` must include its creation and initialization transaction. The checked-in `subgraph.yaml` has an all-zero address for portable code generation and build validation. `configure` creates the ignored `subgraph.deployment.yaml` for deployment. Use the configured manifest with the deployment command supplied by your Graph Studio or Graph Node environment, together with your own deployment name and credentials. This project has no live deployment or endpoint configured.

For a running local Graph Node and IPFS service, registration and deployment use the following commands. Configure the manifest with the Graph Node's actual network name first.

```sh
npx graph create foundation/treasury --node http://localhost:8020
npx graph deploy foundation/treasury subgraph.deployment.yaml --node http://localhost:8020 --ipfs http://localhost:5001 --version-label v1
```

Index from the proxy deployment block. The constructor initializes the proxy atomically. The first handler reads only its fixed `foundationAddress()`, `usdc()`, and `weth()` getters at that historical block. All subsequent accounting is derived from event arguments in log order. Use an RPC/indexer capable of historical contract calls at that block. Starting partway through history cannot reconstruct the ledger and may fail explicitly on missing contribution or ticket creation records.

The ABI is included at `abis/FoundationGrantTreasury.json`, so installation, code generation, compilation, and queries work independently of the parent repository. When upgrading contract behavior, update this ABI, mappings, and schema together and reindex if replay semantics change. Compare the ABI with a fresh contract artifact when changing the contracts. The current project handles upgrade events, while new implementation events or accounting changes require corresponding mapping changes.

The current contract supports primary backend 1 (1inch) or 3 (Uniswap V3) and optional V3 fallback. Backend IDs 2 and 4 and their inactive integration fields remain available for decoding historical records. New configurations require the 1inch router and V3 router/quoter/factory; inactive V2/V4 endpoints are zero.

## Entities used by the UI

| Entity | UI use |
| --- | --- |
| `Treasury` | Fixed addresses, pause state, available USDC, cumulative direct/converted/paid USDC, pending ticket obligations, counts, current implementation, latest safeguards and integration event references |
| `Asset` | Asset allowlist, total contributed and pending input in each token's base units |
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

`npm run check` verifies all ABI event signatures against the manifest and handler/operation-type coverage. `npm test` executes the actual mapping source with an in-memory Graph host adapter, covering partial conversion, repeated same-transaction attempts, aggregate accounting, ticket payment/cancellation, governance updates, large integers, proxy-scoped IDs, complete operation payloads and transaction hashes, and deployment validation. `npm run codegen` checks schema and ABI binding generation, and `npm run build` compiles the real AssemblyScript mappings to WebAssembly. The host-adapter tests complement compilation; a deployed Graph Node sync is a separate integration check.

The validated toolchain pins Graph CLI 0.98.1 and graph-ts 0.38.2. Its upstream dependencies currently produce 26 npm audit advisories, including one critical archive-extraction advisory in `decompress`. These dependencies are local generation/build/deployment tooling. Dependency audit findings remain open.
