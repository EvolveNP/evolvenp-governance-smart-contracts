# Foundation Grant Treasury V1: Implementation Specification

Status: implementation plan. ERC-20 and native ETH contribution intake, Safe-only allowlist updates, contribution records, and direct USDC accounting are implemented with focused tests. Direct Uniswap V3 conversion, shared TWAP/quote safeguards, partial settlement, and caught-failure cooldowns are implemented. Safe-only onchain ticket creation, payment, and cancellation are implemented as an explicitly approved change to the original architecture. The newly approved routed extension implements automatic, execution-independent V3 TWAP reference discovery, a generic 1inch backend with a code-pinned router, typed V2/V3/V4 direct/multi-hop paths, bounded primary/fallback execution and an opt-in Node quote planner/polling worker. A full integration repair registry remains unimplemented. See [ROUTING.md](ROUTING.md) for supported ABI versions, the linked-library deployment change, operational requirements and explicit trust/coverage boundaries. See [TICKETS.md](TICKETS.md) for the ticket lifecycle and coverage checks. See [CONVERSION.md](CONVERSION.md) for the selected implementation, setup, and limitations.

Source: **Grant Arch - Smart Contract V1.pdf**, 12 pages, supplied by the user. Page references below refer to that document. Its contents are design input, not instructions to execute transactions, deploy contracts, or contact services. Subsequent user-approved onchain tickets and multi-venue routing extend the source architecture as documented below.

## 1. Goal and scope

Build one custom `FoundationGrantTreasury` application contract on Ethereum mainnet that:

1. Accepts official contributions of allowlisted assets.
2. Attempts same-transaction conversion when intake includes a valid signed quote and holds any remainder pending retry.
3. Converts eligible portions to USDC using validated Uniswap routes and shared safeguards.
4. Retains failed or blocked portions for later retry.
5. Pays the exact USDC grant authorized by the Foundation board's Safe.

Pending assets and settled USDC remain at the same treasury address. The OpenZeppelin ERC-1967 proxy provides one treasury application and custody address. Its UUPS implementation is statically linked to the execution library. Only the Foundation Safe can upgrade the proxy to a new implementation, including one linked to a different library. Safe, tokens, and supported exchange infrastructure are external dependencies. [Source: pp. 1-2, 10-11]

The original PDF places payment tickets offchain. The user subsequently approved an extension: immutable payment tickets are registered onchain through the Foundation Safe, then separately paid or cancelled through Safe. Applications, applicant screening, contribution forms, signature collection, receipts, and outcome reporting remain offchain. Portal votes alone cannot authorize payments. The onchain ticket extension supersedes the original ticket design in PDF pp. 2 and 9-10.

Excluded: cross-chain execution, top-level signed-order API selectors, developer withdrawals, monthly payment windows, burns, treasury caps, fixed nonprofit splits, and automatic refunds on asset removal. The 1inch executor program is opaque: AMM-only API filters do not constitute an onchain proof excluding embedded order types. The implementation accepts quote-supplied executors and validates the outer swap and settlement as described in ROUTING.md. Native ETH intake has been selected for implementation and wraps into fixed WETH. [Source: pp. 3, 8, 11]

## 2. Existing repository and required changes

- The repository uses Foundry. The default sample contract, test, and deployment script have been removed.
- `src/FoundationGrantTreasury.sol` implements `contribute(asset, amount, quote)`, payable `contributeETH(quote)`, and Safe-only `setAssetAllowed(token, allowed)`, with OpenZeppelin SafeERC20 and reentrancy protection.
- Per-contribution records, aggregate pending token balances, and `availableUSDC` replace the original ambiguous single balance.
- The constructor takes fixed Foundation Safe, USDC, and WETH addresses. USDC and WETH must be distinct deployed contracts. Tokens, including USDC and WETH, start disabled and require Safe approval.
- Native ETH intake requires allowlisted WETH and wraps only `msg.value`; contribution records use WETH as the input asset. Plain ETH transfers are rejected; forced ETH does not enter official accounting. Intake verifies exact token balance increases; rebasing tokens must remain excluded by compatibility review.
- `createTicket(recipient, amount, applicationHash)` creates onchain payment instructions with a unique sequential ticket ID; `payGrant(ticketId)` pays stored details and `cancelTicket(ticketId)` permanently cancels an unpaid ticket. No ERC-721 is used and no funds are reserved at creation.
- No deployer administration or withdrawal rights are exposed. Privileged actions belong to the fixed Foundation Safe.
- Add treasury-specific tests and a deployment script.

