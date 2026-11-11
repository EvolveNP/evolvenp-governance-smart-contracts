// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {PriceReference} from "../src/libraries/PriceReference.sol";
import {IV3Pool} from "../src/interfaces/IUniswapV3.sol";
import {ConversionPool} from "./ConversionMocks.sol";
import {TickMath} from "../lib/uniswap-math/TickMath.sol";

contract AssetConversionDefensesTest is Test {
    ConversionPool internal pool;

    function setUp() public {
        pool = new ConversionPool(address(1), address(2));
    }

    function test_RejectsMalformedOracleArrays() public {
        vm.mockCall(
            address(pool),
            abi.encodeWithSelector(IV3Pool.observe.selector),
            abi.encode(new int56[](1), new uint160[](2))
        );
        vm.expectRevert(PriceReference.InvalidReference.selector);
        this.referencePrice();
    }

    function test_RejectsOutOfRangeMeanTick() public {
        pool.setDelta(int56(887273) * 1800);
        vm.expectRevert(PriceReference.InvalidReference.selector);
        this.referencePrice();
    }

    function test_RejectsZeroCumulativeLiquidityAndLowHistoricalLiquidity() public {
        pool.setLiquidityDelta(0);
        vm.expectRevert(PriceReference.InvalidReference.selector);
        this.referencePrice();
        pool.setLiquidityDelta(uint160(uint256(1800) << 128));
        vm.expectRevert(PriceReference.InsufficientLiquidity.selector);
        this.referencePrice();
    }

    function test_RoundsNegativeMeanTickDown() public {
        pool.setDelta(-1);
        assertEq(this.referencePrice(), TickMath.getSqrtPriceAtTick(-1));
    }

    function test_QuotesBothDirectionsAtLargeSqrtPrice() public pure {
        uint160 price = uint160(1 << 130);
        assertEq(PriceReference.quoteAtSqrt(price, 1, true), 1 << 68);
        assertEq(PriceReference.quoteAtSqrt(price, 1 << 68, false), 1);
    }

    function test_RejectsZeroSqrtPrice() public {
        vm.expectRevert(PriceReference.InvalidReference.selector);
        this.quoteAtZero();
    }

    function referencePrice() external view returns (uint160) {
        return PriceReference.sqrtPrice(IV3Pool(address(pool)), 1800, 1e12);
    }

    function quoteAtZero() external pure returns (uint256) {
        return PriceReference.quoteAtSqrt(0, 1, true);
    }
}
