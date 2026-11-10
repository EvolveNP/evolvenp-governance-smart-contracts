// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {AssetConversion} from "../src/libraries/AssetConversion.sol";
import {IV3Router, IV3Quoter} from "../src/interfaces/IUniswapV3.sol";
import {IntakeToken, IntakeWETH} from "./FoundationGrantTreasury.t.sol";
import {TickMath} from "../lib/uniswap-math/TickMath.sol";

contract ConversionPool {
    address public token0;
    address public token1;
    uint24 public fee = 3000;
    uint128 public liquidity = 1e18;
    int24 public spotTick;
    int56 public tickDelta;
    uint160 public liquidityDelta = uint160((uint256(1800) << 128) / 1e18);
    bool public oracleBroken;
    bool public unlocked = true;

    constructor(address a, address b) {
        token0 = a < b ? a : b;
        token1 = a < b ? b : a;
    }

    function setSpot(int24 tick) external {
        spotTick = tick;
    }

    function setDelta(int56 value) external {
        tickDelta = value;
    }

    function setLiquidity(uint128 value) external {
        liquidity = value;
    }

    function setLiquidityDelta(uint160 value) external {
        liquidityDelta = value;
    }

    function setOracleBroken(bool value) external {
        oracleBroken = value;
    }

    function setUnlocked(bool value) external {
        unlocked = value;
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (TickMath.getSqrtPriceAtTick(spotTick), spotTick, 0, 2, 2, 0, unlocked);
    }

    function observe(uint32[] calldata windows) external view returns (int56[] memory ticks, uint160[] memory liquids) {
        require(!oracleBroken, "OLD");
        require(windows.length == 2 && windows[0] == 1800 && windows[1] == 0, "window");
        ticks = new int56[](2);
        liquids = new uint160[](2);
        ticks[1] = tickDelta;
        liquids[1] = liquidityDelta;
    }
}

contract ConversionFactory {
    mapping(bytes32 => address) internal pools;

    function setPool(address a, address b, uint24 fee, address pool) external {
        pools[_key(a, b, fee)] = pool;
    }

    function getPool(address a, address b, uint24 fee) external view returns (address) {
        return pools[_key(a, b, fee)];
    }

    function _key(address a, address b, uint24 fee) private pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b, fee)) : keccak256(abi.encode(b, a, fee));
    }
}

contract ConversionQuoter {
    address public factory;
    uint256 public quoteRate = 0.99e18;
    uint256 public fixedQuote;
    bool public broken;

    constructor(address factory_) {
        factory = factory_;
    }

    function setRate(uint256 value) external {
        quoteRate = value;
    }

    function setFixedQuote(uint256 value) external {
        fixedQuote = value;
    }

    function setBroken(bool value) external {
        broken = value;
    }

    function quoteExactInputSingle(IV3Quoter.QuoteExactInputSingleParams calldata p)
        external
        view
        returns (uint256, uint160, uint32, uint256)
    {
        require(!broken, "quote failed");
        require(p.sqrtPriceLimitX96 == 0 && p.fee == 3000, "quote params");
        return (fixedQuote == 0 ? (p.amountIn * quoteRate) / 1e18 : fixedQuote, 0, 0, 100000);
    }
}

contract ConversionRouter {
    enum Mode {
        Normal,
        RevertSwap,
        LowOutput,
        UnderSpend,
        Misreport,
        Reenter,
        BurnGas
    }
    address public factory;
    Mode public mode;
    uint256 public fixedOutput;
    uint256 public lastMinimum;
    address public lastRecipient;
    uint256 public lastAllowance;
    bool public usdcAllowanceSeen;

    constructor(address factory_) {
        factory = factory_;
    }

    function setMode(Mode value) external {
        mode = value;
    }

    function setFixedOutput(uint256 value) external {
        fixedOutput = value;
    }

    function exactInputSingle(IV3Router.ExactInputSingleParams calldata p) external payable returns (uint256 out) {
        require(mode != Mode.RevertSwap, "swap failed");
        if (mode == Mode.BurnGas) {
            while (true) {}
        }
        if (mode == Mode.Reenter) {
            FoundationGrantTreasury(msg.sender).attemptConversion(1, address(0), 1, block.timestamp);
        }
        require(msg.value == 0 && p.recipient == msg.sender && p.sqrtPriceLimitX96 == 0 && p.fee == 3000, "params");
        require(p.deadline >= block.timestamp, "expired");
        lastMinimum = p.amountOutMinimum;
        lastRecipient = p.recipient;
        lastAllowance = IntakeToken(p.tokenIn).allowance(msg.sender, address(this));
        usdcAllowanceSeen = IntakeToken(p.tokenOut).allowance(msg.sender, address(this)) != 0;
        uint256 spent = mode == Mode.UnderSpend ? p.amountIn - 1 : p.amountIn;
        require(IntakeToken(p.tokenIn).transferFrom(msg.sender, address(this), spent));
        out = fixedOutput == 0 ? (p.amountIn * 99) / 100 : fixedOutput;
        if (mode == Mode.LowOutput) out = 1;
        // Deliberately ignore minimum in this mock: the library must independently verify output.
        IntakeToken(p.tokenOut).mint(p.recipient, out);
        if (mode == Mode.Misreport) out++;
    }
}