## 3. Requirements versus decisions

The source describes a proposed V1 architecture. This spec adopts its core behavior as the implementation target while preserving explicitly unresolved settings. Function signatures and extra event fields below are proposed implementation details until the ABI is finalized.

### Decisions to finalize before affected implementation or release

| Decision | Required outcome | Blocks |
| --- | --- | --- |
| Foundation Safe | Mainnet address, owners, threshold, and verification that enabled modules cannot bypass intended board approval | Deployment and Safe integration |
| Assets | Initial token addresses, compatibility review, decimals, and initial USDC allowlist status | Intake configuration |
| Native ETH | Implemented through `contributeETH(quote)`; deploy with a verified WETH endpoint and enable WETH through Safe | Deployment configuration |
| Supported exchange interface | Routed generic 1inch V6 and Universal Router 2.0.0 V2/V3/V4; bounded paths, intermediate/executor/hook policy and production endpoints need approval | Deployment and extended routing |
| Price validation | Implemented automatic V3 reference discovery independent of execution, current/harmonic liquidity, spot deviation, native venue quotes and measured settlement in base units; approve source suitability and limits. External USD feeds are not implemented | Production configuration |
| Shared numeric limits | Price impact, deviation, slippage, quote validity, and maximum execution deadline | Safeguards configuration |
| Retry policy | Implemented immediate partial-success eligibility and configurable cooldown after caught failure; approve production retry delay | Production configuration |
| Automation | Node planner/polling worker implemented with bounded discovery, fresh quotes, gas-adjusted comparison, simulation and explicit broadcast; configure API credential, operator permissions/funding and monitoring before operation | Operational deployment |
| Operational limits | Route length, batch size, bounded search work, gas reserved for failure recording, monitoring thresholds | Reliability and release |
| ABI and identifiers | Grant ID type/uniqueness convention, contribution status values, errors, events, and repair configuration schema | Portal contract integration |

The document does **not** adopt 3% as a default safeguard. A one-hour failure cooldown is a suggested starting point, not a finalized requirement. Safe is the proposed governance wallet and is the target used here. Review any Impact Protocol code before deciding to reuse it; no such code is assumed to exist in this repository. [Source: pp. 5-9, 11]

## 4. Contract behavior and interfaces

### State and accounting

Implement:

- Fixed USDC, WETH, and Foundation Safe addresses, with validated constructor inputs.
- Token allowlist, shared safeguards, and a bounded registry/configuration of supported integrations with repair flags.
- Unique contribution IDs and records containing contributor, input asset, received input, remaining input, cumulative USDC, status, and `nextAttemptAt`. A timestamp and attempt metadata are recommended for indexing and diagnostics.
- `availableUSDC`, sequential `ticketCount`, and ticket records containing recipient, amount, application hash, and Pending/Paid/Cancelled status. Ticket status prevents duplicate payment; no separate paid-ID mapping is needed.
- Recommended per-token aggregate pending balances for reconciliation and invariant testing.

Amounts use integer base units. Normalize decimal values explicitly in pricing logic; never assume every input token has USDC's decimals. Use reviewed token-transfer helpers, safe allowance handling, and reentrancy protection. Exclude fee-on-transfer and rebasing tokens unless explicitly designed and tested for them. [Source: pp. 4-7, 9-11]

### Proposed ABI responsibilities

