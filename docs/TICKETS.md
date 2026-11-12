# Onchain grant tickets

## Approved change to the original architecture

The original PDF keeps tickets offchain. The user subsequently authorized onchain tickets. The treasury now stores immutable payment instructions; there is no ERC-721, ownership transfer, separate ticket contract, or fund reservation.

Application screening and duplicate-application checks remain in the Governance Portal and board review. `applicationHash` links a ticket to the screened application/award record but does not prove its validity. The same hash may appear on multiple tickets, for example separate awards; the portal must prevent unintended duplicates.

## Lifecycle and API

Only the fixed Foundation governance address (intended to be the board Safe) can execute these calls. Signature collection and threshold enforcement stay in Safe.

```solidity
uint256 ticketId = treasury.createTicket(recipient, amount, applicationHash);
treasury.payGrant(ticketId);
// Or, before payment:
treasury.cancelTicket(ticketId);
```

1. `createTicket(address _recipient, uint256 _amount, bytes32 _applicationHash)` validates a nonzero recipient distinct from the treasury, positive USDC amount, and nonzero application hash. It assigns a sequential ID starting at one, stores the details with `Pending` status, and emits `TicketCreated(ticketId, recipient, amount, applicationHash)`.
2. The Governance Portal shows the stored recipient, USDC amount, and application reference. The board signs the exact `payGrant(ticketId)` call through Safe; the recipient and amount are read from storage and cannot be substituted in payment calldata.
3. `payGrant(uint256 _ticketId)` rejects nonexistent, paid, or cancelled tickets and requires both sufficient `availableUSDC` and actual USDC. It marks the ticket `Paid` and reduces available funding before safely transferring the stored amount. A failed transfer reverts all changes. Only successful payment emits `GrantPaid(ticketId, recipient, amount)`.
4. `cancelTicket(uint256 _ticketId)` changes an existing `Pending` ticket to `Cancelled` and emits `TicketCancelled(ticketId)`. It does not move or release funds because creation reserved none. Paid/cancelled tickets cannot be reused, reopened, or edited. Corrections require a replacement ticket with a new ID.

The Safe can call `createTickets(TicketInput[])` to register several independent tickets at once. Each entry supplies a recipient, USDC amount in base units, and application hash. The call returns the new IDs in input order and emits one `TicketCreated` event per ticket. Any invalid entry reverts the entire batch. Each ticket can then be paid or cancelled individually.

All ticket entry points are reentrancy guarded. Conversion operators have no ticket authority. Settled-USDC payment remains available when conversions are paused or USDC intake is disabled; new funding still follows the contribution allowlist rules.

## Reading and accounting

- `ticketCount()` is the number of tickets ever created, including terminal tickets.
- `tickets(ticketId)` returns `(recipient, amount, applicationHash, status)`.
- Enum values: `Pending = 0`, `Paid = 1`, `Cancelled = 2`.
- A valid ID is between one and `ticketCount`, inclusive. Solidity mapping getters return default values for unknown IDs, so a zero status alone does not prove existence. Payment and cancellation explicitly validate existence.
- Ticket IDs and contribution IDs are independent counters. There is no one-to-one funding source restriction: grants use aggregate settled USDC.
- Amounts are USDC base units, not 18-decimal safeguard percentages. On mainnet, `10e6` base units represents 10 USDC.
- Pending ticket totals may exceed available funds. Creation changes no balance and makes no funding guarantee. Every payment checks funding at execution.
- Unsolicited USDC does not increase accounted funding. Insufficient funding or failed transfer leaves the ticket pending and eligible for a later Safe-approved retry.
- `availableUSDC = official USDC contributions + verified conversion proceeds - successful grant payments`.

The portal should persist Safe transaction hashes/nonces and match events by treasury address and ticket ID. A Safe signature or successful outer transaction receipt alone is not evidence of grant payment; confirm the matching `GrantPaid` event. Failed Safe executions must not cause the portal to create a duplicate ticket automatically.

## Tests and coverage

Ticket tests cover creation and cancellation events, sequential IDs, invalid input, authorization, immutable payment details, exact payments, cancellation, duplicate execution, insufficient accounted/actual funds, retries, transfer failure/no-return behavior, and reentrant calls from a Safe-authorized callback. Fuzz tests check funding conservation across payment and cancellation.

Direct library defense tests exercise invalid inputs normally rejected by treasury prechecks, including wrong routes/deadlines, malformed oracle responses, out-of-range ticks, dust output, and zero output floors from bypassed configuration validation. No production guard was removed to increase coverage.

Run the reproducible local coverage check:

```sh
mkdir -p .coverage
forge coverage --offline --exclude-tests --report summary --report lcov --report-file .coverage/lcov.info | tee .coverage/summary.txt
python3 script/check_coverage.py .coverage/summary.txt
```

In shell scripts, enable `set -o pipefail` so a failing Forge command is not masked by `tee`. CI enforces 100% measured line, statement, branch, and function coverage for every reported `src/` file. Vendored dependencies and test mocks are outside the production coverage scope; interfaces have no executable code. The optional RPC-backed fork test is separate and is not required to achieve local source coverage. Coverage is an execution metric, not a substitute for independent security review.

Measured result for this change: **112 tests passed**, with the optional RPC-backed fork test skipped because `MAINNET_RPC_URL` was not configured. Both `src/FoundationGrantTreasury.sol` and `src/libraries/AssetConversion.sol` achieved **100% lines, statements, branches, and functions** (213/213 lines, 345/345 statements, 59/59 branches, 26/26 functions total). Formatting and optimized build/size checks passed; treasury runtime is 15,842 bytes. The local report is written to `.coverage/summary.txt`, with machine-readable data in `.coverage/lcov.info`; both are generated artifacts excluded from git.
