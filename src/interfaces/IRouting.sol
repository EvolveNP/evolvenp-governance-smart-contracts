// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

interface IUniversalRouter {
    /// @notice Executes treasury-constructed commands before a bounded deadline.
    /// @param _commands Supported swap command bytes; no caller-supplied commands are forwarded.
    /// @param _inputs Structured command payloads.
    /// @param _deadline Latest execution timestamp.
    function execute(bytes calldata _commands, bytes[] calldata _inputs, uint256 _deadline) external payable;
}

interface IV3PathQuoter {
    /// @notice Simulates a full V3 path using QuoterV2.
    /// @param _path Packed tokens and fees.
    /// @param _amountIn Exact input amount.
    /// @return Output amount.
    /// @return Post-swap sqrt prices.
    /// @return Initialized ticks crossed per pool.
    /// @return Estimated gas.
    function quoteExactInput(bytes calldata _path, uint256 _amountIn)
        external
        returns (uint256, uint160[] memory, uint32[] memory, uint256);
}

interface IOneInchRouter {
    struct SwapDescription {
        address srcToken;
        address dstToken;
        address srcReceiver;
        address dstReceiver;
        uint256 amount;
        uint256 minReturnAmount;
        uint256 flags;
    }
    /// @notice Executes a full-fill aggregation swap using a reviewed executor program.
    /// @param _executor Aggregation executor supplied in the swap calldata.
    /// @param _description Bound token, amount, receiver and minimum-return parameters.
    /// @param _data Executor-specific route program.
    /// @return returnAmount Output reported by the router.
    /// @return spentAmount Input reported spent by the router.
    function swap(address _executor, SwapDescription calldata _description, bytes calldata _data)
        external
        payable
        returns (uint256 returnAmount, uint256 spentAmount);
}