| Interface | Required behavior |
| --- | --- |
| `contribute(address asset, uint256 amount, IntakeQuote quote)` | Open to any wallet; validate allowlist and positive amount; pull ERC-20 funds; record actual received amount and emit `ContributionReceived`; credit allowlisted USDC directly as complete, otherwise attempt conversion with a signed quote when supplied and preserve any pending input for retry |
| `contributeETH(quote)` | Payable, open to any wallet; require positive value and allowlisted WETH; wrap exactly `msg.value`, verify received WETH, record the WETH contribution using the shared ID sequence/event, and attempt conversion with a signed quote when supplied |
| `initialize(foundationAddress, usdc, weth, conversionConfig)` | Called once by the proxy constructor to validate and install safeguards, endpoints, operators and routing permissions; conversions start paused |
| `upgradeToAndCall(newImplementation, data)` | Foundation only through the proxy; install a UUPS-compatible implementation and optionally run migration calldata atomically |
| `setAssetAllowed(address token, bool allowed)` | Safe only; emit `AssetAllowlistUpdated`; removal blocks new intake and conversion without deleting pending balances |
| `setSafeguards(...)` | Safe only; update shared limits independently of token approval; validate parameter ranges |
| `attemptRoutedConversion(plan)` | Foundation/operator only; validate a fixed reference, exact portion, bounded deadline and typed candidate payloads; execute primary then optional independent Uniswap fallback with one common minimum and one final settlement/failure |
| `setRoutingIntegration` / `setRoutingPermission` | Safe only and paused; configure code-pinned endpoints, approved intermediate tokens and V4 hooks |
| `executeRoutedSwap(...)` | External self-only helper under the outer reentrancy guard; validate and execute a constrained swap atomically |
| `beginRepair(...)` | Safe only; pause conversions using the affected integration |
| `completeRepair(...)` | Safe only; install reviewed compatible configuration and close repair mode atomically before resuming |
| `createTicket(recipient, amount, applicationHash)` | Safe only; validate nonzero/non-treasury recipient, positive USDC amount, and nonzero application hash; store immutable Pending ticket and emit `TicketCreated`; reserve no funds |
| `createTickets(TicketInput[])` | Safe only; atomically create a nonempty batch of pending tickets using the single-ticket rules; return IDs in input order |
| `payGrant(ticketId)` | Safe only; require an existing Pending ticket and sufficient accounted/actual USDC; pay its stored details once and emit `GrantPaid` |
| `cancelTicket(ticketId)` | Safe only; permanently cancel an existing Pending ticket and emit `TicketCancelled`; preserve all balances |
| Read interfaces | Expose contribution state, allowlist, safeguards, repair state, available funding, and ticket state without unbounded scans |

Finalize the exact conversion payload, grant ID type, and configuration structs after choosing supported exchange interfaces. Do not expose arbitrary external calls or arbitrary router commands. ETH uses dedicated payable intake; plain ETH transfers are rejected. [Source: pp. 3, 6-7, 10-11]

### Conversion validation and settlement

Before moving assets, verify:

1. Contribution exists, has remaining input, is eligible by time, and remains allowlisted.
2. Portion is positive and does not exceed that contribution's pending input.
3. Integration is supported and not in repair mode.
4. Route starts with the recorded input token, ends in USDC, and uses approved endpoints, pool types, and intermediate assets.
5. Usable liquidity and price impact meet shared limits. Total pool value alone is insufficient for concentrated liquidity.
6. A supported, validated reference passes freshness and permitted deviation checks.
7. Native venue quotes are independently obtained onchain; aggregation is restricted to reviewed generic executor programs with input/receiver/minimum validation and measured settlement. Caller-provided minima cannot weaken the shared reference/impact floors. Opaque underlying aggregation hops are an explicit governance trust boundary.
8. Minimum output follows `validatedQuoteOut * (1e18 - slippage) / 1e18`, with safe arithmetic, rounding behavior, and decimal handling defined. Safeguard percentages are `uint256` fractions scaled to `1e18 = 100%` (for example, `1e16 = 1%`).
9. Deadline is short and bounded, output recipient is this treasury, and router access is limited to the selected input portion.

