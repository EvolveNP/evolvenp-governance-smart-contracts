// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {AssetConversion} from "../src/libraries/AssetConversion.sol";
import {IV3Pool} from "../src/interfaces/IUniswapV3.sol";
import {IntakeToken} from "./FoundationGrantTreasury.t.sol";
import {ConversionFactory, ConversionPool, ConversionQuoter, ConversionRouter} from "./AssetConversion.t.sol";

/// @dev Calls the library directly to verify defensive checks normally preempted by the treasury.
contract AssetConversionHarness {
    function validateRoute(AssetConversion.Integration calldata _integration, AssetConversion.Request calldata _request)
        external
        view
        returns (uint24)
    {
        return AssetConversion.validateRoute(_integration, _request);
    }

    function execute(
        AssetConversion.Integration calldata _integration,
        AssetConversion.Safeguards calldata _limits,
        AssetConversion.Request calldata _request
    ) external returns (uint256) {
        return AssetConversion.execute(_integration, _limits, _request);
    }
}

contract AssetConversionDefensesTest is Test {
    AssetConversionHarness internal harness;
    ConversionPool internal pool;
    AssetConversion.Integration internal integration;
    AssetConversion.Safeguards internal limits;
    AssetConversion.Request internal request;

    function setUp() public {
        vm.warp(10000);
        harness = new AssetConversionHarness();
        IntakeToken input = new IntakeToken(18);
        IntakeToken output = new IntakeToken(6);
        ConversionFactory factory = new ConversionFactory();
        pool = new ConversionPool(address(input), address(output));
        factory.setPool(address(input), address(output), 3000, address(pool));
        integration = AssetConversion.Integration(
            address(new ConversionRouter(address(factory))),
            address(new ConversionQuoter(address(factory))),
            address(factory)
        );
        limits = AssetConversion.Safeguards(1e16, 2e16, 5e16, 1800, 120, 3600, 1500000, 1e12);
        request = AssetConversion.Request(address(input), address(output), address(pool), 1000, block.timestamp + 60);
        input.mint(address(harness), 1000);
    }

    function test_LibraryRejectsUSDCAsInput() public {
        request.asset = request.usdc;
        vm.expectRevert(AssetConversion.InvalidRoute.selector);
        harness.validateRoute(integration, request);
    }

    function test_LibraryRejectsPoolWithoutCode() public {
        request.pool = makeAddr("not a pool");
        vm.expectRevert(AssetConversion.InvalidRoute.selector);
        harness.validateRoute(integration, request);
    }

    function test_LibraryRejectsExpiredAndOverlongDeadlinesIndependently() public {
        request.deadline = block.timestamp - 1;
        vm.expectRevert(AssetConversion.InvalidDeadline.selector);
        harness.execute(integration, limits, request);
        request.deadline = block.timestamp + 121;
        vm.expectRevert(AssetConversion.InvalidDeadline.selector);
        harness.execute(integration, limits, request);
    }

    function test_LibraryRejectsDustWhoseSpotOutputRoundsToZero() public {
        request.amountIn = 1;
        pool.setSpot(request.asset < request.usdc ? int24(-1) : int24(1));
        vm.expectRevert(AssetConversion.InvalidQuote.selector);
        harness.execute(integration, limits, request);
    }

    function test_LibraryRejectsMalformedOracleArrays() public {
        int56[] memory ticks = new int56[](1);
        uint160[] memory liquidityCumulatives = new uint160[](2);
        vm.mockCall(
            address(pool), abi.encodeWithSelector(IV3Pool.observe.selector), abi.encode(ticks, liquidityCumulatives)
        );
        vm.expectRevert(AssetConversion.InvalidReference.selector);
        harness.execute(integration, limits, request);
        ticks = new int56[](2);
        liquidityCumulatives = new uint160[](1);
        vm.mockCall(
            address(pool), abi.encodeWithSelector(IV3Pool.observe.selector), abi.encode(ticks, liquidityCumulatives)
        );
        vm.expectRevert(AssetConversion.InvalidReference.selector);
        harness.execute(integration, limits, request);
    }

    function test_LibraryRejectsOutOfRangeMeanTick() public {
        pool.setDelta(int56(887273) * 1800);
        vm.expectRevert(AssetConversion.InvalidReference.selector);
        harness.execute(integration, limits, request);
        pool.setDelta(int56(-887273) * 1800);
        vm.expectRevert(AssetConversion.InvalidReference.selector);
        harness.execute(integration, limits, request);
    }

    function test_LibraryRejectsZeroMinimumWhenCallerBypassesConfigurationValidation() public {
        // The treasury rejects these 100% limits. A direct library caller still cannot swap at a zero minimum.
        limits.slippage = 1e18;
        limits.maxPriceImpact = 1e18;
        limits.maxDeviation = 1e18;
        vm.expectRevert(AssetConversion.InvalidQuote.selector);
        harness.execute(integration, limits, request);
    }

    function test_LibraryExecutesValidRequest() public {
        assertEq(harness.execute(integration, limits, request), 990);
    }
}
