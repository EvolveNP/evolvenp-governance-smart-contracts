// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {IERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {ReentrancyGuardUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import {IWETH} from "./interfaces/IWETH.sol";
import {AssetConversion} from "./libraries/AssetConversion.sol";
import {RoutedConversion} from "./libraries/RoutedConversion.sol";

import {EIP712Upgradeable} from "@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

contract FoundationGrantTreasury is ReentrancyGuardUpgradeable, UUPSUpgradeable, EIP712Upgradeable {
    using SafeERC20 for IERC20;

    uint256 private constant INTAKE_ROUTE_VALIDATION_GAS = 2_500_000;
    uint256 private constant INTAKE_GAS_RESERVE = 150_000;

    address public foundationAddress;
    address public usdc;
    address public weth;
    uint256 public contributionCount;
    uint256 public availableUSDC;
    uint256 public ticketCount;

    struct InitialRoutingPermission {
        RoutedConversion.Permission kind;
        address target;
    }

    struct ScreeningAuthorization {
        uint256 nonce;
        uint256 deadline;
        bytes signature;
    }

    struct ConversionConfig {
        address screeningAdmin;
        address screeningSigner;
        address managementFeeRecipient;
        AssetConversion.Safeguards safeguards;
        RoutedConversion.Integration integration;
        address[] operators;
        InitialRoutingPermission[] permissions;
    }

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

    struct TicketInput {
        address recipient;
        uint256 amount;
        bytes32 applicationHash;
    }

    mapping(uint256 => Ticket) public tickets;

    error InvalidRecipient();
    error InvalidApplicationHash();
    error EmptyTicketBatch();
    error InvalidTicket();
    error TicketNotPending();
    error InsufficientAvailableUSDC();
    error InsufficientUSDCBalance();

    event TicketCreated(uint256 indexed ticketId, address indexed recipient, uint256 amount, bytes32 applicationHash);
    event TicketCancelled(uint256 indexed ticketId);
    event GrantPaid(uint256 indexed ticketId, address indexed recipient, uint256 amount);

    AssetConversion.Safeguards public safeguards;
    bool public conversionPaused;
    mapping(address => bool) public conversionOperators;
    mapping(uint256 => uint256) public failedAttempts;
    RoutedConversion.Policy private _routing;

    event RoutingIntegrationUpdated(RoutedConversion.Integration integration);
    event RoutingPermissionUpdated(RoutedConversion.Permission indexed kind, address indexed target, bool allowed);
    event RouteAttemptFailed(uint256 indexed contributionId, RoutedConversion.Backend indexed backend);
    event RouteSettled(uint256 indexed contributionId, RoutedConversion.Backend indexed backend, bool usedFallback);

    error ConversionUnavailable();
    error OnlyConversionOperator();
    error InvalidContribution();
    error ConversionNotEligible();
    error OnlySelf();
    error InsufficientExecutionGas();

    event SafeguardsUpdated(AssetConversion.Safeguards safeguards);
    event ConversionOperatorUpdated(address indexed operator, bool allowed);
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
    // Retired replay registry. Keep its slot for existing proxies.
    mapping(bytes32 => bool) private _usedIntakeQuotes;

    error InvalidAddress();
    error OnlyFoundation();
    error AssetNotAllowed(address asset);
    error InvalidAmount();
    error UnsupportedTokenTransfer();

    event AssetAllowlistUpdated(address indexed token, bool allowed);
    event ContributionReceived(
        uint256 indexed contributionId, address indexed contributor, address indexed asset, uint256 amount
    );

    uint256 public constant BASE = 1e18;
    uint256 public constant MANAGEMENT_FEE = 25e15;
    bytes32 public constant SCREENING_TYPEHASH = keccak256(
        "ScreeningAuthorization(address contributor,address asset,uint256 amount,uint256 nonce,uint256 deadline,uint256 signerVersion)"
    );
    address public screeningAdmin;
    address public screeningSigner;
    address public managementFeeRecipient;
    uint256 public signerVersion;
    mapping(address => mapping(uint256 => bool)) public usedScreeningNonces;

    error OnlyScreeningAdmin();
    error ScreeningDisabled();
    error ScreeningExpired();
    error ScreeningNonceUsed();
    error InvalidScreeningSignature();
    event ScreeningAdminConfigured(address indexed admin);
    event ScreeningSignerUpdated(address indexed previousSigner, address indexed newSigner, uint256 version);
    event ManagementFeeRecipientUpdated(address indexed previousRecipient, address indexed newRecipient);
    event ScreeningAuthorizationUsed(
        uint256 indexed contributionId, address indexed contributor, uint256 nonce, uint256 version
    );
    event ManagementFeeCollected(
        uint256 indexed contributionId, address indexed recipient, uint256 grossUSDC, uint256 feeUSDC, uint256 netUSDC
    );

    modifier onlyScreeningAdmin() {
        if (msg.sender != screeningAdmin) revert OnlyScreeningAdmin();
        _;
    }

    function setScreeningSigner(address signer) external onlyScreeningAdmin {
        if (signer == address(0)) revert InvalidAddress();
        _setSigner(signer);
    }

    function revokeScreeningSigner() external onlyScreeningAdmin {
        _setSigner(address(0));
    }

    function _setSigner(address signer) private {
        if (
            signer == foundationAddress || signer == screeningAdmin || signer == address(this)
                || conversionOperators[signer]
        ) revert InvalidAddress();
        emit ScreeningSignerUpdated(screeningSigner, signer, ++signerVersion);
        screeningSigner = signer;
    }

    function setManagementFeeRecipient(address recipient) external onlyByFoundation {
        _setRecipient(recipient);
    }

    function _setRecipient(address recipient) private {
        if (recipient == address(0) || recipient == address(this) || recipient == usdc) revert InvalidAddress();
        emit ManagementFeeRecipientUpdated(managementFeeRecipient, recipient);
        managementFeeRecipient = recipient;
    }

    function _screen(address asset, uint256 amount, ScreeningAuthorization calldata auth) private {
        address signer = screeningSigner;
        if (signer == address(0)) revert ScreeningDisabled();
        if (auth.deadline < block.timestamp) revert ScreeningExpired();
        if (usedScreeningNonces[msg.sender][auth.nonce]) revert ScreeningNonceUsed();
        bytes32 digest = _hashTypedDataV4(
            keccak256(
                abi.encode(SCREENING_TYPEHASH, msg.sender, asset, amount, auth.nonce, auth.deadline, signerVersion)
            )
        );
        (address recovered,,) = ECDSA.tryRecover(digest, auth.signature);
        if (recovered != signer) revert InvalidScreeningSignature();
        usedScreeningNonces[msg.sender][auth.nonce] = true;
        emit ScreeningAuthorizationUsed(contributionCount + 1, msg.sender, auth.nonce, signerVersion);
    }

    /// @dev Compute the incremental fee on cumulative gross proceeds, including rounding dust.
    function _settleUSDC(uint256 id, uint256 gross) private {
        Contribution storage c = contributions[id];
        uint256 previous = c.cumulativeUSDC;
        c.cumulativeUSDC = previous + gross;
        uint256 fee = Math.mulDiv(c.cumulativeUSDC, MANAGEMENT_FEE, BASE) - Math.mulDiv(previous, MANAGEMENT_FEE, BASE);
        address recipient = managementFeeRecipient;
        if (fee != 0) IERC20(usdc).safeTransfer(recipient, fee);
        availableUSDC += gross - fee;
        emit ManagementFeeCollected(id, recipient, gross, fee, gross - fee);
    }

    /// @dev Restricts the decorated function to the fixed Foundation governance address.
    modifier onlyByFoundation() {
        _checkFoundation();
        _;
    }

    /// @dev Locks the implementation. Proxy construction calls initialize atomically.
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes the proxy with its Foundation, tokens, and conversion configuration.
    /// @dev Tokens must have deployed code and USDC must differ from WETH. Conversions start paused.
    /// @param _foundationAddress Nonzero Foundation governance address intended to be the board Safe.
    /// @param _usdc Deployed USDC token used for settlement and available-funding accounting.
    /// @param _weth Deployed WETH token used to wrap native ETH contributions.
    /// @param _config Validated initial safeguards, endpoints, operators, and routing permissions.
    function initialize(address _foundationAddress, address _usdc, address _weth, ConversionConfig calldata _config)
        external
        initializer
    {
        if (_foundationAddress == address(0) || _usdc.code.length == 0 || _weth.code.length == 0 || _weth == _usdc) {
            revert InvalidAddress();
        }
        __ReentrancyGuard_init();
        __UUPSUpgradeable_init();
        __EIP712_init("FoundationGrantTreasury", "1");
        foundationAddress = _foundationAddress;
        usdc = _usdc;
        weth = _weth;
        if (
            _config.screeningAdmin.code.length == 0 || _config.screeningAdmin == _foundationAddress
                || _config.screeningAdmin == address(this)
        ) revert InvalidAddress();
        screeningAdmin = _config.screeningAdmin;
        emit ScreeningAdminConfigured(screeningAdmin);
        _setRecipient(_config.managementFeeRecipient);
        _setSigner(_config.screeningSigner);
        conversionPaused = true;

        _setSafeguards(_config.safeguards);
        _setRoutingIntegration(_config.integration);
        for (uint256 index; index < _config.operators.length; ++index) {
            _setConversionOperator(_config.operators[index], true);
        }
        for (uint256 index; index < _config.permissions.length; ++index) {
            InitialRoutingPermission calldata permission = _config.permissions[index];
            _setRoutingPermission(permission.kind, permission.target, true);
        }
    }

    /// @dev Authorizes UUPS upgrades only from the Foundation governance address.
    function _authorizeUpgrade(address) internal view override onlyByFoundation {}

    /// @notice Accepts an ERC-20 contribution and attempts the submitted route after recording it.
    /// @param _asset Allowlisted contribution token.
    /// @param _amount Exact contribution amount in base units.
    /// @param _plan Plan with contributionId zero. Use backend None to skip conversion.
    /// @param authorization Single-use backend screening approval. Native ETH uses address zero.
    /// @return contributionId Newly recorded contribution ID.
    /// @return converted Whether the quoted portion converted.
    function contribute(
        address _asset,
        uint256 _amount,
        RoutedConversion.Plan calldata _plan,
        ScreeningAuthorization calldata authorization
    ) external nonReentrant returns (uint256 contributionId, bool converted) {
        _screen(_asset, _amount, authorization);
        contributionId = _receiveContribution(_asset, _amount);
        converted = _tryIntakePlan(contributionId, _asset, _plan);
    }

    /// @dev Verifies and records an exact ERC-20 receipt.
    function _receiveContribution(address asset, uint256 amount) private returns (uint256) {
        if (!assetAllowed[asset]) revert AssetNotAllowed(asset);
        if (amount == 0) revert InvalidAmount();

        IERC20 token = IERC20(asset);
        uint256 beforeBalance = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        uint256 afterBalance = token.balanceOf(address(this));
        if (afterBalance < beforeBalance || afterBalance - beforeBalance != amount) revert UnsupportedTokenTransfer();

        return _recordContribution(asset, amount);
    }

    /// @notice Wraps and records native ETH, then attempts the submitted WETH conversion route.
    /// @param _plan Plan with contributionId zero. Use backend None to skip conversion.
    /// @param authorization Single-use backend screening approval. Native ETH uses address zero.
    /// @return contributionId Newly recorded contribution ID.
    /// @return converted Whether the quoted portion converted.
    function contributeETH(RoutedConversion.Plan calldata _plan, ScreeningAuthorization calldata authorization)
        external
        payable
        nonReentrant
        returns (uint256 contributionId, bool converted)
    {
        _screen(address(0), msg.value, authorization);
        contributionId = _receiveETHContribution();
        converted = _tryIntakePlan(contributionId, weth, _plan);
    }

    /// @dev Wraps and records exactly the received ETH.
    function _receiveETHContribution() private returns (uint256) {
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
            cumulativeUSDC: 0,
            nextAttemptAt: isUSDC ? 0 : block.timestamp,
            status: isUSDC ? Status.Converted : Status.Pending
        });
        if (!isUSDC) pendingBalances[asset] += amount;

        emit ContributionReceived(contributionId, msg.sender, asset, amount);
        if (isUSDC) _settleUSDC(contributionId, amount);
    }

    /// @dev Bounds intake plan execution and preserves the recorded contribution if it reverts.
    function _tryIntakePlan(uint256 _contributionId, address _asset, RoutedConversion.Plan calldata _plan)
        private
        returns (bool)
    {
        if (
            _plan.primary.backend == RoutedConversion.Backend.None || _asset == usdc || conversionPaused
                || _plan.primary.data.length > 8192 || _plan.fallbackRoute.data.length > 8192
        ) return false;

        uint256 availableGas = gasleft();
        if (availableGas <= INTAKE_GAS_RESERVE) return false;
        uint256 executionGas = safeguards.executionGasLimit;
        uint256 attempts = _plan.fallbackRoute.backend == RoutedConversion.Backend.None ? 1 : 2;
        uint256 budget =
            INTAKE_ROUTE_VALIDATION_GAS + attempts * (executionGas + executionGas / 63 + 30_000) + INTAKE_GAS_RESERVE;
        uint256 forwardGas = availableGas - INTAKE_GAS_RESERVE;
        if (forwardGas > budget) forwardGas = budget;
        try this.executeIntakePlan{gas: forwardGas}(_contributionId, _plan) returns (bool converted) {
            return converted;
        } catch {
            return false;
        }
    }

    /// @notice Attempts the transaction’s plan only for the contribution just recorded.
    /// @param _contributionId Contribution already recorded by this transaction.
    /// @param _plan Caller-supplied plan with a zero contribution ID.
    /// @return Whether the quoted input portion settled.
    function executeIntakePlan(uint256 _contributionId, RoutedConversion.Plan calldata _plan) external returns (bool) {
        if (msg.sender != address(this)) revert OnlySelf();
        if (_plan.contributionId != 0) return false;

        RoutedConversion.Plan memory plan = _plan;
        plan.contributionId = _contributionId;
        return _attemptRoutedConversion(plan);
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

    /// @notice Updates shared conversion limits after validating their ranges.
    /// @dev Foundation only. Percentage fields use 1e18 = 100% and must be below 1e18. Other required
    /// limits must be positive; execution gas must be between 100,000 and 5,000,000 inclusive.
    /// @param limits Shared pricing, liquidity, deadline, retry, and execution-gas settings.
    function setSafeguards(AssetConversion.Safeguards calldata limits) external onlyByFoundation {
        _setSafeguards(limits);
    }

    /// @dev Shares safeguard validation and events between initialization and Foundation updates.
    /// @param _limits Conversion limits to validate and store.
    function _setSafeguards(AssetConversion.Safeguards calldata _limits) private {
        AssetConversion.validateSafeguards(_limits);
        safeguards = _limits;
        emit SafeguardsUpdated(_limits);
    }

    /// @notice Grants or revokes permission to submit conversion attempts.
    /// @dev Foundation only. Operators cannot change configuration or withdraw funds; the Foundation
    /// itself may always submit attempts without being included in this mapping.
    /// @param operator Nonzero service or wallet address whose permission is being changed.
    /// @param allowed True to authorize conversion attempts; false to revoke that permission.
    function setConversionOperator(address operator, bool allowed) external onlyByFoundation {
        _setConversionOperator(operator, allowed);
    }

    /// @dev Shares operator validation and events between initialization and Foundation updates.
    /// @param _operator Nonzero conversion operator.
    /// @param _allowed Whether the operator can submit conversions.
    function _setConversionOperator(address _operator, bool _allowed) private {
        if (_operator == address(0) || (_allowed && (_operator == screeningAdmin || _operator == screeningSigner))) {
            revert InvalidAddress();
        }
        conversionOperators[_operator] = _allowed;
        emit ConversionOperatorUpdated(_operator, _allowed);
    }

    /// @notice Pauses or resumes conversion attempts without stopping contributions.
    /// @dev Foundation only. Resuming requires configured integration endpoints and safeguards.
    /// Pending contributions, accounting, routing configuration, and operator permissions are preserved.
    /// @param paused True to stop conversions; false to resume configured conversions.
    function setConversionPaused(bool paused) external onlyByFoundation {
        if (!paused && (safeguards.twapWindow == 0 || _routing.integration.universalRouter == address(0))) {
            revert ConversionUnavailable();
        }
        conversionPaused = paused;
        emit ConversionPauseUpdated(paused);
    }

    /// @notice Configures reviewed V3 endpoints while conversions are paused.
    /// @param _integration V3 endpoints.
    function setRoutingIntegration(RoutedConversion.Integration calldata _integration) external onlyByFoundation {
        if (!conversionPaused) revert ConversionUnavailable();
        _setRoutingIntegration(_integration);
    }

    /// @dev Validates, pins, and emits routing endpoints during initialization or a paused update.
    /// @param _integration Routing endpoints to install.
    function _setRoutingIntegration(RoutedConversion.Integration calldata _integration) private {
        RoutedConversion.configure(_routing, _integration);
        emit RoutingIntegrationUpdated(_integration);
    }

    /// @notice Changes V3 pool and intermediate permissions while paused.
    /// @param _kind Pool or intermediate permission class.
    /// @param _target Address whose permission changes.
    /// @param _allowed True to grant permission; false to revoke it.
    function setRoutingPermission(RoutedConversion.Permission _kind, address _target, bool _allowed)
        external
        onlyByFoundation
    {
        if (!conversionPaused) revert ConversionUnavailable();
        _setRoutingPermission(_kind, _target, _allowed);
    }

    /// @dev Shares permission validation and events between initialization and paused updates.
    /// @param _target Pool or intermediate token whose permission changes.
    /// @param _allowed Whether to grant the permission.
    function _setRoutingPermission(RoutedConversion.Permission _kind, address _target, bool _allowed) private {
        RoutedConversion.setPermission(_routing, _kind, _target, _allowed);
        emit RoutingPermissionUpdated(_kind, _target, _allowed);
    }

    /// @notice Reads the installed routed-execution endpoints.
    /// @return Current routed integration, or zero addresses before configuration.
    function getRoutingIntegration() external view returns (RoutedConversion.Integration memory) {
        return _routing.integration;
    }

    /// @notice Reads routing permissions for service discovery and deployment verification.
    /// @param _target Pool or intermediate token address.
    /// @return One for an approved pool or intermediate token; zero otherwise.
    function routingPermission(RoutedConversion.Permission _kind, address _target) external view returns (bytes32) {
        if (_kind == RoutedConversion.Permission.Pool) {
            return _routing.approvedPools[_routing.integration.v3Factory][_target] ? bytes32(uint256(1)) : bytes32(0);
        }
        return _routing.intermediateIndexes[_target] != 0 ? bytes32(uint256(1)) : bytes32(0);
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
        return _attemptRoutedConversion(_plan);
    }

    /// @dev Validates and settles an operator retry or a direct intake route.
    function _attemptRoutedConversion(RoutedConversion.Plan memory _plan) private returns (bool) {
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
            AssetConversion.Request(contribution.asset, usdc, _plan.amountIn, _plan.deadline);
        if (
            _plan.primary.backend != RoutedConversion.Backend.UniswapV3
                || (_plan.fallbackRoute.backend != RoutedConversion.Backend.None
                    && _plan.fallbackRoute.backend != RoutedConversion.Backend.UniswapV3)
        ) revert RoutedConversion.UnsupportedBackend();
        uint256 minimum = RoutedConversion.minimumOutput(_routing, request, safeguards, _plan.minimumUSDC);
        RoutedConversion.validate(_routing, _plan.primary, contribution.asset, usdc);
        bool hasFallback = _plan.fallbackRoute.backend != RoutedConversion.Backend.None;
        if (hasFallback) {
            RoutedConversion.validate(_routing, _plan.fallbackRoute, contribution.asset, usdc);
        }
        uint256 executionGas = safeguards.executionGasLimit;
        uint256 attempts = hasFallback ? 2 : 1;
        if (gasleft() < attempts * (executionGas + executionGas / 63 + 30_000) + 150_000) {
            revert InsufficientExecutionGas();
        }
        try this.executeRoutedSwap{gas: executionGas}(_plan.primary, request, minimum) returns (uint256 proceeds) {
            _settleRouted(_plan.contributionId, _plan.amountIn, proceeds, _plan.primary.backend, false);
            return true;
        } catch {
            emit RouteAttemptFailed(_plan.contributionId, _plan.primary.backend);
        }
        if (hasFallback) {
            try this.executeRoutedSwap{gas: executionGas}(_plan.fallbackRoute, request, minimum) returns (
                uint256 proceeds
            ) {
                _settleRouted(_plan.contributionId, _plan.amountIn, proceeds, _plan.fallbackRoute.backend, true);
                return true;
            } catch {
                emit RouteAttemptFailed(_plan.contributionId, _plan.fallbackRoute.backend);
            }
        }
        _recordConversionFailure(_plan.contributionId, contribution);
        return false;
    }

    /// @dev Applies the shared retry delay after a failed execution attempt.
    /// @param _contributionId Contribution whose execution failed.
    /// @param _contribution Stored pending contribution.
    function _recordConversionFailure(uint256 _contributionId, Contribution storage _contribution) private {
        _contribution.nextAttemptAt = block.timestamp + safeguards.retryDelay;
        failedAttempts[_contributionId]++;
        emit ConversionFailed(_contributionId, _contribution.nextAttemptAt);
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
        return RoutedConversion.execute(_routing, _route, safeguards, _request, _minimum);
    }

    /// @dev Credits a settled routed portion exactly once and leaves any remainder immediately eligible.
    /// @param _contributionId Contribution being settled.
    /// @param _amountIn Exact input spent.
    /// @param _proceeds Measured USDC settlement.
    /// @param _backend Successful backend.
    /// @param _fallback Whether the second candidate succeeded.
    function _settleRouted(
        uint256 _contributionId,
        uint256 _amountIn,
        uint256 _proceeds,
        RoutedConversion.Backend _backend,
        bool _fallback
    ) private {
        Contribution storage contribution = contributions[_contributionId];
        contribution.remainingInput -= _amountIn;

        contribution.nextAttemptAt = contribution.remainingInput == 0 ? 0 : block.timestamp;
        if (contribution.remainingInput == 0) contribution.status = Status.Converted;
        pendingBalances[contribution.asset] -= _amountIn;
        _settleUSDC(_contributionId, _proceeds);
        emit ContributionConverted(
            _contributionId, contribution.asset, _amountIn, _proceeds, contribution.remainingInput
        );
        emit RouteSettled(_contributionId, _backend, _fallback);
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
        return _createTicket(_recipient, _amount, _applicationHash);
    }

    /// @notice Registers multiple grant payment tickets in one transaction without reserving USDC.
    /// @dev Foundation only. A failed entry reverts the whole batch. Each ticket emits TicketCreated.
    /// @param _tickets Nonempty list of ticket details in creation order.
    /// @return ticketIds Sequential IDs in the same order as the input.
    function createTickets(TicketInput[] calldata _tickets)
        external
        onlyByFoundation
        nonReentrant
        returns (uint256[] memory ticketIds)
    {
        if (_tickets.length == 0) revert EmptyTicketBatch();
        ticketIds = new uint256[](_tickets.length);
        for (uint256 index; index < _tickets.length; ++index) {
            TicketInput calldata input = _tickets[index];
            ticketIds[index] = _createTicket(input.recipient, input.amount, input.applicationHash);
        }
    }

    /// @dev Validates and records one pending ticket using the shared ticket ID sequence.
    /// @param _recipient USDC recipient.
    /// @param _amount Payment amount in USDC base units.
    /// @param _applicationHash Hash linking the ticket to the application or award.
    /// @return ticketId Newly allocated ticket ID.
    function _createTicket(address _recipient, uint256 _amount, bytes32 _applicationHash)
        private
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
