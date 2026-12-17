// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {ConversionPool} from "../../../test/ConversionMocks.sol";
import {IntakeToken} from "../../../test/FoundationGrantTreasury.t.sol";
import {emptyIntakePlan} from "../../../test/TreasuryInitialization.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TreasuryCREReceiver} from "../TreasuryCREReceiver.sol";
import {RoutedConversionTest, RoutingCode} from "../../../test/RoutedConversion.t.sol";
import {RoutedConversion} from "../../../src/libraries/RoutedConversion.sol";
import {FoundationGrantTreasury} from "../../../src/FoundationGrantTreasury.sol";

contract TreasuryCREReceiverTest is RoutedConversionTest {
    TreasuryCREReceiver receiver;
    address forwarder;
    bytes metadata;
    bytes report;
    RoutedConversion.Plan plan;

    function setUp() public override {
        super.setUp();
        forwarder = address(new RoutingCode());
        receiver = new TreasuryCREReceiver(treasury, forwarder, safe, bytes32(uint256(7)));
        metadata = abi.encodePacked(bytes32(uint256(7)), bytes10("conversion"), safe);
        plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        report = abi.encode(block.chainid, address(receiver), uint256(1000), plan);
        vm.prank(safe);
        treasury.setConversionOperator(address(receiver), true);
    }

    // Same canonical report digest as the SDK simulation, executed against the real treasury implementation.
    function testCRE_WorkflowPayloadSettlesHalf() public {
        vm.chainId(11155111);
        vm.warp(1700000000);
        vm.etch(address(10002), address(token).code);
        vm.etch(address(10003), address(usdc).code);
        token = IntakeToken(address(10002));
        usdc = IntakeToken(address(10003));
        referencePool = new ConversionPool(address(token), address(usdc));
        factory.setPool(address(token), address(usdc), 500, address(referencePool));
        treasury = FoundationGrantTreasury(
            address(
                new ERC1967Proxy(
                    address(new FoundationGrantTreasury()),
                    abi.encodeCall(
                        FoundationGrantTreasury.initialize, (safe, address(usdc), address(weth), _initialConfig())
                    )
                )
            )
        );
        address target = 0x2222222222222222222222222222222222222222;
        vm.etch(target, address(new TreasuryCREReceiver(treasury, forwarder, safe, bytes32(uint256(7)))).code);
        vm.startPrank(safe);
        treasury.setAssetAllowed(address(token), true);
        treasury.setConversionOperator(target, true);
        treasury.setConversionPaused(false);
        vm.stopPrank();
        _installPool(address(token), address(usdc), 100, address(new ConversionPool(address(token), address(usdc))));
        token.mint(donor, 1000);
        vm.startPrank(donor);
        token.approve(address(treasury), 1000);
        treasury.contribute(address(token), 1000, emptyIntakePlan());
        vm.stopPrank();
        RoutedConversion.Path memory path = _path();
        path.fees[0] = 500;
        plan.primary.data = abi.encode(path);
        path.fees[0] = 100;
        plan.fallbackRoute = RoutedConversion.Route(RoutedConversion.Backend.UniswapV3, abi.encode(path));
        plan.amountIn = 500;
        plan.minimumUSDC = 495;
        plan.deadline = block.timestamp + 110;
        bytes memory payload = abi.encode(block.chainid, target, 1000, plan);
        assertEq(keccak256(payload), 0x56f827ab79e6f6994ed122aabb1b4b3858766cab42a9caefe4b484b171ec4750);
        vm.prank(forwarder);
        TreasuryCREReceiver(target).onReport(metadata, payload);
        assertEq(treasury.pendingBalances(address(token)), 500);
        assertEq(treasury.availableUSDC(), 495);
    }

    function testCRE_SettlesOnce() public {
        assertTrue(receiver.supportsInterface(receiver.onReport.selector));
        vm.prank(forwarder);
        receiver.onReport(metadata, report);
        _assertSettled(990);
        vm.expectRevert(TreasuryCREReceiver.AlreadyConsumed.selector);
        vm.prank(forwarder);
        receiver.onReport(metadata, report);
    }

    function testCRE_RejectsImpersonation() public {
        vm.expectRevert(TreasuryCREReceiver.UnauthorizedReport.selector);
        receiver.onReport(metadata, report);
        vm.startPrank(forwarder);
        vm.expectRevert(TreasuryCREReceiver.UnauthorizedReport.selector);
        receiver.onReport(hex"01", report);
        vm.expectRevert(TreasuryCREReceiver.UnauthorizedReport.selector);
        receiver.onReport(abi.encodePacked(bytes32(uint256(8)), bytes10(0), safe), report);
        vm.expectRevert(TreasuryCREReceiver.UnauthorizedReport.selector);
        receiver.onReport(abi.encodePacked(bytes32(uint256(7)), bytes10(0), donor), report);
        vm.stopPrank();
    }

    function testCRE_RejectsExpiredStaleAndWrongDomain() public {
        vm.startPrank(forwarder);
        vm.expectRevert(TreasuryCREReceiver.InvalidReport.selector);
        receiver.onReport(metadata, abi.encode(block.chainid + 1, address(receiver), 1000, plan));
        vm.expectRevert(TreasuryCREReceiver.InvalidReport.selector);
        receiver.onReport(metadata, abi.encode(block.chainid, donor, 1000, plan));
        vm.expectRevert(TreasuryCREReceiver.StaleContribution.selector);
        receiver.onReport(metadata, abi.encode(block.chainid, address(receiver), 999, plan));
        vm.warp(plan.deadline + 1);
        vm.expectRevert(TreasuryCREReceiver.InvalidReport.selector);
        receiver.onReport(metadata, report);
        vm.stopPrank();
    }

    function testCRE_RevocationStopsExecution() public {
        vm.prank(safe);
        treasury.setConversionOperator(address(receiver), false);
        vm.expectRevert(FoundationGrantTreasury.OnlyConversionOperator.selector);
        vm.prank(forwarder);
        receiver.onReport(metadata, report);
        assertFalse(receiver.consumed(keccak256(report)));
    }

    function testCRE_FailurePreservesCooldown() public {
        universal.setBroken(true);
        vm.prank(forwarder);
        receiver.onReport(metadata, report);
        _assertFailed();
        assertTrue(receiver.consumed(keccak256(report)));
    }
}
