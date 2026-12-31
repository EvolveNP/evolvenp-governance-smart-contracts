// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;
import {signedIntake} from "./TreasuryInitialization.sol";

import {emptyIntakePlan} from "./TreasuryInitialization.sol";
import {Test} from "forge-std/Test.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {IV3Pool} from "../src/interfaces/IUniswapV3.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {AssetConversion} from "../src/libraries/AssetConversion.sol";
import {PriceReference} from "../src/libraries/PriceReference.sol";
import {RoutedConversion} from "../src/libraries/RoutedConversion.sol";
import {IntakeToken, IntakeWETH} from "./FoundationGrantTreasury.t.sol";
import {ConversionFactory, ConversionPool, ConversionQuoter} from "./ConversionMocks.sol";

contract RoutingCode {}

contract RoutingPathQuoter is ConversionQuoter {
    constructor(address _factory) ConversionQuoter(_factory) {}

    function quoteExactInput(bytes calldata, uint256 _amount)
        external
        view
        returns (uint256, uint160[] memory, uint32[] memory, uint256)
    {
        require(!broken, "quoter unavailable");
        return (fixedQuote == 0 ? _amount * quoteRate / 1e18 : fixedQuote, new uint160[](0), new uint32[](0), 100000);
    }
}

contract RoutingUniversal {
    bool public broken;
    bool public leaveDust;
    uint256 public output;
    uint256 public calls;
    uint24 public brokenFee;
    bool public burnOnBrokenFee;
    uint24 public lowOutputFee;
    bytes public lastCommands;
    uint256 public lastMinimum;

    function setBrokenFee(uint24 fee, bool burn) external {
        brokenFee = fee;
        burnOnBrokenFee = burn;
    }

    function setLowOutputFee(uint24 fee) external {
        lowOutputFee = fee;
    }

    function setBroken(bool _broken) external {
        broken = _broken;
    }

    function setLeaveDust(bool _leaveDust) external {
        leaveDust = _leaveDust;
    }

    function setOutput(uint256 _output) external {
        output = _output;
    }

    function execute(bytes calldata _commands, bytes[] calldata _inputs, uint256 _deadline) external payable {
        require(!broken, "native route failed");
        require(
            _commands.length == 1 && _inputs.length == 1 && _deadline >= block.timestamp && msg.value == 0, "envelope"
        );
        calls++;
        lastCommands = _commands;
        address input;
        address outputToken;
        uint256 amount;
        uint256 minimum;
        require(_commands[0] == 0x00, "unsupported command");
        (
            address receiver,
            uint256 exactInput,
            uint256 minOut,
            bytes memory path,
            bool payerIsUser,
            uint256[] memory minHopPriceX36
        ) = abi.decode(_inputs[0], (address, uint256, uint256, bytes, bool, uint256[]));
        require(receiver == msg.sender && !payerIsUser, "V3 recipients");
        require(minHopPriceX36.length == 0, "Unexpected per-hop price floors");
        uint24 fee;
        assembly { fee := shr(232, mload(add(path, 52))) }
        if (fee == brokenFee) {
            if (burnOnBrokenFee) while (true) {}
            revert("V3 path unavailable");
        }
        if (fee == lowOutputFee) output = 1;
        input = _addressAt(path, 0);
        outputToken = _addressAt(path, path.length - 20);
        amount = exactInput;
        minimum = minOut;
        lastMinimum = minimum;
        require(IntakeToken(input).transfer(address(0xfeed), leaveDust ? amount - 1 : amount));
        // Intentionally ignores minOut so the treasury must verify the actual balance increase itself.
        IntakeToken(outputToken).mint(msg.sender, output == 0 ? amount * 99 / 100 : output);
    }

    function _addressAt(bytes memory _path, uint256 _offset) private pure returns (address result) {
        assembly { result := shr(96, mload(add(add(_path, 32), _offset))) }
    }
}

contract RoutingDefenseHarness {
    RoutedConversion.Policy private policy;

    function checkReference(ConversionPool _pool, uint32 _window, uint128 _minimum) external view returns (uint160) {
        (uint160 price,) = PriceReference.sqrtPrice(IV3Pool(address(_pool)), _window, _minimum);
        return price;
    }

    function invalidBackend(RoutedConversion.Route calldata route) external view {
        RoutedConversion.validate(policy, route, address(0), address(0));
    }

    function invalidPortion(RoutedConversion.Route calldata _route) external returns (uint256) {
        AssetConversion.Request memory request;
        AssetConversion.Safeguards memory limits;
        return RoutedConversion.execute(policy, _route, limits, request, 1);
    }
}