contract ConversionMathHarness {
    function quote(uint160 sqrt, uint256 amount, bool zeroForOne) external pure returns (uint256) {
        return AssetConversion.quoteAtSqrt(sqrt, amount, zeroForOne);
    }
}

contract AssetConversionTest is Test {
    FoundationGrantTreasury internal treasury;
    IntakeToken internal token;
    IntakeToken internal usdc;
    IntakeWETH internal weth;
    ConversionFactory internal factory;
    ConversionPool internal pool;
    ConversionQuoter internal quoter;
    ConversionRouter internal router;
    address internal safe = makeAddr("safe");
    address internal operator = makeAddr("operator");
    address internal donor = makeAddr("donor");
    AssetConversion.Safeguards internal limits;

    event ContributionConverted(
        uint256 indexed contributionId,
        address indexed asset,
        uint256 inputSpent,
        uint256 usdcReceived,
        uint256 remainingInput
    );
    event ConversionFailed(uint256 indexed contributionId, uint256 nextAttemptAt);

    function setUp() public {
        vm.warp(10000);
        token = new IntakeToken(18);
        usdc = new IntakeToken(6);
        weth = new IntakeWETH();
        treasury = new FoundationGrantTreasury(safe, address(usdc), address(weth));
        factory = new ConversionFactory();
        pool = new ConversionPool(address(token), address(usdc));
        factory.setPool(address(token), address(usdc), 3000, address(pool));
        quoter = new ConversionQuoter(address(factory));
        router = new ConversionRouter(address(factory));
        // Test settings only: no production defaults are installed by the constructor.
        limits = AssetConversion.Safeguards(1e16, 2e16, 5e16, 1800, 120, 3600, 1500000, 1e12);
        vm.startPrank(safe);
        treasury.setAssetAllowed(address(token), true);
        treasury.setAssetAllowed(address(usdc), true);
        treasury.setConversionIntegration(
            AssetConversion.Integration(address(router), address(quoter), address(factory))
        );
        treasury.setSafeguards(limits);
        treasury.setConversionPool(address(token), address(pool), true);
        treasury.setConversionOperator(operator, true);
        treasury.setConversionPaused(false);
        vm.stopPrank();
        token.mint(donor, 10000);
        vm.startPrank(donor);
        token.approve(address(treasury), 10000);
        treasury.contribute(address(token), 1000);
        vm.stopPrank();
    }

    function test_FullConversionCreditsOnlyActualProceeds() public {
        usdc.mint(donor, 100);
        vm.startPrank(donor);
        usdc.approve(address(treasury), 50);
        treasury.contribute(address(usdc), 50);
        assertTrue(usdc.transfer(address(treasury), 50));
        vm.stopPrank();
        vm.expectEmit(true, true, false, true, address(treasury));
        emit ContributionConverted(1, address(token), 1000, 990, 0);
        assertTrue(_attempt(1000));
        _assertRecord(0, 990, FoundationGrantTreasury.Status.Converted);
        assertEq(treasury.availableUSDC(), 1040);
        assertEq(usdc.balanceOf(address(treasury)), 1090);
        assertEq(treasury.pendingBalances(address(token)), 0);
        assertEq(token.balanceOf(address(treasury)), 0);
        assertEq(token.allowance(address(treasury), address(router)), 0);
        assertEq(router.lastAllowance(), 1000);
        assertEq(router.lastRecipient(), address(treasury));
        assertFalse(router.usdcAllowanceSeen());
        assertEq(router.lastMinimum(), 980);
    }

    function test_PartialThenCompleteConversion() public {
        assertTrue(_attempt(400));
        _assertRecord(600, 396, FoundationGrantTreasury.Status.Pending);
        assertEq(treasury.pendingBalances(address(token)), 600);
        assertEq(treasury.availableUSDC(), 396);
        assertTrue(_attempt(600));
        _assertRecord(0, 990, FoundationGrantTreasury.Status.Converted);
    }

    function testFuzz_PartialAccounting(uint16 portion) public {
        uint256 amount = bound(portion, 100, 999);
        assertTrue(_attempt(amount));
        _assertRecord(1000 - amount, (amount * 99) / 100, FoundationGrantTreasury.Status.Pending);
        assertEq(treasury.pendingBalances(address(token)), 1000 - amount);
        assertEq(token.balanceOf(address(treasury)), 1000 - amount);
        assertEq(treasury.availableUSDC(), (amount * 99) / 100);
    }

    function test_FailureRetainsTokensAndPersistsCooldown() public {
        router.setMode(ConversionRouter.Mode.RevertSwap);
        vm.expectEmit(true, false, false, true, address(treasury));
        emit ConversionFailed(1, block.timestamp + 3600);
        assertFalse(_attempt(1000));
        _assertFailure();
        vm.expectRevert(FoundationGrantTreasury.ConversionNotEligible.selector);
        _attempt(1000);
        vm.warp(block.timestamp + 3600);
        router.setMode(ConversionRouter.Mode.Normal);
        assertTrue(_attempt(1000));
        _assertRecord(0, 990, FoundationGrantTreasury.Status.Converted);
    }

    function test_InnerOutOfGasStillRecordsFailure() public {
        router.setMode(ConversionRouter.Mode.BurnGas);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_UnexpectedInputSpendRollsBack() public {
        router.setMode(ConversionRouter.Mode.UnderSpend);
        assertFalse(_attempt(1000));
        _assertFailure();
        assertEq(token.balanceOf(address(router)), 0);
    }

    function test_LowOutputRollsBackEvenWhenRouterIgnoresMinimum() public {
        router.setMode(ConversionRouter.Mode.LowOutput);
        assertFalse(_attempt(1000));
        _assertFailure();
        assertEq(usdc.balanceOf(address(treasury)), 0);
    }

    function test_RouterMisreportRejected() public {
        router.setMode(ConversionRouter.Mode.Misreport);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_ReentrantConversionRollsBack() public {
        router.setMode(ConversionRouter.Mode.Reenter);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_PriceImpactLimitEnforced() public {
        quoter.setRate(0.97e18);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_QuoteReferenceDeviationEnforced() public {
        quoter.setRate(1.1e18);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_SpotReferenceDeviationEnforced() public {
        pool.setSpot(10000);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_ActiveLiquidityLimitEnforced() public {
        pool.setLiquidity(1);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_HistoricalLiquidityLimitEnforced() public {
        pool.setLiquidityDelta(uint160(uint256(1800) << 128));
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_MissingOracleHistoryBlocksConversion() public {
        pool.setOracleBroken(true);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_InvalidReferenceBlocksConversion() public {
        pool.setLiquidityDelta(0);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_LockedPoolBlocksConversion() public {
        pool.setUnlocked(false);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_ZeroQuoteBlocksConversion() public {
        quoter.setRate(0);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_BrokenQuoterBlocksConversion() public {
        quoter.setBroken(true);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_DeadlineMustBeFreshAndBounded() public {
        vm.startPrank(operator);
        vm.expectRevert(AssetConversion.InvalidDeadline.selector);
        treasury.attemptConversion(1, address(pool), 1000, block.timestamp - 1);
        vm.expectRevert(AssetConversion.InvalidDeadline.selector);
        treasury.attemptConversion(1, address(pool), 1000, block.timestamp + 121);
        vm.stopPrank();
        assertEq(treasury.failedAttempts(1), 0);
    }

    function test_OnlyOperatorOrSafeMayAttempt() public {
        vm.expectRevert(FoundationGrantTreasury.OnlyConversionOperator.selector);
        treasury.attemptConversion(1, address(pool), 1000, block.timestamp);
        vm.prank(safe);
        assertTrue(treasury.attemptConversion(1, address(pool), 1000, block.timestamp));
    }

    function test_RevokedOperatorCannotAttempt() public {
        vm.prank(safe);
        treasury.setConversionOperator(operator, false);
        vm.expectRevert(FoundationGrantTreasury.OnlyConversionOperator.selector);
        _attempt(1000);
    }

    function test_ExecuteHelperIsSelfOnly() public {
        vm.expectRevert(FoundationGrantTreasury.OnlySelf.selector);
        treasury.executeSwap(
            AssetConversion.Request(address(usdc), address(token), address(pool), 1000, block.timestamp)
        );
    }

    function test_CompletedContributionCannotBeSpentTwice() public {
        assertTrue(_attempt(1000));
        vm.expectRevert(FoundationGrantTreasury.InvalidContribution.selector);
        _attempt(1000);
    }

    function test_UnknownContributionRejected() public {
        vm.prank(operator);
        vm.expectRevert(FoundationGrantTreasury.InvalidContribution.selector);
        treasury.attemptConversion(999, address(pool), 1000, block.timestamp);
    }

    function test_DirectUSDCContributionCannotBeSwapped() public {
        usdc.mint(donor, 1000);
        vm.startPrank(donor);
        usdc.approve(address(treasury), 1000);
        treasury.contribute(address(usdc), 1000);
        vm.stopPrank();
        vm.prank(operator);
        vm.expectRevert(FoundationGrantTreasury.InvalidContribution.selector);
        treasury.attemptConversion(2, address(pool), 1000, block.timestamp);
    }

    function test_ZeroAndOversizedPortionsRejected() public {
        vm.expectRevert(FoundationGrantTreasury.InvalidAmount.selector);
        _attempt(0);
        vm.expectRevert(FoundationGrantTreasury.InvalidAmount.selector);
        _attempt(1001);
        assertEq(treasury.failedAttempts(1), 0);
    }

    function test_RemovedAssetCannotConvert() public {
        vm.prank(safe);
        treasury.setAssetAllowed(address(token), false);
        vm.expectRevert(abi.encodeWithSelector(FoundationGrantTreasury.AssetNotAllowed.selector, address(token)));
        _attempt(1000);
        assertEq(token.balanceOf(address(treasury)), 1000);
    }

    function test_PoolMustBeExplicitlyApproved() public {
        vm.prank(safe);
        treasury.setConversionPool(address(token), address(pool), false);
        vm.expectRevert(AssetConversion.InvalidRoute.selector);
        _attempt(1000);
    }

    function test_PoolMustBelongToConfiguredFactory() public {
        factory.setPool(address(token), address(usdc), 3000, address(0));
        vm.expectRevert(AssetConversion.InvalidRoute.selector);
        _attempt(1000);
    }

    function test_WrongTokenPoolCannotBeApproved() public {
        ConversionPool wrong = new ConversionPool(address(weth), address(usdc));
        vm.prank(safe);
        vm.expectRevert(AssetConversion.InvalidRoute.selector);
        treasury.setConversionPool(address(token), address(wrong), true);
    }

    function test_IntegrationChangesRequirePauseAndMatchingFactories() public {
        vm.prank(safe);
        vm.expectRevert(FoundationGrantTreasury.ConversionUnavailable.selector);
        treasury.setConversionIntegration(
            AssetConversion.Integration(address(router), address(quoter), address(factory))
        );
        vm.prank(safe);
        treasury.setConversionPaused(true);
        ConversionFactory other = new ConversionFactory();
        vm.prank(safe);
        vm.expectRevert(AssetConversion.InvalidConfiguration.selector);
        treasury.setConversionIntegration(AssetConversion.Integration(address(router), address(quoter), address(other)));
        vm.prank(safe);
        treasury.setConversionIntegration(
            AssetConversion.Integration(address(router), address(quoter), address(factory))
        );
        vm.expectRevert(FoundationGrantTreasury.ConversionUnavailable.selector);
        _attempt(1000);
        vm.prank(safe);
        treasury.setConversionPaused(false);
        assertTrue(_attempt(1000));
    }

    function test_CannotEnableBeforeConfiguration() public {
        FoundationGrantTreasury fresh = new FoundationGrantTreasury(safe, address(usdc), address(weth));
        vm.prank(safe);
        vm.expectRevert(FoundationGrantTreasury.ConversionUnavailable.selector);
        fresh.setConversionPaused(false);
    }

    function test_AllConversionAdministrationIsSafeOnly() public {
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.setConversionIntegration(
            AssetConversion.Integration(address(router), address(quoter), address(factory))
        );
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.setSafeguards(limits);
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.setConversionPool(address(token), address(pool), false);
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.setConversionOperator(donor, true);
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.setConversionPaused(true);
    }

    function test_InvalidSafeguardsRejected() public {
        AssetConversion.Safeguards memory s = limits;
        s.slippage = 1e18;
        _rejectLimits(s);
        s = limits;
        s.maxPriceImpact = 1e18;
        _rejectLimits(s);
        s = limits;
        s.maxDeviation = 1e18;
        _rejectLimits(s);
        s = limits;
        s.twapWindow = 0;
        _rejectLimits(s);
        s = limits;
        s.maxDeadlineDelay = 0;
        _rejectLimits(s);
        s = limits;
        s.retryDelay = 0;
        _rejectLimits(s);
        s = limits;
        s.minLiquidity = 0;
        _rejectLimits(s);
        s = limits;
        s.executionGasLimit = 99999;
        _rejectLimits(s);
        s = limits;
        s.executionGasLimit = 5000001;
        _rejectLimits(s);
    }

    function test_BlockedContributionDoesNotBlockHealthyOne() public {
        vm.prank(donor);
        treasury.contribute(address(token), 1000);
        router.setMode(ConversionRouter.Mode.RevertSwap);
        assertFalse(_attempt(1000));
        router.setMode(ConversionRouter.Mode.Normal);
        vm.prank(operator);
        assertTrue(treasury.attemptConversion(2, address(pool), 1000, block.timestamp));
        _assertRecord(1000, 0, FoundationGrantTreasury.Status.Pending);
        assertEq(treasury.availableUSDC(), 990);
    }

    function test_InsufficientOuterGasRevertsWithoutCooldown() public {
        vm.prank(operator);
        (bool ok, bytes memory result) = address(treasury).call{gas: 200000}(
            abi.encodeCall(treasury.attemptConversion, (1, address(pool), 1000, block.timestamp))
        );
        assertFalse(ok);
        assertEq(result, abi.encodeWithSelector(FoundationGrantTreasury.InsufficientExecutionGas.selector));
        assertEq(treasury.failedAttempts(1), 0);
    }

    function test_WrappedETHContributionConvertsToUSDC() public {
        ConversionPool ethPool = new ConversionPool(address(weth), address(usdc));
        factory.setPool(address(weth), address(usdc), 3000, address(ethPool));
        vm.startPrank(safe);
        treasury.setAssetAllowed(address(weth), true);
        treasury.setConversionPool(address(weth), address(ethPool), true);
        vm.stopPrank();
        vm.deal(donor, 1 ether);
        vm.prank(donor);
        treasury.contributeETH{value: 1 ether}();
        vm.prank(operator);
        assertTrue(treasury.attemptConversion(2, address(ethPool), 1 ether, block.timestamp));
        assertEq(treasury.pendingBalances(address(weth)), 0);
        assertEq(treasury.availableUSDC(), 0.99 ether);
        assertEq(weth.balanceOf(address(treasury)), 0);
    }

    function test_DecimalsAndBothTokenOrderings() public {
        ConversionMathHarness math = new ConversionMathHarness();
        // About 1e-12 output base units per input base unit: 18-decimal input, 6-decimal output.
        uint256 expected = math.quote(TickMath.getSqrtPriceAtTick(-276324), 1 ether, true);
        assertApproxEqAbs(expected, 1e6, 100);
        uint256 inverseOrder = math.quote(TickMath.getSqrtPriceAtTick(276324), 1 ether, false);
        assertApproxEqAbs(inverseOrder, 1e6, 100);
        // Exercise the Q128 branch in both directions (sqrt price > uint128 max).
        uint160 largeSqrt = uint160(uint256(1) << 140);
        assertEq(math.quote(largeSqrt, 1, true), uint256(1) << 88);
        assertEq(math.quote(largeSqrt, uint256(1) << 88, false), 1);
        vm.expectRevert(AssetConversion.InvalidReference.selector);
        math.quote(0, 1, true);
    }

    function test_RealisticDecimalConversion() public {
        int24 tick = address(token) < address(usdc) ? int24(-276324) : int24(276324);
        pool.setSpot(tick);
        pool.setDelta(int56(tick) * 1800);
        ConversionMathHarness math = new ConversionMathHarness();
        uint256 referenceOut = math.quote(TickMath.getSqrtPriceAtTick(tick), 1 ether, address(token) < address(usdc));
        uint256 proceeds = (referenceOut * 99) / 100;
        quoter.setFixedQuote(proceeds);
        router.setFixedOutput(proceeds);
        token.mint(donor, 1 ether);
        vm.startPrank(donor);
        token.approve(address(treasury), 1 ether);
        treasury.contribute(address(token), 1 ether);
        vm.stopPrank();
        vm.prank(operator);
        assertTrue(treasury.attemptConversion(2, address(pool), 1 ether, block.timestamp));
        assertApproxEqAbs(treasury.availableUSDC(), 990000, 100);
    }

    function test_NegativeTWAPRoundsTowardNegativeInfinity() public {
        // -1 / 1800 must round to tick -1, rather than zero.
        pool.setDelta(-1);
        limits.slippage = 0;
        limits.maxPriceImpact = 0.9999e18;
        limits.maxDeviation = 0;
        vm.prank(safe);
        treasury.setSafeguards(limits);
        pool.setSpot(-1);
        ConversionMathHarness math = new ConversionMathHarness();
        uint256 expected = math.quote(TickMath.getSqrtPriceAtTick(-1), 100000, address(token) < address(usdc));
        quoter.setFixedQuote(expected);
        router.setFixedOutput(expected);
        token.mint(donor, 100000);
        vm.startPrank(donor);
        token.approve(address(treasury), 100000);
        treasury.contribute(address(token), 100000);
        vm.stopPrank();
        vm.prank(operator);
        assertTrue(treasury.attemptConversion(2, address(pool), 100000, block.timestamp));
        assertEq(treasury.availableUSDC(), expected);
    }

    function test_ActualOutputMustRespectSlippageFloor() public {
        limits.maxPriceImpact = 1e17;
        vm.prank(safe);
        treasury.setSafeguards(limits);
        // Quote 990, slippage floor 980; impact floor is only 900.
        router.setFixedOutput(979);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_ActualOutputMustRespectReferenceFloor() public {
        limits.maxPriceImpact = 1e17;
        limits.slippage = 1e17;
        limits.maxDeviation = 1e16;
        quoter.setRate(1e18);
        router.setFixedOutput(989);
        vm.prank(safe);
        treasury.setSafeguards(limits);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_ActualOutputMustRespectImpactFloor() public {
        limits.slippage = 1e17;
        vm.prank(safe);
        treasury.setSafeguards(limits);
        // Slippage floor 891 and reference floor 950 cannot weaken impact floor 980.
        router.setFixedOutput(979);
        assertFalse(_attempt(1000));
        _assertFailure();
    }

    function test_UnsolicitedInputCannotIncreaseConvertiblePortion() public {
        token.mint(address(treasury), 5000);
        vm.expectRevert(FoundationGrantTreasury.InvalidAmount.selector);
        _attempt(6000);
        assertTrue(_attempt(1000));
        assertEq(token.balanceOf(address(treasury)), 5000);
        assertEq(treasury.pendingBalances(address(token)), 0);
    }

    function test_ZeroOperatorAndInvalidEndpointsRejected() public {
        vm.startPrank(safe);
        vm.expectRevert(FoundationGrantTreasury.InvalidAddress.selector);
        treasury.setConversionOperator(address(0), true);
        treasury.setConversionPaused(true);
        vm.expectRevert(AssetConversion.InvalidConfiguration.selector);
        treasury.setConversionIntegration(AssetConversion.Integration(address(0), address(quoter), address(factory)));
        vm.stopPrank();
    }

    function test_FailureAfterPartialConversionPreservesPriorSettlement() public {
        assertTrue(_attempt(400));
        router.setMode(ConversionRouter.Mode.RevertSwap);
        assertFalse(_attempt(600));
        _assertRecord(600, 396, FoundationGrantTreasury.Status.Pending);
        assertEq(treasury.availableUSDC(), 396);
        assertEq(usdc.balanceOf(address(treasury)), 396);
        assertEq(token.balanceOf(address(treasury)), 600);
        assertEq(treasury.pendingBalances(address(token)), 600);
        assertEq(token.allowance(address(treasury), address(router)), 0);
    }

    function test_SubBasisPointSlippagePrecision() public {
        uint256 inputAmount = 1e12;
        uint256 expectedMinimum = inputAmount - 1e6;
        // 0.0001%, smaller than one basis point (0.01%).
        limits.slippage = 1e12;
        vm.prank(safe);
        treasury.setSafeguards(limits);
        quoter.setFixedQuote(inputAmount);
        router.setFixedOutput(expectedMinimum - 1);
        token.mint(donor, inputAmount);
        vm.startPrank(donor);
        token.approve(address(treasury), inputAmount);
        uint256 contributionId = treasury.contribute(address(token), inputAmount);
        vm.stopPrank();
        vm.prank(operator);
        assertFalse(treasury.attemptConversion(contributionId, address(pool), inputAmount, block.timestamp));
        assertEq(treasury.availableUSDC(), 0);
        assertEq(token.balanceOf(address(treasury)), inputAmount + 1000);

        vm.warp(block.timestamp + limits.retryDelay);
        router.setFixedOutput(expectedMinimum);
        vm.prank(operator);
        assertTrue(treasury.attemptConversion(contributionId, address(pool), inputAmount, block.timestamp));
        assertEq(router.lastMinimum(), expectedMinimum);
        assertEq(treasury.availableUSDC(), expectedMinimum);
    }

    function test_PercentageLimitsAcceptBelowOneAndRejectAboveOne() public {
        limits.slippage = 1e18 - 1;
        limits.maxPriceImpact = 1e18 - 1;
        limits.maxDeviation = 1e18 - 1;
        vm.prank(safe);
        treasury.setSafeguards(limits);
        assertTrue(_attempt(1000));
        AssetConversion.Safeguards memory invalidLimits = limits;
        invalidLimits.slippage = type(uint256).max;
        _rejectLimits(invalidLimits);
        invalidLimits = limits;
        invalidLimits.maxPriceImpact = 1e18 + 1;
        _rejectLimits(invalidLimits);
        invalidLimits = limits;
        invalidLimits.maxDeviation = 1e18 + 1;
        _rejectLimits(invalidLimits);
    }

    function test_TicketPaymentUsesSettledConversionProceedsAndPreservesPendingInput() public {
        address recipient = makeAddr("grant recipient");
        vm.prank(safe);
        uint256 ticketId = treasury.createTicket(recipient, 396, keccak256("screened application"));
        assertEq(treasury.availableUSDC(), 0);
        assertTrue(_attempt(400));
        vm.prank(safe);
        treasury.payGrant(ticketId);
        assertEq(usdc.balanceOf(recipient), 396);
        assertEq(usdc.balanceOf(address(treasury)), 0);
        assertEq(treasury.availableUSDC(), 0);
        assertEq(treasury.pendingBalances(address(token)), 600);
        assertEq(token.balanceOf(address(treasury)), 600);
        _assertRecord(600, 396, FoundationGrantTreasury.Status.Pending);
        (,,, FoundationGrantTreasury.TicketStatus status) = treasury.tickets(ticketId);
        assertEq(uint256(status), uint256(FoundationGrantTreasury.TicketStatus.Paid));
    }

    function _rejectLimits(AssetConversion.Safeguards memory s) internal {
        vm.prank(safe);
        vm.expectRevert(AssetConversion.InvalidConfiguration.selector);
        treasury.setSafeguards(s);
    }

    function _attempt(uint256 amount) internal returns (bool) {
        vm.prank(operator);
        return treasury.attemptConversion(1, address(pool), amount, block.timestamp + 60);
    }

    function _assertRecord(uint256 remaining, uint256 cumulative, FoundationGrantTreasury.Status expected)
        internal
        view
    {
        (,,,,, uint256 r, uint256 c,, FoundationGrantTreasury.Status status) = treasury.contributions(1);
        assertEq(r, remaining);
        assertEq(c, cumulative);
        assertEq(uint256(status), uint256(expected));
    }

    function _assertFailure() internal view {
        _assertRecord(1000, 0, FoundationGrantTreasury.Status.Pending);
        assertEq(treasury.pendingBalances(address(token)), 1000);
        assertEq(token.balanceOf(address(treasury)), 1000);
        assertEq(treasury.availableUSDC(), 0);
        assertEq(token.allowance(address(treasury), address(router)), 0);
        assertEq(treasury.failedAttempts(1), 1);
        (,,,,,,, uint256 retryAt,) = treasury.contributions(1);
        assertEq(retryAt, block.timestamp + 3600);
    }
}
