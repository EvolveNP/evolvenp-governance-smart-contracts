// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {IERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "../lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import {IWETH} from "./interfaces/IWETH.sol";
import {AssetConversion} from "./libraries/AssetConversion.sol";

contract FoundationGrantTreasury is ReentrancyGuard {
    using SafeERC20 for IERC20;

    address public immutable foundationAddress;
    address public immutable usdc;
    address public immutable weth;
    uint256 public contributionCount;
    uint256 public availableUSDC;
    uint256 public ticketCount;

    enum TicketStatus {
        Pending,
        Paid,
        Cancelled
    }

    struct Ticket {
        address recipient;
        uint256 amount;
        bytes32 applicationHash;
        TicketStatus status;
    }

    mapping(uint256 => Ticket) public tickets;

    error InvalidRecipient();
    error InvalidApplicationHash();
    error InvalidTicket();
    error TicketNotPending();
    error InsufficientAvailableUSDC();
    error InsufficientUSDCBalance();

    event TicketCreated(uint256 indexed ticketId, address indexed recipient, uint256 amount, bytes32 applicationHash);
    event TicketCancelled(uint256 indexed ticketId);
    event GrantPaid(uint256 indexed ticketId, address indexed recipient, uint256 amount);

    AssetConversion.Integration public conversionIntegration;
    AssetConversion.Safeguards public safeguards;
    bool public conversionPaused = true;
    mapping(address => bool) public conversionOperators;
    mapping(address => bool) public conversionPools;
    mapping(uint256 => uint256) public failedAttempts;

    error ConversionUnavailable();
    error OnlyConversionOperator();
    error InvalidContribution();
    error ConversionNotEligible();
    error OnlySelf();
    error InsufficientExecutionGas();

    event ConversionIntegrationUpdated(address indexed router, address indexed quoter, address indexed factory);
    event SafeguardsUpdated(AssetConversion.Safeguards safeguards);
    event ConversionOperatorUpdated(address indexed operator, bool allowed);
    event ConversionPoolUpdated(address indexed pool, bool allowed);
    event ConversionPauseUpdated(bool paused);
    event ContributionConverted(
        uint256 indexed contributionId,
        address indexed asset,
        uint256 inputSpent,
        uint256 usdcReceived,
        uint256 remainingInput
    );
    event ConversionFailed(uint256 indexed contributionId, uint256 nextAttemptAt);

    enum Status {
        Pending,
        Converted
    }

    struct Contribution {
        uint256 id;
        address contributor;
        address asset;
        uint256 amount;
        uint256 timestamp;
        uint256 remainingInput;
        uint256 cumulativeUSDC;
        uint256 nextAttemptAt;
        Status status;
    }

    mapping(address => bool) public assetAllowed;
    mapping(uint256 => Contribution) public contributions;
    mapping(address => uint256) public pendingBalances;

    error InvalidAddress();
    error OnlyFoundation();
    error AssetNotAllowed(address asset);
    error InvalidAmount();
    error UnsupportedTokenTransfer();

    event AssetAllowlistUpdated(address indexed token, bool allowed);
    event ContributionReceived(
        uint256 indexed contributionId, address indexed contributor, address indexed asset, uint256 amount
    );

    /// @dev Restricts the decorated function to the fixed Foundation governance address.
    modifier onlyByFoundation() {
        _checkFoundation();
        _;
    }

    /// @notice Creates a treasury with fixed Foundation, USDC, and WETH addresses.
    /// @dev Tokens must have deployed code and USDC must differ from WETH. Conversions start paused;
    /// no assets, pools, or operators are enabled. The caller must verify the supplied contract identities.
    /// @param foundationAddress_ Nonzero Foundation governance address intended to be the board Safe.
    /// @param usdc_ Deployed USDC token used for settlement and available-funding accounting.
    /// @param weth_ Deployed WETH token used to wrap native ETH contributions.
    constructor(address foundationAddress_, address usdc_, address weth_) {
        if (foundationAddress_ == address(0) || usdc_.code.length == 0 || weth_.code.length == 0 || weth_ == usdc_) {
            revert InvalidAddress();
        }
        foundationAddress = foundationAddress_;
        usdc = usdc_;
        weth = weth_;
    }

    /// @notice Receives an allowlisted ERC-20 contribution and records its contribution ID.
    /// @dev Requires prior token allowance and an exact balance increase. USDC settles immediately;
    /// other assets remain pending for a separate conversion transaction. Transfer-tax/rebasing assets
    /// are unsupported, and direct token transfers do not create official contribution records.
    /// @param asset Address of the allowlisted ERC-20 token to receive.
    /// @param amount Positive contribution amount in the input token's base units.
    /// @return contributionId New contribution ID, starting at one.
    function contribute(address asset, uint256 amount) external nonReentrant returns (uint256 contributionId) {
        if (!assetAllowed[asset]) revert AssetNotAllowed(asset);
        if (amount == 0) revert InvalidAmount();

        IERC20 token = IERC20(asset);
        uint256 beforeBalance = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        uint256 afterBalance = token.balanceOf(address(this));
        if (afterBalance < beforeBalance || afterBalance - beforeBalance != amount) revert UnsupportedTokenTransfer();

        return _recordContribution(asset, amount);
    }

    /// @notice Wraps the supplied native ETH into WETH and records it as pending conversion.
    /// @dev Requires positive msg.value and allowlisted WETH; verifies the exact WETH balance increase.
    /// No ERC-20 approval is needed. Plain ETH transfers are rejected; pre-existing ETH is not wrapped.
    /// @return contributionId New contribution ID whose input asset is the configured WETH token.
    function contributeETH() external payable nonReentrant returns (uint256 contributionId) {
        if (!assetAllowed[weth]) revert AssetNotAllowed(weth);
        if (msg.value == 0) revert InvalidAmount();

        uint256 beforeBalance = IERC20(weth).balanceOf(address(this));
        IWETH(weth).deposit{value: msg.value}();
        uint256 afterBalance = IERC20(weth).balanceOf(address(this));
        if (afterBalance < beforeBalance || afterBalance - beforeBalance != msg.value) {
            revert UnsupportedTokenTransfer();
        }
        return _recordContribution(weth, msg.value);
    }

    /// @dev Records already-received funds for msg.sender and emits ContributionReceived.
    /// The caller must validate intake and receive the exact amount before invoking this helper.
    /// USDC increases availableUSDC; other assets increase pendingBalances and are eligible immediately.
    /// @param asset Token address under which the received contribution is recorded.
    /// @param amount Received amount in that token's base units.
    /// @return contributionId Newly allocated contribution ID.
    function _recordContribution(address asset, uint256 amount) internal returns (uint256 contributionId) {
        bool isUSDC = asset == usdc;
        contributionId = ++contributionCount;
        contributions[contributionId] = Contribution({
            id: contributionId,
            contributor: msg.sender,
            asset: asset,
            amount: amount,
            timestamp: block.timestamp,
            remainingInput: isUSDC ? 0 : amount,
            cumulativeUSDC: isUSDC ? amount : 0,
            nextAttemptAt: isUSDC ? 0 : block.timestamp,
            status: isUSDC ? Status.Converted : Status.Pending
        });
        if (isUSDC) availableUSDC += amount;
        else pendingBalances[asset] += amount;

        emit ContributionReceived(contributionId, msg.sender, asset, amount);
    }

    /// @notice Enables or disables an asset for contribution intake and conversion.
    /// @dev Foundation only. The token must have code. Disabling preserves pending balances and records;
    /// disabling WETH also blocks native ETH contributions. No refund or conversion is triggered.
    /// @param token Deployed ERC-20 token whose approval is being changed.
    /// @param allowed True to enable the asset; false to block new intake and conversion.
    function setAssetAllowed(address token, bool allowed) external onlyByFoundation {
        if (token.code.length == 0) revert InvalidAddress();
        assetAllowed[token] = allowed;
        emit AssetAllowlistUpdated(token, allowed);
    }

    /// @notice Configures compatible V3 router, QuoterV2, and factory endpoints.
    /// @dev Foundation only and requires conversions to be paused. Endpoints must have code and the
    /// router/quoter must report the configured factory. Pool approvals persist; this does not unpause.
    /// @param integration Reviewed original V3 SwapRouter, QuoterV2, and factory configuration.
    function setConversionIntegration(AssetConversion.Integration calldata integration) external onlyByFoundation {
        if (!conversionPaused) revert ConversionUnavailable();
        AssetConversion.validateIntegration(integration);
        conversionIntegration = integration;
        emit ConversionIntegrationUpdated(integration.router, integration.quoter, integration.factory);
    }

    /// @notice Updates shared conversion limits after validating their ranges.
    /// @dev Foundation only. Percentage fields use 1e18 = 100% and must be below 1e18. Other required
    /// limits must be positive; execution gas must be between 100,000 and 5,000,000 inclusive.
    /// @param limits Shared pricing, liquidity, deadline, retry, and execution-gas settings.
    function setSafeguards(AssetConversion.Safeguards calldata limits) external onlyByFoundation {
        AssetConversion.validateSafeguards(limits);
        safeguards = limits;
        emit SafeguardsUpdated(limits);
    }

    /// @notice Grants or revokes permission to submit conversion attempts.
    /// @dev Foundation only. Operators cannot change configuration or withdraw funds; the Foundation
    /// itself may always submit attempts without being included in this mapping.
    /// @param operator Nonzero service or wallet address whose permission is being changed.
    /// @param allowed True to authorize conversion attempts; false to revoke that permission.
    function setConversionOperator(address operator, bool allowed) external onlyByFoundation {
        if (operator == address(0)) revert InvalidAddress();
        conversionOperators[operator] = allowed;
        emit ConversionOperatorUpdated(operator, allowed);
    }

    /// @notice Enables or disables a direct input-token/USDC pool for conversion.
    /// @dev Foundation only. Enabling verifies pool tokens and configured factory membership. Disabling
    /// skips route validation, so an obsolete pool can be revoked; no funds or pending records are changed.
    /// @param asset Input token expected in the pool; used for validation when enabling.
    /// @param pool Pool address whose conversion approval is being changed.
    /// @param allowed True to enable the validated pool; false to revoke it.
    function setConversionPool(address asset, address pool, bool allowed) external onlyByFoundation {
        if (allowed) {
            AssetConversion.validateRoute(conversionIntegration, AssetConversion.Request(asset, usdc, pool, 0, 0));
        }
        conversionPools[pool] = allowed;
        emit ConversionPoolUpdated(pool, allowed);
    }

    /// @notice Pauses or resumes conversion attempts without stopping contributions.
    /// @dev Foundation only. Resuming requires configured integration endpoints and safeguards.
    /// Pending contributions, accounting, pool approvals, and operator permissions are preserved.
    /// @param paused True to stop conversions; false to resume configured conversions.
    function setConversionPaused(bool paused) external onlyByFoundation {
        if (!paused && (conversionIntegration.router == address(0) || safeguards.twapWindow == 0)) {
            revert ConversionUnavailable();
        }
        conversionPaused = paused;
        emit ConversionPauseUpdated(paused);
    }

    /// @notice Attempts conversion of one portion of an existing pending contribution into USDC.
    /// @dev Foundation or authorized operator only. Validates eligibility, pool, portion, deadline, and
    /// outer gas budget before a guarded, gas-bounded self-call. A caught inner failure rolls back swaps
    /// and approvals, records a cooldown, and returns false. Outer validation errors revert without a
    /// new cooldown. Successful portions credit actual USDC and leave any remainder pending.
    /// @param contributionId Existing pending contribution ID whose input will be spent.
    /// @param pool Approved direct pool for the contribution's input token and fixed USDC.
    /// @param amountIn Positive input portion, no greater than the contribution's remainingInput.
    /// @param deadline Unix timestamp at or after execution time and within maxDeadlineDelay.
    /// @return success True after settlement; false after a caught failure and recorded retry delay.
    function attemptConversion(uint256 contributionId, address pool, uint256 amountIn, uint256 deadline)
        external
        nonReentrant
        returns (bool success)
    {
        if (msg.sender != foundationAddress && !conversionOperators[msg.sender]) {
            revert OnlyConversionOperator();
        }
        if (conversionPaused) revert ConversionUnavailable();
        Contribution storage contribution = contributions[contributionId];
        if (contribution.id == 0 || contribution.status != Status.Pending) revert InvalidContribution();
        if (!assetAllowed[contribution.asset]) revert AssetNotAllowed(contribution.asset);
        if (amountIn == 0 || amountIn > contribution.remainingInput) revert InvalidAmount();
        if (block.timestamp < contribution.nextAttemptAt) revert ConversionNotEligible();
        if (!conversionPools[pool]) revert AssetConversion.InvalidRoute();
        AssetConversion.Request memory request =
            AssetConversion.Request(contribution.asset, usdc, pool, amountIn, deadline);
        AssetConversion.validateRoute(conversionIntegration, request);
        if (deadline < block.timestamp || deadline - block.timestamp > safeguards.maxDeadlineDelay) {
            revert AssetConversion.InvalidDeadline();
        }
        uint256 executionGas = safeguards.executionGasLimit;
        // Cover EIP-150 forwarding and preserve gas for cooldown/event writes after an inner OOG.
        if (gasleft() < executionGas + executionGas / 63 + 100_000) revert InsufficientExecutionGas();
        try this.executeSwap{gas: executionGas}(request) returns (uint256 proceeds) {
            contribution.remainingInput -= amountIn;
            contribution.cumulativeUSDC += proceeds;
            contribution.nextAttemptAt = contribution.remainingInput == 0 ? 0 : block.timestamp;
            if (contribution.remainingInput == 0) contribution.status = Status.Converted;
            pendingBalances[contribution.asset] -= amountIn;
            availableUSDC += proceeds;
            emit ContributionConverted(
                contributionId, contribution.asset, amountIn, proceeds, contribution.remainingInput
            );
            return true;
        } catch {
            // Do not copy unbounded revert data from external integrations.
            contribution.nextAttemptAt = block.timestamp + safeguards.retryDelay;
            failedAttempts[contributionId]++;
            emit ConversionFailed(contributionId, contribution.nextAttemptAt);
            return false;
        }
    }

    /// @notice Executes the atomic swap portion of a conversion attempt.
    /// @dev Self-only helper called under attemptConversion's reentrancy guard. This function does not
    /// update contribution accounting; reverting rolls back approvals and all inner swap effects.
    /// @param request Input asset, fixed USDC, validated pool, input portion, and bounded deadline.
    /// @return proceeds Actual increase in the treasury's USDC balance, in USDC base units.
    function executeSwap(AssetConversion.Request calldata request) external returns (uint256 proceeds) {
        if (msg.sender != address(this)) revert OnlySelf();
        return AssetConversion.execute(conversionIntegration, safeguards, request);
    }

    /// @notice Registers an immutable grant payment ticket without reserving USDC.
    /// @dev Foundation only. IDs start at one. Application screening and duplicate-application
    /// checks remain offchain; the hash is a reference, not proof of application validity.
    /// Corrections require cancelling the pending ticket and creating a replacement.
    /// @param _recipient Nonzero USDC recipient distinct from this treasury.
    /// @param _amount Positive payment amount in USDC base units.
    /// @param _applicationHash Nonzero hash linking the ticket to its screened application/award record.
    /// @return ticketId Newly allocated ticket ID, independent of contribution IDs.
    function createTicket(address _recipient, uint256 _amount, bytes32 _applicationHash)
        external
        onlyByFoundation
        nonReentrant
        returns (uint256 ticketId)
    {
        if (_recipient == address(0) || _recipient == address(this)) revert InvalidRecipient();
        if (_amount == 0) revert InvalidAmount();
        if (_applicationHash == bytes32(0)) revert InvalidApplicationHash();
        ticketId = ++ticketCount;
        tickets[ticketId] = Ticket(_recipient, _amount, _applicationHash, TicketStatus.Pending);
        emit TicketCreated(ticketId, _recipient, _amount, _applicationHash);
    }

    /// @notice Pays the exact recipient and amount stored in a pending ticket.
    /// @dev Foundation only. Requires sufficient accounted and actual USDC. Marks the ticket
    /// paid and reduces available funding before transfer; a failed transfer reverts all changes.
    /// Neither intake approval nor conversion pause affects payment of already-settled USDC.
    /// @param _ticketId Existing pending ticket approved for execution by the Foundation Safe.
    function payGrant(uint256 _ticketId) external onlyByFoundation nonReentrant {
        Ticket storage ticket = _pendingTicket(_ticketId);
        uint256 amount = ticket.amount;
        if (amount > availableUSDC) revert InsufficientAvailableUSDC();
        if (amount > IERC20(usdc).balanceOf(address(this))) revert InsufficientUSDCBalance();
        ticket.status = TicketStatus.Paid;
        availableUSDC -= amount;
        IERC20(usdc).safeTransfer(ticket.recipient, amount);
        emit GrantPaid(_ticketId, ticket.recipient, amount);
    }

    /// @notice Permanently cancels an unpaid ticket without changing treasury balances.
    /// @dev Foundation only. Paid/cancelled tickets cannot be cancelled or reused.
    /// @param _ticketId Existing pending ticket to cancel.
    function cancelTicket(uint256 _ticketId) external onlyByFoundation nonReentrant {
        Ticket storage ticket = _pendingTicket(_ticketId);
        ticket.status = TicketStatus.Cancelled;
        emit TicketCancelled(_ticketId);
    }

    /// @dev Resolves a ticket and rejects unknown IDs or terminal ticket states.
    /// @param _ticketId Sequential ticket ID to validate.
    /// @return ticket Storage reference to the validated pending ticket.
    function _pendingTicket(uint256 _ticketId) internal view returns (Ticket storage ticket) {
        if (_ticketId == 0 || _ticketId > ticketCount) revert InvalidTicket();
        ticket = tickets[_ticketId];
        if (ticket.status != TicketStatus.Pending) revert TicketNotPending();
    }

    /// @dev Reverts with OnlyFoundation unless msg.sender equals the fixed Foundation address.
    function _checkFoundation() internal view {
        if (msg.sender != foundationAddress) revert OnlyFoundation();
    }
}
