// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {IV3Quoter} from "../interfaces/IUniswapV3.sol";

/// @notice Shared configuration and request types for routed conversion.
/// @dev Pool quotes are in raw token units, so differing token decimals need no extra scaling.
library AssetConversion {
    // Percentage scale: 1e18 = 100%, 1e16 = 1%, 1e14 = one basis point.
    uint256 internal constant BPS = 1e18;

    struct Integration {
        address quoter;
        address factory;
    }

    struct Safeguards {
        uint256 slippage;
        uint256 maxPriceImpact;
        uint256 maxDeviation;
        uint32 twapWindow;
        uint32 maxDeadlineDelay;
        uint32 retryDelay;
        uint32 executionGasLimit;
        uint128 minLiquidity;
    }

    struct Request {
        address asset;
        address usdc;
        uint256 amountIn;
        uint256 deadline;
    }

    error InvalidConfiguration();
    error InvalidDeadline();

    /// @notice Checks that shared conversion limits fall within supported ranges.
    /// @dev Reverts with InvalidConfiguration for percentage limits at or above 1e18, zero required
    /// limits, or execution gas outside 100,000 to 5,000,000. Zero percentage tolerances are allowed.
    /// @param _safeguards Limits to validate; percentages use 1e18 = 100%.
    function validateSafeguards(Safeguards memory _safeguards) internal pure {
        if (
            _safeguards.slippage >= BPS || _safeguards.maxPriceImpact >= BPS || _safeguards.maxDeviation >= BPS
                || _safeguards.twapWindow == 0 || _safeguards.maxDeadlineDelay == 0 || _safeguards.retryDelay == 0
                || _safeguards.minLiquidity == 0 || _safeguards.executionGasLimit < 100_000
                || _safeguards.executionGasLimit > 5_000_000
        ) revert InvalidConfiguration();
    }

    /// @notice Checks endpoint code presence and quoter factory consistency.
    /// @dev Reverts for invalid configuration or incompatible endpoint calls. Matching factory getters
    /// do not prove authenticity; the Foundation must separately review endpoint identities and code.
    /// @param _integration V3 QuoterV2 and factory endpoints to validate.
    function validateIntegration(Integration memory _integration) internal view {
        if (
            _integration.quoter.code.length == 0 || _integration.factory.code.length == 0
                || IV3Quoter(_integration.quoter).factory() != _integration.factory
        ) {
            revert InvalidConfiguration();
        }
    }
}