Authorize only the selected input, execute the constrained swap, clear residual allowance, and measure the actual USDC balance increase. Exclude previously held USDC from proceeds. On success, reduce `remainingInput`, increase `cumulativeUSDC` and `availableUSDC`, and emit a portion settlement event. Mark complete only when remaining input is zero. Every subsequent portion needs a fresh quote and independent validation. [Source: pp. 4-6]

### Failure and repair behavior

- First conversion eligibility is immediate after contribution; intake and swap are separate transactions.
- Offchain market-check failures leave funds pending without requiring a failed transaction.
- Use the source's proposed outer `try/catch` and self-only helper boundary, or demonstrate an equivalent design: an inner failed swap rolls back token movement and allowances while the outer function records failure and cooldown.
- Preserve enough gas to record failure. A full transaction revert preserves prior pending funds but cannot persist a new failure event or delay.
- Define which invalid submissions revert and which execution failures receive cooldown. The caller authorization policy must prevent unauthorized callers from repeatedly delaying valid contributions.
- Never weaken safeguards due to age or repeated failures.
- Bound queue scans, route data, and portion searches; skip blocked entries so healthy contributions can continue.
- Repair affects only its integration. The board activates repair mode and approves compatible endpoint updates; EvolveNP prepares fixes without an independent administration key.
- Validate replacement addresses and code against the supported interface and security rules. Interface changes requiring new code cannot be achieved through configuration alone.

[Source: pp. 6-8]

### Grant payments

`createTicket` validates and stores an immutable recipient, positive USDC amount, and nonzero application hash under a sequential ID. Creation does not reserve funds, so pending tickets may exceed available funding. `payGrant(ticketId)` requires the fixed Safe caller, an existing Pending ticket, sufficient `availableUSDC`, and sufficient actual USDC balance. It marks the ticket Paid and reduces funding before safely transferring the stored amount; transfer failure reverts all changes. Emit `GrantPaid(ticketId, recipient, amount)` only on success. `cancelTicket(ticketId)` permanently cancels only Pending tickets and preserves funding. All ticket entry points are reentrancy guarded. Application validity/uniqueness remain offchain, and the hash is a reference rather than proof. This approved extension replaces the PDF's offchain grant-ID payment design.

Direct token transfers create neither official contribution records nor retry entries. Unsolicited USDC does not increase `availableUSDC`. Do not introduce a sweep or recovery policy without a separate design decision. Conversion approvals must never authorize spending accumulated USDC. [Source: pp. 2, 8-9]

## 5. Step-by-step implementation checklist

Follow the source order: intake, conversion, retries/automation, then Safe payments. Resolve each relevant decision before coding its dependent behavior.

### Step 1: Finalize architecture and configuration

- [ ] Resolve the decision table and document reviewed mainnet addresses and source versions.
- [ ] Specify accepted token behavior, integration trust boundaries, quote/reference verification, and automation permissions.
- [ ] Finalize the state model, ABI, events, errors, and grant ID convention with portal implementers.
- [ ] Document exact guard placement, swap rollback boundary, and failure gas budget.

Acceptance: no unresolved exchange or reference mechanism is represented as a working security check; unresolved production settings remain release blockers.

### Step 2: Prepare the Foundry implementation

- [ ] Select and pin compatible Solidity and reviewed library versions, including token-transfer and reentrancy helpers.
- [ ] Evolve the existing treasury stub into the agreed structure without retaining deployer privileges; implement onchain tickets only as explicitly approved in the updated ticket design.
- [ ] Add mocks for tokens, exchange behavior, reference sources, and the Safe caller.
- [ ] Add constructor validation and read interfaces.

Acceptance: treasury compiles, dependencies are reproducible, and authority tests show no deployer or EvolveNP bypass.

### Step 3: Implement contribution intake and allowlist administration

