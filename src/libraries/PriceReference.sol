// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {AssetConversion} from "./AssetConversion.sol";
import {IV3Pool, IV3Factory} from "../interfaces/IUniswapV3.sol";
import {TickMath} from "../../lib/uniswap-math/TickMath.sol";
import {FullMath} from "../../lib/uniswap-math/FullMath.sol";

/// @notice Discovers execution-independent TWAP references in the configured V3 factory.
library PriceReference {
    uint256 internal constant SCALE = 1e18;

    struct PoolPrice {
        uint160 averageSqrt;
        uint160 spotSqrt;
        uint256 harmonicLiquidity;
    }

    error InvalidReference();
    error ReferenceDeviation();

    /// @notice Values an input through a direct pool or through one approved intermediate.
    /// @param _factory Configured canonical V3 factory.
    /// @param _approved Pool permissions for the configured factory.
    /// @param _intermediates Bounded list of approved bridge tokens.
    /// @param _asset Input token.
    /// @param _usdc Settlement token.
    /// @param _amount Input amount in base units.
    /// @param _limits TWAP lookback, liquidity and deviation limits.
    /// @return USDC reference value in base units.
    function quote(
        address _factory,
        mapping(address => bool) storage _approved,
        address[] storage _intermediates,
        address _asset,
        address _usdc,
        uint256 _amount,
        AssetConversion.Safeguards memory _limits
    ) internal view returns (uint256) {
        PoolPrice memory direct =
            _bestPool(_factory, _approved, _asset, _usdc, _limits.twapWindow, _limits.minLiquidity);
        if (direct.averageSqrt != 0) return _checkedQuote(direct, _amount, _asset < _usdc, _limits.maxDeviation);

        for (uint256 index; index < _intermediates.length; ++index) {
            address intermediate = _intermediates[index];
            if (intermediate == _asset || intermediate == _usdc || intermediate.code.length == 0) continue;
            PoolPrice memory first =
                _bestPool(_factory, _approved, _asset, intermediate, _limits.twapWindow, _limits.minLiquidity);
            if (first.averageSqrt == 0) continue;
            PoolPrice memory second =
                _bestPool(_factory, _approved, intermediate, _usdc, _limits.twapWindow, _limits.minLiquidity);
            if (second.averageSqrt == 0) continue;
            uint256 intermediateOut = _checkedQuote(first, _amount, _asset < intermediate, _limits.maxDeviation);
            return _checkedQuote(second, intermediateOut, intermediate < _usdc, _limits.maxDeviation);
        }
        revert InvalidReference();
    }

    /// @dev Selects the highest harmonic liquidity for the same pair, with ties favoring the lower fee tier.
    function _bestPool(
        address _factory,
        mapping(address => bool) storage _approved,
        address _input,
        address _output,
        uint32 _window,
        uint128 _minLiquidity
    ) private view returns (PoolPrice memory best) {
        uint24[4] memory fees = [uint24(100), 500, 3000, 10000];
        for (uint256 index; index < fees.length; ++index) {
            address pool = IV3Factory(_factory).getPool(_input, _output, fees[index]);
            if (!_approved[pool] || pool.code.length == 0) continue;
            (uint160 spotSqrt,,,,,, bool unlocked) = IV3Pool(pool).slot0();
            if (!unlocked || spotSqrt == 0) continue;
            (uint160 averageSqrt, uint256 harmonicLiquidity) = sqrtPrice(IV3Pool(pool), _window, _minLiquidity);
            if (harmonicLiquidity > best.harmonicLiquidity) {
                best = PoolPrice(averageSqrt, spotSqrt, harmonicLiquidity);
            }
        }
    }

    /// @dev Checks spot deviation on the selected pool before using its TWAP to value a hop.
    function _checkedQuote(PoolPrice memory _price, uint256 _amount, bool _zeroForOne, uint256 _maxDeviation)
        private
        pure
        returns (uint256 referenceOut)
    {
        uint256 spotOut = quoteAtSqrt(_price.spotSqrt, _amount, _zeroForOne);
        referenceOut = quoteAtSqrt(_price.averageSqrt, _amount, _zeroForOne);
        uint256 difference = spotOut > referenceOut ? spotOut - referenceOut : referenceOut - spotOut;
        if (referenceOut == 0 || difference > FullMath.mulDiv(referenceOut, _maxDeviation, SCALE)) {
            revert ReferenceDeviation();
        }
    }

    /// @notice Reads a pool TWAP and harmonic liquidity, returning zeros when liquidity or history is insufficient.
    /// @param _pool Canonical V3 reference pool.
    /// @param _window Lookback in seconds.
    /// @param _minLiquidity Minimum V3 liquidity units.
    /// @return averageSqrt Mean-tick sqrt price in Q64.96.
    /// @return harmonicLiquidity Harmonic mean of active liquidity during the window.
    function sqrtPrice(IV3Pool _pool, uint32 _window, uint128 _minLiquidity)
        internal
        view
        returns (uint160 averageSqrt, uint256 harmonicLiquidity)
    {
        if (_window == 0) revert InvalidReference();
        if (_pool.liquidity() < _minLiquidity) return (0, 0);
        uint32[] memory windows = new uint32[](2);
        windows[0] = _window;
        try _pool.observe(windows) returns (int56[] memory ticks, uint160[] memory liquidityCumulatives) {
            if (ticks.length != 2 || liquidityCumulatives.length != 2) revert InvalidReference();
            int56 delta;
            uint160 liquidityDelta;
            unchecked {
                delta = ticks[1] - ticks[0];
                liquidityDelta = liquidityCumulatives[1] - liquidityCumulatives[0];
            }
            if (liquidityDelta == 0) revert InvalidReference();
            int56 window = int56(uint56(_window));
            int56 mean = delta / window;
            if (delta < 0 && delta % window != 0) --mean;
            if (mean < -887272 || mean > 887272) revert InvalidReference();
            harmonicLiquidity = uint192(_window) * type(uint160).max / (uint192(liquidityDelta) << 32);
            if (harmonicLiquidity < _minLiquidity) return (0, 0);
            // The tick bounds above are narrower than int24.
            // forge-lint: disable-next-line(unsafe-typecast)
            averageSqrt = TickMath.getSqrtPriceAtTick(int24(mean));
        } catch {
            return (0, 0);
        }
    }

    /// @notice Converts raw token units at a pool sqrt price without assuming equal token decimals.
    /// @param _sqrtPriceX96 Nonzero Q64.96 sqrt price.
    /// @param _inputAmount Input token base units.
    /// @param _zeroForOne Whether input is the lower-address token.
    /// @return Output base units, rounded down.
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
