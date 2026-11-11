// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {IOneInchRouter} from "../interfaces/IRouting.sol";

/// @notice Restricts aggregation to generic full-fill swaps with a bound swap description.
/// @dev Executor programs remain opaque: the treasury validates the outer swap and settlement.
library OneInchConversion {
    error InvalidAggregationCall();

    /// @notice Decodes API calldata and rejects unsafe selectors, receivers, flags or amounts.
    /// @param _callData Raw generic swap calldata returned by the Classic Swap API.
    /// @param _asset Bound input token.
    /// @param _usdc Fixed output token.
    /// @param _amount Bound exact input portion.
    /// @param _minimum Independently enforced minimum output.
    /// @return executor Executor address decoded from the API calldata.
    /// @return description Decoded, bound swap description.
    /// @return program Opaque program supplied to the executor.
    function validate(bytes calldata _callData, address _asset, address _usdc, uint256 _amount, uint256 _minimum)
        internal
        view
        returns (address executor, IOneInchRouter.SwapDescription memory description, bytes memory program)
    {
        if (_callData.length < 4 || _callData.length > 8192 || bytes4(_callData[:4]) != IOneInchRouter.swap.selector) {
            revert InvalidAggregationCall();
        }
        (executor, description, program) = abi.decode(_callData[4:], (address, IOneInchRouter.SwapDescription, bytes));
        if (
            description.srcToken != _asset || description.dstToken != _usdc || description.srcReceiver != executor
                || description.dstReceiver != address(this) || description.amount != _amount || description.flags != 0
                || description.minReturnAmount == 0 || description.minReturnAmount < _minimum
        ) revert InvalidAggregationCall();
    }
}