- [x] Implement Safe-only allowlist updates with events.
- [x] Implement ERC-20 intake with amount/allowlist checks and balance-delta recording.
- [x] Assign unique IDs and initialize pending conversion records with immediate eligibility.
- [x] Credit official allowlisted USDC directly, with no router interaction.
- [x] Implement dedicated ETH intake with WETH wrapping, allowlist checks, and rejection of plain ETH transfers.
- [x] Ensure unsolicited transfers are excluded from official accounting.

Acceptance: tests cover successful intake, zero amounts, unapproved assets, unauthorized updates, token-transfer failures, direct USDC settlement, unsolicited transfers, and removal/re-enabling with pending funds preserved.

### Step 4: Implement safeguards and constrained route validation

- [x] Implement Safe-controlled shared limits with range checks.
- [x] Validate direct V3 pool routes, endpoints, exact input asset, fixed USDC output, and fixed treasury recipient. Routed mode also supports bounded, acyclic V2/V3/V4 paths with approved intermediate assets and reviewed/no V4 hooks.
- [x] Implement current-window pool TWAP deviation, active/harmonic liquidity, fee-inclusive price impact, independent onchain quote checks, minimum output, and bounded deadline enforcement for direct pools.
- [x] Reject unsupported routes, arbitrary recipients/commands (no calldata execution API), oversized input, and invalid pool/deadline parameters.

Acceptance: adversarial route and quote tests prove that even a malicious submitting service cannot bypass shared limits, redirect proceeds, or obtain access to settled USDC.

### Step 5: Implement partial conversion and settlement

- [x] Add the guarded conversion entry point and self-only atomic swap helper.
- [x] Apply bounded allowances and clear residual approvals after success.
- [x] Measure input spent and actual USDC received according to the supported exact-input execution policy.
- [x] Update remaining input, cumulative proceeds, and available funding only after validated settlement.
- [x] Emit events sufficient to reconstruct each portion and contribution completion.

Acceptance: tests cover multiple portions, complete settlement, old USDC excluded from new proceeds, minimum-output enforcement, repeated/stale attempts, allowance cleanup, and reentrant exchange/token behavior.

### Step 6: Implement retries, repair, and automation

- [x] Catch inner execution failures and persist failure metadata and the configured retry delay without losing pending funds (production delay still needs approval).
- [ ] Test the full-revert case and document why no new failure metadata persists then.
- [ ] Implement bounded eligibility inspection and skip blocked entries.
- [ ] Implement integration-specific repair activation and compatible update/reactivation, controlled by Safe.
- [x] Build bounded offchain routing and portion selection with fresh route data for each attempt; live credential/configuration validation is operational setup.
- [ ] Deploy/configure the opt-in worker and fund its operator. No live worker is started as part of source implementation.
- [ ] Revalidate route data onchain at execution; `checkUpkeep` cannot call a web routing API directly.

Acceptance: failures preserve balances; cooldown is enforced; one blocked contribution cannot stop healthy work; repair pauses only affected integrations and closes before resumption; routing and execution pass an integrated test.

### Step 7: Implement Safe-authorized grant payment

- [x] Add Safe-only ticket creation/cancellation and ticket-state duplicate protection, with exact USDC payment and the checks in Section 4.
- [x] Apply checks-effects-interactions and reentrancy protection as appropriate.
- [x] Emit `TicketCreated`, `TicketCancelled`, and `GrantPaid` for successful lifecycle transitions.

Acceptance: tests cover unauthorized callers, duplicate IDs, zero amount, zero/self recipient, insufficient accounted/actual funds, exact payment, failed token transfers, and successful retry after a reverted payment.

### Step 8: Integrate portals, indexing, and monitoring

- [ ] Members Portal: mainnet connection, token approval, contribution call, confirmed transaction/ID linkage, and receipts showing actual proceeds and partial settlement.
- [ ] Governance Portal: mainnet recipient-control/usability screening and tickets showing the existing onchain ticket ID, immutable recipient/amount, application hash, network, and exact treasury call.
- [ ] Safe workflow: collect signatures and execute the approved transaction when the threshold is reached; handle wallet confirmation, gas, failed execution, and nonce/retry behavior.
- [ ] Mark grants paid only after successful execution and `GrantPaid`, never from signatures alone.
- [ ] Index confirmed events and receipts with replay/deduplication and chain-reorganization handling (recommended integration detail).
- [ ] Monitor repeated execution failures, aging pending contributions, shared integration failures, and missing automation activity; distinguish market delays from execution errors.
- [ ] Configure alerts for Foundation and EvolveNP review. Alerts must not alter permissions or activate repair automatically.

