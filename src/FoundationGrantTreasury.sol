// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {IERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "../lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import {IWETH} from "./interfaces/IWETH.sol";

contract FoundationGrantTreasury is ReentrancyGuard {
    using SafeERC20 for IERC20;

    address public immutable foundationAddress;
    address public immutable usdc;
    address public immutable weth;
    uint256 public contributionCount;
    uint256 public availableUSDC;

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

    function _checkFoundation() internal view {
        if (msg.sender != foundationAddress) revert OnlyFoundation();
    }
}
