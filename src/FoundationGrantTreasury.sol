// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {IERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "../lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import {IWETH} from "./interfaces/IWETH.sol";
import {AssetConversion} from "./libraries/AssetConversion.sol";
import {PriceReference} from "./libraries/PriceReference.sol";
import {RoutedConversion} from "./libraries/RoutedConversion.sol";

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
    RoutedConversion.Policy private _routing;

    event RoutingIntegrationUpdated(RoutedConversion.Integration integration);
    event RoutingPermissionUpdated(RoutedConversion.Permission indexed kind, address indexed target, bool allowed);
    event PriceReferenceUpdated(address indexed asset, address[] tokens, uint24[] fees);
    event RouteAttemptFailed(uint256 indexed contributionId, RoutedConversion.Backend indexed backend);
    event RouteSettled(uint256 indexed contributionId, RoutedConversion.Backend indexed backend, bool usedFallback);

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
        if (conversionPaused || _routing.integration.universalRouter != address(0)) revert ConversionUnavailable();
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

    /// @notice Configures reviewed 1inch and Universal Router endpoints while conversions are paused.
    /// @dev Enables routed mode and permanently disables the legacy single-pool entry point to avoid oracle-policy bypass.
    /// @param _integration Router, V2 factory, V4 state lens and V4 quoter addresses; runtime hashes are pinned.
    function setRoutingIntegration(RoutedConversion.Integration calldata _integration) external onlyByFoundation {
        if (!conversionPaused) revert ConversionUnavailable();
        RoutedConversion.configure(_routing, _integration);
        emit RoutingIntegrationUpdated(_integration);
    }

    /// @notice Changes an intermediate-token, 1inch-executor, or V4-hook permission while paused.
    /// @param _kind Permission class; executors and hooks are pinned to their current runtime code.
    /// @param _target Address whose permission changes.
    /// @param _allowed True to grant permission; false to revoke it.
    function setRoutingPermission(RoutedConversion.Permission _kind, address _target, bool _allowed)
        external
        onlyByFoundation
    {
        if (!conversionPaused) revert ConversionUnavailable();
        RoutedConversion.setPermission(_routing, _kind, _target, _allowed);
        emit RoutingPermissionUpdated(_kind, _target, _allowed);
    }

    /// @notice Sets the fixed, execution-independent reference path for one input asset while paused.
    /// @param _asset Input token whose USDC valuation will use this path.
    /// @param _path Governance-selected V3 tokens and fee tiers, limited to three hops.
    function setPriceReference(address _asset, PriceReference.Path calldata _path) external onlyByFoundation {
        if (!conversionPaused) revert ConversionUnavailable();
        RoutedConversion.setReference(_routing, _asset, usdc, conversionIntegration.factory, _path);
        emit PriceReferenceUpdated(_asset, _path.tokens, _path.fees);
    }

    /// @notice Reads the installed routed-execution endpoints.
    /// @return Current routed integration, or zero addresses before configuration.
    function getRoutingIntegration() external view returns (RoutedConversion.Integration memory) {
        return _routing.integration;
    }

    /// @notice Reads the Foundation-selected reference path for an asset.
    /// @param _asset Input token to inspect.
    /// @return Configured V3 reference path, or empty arrays if unavailable.
    function getPriceReference(address _asset) external view returns (PriceReference.Path memory) {
        return _routing.references[_asset];
    }

    /// @notice Reads routing permissions for service discovery and deployment verification.
    /// @param _kind Permission class.
    /// @param _target Token, executor or hook address.
    /// @return Permission marker (one for an intermediate) or pinned executor/hook runtime hash; zero means disabled.
    function routingPermission(RoutedConversion.Permission _kind, address _target) external view returns (bytes32) {
        if (_kind == RoutedConversion.Permission.Intermediate) {
            return _routing.intermediates[_target] ? bytes32(uint256(1)) : bytes32(0);
        }
        if (_kind == RoutedConversion.Permission.OneInchExecutor) return _routing.executors[_target];
        return _routing.hooks[_target];
    }

    /// @notice Attempts one route and, after atomic rollback on failure, an optional independent Uniswap fallback.
    /// @dev Common reference validation precedes both attempts. Invalid references/payloads revert without cooldown.
    /// Only an overall execution failure creates a retry delay. Successful accounting occurs once, on measured USDC.
    /// @param _plan Contribution, exact portion (at most uint128), deadline, minimum and prebuilt candidates.
    /// @return success Whether one candidate settled successfully.
    function attemptRoutedConversion(RoutedConversion.Plan calldata _plan)
        external
        nonReentrant
        returns (bool success)
    {
        if (msg.sender != foundationAddress && !conversionOperators[msg.sender]) {
            revert OnlyConversionOperator();
        }
        if (conversionPaused || _routing.integration.universalRouter == address(0)) revert ConversionUnavailable();
        Contribution storage contribution = contributions[_plan.contributionId];
        if (contribution.id == 0 || contribution.status != Status.Pending) revert InvalidContribution();
        if (!assetAllowed[contribution.asset]) revert AssetNotAllowed(contribution.asset);
        if (
            _plan.amountIn == 0 || _plan.amountIn > contribution.remainingInput || _plan.amountIn > type(uint128).max
                || _plan.minimumUSDC == 0
        ) revert InvalidAmount();
        if (block.timestamp < contribution.nextAttemptAt) revert ConversionNotEligible();
        if (_plan.deadline < block.timestamp || _plan.deadline - block.timestamp > safeguards.maxDeadlineDelay) {
            revert AssetConversion.InvalidDeadline();
        }
        AssetConversion.Request memory request =
            AssetConversion.Request(contribution.asset, usdc, address(0), _plan.amountIn, _plan.deadline);
        uint256 minimum = RoutedConversion.minimumOutput(
            _routing, request, conversionIntegration.factory, safeguards, _plan.minimumUSDC
        );
        if (_plan.fallbackRoute.backend == RoutedConversion.Backend.OneInch) {
            revert RoutedConversion.UnsupportedBackend();
        }
        RoutedConversion.validate(_routing, _plan.primary, contribution.asset, usdc, _plan.amountIn, minimum);
        bool hasFallback = _plan.fallbackRoute.backend != RoutedConversion.Backend.None;
        if (hasFallback) {
            RoutedConversion.validate(_routing, _plan.fallbackRoute, contribution.asset, usdc, _plan.amountIn, minimum);
        }
        uint256 executionGas = safeguards.executionGasLimit;
        uint256 attempts = hasFallback ? 2 : 1;
        if (gasleft() < attempts * (executionGas + executionGas / 63 + 30_000) + 150_000) {
            revert InsufficientExecutionGas();
        }
        try this.executeRoutedSwap{gas: executionGas}(_plan.primary, request, minimum) returns (uint256 proceeds) {
            _settleRouted(_plan, proceeds, _plan.primary.backend, false);
            return true;
        } catch {
            emit RouteAttemptFailed(_plan.contributionId, _plan.primary.backend);
        }
        if (hasFallback) {
            try this.executeRoutedSwap{gas: executionGas}(_plan.fallbackRoute, request, minimum) returns (
                uint256 proceeds
            ) {
                _settleRouted(_plan, proceeds, _plan.fallbackRoute.backend, true);
                return true;
            } catch {
                emit RouteAttemptFailed(_plan.contributionId, _plan.fallbackRoute.backend);
            }
        }
        contribution.nextAttemptAt = block.timestamp + safeguards.retryDelay;
        failedAttempts[_plan.contributionId]++;
        emit ConversionFailed(_plan.contributionId, contribution.nextAttemptAt);
        return false;
    }

    /// @notice Executes a route inside the outer attempt's rollback boundary.
    /// @param _route Validated backend payload.
    /// @param _request Input-bound portion and deadline.
    /// @param _minimum Common TWAP/impact/plan floor; it cannot be reduced by fallback.
    /// @return Measured USDC proceeds.
    function executeRoutedSwap(
        RoutedConversion.Route calldata _route,
        AssetConversion.Request calldata _request,
        uint256 _minimum
    ) external returns (uint256) {
        if (msg.sender != address(this)) revert OnlySelf();
        return RoutedConversion.execute(_routing, _route, conversionIntegration, safeguards, _request, _minimum);
    }

    /// @dev Credits a settled routed portion exactly once and leaves any remainder immediately eligible.
    /// @param _plan Input-bound conversion plan.
    /// @param _proceeds Measured USDC settlement.
    /// @param _backend Successful backend.
    /// @param _fallback Whether the second candidate succeeded.
    function _settleRouted(
        RoutedConversion.Plan calldata _plan,
        uint256 _proceeds,
        RoutedConversion.Backend _backend,
        bool _fallback
    ) private {
        Contribution storage contribution = contributions[_plan.contributionId];
        contribution.remainingInput -= _plan.amountIn;
        contribution.cumulativeUSDC += _proceeds;
        contribution.nextAttemptAt = contribution.remainingInput == 0 ? 0 : block.timestamp;
        if (contribution.remainingInput == 0) contribution.status = Status.Converted;
        pendingBalances[contribution.asset] -= _plan.amountIn;
        availableUSDC += _proceeds;
        emit ContributionConverted(
            _plan.contributionId, contribution.asset, _plan.amountIn, _proceeds, contribution.remainingInput
        );
        emit RouteSettled(_plan.contributionId, _backend, _fallback);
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