Acceptance: end-to-end tests link contribution receipts and payment events to offchain records; failed Safe execution never appears as a completed grant or creates a second award during retry.

### Step 9: Verify security and accounting

- [ ] Run unit and fuzz tests for intake, routes, limits, partial conversions, failed retries, duplicate attempts/payments, asset removal, and repair closeout.
- [ ] Add stateful invariants for the accounting rules below and failure rollback.
- [ ] Run fork integration tests against the chosen mainnet token, exchange, reference, and Safe interfaces at a documented block.
- [ ] Test decimal differences, reference edge cases, stale quotes, insufficient liquidity, malicious payloads, gas bounds, and token failures.
- [ ] Review any proposed Impact Protocol reuse before inclusion.
- [ ] Complete independent security review and resolve release-blocking findings.

Acceptance: reproducible checks pass; supported routing and real execution are tested together; unresolved security assumptions and production settings block release.

### Step 10: Prepare deployment and operational handoff

- [ ] Add a treasury deployment script, reproducible configuration, and deployment instructions.
- [ ] Validate Ethereum mainnet chain ID, fixed Safe/USDC addresses, initial allowlist, supported endpoints/references, safeguards, retry timing, and automation funding.
- [ ] Verify Safe owners/threshold and module configuration, then document the initialization transactions executed by Safe.
- [ ] Rehearse deployment, contributions, partial conversion, failed retry, grant payment, and repair on a fork/staging setup.
- [ ] Prepare source verification, deployment manifest, event/ABI documentation, monitoring setup, and repair runbook.
- [ ] Obtain explicit deployment authorization before broadcasting mainnet transactions; this spec request does not authorize deployment.

Acceptance: deployment artifacts are reviewable, configuration matches approved decisions, and operations can monitor and repair supported integrations without developer custody privileges.

## 6. Accounting invariants and release checks

For the supported non-rebasing, non-transfer-tax asset model:

1. `availableUSDC = official USDC contributions + verified swap proceeds - successful grant payments`.
2. `availableUSDC <= actual treasury USDC balance`; unsolicited USDC creates surplus, not available grant funding.
3. Each contribution's received input equals its remaining input plus successfully consumed conversion input.
4. Aggregate pending accounting for each non-USDC token never exceeds the treasury's actual balance of that token.
5. A complete contribution has zero remaining input; direct official USDC contributions are complete immediately.
6. Failed inner swaps change no asset balances or settlement accounting; only outer failure/retry metadata may persist.
7. A Paid or Cancelled ticket cannot produce another successful payment. Failed payments leave the ticket Pending and preserve available funding. Ticket creation/cancellation does not reserve or change available funds.
8. External exchange allowances are bounded to the active portion and zero after the completed attempt; no exchange allowance permits spending settled USDC.
9. Only the fixed Safe can change privileged configuration or authorize grants; only the treasury can invoke its swap helper.
10. Removal, retry delay, and repair preserve pending ownership/accounting and cannot weaken safeguards.

Recommended implementation checks: `forge fmt --check`, `forge build`, and `forge test`, plus documented fork tests using the configured RPC. Intake tests are in `test/FoundationGrantTreasury.t.sol`, conversion tests in `test/RoutedConversion.t.sol`, and optional real-contract fork coverage in `test/RoutedConversionFork.t.sol`. Ticket lifecycle tests are in `test/GrantTickets.t.sol`; defensive library tests are in `test/AssetConversionDefenses.t.sol`. CI requires 100% measured production line, statement, branch, and function coverage. The treasury is not audited or ready for mainnet.
