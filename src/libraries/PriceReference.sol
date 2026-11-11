// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {IV3Pool, IV3Factory} from "../interfaces/IUniswapV3.sol";
import {TickMath} from "../../lib/uniswap-math/TickMath.sol";
import {FullMath} from "../../lib/uniswap-math/FullMath.sol";

/// @notice Execution-independent V3 TWAP reference paths, selected by Foundation governance.
library PriceReference {
    uint256 internal constant SCALE = 1e18;
    uint256 internal constant MAX_HOPS = 3;

    struct Path {
        address[] tokens;
        uint24[] fees;
    }

    error InvalidReference();
    error InsufficientLiquidity();
    error ReferenceDeviation();

    /// @notice Checks path endpoints, length, uniqueness, and factory membership without executing a swap.
    /// @param _path Governance-selected reference path of at most three V3 pools.
    /// @param _factory Canonical V3 factory used to resolve pools.
    /// @param _asset Expected input token.
    /// @param _usdc Fixed output token.
    function validate(Path memory _path, address _factory, address _asset, address _usdc) internal view {
        uint256 hops = _path.fees.length;
        if (
            hops == 0 || hops > MAX_HOPS || _path.tokens.length != hops + 1 || _path.tokens[0] != _asset
                || _path.tokens[hops] != _usdc
        ) revert InvalidReference();
        for (uint256 index; index <= hops; ++index) {
            if (_path.tokens[index].code.length == 0) revert InvalidReference();
            for (uint256 previous; previous < index; ++previous) {
                if (_path.tokens[index] == _path.tokens[previous]) revert InvalidReference();
            }
            if (
                index < hops
                    && IV3Factory(_factory).getPool(_path.tokens[index], _path.tokens[index + 1], _path.fees[index])
                            .code.length == 0
            ) {
                revert InvalidReference();
            }
        }
    }

    /// @notice Quotes an input portion through the configured reference path and checks reference-market health.
    /// @param _path Previously configured path; revalidated against the factory on every attempt.
    /// @param _factory Canonical V3 factory.
    /// @param _amount Input token base units to value.
    /// @param _window Required lookback in seconds.
    /// @param _minLiquidity Minimum current and historical liquidity per reference pool.
    /// @param _maxDeviation Maximum spot/TWAP deviation, scaled to 1e18.
    /// @return referenceOut USDC base units at the chained TWAP price.
    function quote(
        Path memory _path,
        address _factory,
        uint256 _amount,
        uint32 _window,
        uint128 _minLiquidity,
        uint256 _maxDeviation
    ) internal view returns (uint256 referenceOut) {
        validate(
            _path,
            _factory,
            _path.tokens.length == 0 ? address(0) : _path.tokens[0],
            _path.tokens.length == 0 ? address(0) : _path.tokens[_path.tokens.length - 1]
        );
        referenceOut = _amount;
        for (uint256 index; index < _path.fees.length; ++index) {
            IV3Pool pool =
                IV3Pool(IV3Factory(_factory).getPool(_path.tokens[index], _path.tokens[index + 1], _path.fees[index]));
            (uint160 spotSqrt,,,,,, bool unlocked) = pool.slot0();
            if (!unlocked) revert InvalidReference();
            uint160 averageSqrt = sqrtPrice(pool, _window, _minLiquidity);
            bool zeroForOne = _path.tokens[index] < _path.tokens[index + 1];
            uint256 spotOut = quoteAtSqrt(spotSqrt, referenceOut, zeroForOne);
            referenceOut = quoteAtSqrt(averageSqrt, referenceOut, zeroForOne);
            uint256 difference = spotOut > referenceOut ? spotOut - referenceOut : referenceOut - spotOut;
            if (referenceOut == 0 || difference > FullMath.mulDiv(referenceOut, _maxDeviation, SCALE)) {
                revert ReferenceDeviation();
            }
        }
    }

    /// @notice Calculates a current-window TWAP sqrt price with current and harmonic liquidity checks.
    /// @param _pool Canonical V3 reference pool.
    /// @param _window Lookback in seconds; must be positive.
    /// @param _minLiquidity Minimum V3 liquidity units.
    /// @return Average sqrt price in Q64.96.
    function sqrtPrice(IV3Pool _pool, uint32 _window, uint128 _minLiquidity) internal view returns (uint160) {
        if (_window == 0) revert InvalidReference();
        if (_pool.liquidity() < _minLiquidity) revert InsufficientLiquidity();
        uint32[] memory windows = new uint32[](2);
        windows[0] = _window;
        (int56[] memory ticks, uint160[] memory liquidityCumulatives) = _pool.observe(windows);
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
        uint256 meanLiquidity = uint192(_window) * type(uint160).max / (uint192(liquidityDelta) << 32);
        if (meanLiquidity < _minLiquidity) revert InsufficientLiquidity();
        // The tick bounds above are narrower than int24.
        // forge-lint: disable-next-line(unsafe-typecast)
        return TickMath.getSqrtPriceAtTick(int24(mean));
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
