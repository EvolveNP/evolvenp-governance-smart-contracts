// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {IERC20} from "../../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

interface IWETH is IERC20 {
    /// @notice Wraps msg.value of native ETH into WETH credited to the caller.
    /// @dev The configured WETH implementation must credit one WETH base unit per wei deposited.
    function deposit() external payable;
}
