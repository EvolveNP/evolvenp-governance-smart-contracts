// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {IOneInchRouter} from "../interfaces/IRouting.sol";

/// @notice Restricts aggregation to generic full-fill swaps through code-pinned, governance-reviewed executors.
/// @dev Executor programs remain opaque: executor trust replaces per-underlying-pool validation for this backend.
library OneInchConversion {
    error InvalidAggregationCall();
    error UnapprovedExecutor();

    /// @notice Decodes API calldata and rejects unsafe selectors, receivers, flags, amounts or executors.
    /// @param _callData Raw generic swap calldata returned by the Classic Swap API.
    /// @param _executors Approved executor runtime hashes.
    /// @param _asset Bound input token.
    /// @param _usdc Fixed output token.
    /// @param _amount Bound exact input portion.
    /// @param _minimum Independently enforced minimum output.
    /// @return executor Validated executor address.
    /// @return description Decoded, bound swap description.
    /// @return program Opaque program executable only by the reviewed executor.
    function validate(
        bytes calldata _callData,
        mapping(address => bytes32) storage _executors,
        address _asset,
        address _usdc,
        uint256 _amount,
        uint256 _minimum
    )
        internal
        view
        returns (address executor, IOneInchRouter.SwapDescription memory description, bytes memory program)
    {
        if (_callData.length < 4 || _callData.length > 8192 || bytes4(_callData[:4]) != IOneInchRouter.swap.selector) {
            revert InvalidAggregationCall();
        }
        (executor, description, program) = abi.decode(_callData[4:], (address, IOneInchRouter.SwapDescription, bytes));
        bytes32 approvedHash = _executors[executor];
        if (approvedHash == bytes32(0) || executor.codehash != approvedHash) revert UnapprovedExecutor();
        if (
            description.srcToken != _asset || description.dstToken != _usdc || description.srcReceiver != executor
                || description.dstReceiver != address(this) || description.amount != _amount || description.flags != 0
                || description.minReturnAmount == 0 || description.minReturnAmount < _minimum
        ) revert InvalidAggregationCall();
    }
}
