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

    modifier onlyByFoundation() {
        _checkFoundation();
        _;
    }

    constructor(address foundationAddress_, address usdc_, address weth_) {
        if (foundationAddress_ == address(0) || usdc_.code.length == 0 || weth_.code.length == 0 || weth_ == usdc_) {
            revert InvalidAddress();
        }
        foundationAddress = foundationAddress_;
        usdc = usdc_;
        weth = weth_;
    }

    /// @notice Records an official contribution. ERC-20 approval is required first.
    /// @dev Use contributeETH for native ETH. Transfer-tax/rebasing tokens are not supported.
    /// IDs start at one; direct token transfers do not create contributions.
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

    /// @notice Wraps msg.value into allowlisted WETH and records pending input.
    /// @dev No token approval is needed. Plain ETH transfers are rejected.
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

    function setAssetAllowed(address token, bool allowed) external onlyByFoundation {
        if (token.code.length == 0) revert InvalidAddress();
        assetAllowed[token] = allowed;
        emit AssetAllowlistUpdated(token, allowed);
    }

    /// @notice Integration changes require conversions to be paused first.
    function setConversionIntegration(AssetConversion.Integration calldata integration) external onlyByFoundation {
        if (!conversionPaused) revert ConversionUnavailable();
        AssetConversion.validateIntegration(integration);
        conversionIntegration = integration;
        emit ConversionIntegrationUpdated(integration.router, integration.quoter, integration.factory);
    }

    function setSafeguards(AssetConversion.Safeguards calldata limits) external onlyByFoundation {
        AssetConversion.validateSafeguards(limits);
        safeguards = limits;
        emit SafeguardsUpdated(limits);
    }

    function setConversionOperator(address operator, bool allowed) external onlyByFoundation {
        if (operator == address(0)) revert InvalidAddress();
        conversionOperators[operator] = allowed;
        emit ConversionOperatorUpdated(operator, allowed);
    }

    function setConversionPool(address asset, address pool, bool allowed) external onlyByFoundation {
        if (allowed) {
            AssetConversion.validateRoute(conversionIntegration, AssetConversion.Request(asset, usdc, pool, 0, 0));
        }
        conversionPools[pool] = allowed;
        emit ConversionPoolUpdated(pool, allowed);
    }

    function setConversionPaused(bool paused) external onlyByFoundation {
        if (!paused && (conversionIntegration.router == address(0) || safeguards.twapWindow == 0)) {
            revert ConversionUnavailable();
        }
        conversionPaused = paused;
        emit ConversionPauseUpdated(paused);
    }

    /// @notice Settles one selected portion; an authorized service supplies a pool and deadline, never arbitrary calldata.
    /// @return success False when the atomic inner attempt failed and a retry delay was recorded.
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

    /// @dev Only invoked through the guarded outer attempt. A revert rolls back approvals and all swap effects.
    function executeSwap(AssetConversion.Request calldata request) external returns (uint256 proceeds) {
        if (msg.sender != address(this)) revert OnlySelf();
        return AssetConversion.execute(conversionIntegration, safeguards, request);
    }

    function _checkFoundation() internal view {
        if (msg.sender != foundationAddress) revert OnlyFoundation();
    }
}
