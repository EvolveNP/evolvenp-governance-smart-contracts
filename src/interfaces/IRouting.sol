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
