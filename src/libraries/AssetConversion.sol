// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {IERC20} from "../../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {TickMath} from "../../lib/uniswap-math/TickMath.sol";
import {FullMath} from "../../lib/uniswap-math/FullMath.sol";
import {IV3Router, IV3Quoter, IV3Factory, IV3Pool} from "../interfaces/IUniswapV3.sol";

/// @notice Constrained direct-pool V3 conversions. Internal functions compile into the treasury.
/// @dev Pool quotes are in raw token units, so differing token decimals need no extra scaling.
library AssetConversion {
    using SafeERC20 for IERC20;
    // Percentage scale: 1e18 = 100%, 1e16 = 1%, 1e14 = one basis point.
    uint256 internal constant BPS = 1e18;

    struct Integration {
        address router;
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
        address pool;
        uint256 amountIn;
        uint256 deadline;
    }

    error InvalidConfiguration();
    error InvalidRoute();
    error InvalidDeadline();
    error InsufficientLiquidity();
    error InvalidReference();
    error ReferenceDeviation();
    error PriceImpactExceeded();
    error InvalidQuote();
    error InvalidSettlement();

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

    /// @notice Checks endpoint code presence and router/quoter factory consistency.
    /// @dev Reverts for invalid configuration or incompatible endpoint calls. Matching factory getters
    /// do not prove authenticity; the Foundation must separately review endpoint identities and code.
    /// @param _integration Original V3 SwapRouter, QuoterV2, and factory endpoints to validate.
    function validateIntegration(Integration memory _integration) internal view {
        if (
            _integration.router.code.length == 0 || _integration.quoter.code.length == 0
                || _integration.factory.code.length == 0
                || IV3Router(_integration.router).factory() != _integration.factory
                || IV3Quoter(_integration.quoter).factory() != _integration.factory
        ) {
            revert InvalidConfiguration();
        }
    }

    /// @notice Validates a direct input-token/USDC pool against the configured factory.
    /// @dev Checks sorted pool tokens and factory lookup for its fee. Does not check pool approval,
    /// contribution eligibility, amount, deadline, or market safeguards; those are caller responsibilities.
    /// @param _integration Integration whose factory must recognize the pool.
    /// @param _request Request containing the input asset, USDC address, and selected pool.
    /// @return fee Validated pool fee in Uniswap's native fee units, not the 1e18 safeguard scale.
    function validateRoute(Integration memory _integration, Request memory _request)
        internal
        view
        returns (uint24 fee)
    {
        if (_request.asset == _request.usdc || _request.pool.code.length == 0) {
            revert InvalidRoute();
        }
        IV3Pool pool = IV3Pool(_request.pool);
        address token0 = pool.token0();
        address token1 = pool.token1();
        if (
            token0 != (_request.asset < _request.usdc ? _request.asset : _request.usdc)
                || token1 != (_request.asset < _request.usdc ? _request.usdc : _request.asset)
        ) {
            revert InvalidRoute();
        }
        fee = pool.fee();
        if (IV3Factory(_integration.factory).getPool(_request.asset, _request.usdc, fee) != _request.pool) {
            revert InvalidRoute();
        }
    }

    /// @notice Performs a constrained exact-input swap and verifies actual token settlement.
    /// @dev Runs in the treasury context. The caller must enforce contribution eligibility, pool
    /// approval, bounded input, and reentrancy protection. Approves only the portion, clears approval,
    /// and requires exact input spend plus measured USDC proceeds matching the router report and minimum.
    /// Any failure reverts the complete library execution, including token movements and approvals.
    /// @param _integration Reviewed exchange endpoints used to quote and execute the swap.
    /// @param _safeguards Shared limits, with percentage values scaled to 1e18 = 100%.
    /// @param _request Input token, USDC output, direct pool, input portion, and execution deadline.
    /// @return proceeds Actual USDC balance increase in base units, excluding pre-existing USDC.
    function execute(Integration memory _integration, Safeguards memory _safeguards, Request memory _request)
        internal
        returns (uint256 proceeds)
    {
        uint24 fee = validateRoute(_integration, _request);
        if (_request.deadline < block.timestamp || _request.deadline - block.timestamp > _safeguards.maxDeadlineDelay) {
            revert InvalidDeadline();
        }
        uint256 minOut = _minimumOutput(_integration, _safeguards, _request, fee);
        IERC20 input = IERC20(_request.asset);
        IERC20 output = IERC20(_request.usdc);
        uint256 inputBefore = input.balanceOf(address(this));
        uint256 outputBefore = output.balanceOf(address(this));

        input.forceApprove(_integration.router, _request.amountIn);
        uint256 reported = IV3Router(_integration.router)
            .exactInputSingle(
                IV3Router.ExactInputSingleParams({
                    tokenIn: _request.asset,
                    tokenOut: _request.usdc,
                    fee: fee,
                    recipient: address(this),
                    deadline: _request.deadline,
                    amountIn: _request.amountIn,
                    amountOutMinimum: minOut,
                    sqrtPriceLimitX96: 0
                })
            );
        input.forceApprove(_integration.router, 0);
        uint256 inputAfter = input.balanceOf(address(this));
        uint256 outputAfter = output.balanceOf(address(this));
        if (inputAfter > inputBefore || inputBefore - inputAfter != _request.amountIn || outputAfter < outputBefore) {
            revert InvalidSettlement();
        }
        proceeds = outputAfter - outputBefore;
        if (proceeds < minOut || proceeds != reported) revert InvalidSettlement();
    }

    /// @dev Validates market conditions and computes the strictest acceptable output floor.
    /// Checks active/harmonic liquidity, spot and quote deviation from pool TWAP, and fee-inclusive
    /// price impact. QuoterV2 is called onchain and may consume substantial gas; no service quote is trusted.
    /// @param _integration Integration providing the configured QuoterV2 endpoint.
    /// @param _safeguards Shared percentage, oracle-window, and liquidity limits.
    /// @param _request Direct conversion request whose portion is being priced.
    /// @param _fee Validated V3 pool fee in Uniswap fee units.
    /// @return minOut Maximum of quote-slippage, spot-impact, and TWAP-deviation floors in USDC base units.
    function _minimumOutput(
        Integration memory _integration,
        Safeguards memory _safeguards,
        Request memory _request,
        uint24 _fee
    ) private returns (uint256 minOut) {
        IV3Pool pool = IV3Pool(_request.pool);
        if (pool.liquidity() < _safeguards.minLiquidity) revert InsufficientLiquidity();
        (uint160 spotSqrt,,,,,, bool unlocked) = pool.slot0();
        if (!unlocked) revert InvalidReference();
        uint160 referenceSqrt = _reference(pool, _safeguards);
        uint256 spot = quoteAtSqrt(spotSqrt, _request.amountIn, _request.asset < _request.usdc);
        uint256 referenceOut = quoteAtSqrt(referenceSqrt, _request.amountIn, _request.asset < _request.usdc);
        if (spot == 0 || referenceOut == 0) revert InvalidQuote();
        _checkDeviation(spot, referenceOut, _safeguards.maxDeviation);

        (uint256 quoted,,,) = IV3Quoter(_integration.quoter)
            .quoteExactInputSingle(
                IV3Quoter.QuoteExactInputSingleParams({
                    tokenIn: _request.asset,
                    tokenOut: _request.usdc,
                    amountIn: _request.amountIn,
                    fee: _fee,
                    sqrtPriceLimitX96: 0
                })
            );
        if (quoted == 0) revert InvalidQuote();
        _checkDeviation(quoted, referenceOut, _safeguards.maxDeviation);
        // Conservative fee-inclusive impact relative to current marginal pool price.
        if (quoted < spot && spot - quoted > FullMath.mulDiv(spot, _safeguards.maxPriceImpact, BPS)) {
            revert PriceImpactExceeded();
        }
        minOut = FullMath.mulDiv(quoted, BPS - _safeguards.slippage, BPS);
        // Slippage cannot weaken the shared impact or reference-price floors.
        uint256 impactFloor = spot - FullMath.mulDiv(spot, _safeguards.maxPriceImpact, BPS);
        uint256 referenceFloor = referenceOut - FullMath.mulDiv(referenceOut, _safeguards.maxDeviation, BPS);
        if (impactFloor > minOut) minOut = impactFloor;
        if (referenceFloor > minOut) minOut = referenceFloor;
        if (minOut == 0) revert InvalidQuote();
    }

    /// @dev Calculates the pool TWAP reference sqrt price over the configured lookback.
    /// Requires observations spanning the window and sufficient harmonic mean liquidity. Handles
    /// cumulative wraparound and rounds negative mean ticks toward negative infinity. This is the pool's
    /// own reference, not an external USD oracle; unsuitable pools must be excluded by configuration.
    /// @param _pool V3 pool whose observations supply the price and liquidity history.
    /// @param _safeguards TWAP lookback in seconds and minimum liquidity in V3 liquidity units.
    /// @return TWAP-derived sqrt price encoded as Q64.96.
    function _reference(IV3Pool _pool, Safeguards memory _safeguards) private view returns (uint160) {
        uint32[] memory windows = new uint32[](2);
        windows[0] = _safeguards.twapWindow;
        (int56[] memory ticks, uint160[] memory secondsPerLiquidity) = _pool.observe(windows);
        if (ticks.length != 2 || secondsPerLiquidity.length != 2) revert InvalidReference();
        int56 delta;
        uint160 liquidityDelta;
        // Uniswap oracle cumulatives intentionally wrap at their fixed-width boundaries.
        unchecked {
            delta = ticks[1] - ticks[0];
            liquidityDelta = secondsPerLiquidity[1] - secondsPerLiquidity[0];
        }
        if (liquidityDelta == 0) revert InvalidReference();
        int56 window = int56(uint56(_safeguards.twapWindow));
        int56 mean = delta / window;
        if (delta < 0 && delta % window != 0) mean--;
        if (mean < -887272 || mean > 887272) revert InvalidReference();
        uint256 meanLiquidity = (uint192(_safeguards.twapWindow) * type(uint160).max) / (uint192(liquidityDelta) << 32);
        if (meanLiquidity < _safeguards.minLiquidity) revert InsufficientLiquidity();
        // The explicit tick bounds above fit within int24.
        // forge-lint: disable-next-line(unsafe-typecast)
        return TickMath.getSqrtPriceAtTick(int24(mean));
    }

    /// @dev Reverts with ReferenceDeviation if absolute output deviation exceeds the allowed fraction.
    /// @param _outputAmount Observed or quoted output amount in output-token base units.
    /// @param _referenceOut Reference output for the same input portion, in the same base units.
    /// @param _maxDeviation Maximum absolute deviation fraction, scaled to 1e18 = 100%.
    function _checkDeviation(uint256 _outputAmount, uint256 _referenceOut, uint256 _maxDeviation) private pure {
        uint256 difference =
            _outputAmount > _referenceOut ? _outputAmount - _referenceOut : _referenceOut - _outputAmount;
        if (difference > FullMath.mulDiv(_referenceOut, _maxDeviation, BPS)) revert ReferenceDeviation();
    }

    /// @notice Converts an input amount into an output quote at a supplied pool sqrt price.
    /// @dev Uses full-precision multiplication and floors to output base units. Both tokens' decimals
    /// are already represented by the pool price, so no additional decimal normalization is applied.
    /// @param _sqrtPriceX96 Nonzero pool sqrt price encoded as Q64.96.
    /// @param _inputAmount Input amount in the input token's base units.
    /// @param _zeroForOne True when input is sorted token0 and output token1; false for the reverse.
    /// @return Output amount in output-token base units, rounded down.
    function quoteAtSqrt(uint160 _sqrtPriceX96, uint256 _inputAmount, bool _zeroForOne)
        internal
        pure
        returns (uint256)
    {
        if (_sqrtPriceX96 == 0) revert InvalidReference();
        if (_sqrtPriceX96 <= type(uint128).max) {
            uint256 ratio = uint256(_sqrtPriceX96) * _sqrtPriceX96;
            return _zeroForOne
                ? FullMath.mulDiv(ratio, _inputAmount, 1 << 192)
                : FullMath.mulDiv(1 << 192, _inputAmount, ratio);
        }
        uint256 ratioX128 = FullMath.mulDiv(_sqrtPriceX96, _sqrtPriceX96, 1 << 64);
        return _zeroForOne
            ? FullMath.mulDiv(ratioX128, _inputAmount, 1 << 128)
            : FullMath.mulDiv(1 << 128, _inputAmount, ratioX128);
    }
}