contract RoutedConversionTest is Test {
    event RouteSettled(uint256 indexed contributionId, RoutedConversion.Backend indexed backend, bool usedFallback);
    using stdStorage for StdStorage;
    FoundationGrantTreasury internal treasury;
    IntakeToken internal token;
    IntakeToken internal usdc;
    IntakeToken internal bridge;
    IntakeWETH internal weth;
    ConversionFactory internal factory;
    ConversionPool internal referencePool;
    RoutingPathQuoter internal quoter;
    RoutingUniversal internal universal;
    RoutingCode internal extraEndpoint;
    address internal safe = makeAddr("safe");
    address internal operator = makeAddr("operator");
    address internal donor = makeAddr("donor");
    RoutedConversion.Integration internal integration;
    AssetConversion.Safeguards internal limits;

    function setUp() public {
        vm.warp(10000);
        token = new IntakeToken(18);
        usdc = new IntakeToken(6);
        bridge = new IntakeToken(18);
        weth = new IntakeWETH();
        factory = new ConversionFactory();
        referencePool = new ConversionPool(address(token), address(usdc));
        factory.setPool(address(token), address(usdc), 3000, address(referencePool));
        quoter = new RoutingPathQuoter(address(factory));
        extraEndpoint = new RoutingCode();
        universal = new RoutingUniversal();
        integration = RoutedConversion.Integration(address(universal), address(quoter), address(factory));
        limits = AssetConversion.Safeguards(1e16, 2e16, 5e16, 1800, 120, 3600, 1500000, 1e12);
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(new FoundationGrantTreasury()),
            abi.encodeCall(FoundationGrantTreasury.initialize, (safe, address(usdc), address(weth), _initialConfig()))
        );
        treasury = FoundationGrantTreasury(address(proxy));
        vm.startPrank(safe);
        treasury.setAssetAllowed(address(token), true);
        treasury.setAssetAllowed(address(usdc), true);
        vm.stopPrank();
        token.mint(donor, 10000);
        vm.startPrank(donor);
        token.approve(address(treasury), 10000);
        treasury.contribute(address(token), 1000, emptyIntakePlan(), signedIntake(treasury, address(token), 1000));
        vm.stopPrank();
        vm.prank(safe);
        treasury.setConversionPaused(false);
    }

    function _initialConfig() internal view returns (FoundationGrantTreasury.ConversionConfig memory config) {
        config.screeningSigner = 0x7E5F4552091A69125d5DfCb7b8C2659029395Bdf;
        config.screeningAdmin = address(extraEndpoint);
        config.managementFeeRecipient = address(0xfee);
        config.safeguards = limits;
        config.integration = integration;
        config.operators = new address[](1);
        config.operators[0] = operator;
        config.permissions = new FoundationGrantTreasury.InitialRoutingPermission[](2);
        config.permissions[1] =
            FoundationGrantTreasury.InitialRoutingPermission(RoutedConversion.Permission.Pool, address(referencePool));
        config.permissions[0] =
            FoundationGrantTreasury.InitialRoutingPermission(RoutedConversion.Permission.Intermediate, address(bridge));
    }

    function test_RetryAfterRevocationChargesCumulativeFeeOnlyOnSettlement() public {
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        universal.setLeaveDust(true);
        assertFalse(_attempt(plan));
        assertEq(usdc.balanceOf(address(0xfee)), 0);
        universal.setLeaveDust(false);
        vm.prank(treasury.screeningAdmin());
        treasury.revokeScreeningSigner();
        vm.warp(block.timestamp + 3601);
        plan.deadline = block.timestamp + 60;
        plan.amountIn = 400;
        plan.minimumUSDC = 390;
        assertTrue(_attempt(plan));
        assertEq(usdc.balanceOf(address(0xfee)), 9);
        plan.amountIn = 600;
        plan.minimumUSDC = 588;
        assertTrue(_attempt(plan));
        assertEq(usdc.balanceOf(address(0xfee)), 24);
        _assertSettled(990);
    }

    function test_ReusablePlanOnlyConvertsEachNewDeposit() public {
        RoutedConversion.Plan memory plan = _intakePlan(address(token));
        vm.prank(donor);
        (uint256 id, bool converted) =
            treasury.contribute(address(token), 1000, plan, signedIntake(treasury, address(token), 1000));
        assertTrue(converted);
        assertFalse(treasury.conversionOperators(donor));
        assertEq(id, 2);
        assertEq(treasury.availableUSDC(), 966);
        assertEq(universal.calls(), 1);

        vm.prank(donor);
        (id, converted) = treasury.contribute(address(token), 1000, plan, signedIntake(treasury, address(token), 1000));
        assertTrue(converted);
        assertEq(id, 3);
        assertEq(treasury.availableUSDC(), 1932);
        assertEq(treasury.pendingBalances(address(token)), 1000);
        (,,,,, uint256 remaining,,,) = treasury.contributions(1);
        assertEq(remaining, 1000);
    }

    function test_IntakeRejectsExcessInputAndExpiredPlan() public {
        RoutedConversion.Plan memory plan = _intakePlan(address(token));
        plan.amountIn = 1001;
        vm.prank(donor);
        (, bool converted) =
            treasury.contribute(address(token), 1000, plan, signedIntake(treasury, address(token), 1000));
        assertFalse(converted);
        plan.amountIn = 1000;
        vm.warp(plan.deadline + 1);
        vm.prank(donor);
        (uint256 id, bool settled) =
            treasury.contribute(address(token), 1000, plan, signedIntake(treasury, address(token), 1000));
        assertFalse(settled);
        assertEq(treasury.failedAttempts(id), 0);
        assertEq(treasury.pendingBalances(address(token)), 3000);
    }

    function test_ETHIntakeUsesV3() public {
        _installPool(address(weth), address(usdc), 3000, address(new ConversionPool(address(weth), address(usdc))));
        vm.prank(safe);
        treasury.setAssetAllowed(address(weth), true);
        RoutedConversion.Plan memory plan = _intakePlan(address(weth));
        vm.deal(donor, 1 ether);
        vm.prank(donor);
        (, bool converted) = treasury.contributeETH{value: 1000}(plan, signedIntake(treasury, address(0), 1000));
        assertTrue(converted);
        assertEq(treasury.availableUSDC(), 966);
        assertEq(treasury.pendingBalances(address(weth)), 0);
    }

    function test_IntakeRejectsExistingIdAndMalformedPath() public {
        RoutedConversion.Plan memory plan = _intakePlan(address(token));
        plan.contributionId = 1;
        vm.prank(donor);
        (, bool converted) =
            treasury.contribute(address(token), 1000, plan, signedIntake(treasury, address(token), 1000));
        assertFalse(converted);

        plan.contributionId = 0;
        plan.primary.data = hex"ff";
        vm.prank(donor);
        (, converted) = treasury.contribute(address(token), 1000, plan, signedIntake(treasury, address(token), 1000));
        assertFalse(converted);
        assertEq(treasury.pendingBalances(address(token)), 3000);
        vm.expectRevert(FoundationGrantTreasury.OnlySelf.selector);
        treasury.executeIntakePlan(1, plan);
    }

    function test_IntakeSwapFailurePreservesDepositAndRecordsCooldown() public {
        RoutedConversion.Plan memory plan = _intakePlan(address(token));
        universal.setBroken(true);
        vm.prank(donor);
        (uint256 id, bool converted) =
            treasury.contribute(address(token), 1000, plan, signedIntake(treasury, address(token), 1000));
        assertFalse(converted);
        assertEq(treasury.failedAttempts(id), 1);
        assertEq(treasury.failedAttempts(1), 0);
        assertEq(treasury.pendingBalances(address(token)), 2000);
        assertEq(token.balanceOf(address(treasury)), 2000);
        (,,,,, uint256 remaining,, uint256 nextAttempt,) = treasury.contributions(id);
        assertEq(remaining, 1000);
        assertEq(nextAttempt, block.timestamp + limits.retryDelay);
    }

    function test_IntakeRevokedPrimaryUsesApprovedFallback() public {
        RoutedConversion.Plan memory plan = alternativePlan();
        plan.contributionId = 0;
        _permission(factory.getPool(address(token), address(usdc), 500), false);
        vm.expectEmit(true, true, false, true, address(treasury));
        emit RouteSettled(2, RoutedConversion.Backend.UniswapV3, true);
        vm.prank(donor);
        (uint256 id, bool converted) =
            treasury.contribute(address(token), 1000, plan, signedIntake(treasury, address(token), 1000));
        assertTrue(converted);
        assertEq(treasury.failedAttempts(id), 0);
        assertEq(treasury.availableUSDC(), 966);
        assertEq(treasury.pendingBalances(address(token)), 1000);
    }

    function test_IntakeMissingApprovedReferenceLeavesFullDepositPending() public {
        RoutedConversion.Plan memory plan = _intakePlan(address(token));
        _permission(address(referencePool), false);
        vm.prank(donor);
        (uint256 id, bool converted) =
            treasury.contribute(address(token), 1000, plan, signedIntake(treasury, address(token), 1000));
        assertFalse(converted);
        assertEq(treasury.failedAttempts(id), 0);
        assertEq(treasury.pendingBalances(address(token)), 2000);
        assertEq(token.balanceOf(address(treasury)), 2000);
        assertEq(universal.calls(), 0);
    }

    function test_IntakeWhilePausedStaysPending() public {
        RoutedConversion.Plan memory plan = _intakePlan(address(token));
        vm.prank(safe);
        treasury.setConversionPaused(true);
        vm.prank(donor);
        (uint256 id, bool converted) =
            treasury.contribute(address(token), 1000, plan, signedIntake(treasury, address(token), 1000));

        assertFalse(converted);
        assertEq(treasury.pendingBalances(address(token)), 2000);
        assertEq(treasury.failedAttempts(id), 0);
    }

    function test_IntakeWithLimitedGasPreservesContribution() public {
        RoutedConversion.Plan memory plan = _intakePlan(address(token));
        vm.prank(donor);
        (, bool converted) =
            treasury.contribute{gas: 300_000}(address(token), 1000, plan, signedIntake(treasury, address(token), 1000));
        assertFalse(converted);
        assertEq(treasury.pendingBalances(address(token)), 2000);
    }

    function _intakePlan(address asset) internal view returns (RoutedConversion.Plan memory plan) {
        plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        plan.contributionId = 0;
        RoutedConversion.Path memory path = _path();
        path.tokens[0] = asset;
        plan.primary.data = abi.encode(path);
    }

    function test_EmptyPlanRecordsContributionWithoutRouting() public {
        vm.prank(donor);
        (uint256 id, bool converted) =
            treasury.contribute(address(token), 1000, emptyIntakePlan(), signedIntake(treasury, address(token), 1000));

        assertFalse(converted);
        assertEq(treasury.pendingBalances(address(token)), 2000);
        assertEq(treasury.failedAttempts(id), 0);
        assertEq(universal.calls(), 0);
    }

    function test_EmptyETHPlanWrapsAndRecordsWithoutRouting() public {
        _installPool(address(weth), address(usdc), 500, address(new ConversionPool(address(weth), address(usdc))));
        vm.prank(safe);
        treasury.setAssetAllowed(address(weth), true);
        vm.deal(donor, 1 ether);
        vm.prank(donor);
        (uint256 id, bool converted) =
            treasury.contributeETH{value: 1000}(emptyIntakePlan(), signedIntake(treasury, address(0), 1000));

        assertFalse(converted);
        assertEq(treasury.pendingBalances(address(weth)), 1000);
        assertEq(weth.balanceOf(address(treasury)), 1000);
        assertEq(treasury.failedAttempts(id), 0);
        assertEq(universal.calls(), 0);
    }

    function test_StandaloneV3RouteSucceeds() public {
        assertTrue(_attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None)));
        _assertSettled(990);
        assertEq(universal.lastCommands(), hex"00");
    }

    function test_PrimaryRevertRollsBackAndUsesFallbackOnce() public {
        RoutedConversion.Plan memory plan = alternativePlan();
        universal.setBrokenFee(500, false);
        assertTrue(_attempt(plan));
        _assertSettled(990);
        assertEq(universal.calls(), 1);
    }

    function test_PrimaryLowOutputCannotUseOldUSDCToPassMinimum() public {
        usdc.mint(address(treasury), 5000);
        RoutedConversion.Plan memory plan = alternativePlan();
        universal.setLowOutputFee(500);
        assertTrue(_attempt(plan));
        _assertSettled(990);
        assertEq(usdc.balanceOf(address(treasury)), 5966);
    }

    function test_InnerOutOfGasPreservesGasForFallback() public {
        RoutedConversion.Plan memory plan = alternativePlan();
        universal.setBrokenFee(500, true);
        assertTrue(_attempt(plan));
        _assertSettled(990);
    }

    function test_BothFailuresRecordOneCooldown() public {
        universal.setBroken(true);
        assertFalse(_attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.UniswapV3)));
        _assertFailed();
        vm.expectRevert(FoundationGrantTreasury.ConversionNotEligible.selector);
        _attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None));
        vm.warp(block.timestamp + 3600);
        universal.setBroken(false);
        assertTrue(_attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None)));
    }

    function test_NoFallbackFailurePreservesFunds() public {
        universal.setBroken(true);
        assertFalse(_attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None)));
        _assertFailed();
    }

    function test_PlanMinimumAppliesToFallbackWithoutWeakening() public {
        RoutedConversion.Plan memory plan =
            _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.UniswapV3);
        plan.minimumUSDC = 1000;
        assertFalse(_attempt(plan));
        _assertFailed();
    }

    function test_RouterCannotIgnoreQuoteSlippageFloorWithOldBalances() public {
        usdc.mint(address(treasury), 10000);
        universal.setOutput(980);
        // A 1000 V3 quote requires at least 990 after quote slippage.
        quoter.setFixedQuote(1000);
        assertFalse(_attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None)));
        _assertFailed();
    }

    function test_UnconsumedRouterInputRollsBack() public {
        universal.setLeaveDust(true);
        assertFalse(_attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None)));
        _assertFailed();
        assertEq(token.balanceOf(address(universal)), 0);
    }

    function test_ReferenceFailureCannotTriggerFallbackOrCooldown() public {
        referencePool.setOracleBroken(true);
        vm.expectRevert(PriceReference.InvalidReference.selector);
        _attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.UniswapV3));
        assertEq(universal.calls(), 0);
        assertEq(treasury.failedAttempts(1), 0);
    }

    function test_PartialRoutedSettlementThenTicketPayment() public {
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        plan.amountIn = 400;
        plan.minimumUSDC = 390;
        assertTrue(_attempt(plan));
        assertEq(treasury.availableUSDC(), 387);
        assertEq(treasury.pendingBalances(address(token)), 600);
        vm.startPrank(safe);
        uint256 ticket = treasury.createTicket(donor, 387, keccak256("application"));
        treasury.payGrant(ticket);
        vm.stopPrank();
        assertEq(treasury.availableUSDC(), 0);
        assertEq(usdc.balanceOf(donor), 387);
    }

    function test_RoutedHelperSelfOnly() public {
        AssetConversion.Request memory request =
            AssetConversion.Request(address(token), address(usdc), 1000, block.timestamp);
        vm.expectRevert(FoundationGrantTreasury.OnlySelf.selector);
        treasury.executeRoutedSwap(_route(RoutedConversion.Backend.UniswapV3), request, 980);
    }

    function test_UnauthorizedAndPausedAttempt() public {
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        vm.expectRevert(FoundationGrantTreasury.OnlyConversionOperator.selector);
        treasury.attemptRoutedConversion(plan);
        vm.prank(safe);
        treasury.setConversionPaused(true);
        vm.expectRevert(FoundationGrantTreasury.ConversionUnavailable.selector);
        _attempt(plan);
    }

    function test_InvalidAmountsContributionAndDeadline() public {
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        plan.contributionId = 0;
        vm.expectRevert(FoundationGrantTreasury.InvalidContribution.selector);
        _attempt(plan);
        plan.contributionId = 1;
        plan.amountIn = 0;
        vm.expectRevert(FoundationGrantTreasury.InvalidAmount.selector);
        _attempt(plan);
        plan.amountIn = 1001;
        vm.expectRevert(FoundationGrantTreasury.InvalidAmount.selector);
        _attempt(plan);
        plan.amountIn = 1000;
        plan.minimumUSDC = 0;
        vm.expectRevert(FoundationGrantTreasury.InvalidAmount.selector);
        _attempt(plan);
        plan.minimumUSDC = 980;
        plan.deadline = block.timestamp - 1;
        vm.expectRevert(AssetConversion.InvalidDeadline.selector);
        _attempt(plan);
        plan.deadline = block.timestamp + 121;
        vm.expectRevert(AssetConversion.InvalidDeadline.selector);
        _attempt(plan);
    }

    function test_RemovedAssetCannotConvert() public {
        vm.prank(safe);
        treasury.setAssetAllowed(address(token), false);
        vm.expectRevert(abi.encodeWithSelector(FoundationGrantTreasury.AssetNotAllowed.selector, address(token)));
        _attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None));
    }

    function test_GovernanceConfigurationRequiresSafeAndPause() public {
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.setRoutingIntegration(integration);
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(extraEndpoint), true);
        vm.startPrank(safe);
        vm.expectRevert(FoundationGrantTreasury.ConversionUnavailable.selector);
        treasury.setRoutingIntegration(integration);
        vm.expectRevert(FoundationGrantTreasury.ConversionUnavailable.selector);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(extraEndpoint), true);
        vm.stopPrank();
    }

    function test_FreshRoutingAbiContainsOnlyActiveEndpointsAndPathFields() public view {
        assertEq(uint256(RoutedConversion.Backend.None), 0);
        assertEq(uint256(RoutedConversion.Backend.UniswapV3), 2);
        assertEq(abi.encode(integration).length, 3 * 32);
        RoutedConversion.Path memory path = _path();
        assertEq(abi.encode(path).length, 256);
    }

    function test_ConfigurationGettersAndPermissions() public {
        assertEq(
            treasury.routingPermission(RoutedConversion.Permission.Pool, address(referencePool)), bytes32(uint256(1))
        );
        assertEq(treasury.getRoutingIntegration().v3Quoter, address(quoter));
        assertEq(treasury.getRoutingIntegration().v3Factory, address(factory));
        assertEq(
            treasury.routingPermission(RoutedConversion.Permission.Intermediate, address(bridge)), bytes32(uint256(1))
        );
        assertEq(treasury.routingPermission(RoutedConversion.Permission.Intermediate, address(token)), bytes32(0));
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(bridge), false);
        vm.stopPrank();
        assertEq(treasury.routingPermission(RoutedConversion.Permission.Intermediate, address(bridge)), bytes32(0));
    }

    function test_V3MultiHopAcrossFeeTiers() public {
        _installBridgePools();
        assertTrue(_attempt(_bridgePlan()));
        _assertSettled(990);
    }

    function test_RevokedSecondHopBlocksExecutionAndBridgeReference() public {
        _installBridgePools();
        address second = factory.getPool(address(bridge), address(usdc), 10000);
        _permission(second, false);
        assertEq(treasury.routingPermission(RoutedConversion.Permission.Pool, second), bytes32(0));
        assertFalse(_attempt(_bridgePlan()));
        _assertFailed();
        vm.warp(block.timestamp + limits.retryDelay);
        referencePool.setOracleBroken(true);
        vm.expectRevert(PriceReference.InvalidReference.selector);
        _attempt(_bridgePlan());
    }

    function test_RetiredBackendCannotExecute() public {
        vm.expectRevert(RoutedConversion.UnsupportedBackend.selector);
        _attempt(_plan(RoutedConversion.Backend.Reserved, RoutedConversion.Backend.None));
        vm.expectRevert(RoutedConversion.UnsupportedBackend.selector);
        _attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.Reserved));
    }

    function _bridgePlan() internal view returns (RoutedConversion.Plan memory) {
        RoutedConversion.Path memory path;
        path.tokens = new address[](3);
        path.tokens[0] = address(token);
        path.tokens[1] = address(bridge);
        path.tokens[2] = address(usdc);
        path.fees = new uint24[](2);
        path.fees[0] = 500;
        path.fees[1] = 10000;
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        plan.primary.data = abi.encode(path);
        return plan;
    }

    function test_ChangedEndpointRejected() public {
        vm.etch(address(universal), hex"60006000fd");
        vm.expectRevert(RoutedConversion.EndpointChanged.selector);
        _attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None));
    }

    function test_UnsafePathEncodingsRejected() public {
        for (uint256 scenario; scenario < 6; ++scenario) {
            RoutedConversion.Path memory path = _path();
            RoutedConversion.Backend backend = RoutedConversion.Backend.UniswapV3;
            if (scenario == 0) {
                path.tokens = new address[](0);
            } else if (scenario == 1) {
                path.tokens[0] = address(bridge);
            } else if (scenario == 2) {
                path.fees = new uint24[](0);
            } else if (scenario == 3) {
                path.tokens[1] = address(token);
            } else if (scenario == 4) {
                path.tokens = new address[](3);
                path.tokens[0] = address(token);
                path.tokens[1] = donor;
                path.tokens[2] = address(usdc);
                path.fees = new uint24[](2);
            } else {
                path.tokens = new address[](3);
                path.tokens[0] = address(token);
                path.tokens[1] = address(bridge);
                path.tokens[2] = address(token);
                path.fees = new uint24[](2);
            }
            RoutedConversion.Plan memory plan = _plan(backend, RoutedConversion.Backend.None);
            plan.primary.data = abi.encode(path);
            vm.expectRevert(RoutedConversion.InvalidPath.selector);
            _attempt(plan);
        }
        RoutedConversion.Plan memory oversized =
            _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        oversized.primary.data = new bytes(8193);
        vm.expectRevert(RoutedConversion.InvalidPath.selector);
        _attempt(oversized);
        vm.expectRevert(RoutedConversion.UnsupportedBackend.selector);
        _attempt(_plan(RoutedConversion.Backend.None, RoutedConversion.Backend.None));
    }

    function test_RepeatedTokenAndDisallowedIntermediateRejected() public {
        _installBridgePools();
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(token), true);
        treasury.setConversionPaused(false);
        vm.stopPrank();
        RoutedConversion.Path memory path = _path();
        path.tokens = new address[](4);
        path.tokens[0] = address(token);
        path.tokens[1] = address(bridge);
        path.tokens[2] = address(token);
        path.tokens[3] = address(usdc);
        path.fees = new uint24[](3);
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        plan.primary.data = abi.encode(path);
        vm.expectRevert(RoutedConversion.InvalidPath.selector);
        _attempt(plan);
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(bridge), false);
        treasury.setConversionPaused(false);
        vm.stopPrank();
        path.tokens = new address[](3);
        path.tokens[0] = address(token);
        path.tokens[1] = address(bridge);
        path.tokens[2] = address(usdc);
        path.fees = new uint24[](2);
        plan.primary.data = abi.encode(path);
        vm.expectRevert(RoutedConversion.InvalidPath.selector);
        _attempt(plan);
    }

    function test_ReferencePrefersDirectPoolWithHighestHarmonicLiquidity() public {
        _installBridgePools();
        ConversionPool deeper = new ConversionPool(address(token), address(usdc));
        deeper.setLiquidityDelta(uint160((uint256(1800) << 128) / 2e18));
        deeper.setSpot(10000);
        _installPool(address(token), address(usdc), 500, address(deeper));
        vm.expectRevert(PriceReference.ReferenceDeviation.selector);
        _attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.UniswapV3));

        deeper.setOracleBroken(true);
        assertTrue(_attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.UniswapV3)));
    }

    function test_ReferenceRequiresApprovedCompleteIntermediatePath() public {
        referencePool.setOracleBroken(true);
        _installBridgePools();
        factory.setPool(address(bridge), address(usdc), 10000, address(0));
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        vm.expectRevert(PriceReference.InvalidReference.selector);
        _attempt(plan);

        _installBridgePools();
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(bridge), false);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(token), true);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(usdc), true);
        treasury.setConversionPaused(false);
        vm.stopPrank();
        vm.expectRevert(PriceReference.InvalidReference.selector);
        _attempt(plan);
    }

    function test_IntermediateRegistryIsBoundedAndReusesRevokedSlots() public {
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(bridge), true);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(weth), true);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(usdc), true);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(token), true);
        vm.expectRevert(RoutedConversion.InvalidRoutingConfiguration.selector);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(extraEndpoint), true);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(bridge), false);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(bridge), false);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(extraEndpoint), true);
        vm.stopPrank();
        assertEq(
            treasury.routingPermission(RoutedConversion.Permission.Intermediate, address(token)), bytes32(uint256(1))
        );
        assertEq(
            treasury.routingPermission(RoutedConversion.Permission.Intermediate, address(extraEndpoint)),
            bytes32(uint256(1))
        );
    }

    function test_LockedOrDeviatingReferenceCannotBeBypassed() public {
        referencePool.setUnlocked(false);
        vm.expectRevert(PriceReference.InvalidReference.selector);
        _attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.UniswapV3));
        referencePool.setUnlocked(true);
        referencePool.setSpot(10000);
        vm.expectRevert(PriceReference.ReferenceDeviation.selector);
        _attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.UniswapV3));
    }

    function test_RoutedGasReserveRejectsUnderfundedOuterCall() public {
        RoutedConversion.Plan memory plan =
            _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.UniswapV3);
        vm.prank(operator);
        (bool success, bytes memory result) =
            address(treasury).call{gas: 700000}(abi.encodeCall(treasury.attemptRoutedConversion, (plan)));
        assertFalse(success);
        assertEq(result, abi.encodeWithSelector(FoundationGrantTreasury.InsufficientExecutionGas.selector));
        assertEq(treasury.failedAttempts(1), 0);
    }

    function test_DefensiveReferenceWindowAndCurrentLiquidityChecks() public {
        RoutingDefenseHarness harness = new RoutingDefenseHarness();
        vm.expectRevert(PriceReference.InvalidReference.selector);
        harness.checkReference(referencePool, 0, 1);
        assertEq(harness.checkReference(referencePool, 1800, type(uint128).max), 0);
        vm.expectRevert(RoutedConversion.InvalidRouteQuote.selector);
        harness.invalidPortion(RoutedConversion.Route(RoutedConversion.Backend.None, bytes("")));
    }

    function test_ZeroNativeQuoteAndLowExecutionLiquidity() public {
        uint256 snapshot = vm.snapshotState();
        quoter.setRate(0);
        assertFalse(_attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None)));
        _assertFailed();
        assertTrue(vm.revertToState(snapshot));
        ConversionPool executionPool = new ConversionPool(address(token), address(usdc));
        executionPool.setLiquidity(1);
        _installPool(address(token), address(usdc), 500, address(executionPool));
        RoutedConversion.Path memory path = _path();
        path.fees[0] = 500;
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        plan.primary.data = abi.encode(path);
        assertFalse(_attempt(plan));
        _assertFailed();
    }

    function alternativePlan() internal returns (RoutedConversion.Plan memory plan) {
        _installPool(address(token), address(usdc), 500, address(new ConversionPool(address(token), address(usdc))));
        plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.UniswapV3);
        RoutedConversion.Path memory path = _path();
        path.fees[0] = 500;
        plan.primary.data = abi.encode(path);
    }

    function test_ReferenceCanUseCompleteApprovedBridge() public {
        _installBridgePools();
        referencePool.setOracleBroken(true);
        assertTrue(_attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None)));
        _assertSettled(990);
    }

    function test_MissingExecutionPoolFailsAndCanUseAlternativeV3() public {
        RoutedConversion.Plan memory plan = alternativePlan();
        factory.setPool(address(token), address(usdc), 500, address(0));
        assertTrue(_attempt(plan));
        _assertSettled(990);
    }

    function test_InvalidPermissionTargetsAreRejected() public {
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        vm.expectRevert(RoutedConversion.InvalidRoutingConfiguration.selector);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(0), true);
        vm.expectRevert(RoutedConversion.InvalidRoutingConfiguration.selector);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, donor, true);
        vm.stopPrank();
    }

    function test_LibraryRejectsInactiveBackendBeforeEndpointCalls() public {
        RoutingDefenseHarness harness = new RoutingDefenseHarness();
        vm.expectRevert(RoutedConversion.UnsupportedBackend.selector);
        harness.invalidBackend(_route(RoutedConversion.Backend.None));
    }

    function test_FinalInputSettlementRejectsUnexpectedBalanceChange() public {
        bytes[] memory balances = new bytes[](2);
        balances[0] = abi.encode(uint256(1000));
        balances[1] = abi.encode(uint256(1001));
        vm.mockCalls(address(token), abi.encodeWithSignature("balanceOf(address)", address(treasury)), balances);
        assertFalse(_attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None)));
        assertEq(treasury.failedAttempts(1), 1);
    }

    function test_FinalOutputSettlementRejectsUnstableTokenBalances() public {
        bytes[] memory balances = new bytes[](4);
        balances[0] = abi.encode(uint256(0));
        balances[1] = abi.encode(uint256(0));
        balances[2] = abi.encode(uint256(990));
        balances[3] = abi.encode(uint256(979));
        vm.mockCalls(address(usdc), abi.encodeWithSignature("balanceOf(address)", address(treasury)), balances);
        assertFalse(_attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None)));
        assertEq(treasury.failedAttempts(1), 1);
    }

    function _installBridgePools() internal {
        ConversionPool first = new ConversionPool(address(token), address(bridge));
        ConversionPool second = new ConversionPool(address(bridge), address(usdc));
        _installPool(address(token), address(bridge), 500, address(first));
        _installPool(address(bridge), address(usdc), 10000, address(second));
    }

    function _path() internal view returns (RoutedConversion.Path memory path) {
        path.tokens = new address[](2);
        path.tokens[0] = address(token);
        path.tokens[1] = address(usdc);
        path.fees = new uint24[](1);
        path.fees[0] = 3000;
    }

    function _route(RoutedConversion.Backend backend) internal view returns (RoutedConversion.Route memory) {
        return
            RoutedConversion.Route(backend, backend == RoutedConversion.Backend.None ? bytes("") : abi.encode(_path()));
    }

    function _plan(RoutedConversion.Backend _primary, RoutedConversion.Backend _fallback)
        internal
        view
        returns (RoutedConversion.Plan memory)
    {
        return RoutedConversion.Plan(1, 1000, block.timestamp + 60, 980, _route(_primary), _route(_fallback));
    }

    function test_InitializeInstallsConversionConfigurationWhilePaused() public {
        FoundationGrantTreasury.ConversionConfig memory config = _initialConfig();
        config.permissions[0] = FoundationGrantTreasury.InitialRoutingPermission(
            RoutedConversion.Permission.Intermediate, address(extraEndpoint)
        );
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(new FoundationGrantTreasury()),
            abi.encodeCall(FoundationGrantTreasury.initialize, (safe, address(usdc), address(weth), config))
        );
        FoundationGrantTreasury fresh = FoundationGrantTreasury(address(proxy));

        assertTrue(fresh.conversionPaused());
        assertTrue(fresh.conversionOperators(operator));
        (,,, uint32 twapWindow,,,,) = fresh.safeguards();
        assertEq(twapWindow, limits.twapWindow);
        assertEq(
            fresh.routingPermission(RoutedConversion.Permission.Intermediate, address(extraEndpoint)),
            bytes32(uint256(1))
        );
    }

    function test_CannotResumeLegacyProxyWithoutRoutedEndpoints() public {
        vm.prank(safe);
        treasury.setConversionPaused(true);

        // An earlier proxy could be initialized before its routing endpoints were installed.
        stdstore.target(address(treasury)).sig(treasury.getRoutingIntegration.selector).depth(0)
            .checked_write(address(0));
        vm.prank(safe);
        vm.expectRevert(FoundationGrantTreasury.ConversionUnavailable.selector);
        treasury.setConversionPaused(false);
    }

    function test_InitializeRejectsInvalidConversionConfiguration() public {
        FoundationGrantTreasury implementation = new FoundationGrantTreasury();
        FoundationGrantTreasury.ConversionConfig memory config = _initialConfig();

        config.safeguards.twapWindow = 0;
        _expectInitializationRevert(implementation, config, AssetConversion.InvalidConfiguration.selector);

        config = _initialConfig();
        config.integration.universalRouter = address(0);
        _expectInitializationRevert(implementation, config, RoutedConversion.InvalidRoutingConfiguration.selector);

        config = _initialConfig();
        config.operators[0] = address(0);
        _expectInitializationRevert(implementation, config, FoundationGrantTreasury.InvalidAddress.selector);
    }

    function _expectInitializationRevert(
        FoundationGrantTreasury _implementation,
        FoundationGrantTreasury.ConversionConfig memory _config,
        bytes4 _error
    ) private {
        vm.expectRevert(_error);
        new ERC1967Proxy(
            address(_implementation),
            abi.encodeCall(FoundationGrantTreasury.initialize, (safe, address(usdc), address(weth), _config))
        );
    }

    function test_V3ConfigurationRejectsMismatchedQuoterFactory() public {
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        integration.v3Factory = address(new ConversionFactory());
        vm.expectRevert(RoutedConversion.InvalidRoutingConfiguration.selector);
        treasury.setRoutingIntegration(integration);
        vm.stopPrank();
    }

    function test_V3EndpointCodeChangesBlockReferenceAndQuote() public {
        uint256 snapshot = vm.snapshotState();
        vm.etch(address(quoter), hex"60006000fd");
        assertFalse(_attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None)));
        assertTrue(vm.revertToState(snapshot));

        vm.etch(address(factory), hex"60006000fd");
        vm.expectRevert(RoutedConversion.EndpointChanged.selector);
        _attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None));
    }

    function test_RejectsInvalidSafeguardsAndZeroOperator() public {
        vm.startPrank(safe);
        limits.slippage = 1e18;
        vm.expectRevert(AssetConversion.InvalidConfiguration.selector);
        treasury.setSafeguards(limits);
        vm.expectRevert(FoundationGrantTreasury.InvalidAddress.selector);
        treasury.setConversionOperator(address(0), true);
        vm.stopPrank();
    }

    function testFuzz_RoutedPartialAccounting(uint256 portion) public {
        portion = bound(portion, 100, 999);
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        plan.amountIn = portion;
        plan.minimumUSDC = portion * 98 / 100;
        assertTrue(_attempt(plan));
        assertEq(treasury.pendingBalances(address(token)), 1000 - portion);
        assertEq(treasury.availableUSDC(), portion * 99 / 100 - (portion * 99 / 100) / 40);
    }

    function _attempt(RoutedConversion.Plan memory _planValue) internal returns (bool) {
        vm.prank(operator);
        return treasury.attemptRoutedConversion(_planValue);
    }

    function _assertSettled(uint256 _proceeds) internal view {
        assertEq(treasury.availableUSDC(), _proceeds - _proceeds / 40);
        assertEq(treasury.pendingBalances(address(token)), 0);
        (,,,,, uint256 remaining, uint256 cumulative,, FoundationGrantTreasury.Status status) =
            treasury.contributions(1);
        assertEq(remaining, 0);
        assertEq(cumulative, _proceeds);
        assertEq(uint256(status), uint256(FoundationGrantTreasury.Status.Converted));
    }

    function _assertFailed() internal view {
        assertEq(treasury.failedAttempts(1), 1);
        assertEq(treasury.availableUSDC(), 0);
        assertEq(treasury.pendingBalances(address(token)), 1000);
        assertEq(token.balanceOf(address(treasury)), 1000);
        assertEq(token.allowance(address(treasury), address(universal)), 0);
        (,,,,,,, uint256 nextAttempt,) = treasury.contributions(1);
        assertEq(nextAttempt, block.timestamp + 3600);
    }

    function _installPool(address a, address b, uint24 fee, address pool) internal {
        factory.setPool(a, b, fee, pool);
        _permission(pool, true);
    }

    function _permission(address pool, bool allowed) internal {
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        treasury.setRoutingPermission(RoutedConversion.Permission.Pool, pool, allowed);
        treasury.setConversionPaused(false);
        vm.stopPrank();
    }

    function test_UnapprovedDeeperPoolIgnoredByOracleAndRejectedForExecution() public {
        ConversionPool other = new ConversionPool(address(token), address(usdc));
        other.setLiquidityDelta(uint160((uint256(1800) << 128) / 2e18));
        other.setSpot(10000);
        factory.setPool(address(token), address(usdc), 500, address(other));
        RoutedConversion.Plan memory plan =
            _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.UniswapV3);
        RoutedConversion.Path memory path = _path();
        path.fees[0] = 500;
        plan.primary.data = abi.encode(path);
        vm.expectEmit(true, true, false, true, address(treasury));
        emit RouteSettled(1, RoutedConversion.Backend.UniswapV3, true);
        assertTrue(_attempt(plan));
        _assertSettled(990);
    }

    function test_RevokingOnlyReferenceFailsClosed() public {
        _permission(address(referencePool), false);
        vm.expectRevert(PriceReference.InvalidReference.selector);
        _attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None));
        assertEq(treasury.failedAttempts(1), 0);
    }

    function test_RejectPoolOutsideFactory() public {
        ConversionPool other = new ConversionPool(address(token), address(usdc));
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        vm.expectRevert(RoutedConversion.InvalidRoutingConfiguration.selector);
        treasury.setRoutingPermission(RoutedConversion.Permission.Pool, address(other), true);
        vm.stopPrank();
    }
}
