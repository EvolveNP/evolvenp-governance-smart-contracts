// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {emptyIntakeQuote} from "./TreasuryInitialization.sol";
import {Test} from "forge-std/Test.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {IV3Pool} from "../src/interfaces/IUniswapV3.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IOneInchRouter} from "../src/interfaces/IRouting.sol";
import {OneInchConversion} from "../src/libraries/OneInchConversion.sol";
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

contract RoutingOneInch {
    enum Mode {
        Normal,
        RevertSwap,
        LowOutput,
        UnderSpend,
        Misreport,
        WrongSpent,
        Reenter,
        BurnGas,
        ExtraInput
    }
    Mode public mode;
    uint256 public output;
    uint256 public calls;
    uint256 public lastAllowance;

    function setMode(Mode _mode) external {
        mode = _mode;
    }

    function setOutput(uint256 _output) external {
        output = _output;
    }

    function swap(address _executor, IOneInchRouter.SwapDescription calldata _description, bytes calldata)
        external
        payable
        returns (uint256 returned, uint256 spent)
    {
        require(mode != Mode.RevertSwap, "aggregation failed");
        if (mode == Mode.BurnGas) {
            while (true) {}
        }
        if (mode == Mode.Reenter) {
            FoundationGrantTreasury(msg.sender).contribute(_description.srcToken, 1, emptyIntakeQuote());
        }
        calls++;
        lastAllowance = IntakeToken(_description.srcToken).allowance(msg.sender, address(this));
        spent = mode == Mode.UnderSpend ? _description.amount - 1 : _description.amount;
        require(IntakeToken(_description.srcToken).transferFrom(msg.sender, _executor, spent));
        returned = output == 0 ? _description.amount * 101 / 100 : output;
        if (mode == Mode.LowOutput) returned = 1;
        IntakeToken(_description.dstToken).mint(_description.dstReceiver, returned);
        if (mode == Mode.Misreport) returned++;
        if (mode == Mode.WrongSpent) spent--;
        if (mode == Mode.ExtraInput) IntakeToken(_description.srcToken).mint(msg.sender, _description.amount + 1);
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
        RoutedConversion.validate(policy, route, address(0), address(0), 0, 0);
    }

    function invalidPortion(RoutedConversion.Route calldata _route) external returns (uint256) {
        AssetConversion.Request memory request;
        AssetConversion.Safeguards memory limits;
        return RoutedConversion.execute(policy, _route, limits, request, 1);
    }
}

contract RoutedConversionTest is Test {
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
    RoutingOneInch internal oneInch;
    RoutingCode internal executor;
    RoutingCode internal hook;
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
        executor = new RoutingCode();
        hook = new RoutingCode();
        universal = new RoutingUniversal();
        oneInch = new RoutingOneInch();
        integration = RoutedConversion.Integration(
            address(oneInch), address(universal), address(0), address(0), address(0), address(quoter), address(factory)
        );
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
        treasury.contribute(address(token), 1000, emptyIntakeQuote());
        vm.stopPrank();
        vm.prank(safe);
        treasury.setConversionPaused(false);
    }

    function _initialConfig() internal view returns (FoundationGrantTreasury.ConversionConfig memory config) {
        config.safeguards = limits;
        config.integration = integration;
        config.operators = new address[](1);
        config.operators[0] = operator;
        config.permissions = new FoundationGrantTreasury.InitialRoutingPermission[](1);
        config.permissions[0] =
            FoundationGrantTreasury.InitialRoutingPermission(RoutedConversion.Permission.Intermediate, address(bridge));
    }

    function test_SignedIntakeUsesV3AndPreventsReplay() public {
        FoundationGrantTreasury.IntakeQuote memory quote = _signedQuote(donor, address(token), 1000);
        vm.prank(donor);
        (uint256 id, bool converted) = treasury.contribute(address(token), 1000, quote);
        assertTrue(converted);
        assertFalse(treasury.conversionOperators(donor));
        assertEq(id, 2);
        assertEq(treasury.availableUSDC(), 990);
        assertEq(universal.calls(), 1);

        vm.prank(donor);
        (id, converted) = treasury.contribute(address(token), 1000, quote);
        assertFalse(converted);
        assertEq(treasury.pendingBalances(address(token)), 2000);
        assertEq(treasury.failedAttempts(id), 0);
    }

    function test_SignedIntakeBindsDonorAndLeavesStaleQuotePending() public {
        FoundationGrantTreasury.IntakeQuote memory quote = _signedQuote(operator, address(token), 1000);
        vm.prank(donor);
        (, bool converted) = treasury.contribute(address(token), 1000, quote);
        assertFalse(converted);

        quote = _signedQuote(donor, address(token), 1000);
        vm.warp(quote.plan.deadline + 1);
        vm.prank(donor);
        (uint256 id, bool settled) = treasury.contribute(address(token), 1000, quote);
        assertFalse(settled);
        assertEq(treasury.failedAttempts(id), 0);
        assertEq(treasury.pendingBalances(address(token)), 3000);
    }

    function test_SignedETHIntakeUsesV3() public {
        factory.setPool(address(weth), address(usdc), 3000, address(new ConversionPool(address(weth), address(usdc))));
        vm.prank(safe);
        treasury.setAssetAllowed(address(weth), true);
        FoundationGrantTreasury.IntakeQuote memory quote = _signedQuote(donor, address(weth), 1000);
        vm.deal(donor, 1 ether);
        vm.prank(donor);
        (, bool converted) = treasury.contributeETH{value: 1000}(quote);
        assertTrue(converted);
        assertEq(treasury.availableUSDC(), 990);
        assertEq(treasury.pendingBalances(address(weth)), 0);
    }

    function test_SignedIntakeRejectsWrongSignerAndNonzeroContributionId() public {
        FoundationGrantTreasury.IntakeQuote memory quote = _signedQuote(donor, address(token), 1000);
        quote.plan.contributionId = 1;
        vm.prank(donor);
        (, bool converted) = treasury.contribute(address(token), 1000, quote);
        assertFalse(converted);

        quote.plan.contributionId = 0;
        (, uint256 operatorKey) = makeAddrAndKey("operator");
        quote.signer = operator;
        quote.signature = _signatureFor(quote, donor, address(token), 1000, operatorKey);
        vm.prank(donor);
        (, converted) = treasury.contribute(address(token), 1000, quote);
        assertFalse(converted);
        assertEq(treasury.pendingBalances(address(token)), 3000);
        vm.expectRevert(FoundationGrantTreasury.OnlySelf.selector);
        treasury.executeIntakeQuote(1, quote);
    }

    function test_SignedIntakeWhilePausedStaysPending() public {
        FoundationGrantTreasury.IntakeQuote memory quote = _signedQuote(donor, address(token), 1000);
        vm.prank(safe);
        treasury.setConversionPaused(true);
        vm.prank(donor);
        (uint256 id, bool converted) = treasury.contribute(address(token), 1000, quote);

        assertFalse(converted);
        assertEq(treasury.pendingBalances(address(token)), 2000);
        assertEq(treasury.failedAttempts(id), 0);
    }

    function test_SignedIntakeWithLimitedGasPreservesContribution() public {
        FoundationGrantTreasury.IntakeQuote memory quote = _signedQuote(donor, address(token), 1000);
        vm.prank(donor);
        (, bool converted) = treasury.contribute{gas: 300_000}(address(token), 1000, quote);
        assertFalse(converted);
        assertEq(treasury.pendingBalances(address(token)), 2000);
    }

    function _signedQuote(address _donor, address _asset, uint256 _amount)
        private
        returns (FoundationGrantTreasury.IntakeQuote memory quote)
    {
        (, uint256 key) = makeAddrAndKey(_donor == donor ? "donor" : "operator");
        quote.signer = _donor;
        quote.salt = keccak256("unique quote");
        quote.plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        quote.plan.contributionId = 0;
        RoutedConversion.Path memory path = _path();
        path.tokens[0] = _asset;
        quote.plan.primary.data = abi.encode(path);
        quote.signature = _signatureFor(quote, _donor, _asset, _amount, key);
    }

    function _signatureFor(
        FoundationGrantTreasury.IntakeQuote memory quote,
        address _donor,
        address _asset,
        uint256 _amount,
        uint256 key
    ) private view returns (bytes memory) {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("FoundationGrantTreasury"),
                keccak256("1"),
                block.chainid,
                address(treasury)
            )
        );
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "IntakeQuote(address signer,address contributor,address asset,uint256 amount,bytes32 planHash,bytes32 salt)"
                ),
                quote.signer,
                _donor,
                _asset,
                _amount,
                keccak256(abi.encode(quote.plan)),
                quote.salt
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, keccak256(abi.encodePacked(hex"1901", domain, structHash)));
        return abi.encodePacked(r, s, v);
    }

    function test_SignedDisabledBackendLeavesAcceptedContributionPending() public {
        RoutedConversion.Backend[2] memory disabled =
            [RoutedConversion.Backend.UniswapV2, RoutedConversion.Backend.UniswapV4];
        (, uint256 key) = makeAddrAndKey("donor");
        for (uint256 index; index < disabled.length; ++index) {
            FoundationGrantTreasury.IntakeQuote memory quote = _signedQuote(donor, address(token), 1000);
            quote.plan.primary.backend = disabled[index];
            quote.signature = _signatureFor(quote, donor, address(token), 1000, key);
            vm.prank(donor);
            (uint256 id, bool settled) = treasury.contribute(address(token), 1000, quote);
            assertFalse(settled);
            assertEq(treasury.failedAttempts(id), 0);
        }
        assertEq(treasury.pendingBalances(address(token)), 3000);
        assertEq(treasury.availableUSDC(), 0);
        assertEq(universal.calls(), 0);
    }

    function test_EmptyQuoteRecordsContributionWithoutRouting() public {
        vm.prank(donor);
        (uint256 id, bool converted) = treasury.contribute(address(token), 1000, emptyIntakeQuote());

        assertFalse(converted);
        assertEq(treasury.pendingBalances(address(token)), 2000);
        assertEq(treasury.failedAttempts(id), 0);
        assertEq(universal.calls(), 0);
    }

    function test_EmptyETHQuoteWrapsAndRecordsWithoutRouting() public {
        factory.setPool(address(weth), address(usdc), 500, address(new ConversionPool(address(weth), address(usdc))));
        vm.prank(safe);
        treasury.setAssetAllowed(address(weth), true);
        vm.deal(donor, 1 ether);
        vm.prank(donor);
        (uint256 id, bool converted) = treasury.contributeETH{value: 1000}(emptyIntakeQuote());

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
        assertEq(usdc.balanceOf(address(treasury)), 5990);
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
        assertEq(treasury.availableUSDC(), 396);
        assertEq(treasury.pendingBalances(address(token)), 600);
        vm.startPrank(safe);
        uint256 ticket = treasury.createTicket(donor, 396, keccak256("application"));
        treasury.payGrant(ticket);
        vm.stopPrank();
        assertEq(treasury.availableUSDC(), 0);
        assertEq(usdc.balanceOf(donor), 396);
    }

    function test_RoutedHelperSelfOnly() public {
        AssetConversion.Request memory request =
            AssetConversion.Request(address(token), address(usdc), 1000, block.timestamp);
        vm.expectRevert(FoundationGrantTreasury.OnlySelf.selector);
        treasury.executeRoutedSwap(_route(RoutedConversion.Backend.UniswapV3), request, 980);
    }

    function test_OnlyOneInchAndV3BackendsCanExecute() public {
        RoutedConversion.Backend[2] memory disabled =
            [RoutedConversion.Backend.UniswapV2, RoutedConversion.Backend.UniswapV4];
        for (uint256 index; index < disabled.length; ++index) {
            vm.expectRevert(RoutedConversion.UnsupportedBackend.selector);
            _attempt(_plan(disabled[index], RoutedConversion.Backend.None));
            vm.expectRevert(RoutedConversion.UnsupportedBackend.selector);
            _attempt(_plan(RoutedConversion.Backend.UniswapV3, disabled[index]));
        }
        assertEq(treasury.failedAttempts(1), 0);
        assertEq(universal.calls(), 0);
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
        treasury.setRoutingPermission(RoutedConversion.Permission.V4Hook, address(hook), true);
        vm.startPrank(safe);
        vm.expectRevert(FoundationGrantTreasury.ConversionUnavailable.selector);
        treasury.setRoutingIntegration(integration);
        vm.expectRevert(FoundationGrantTreasury.ConversionUnavailable.selector);
        treasury.setRoutingPermission(RoutedConversion.Permission.V4Hook, address(hook), true);
        vm.stopPrank();
    }

    function test_ConfigurationGettersAndPermissions() public {
        assertEq(treasury.getRoutingIntegration().oneInchRouter, address(oneInch));
        assertEq(treasury.getRoutingIntegration().v3Quoter, address(quoter));
        assertEq(treasury.getRoutingIntegration().v3Factory, address(factory));
        assertEq(
            treasury.routingPermission(RoutedConversion.Permission.Intermediate, address(bridge)), bytes32(uint256(1))
        );
        assertEq(treasury.routingPermission(RoutedConversion.Permission.Intermediate, address(token)), bytes32(0));
        assertEq(treasury.routingPermission(RoutedConversion.Permission.V4Hook, address(hook)), bytes32(0));
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        vm.expectRevert(RoutedConversion.InvalidRoutingConfiguration.selector);
        treasury.setRoutingPermission(RoutedConversion.Permission.V4Hook, address(hook), true);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(bridge), false);
        treasury.setRoutingPermission(RoutedConversion.Permission.V4Hook, address(hook), false);
        vm.stopPrank();
        assertEq(treasury.routingPermission(RoutedConversion.Permission.Intermediate, address(bridge)), bytes32(0));
        assertEq(treasury.routingPermission(RoutedConversion.Permission.V4Hook, address(hook)), bytes32(0));
    }

    function test_V3MultiHopAcrossFeeTiers() public {
        _installBridgePools();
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
        assertTrue(_attempt(plan));
        _assertSettled(990);
    }

    function test_ReservedPermissionCannotBeGranted() public {
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        vm.expectRevert(RoutedConversion.InvalidRoutingConfiguration.selector);
        treasury.setRoutingPermission(RoutedConversion.Permission.Reserved, address(executor), true);
        vm.stopPrank();
        assertEq(treasury.routingPermission(RoutedConversion.Permission.Reserved, address(executor)), bytes32(0));
    }

    function test_ChangedEndpointRejected() public {
        vm.etch(address(universal), hex"60006000fd");
        vm.expectRevert(RoutedConversion.EndpointChanged.selector);
        _attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None));
    }

    function test_UnsafePathEncodingsRejected() public {
        for (uint256 scenario; scenario < 9; ++scenario) {
            RoutedConversion.Path memory path = _path();
            RoutedConversion.Backend backend = RoutedConversion.Backend.UniswapV3;
            if (scenario == 0) {
                path.tokens = new address[](0);
            } else if (scenario == 1) {
                path.tokens[0] = address(bridge);
            } else if (scenario == 2) {
                path.fees = new uint24[](0);
            } else if (scenario == 3) {
                path.tickSpacings = new int24[](1);
            } else if (scenario == 4) {
                path.hooks = new address[](1);
            } else if (scenario == 5) {
                path.hookData = new bytes[](1);
            } else if (scenario == 6) {
                path.tokens[1] = address(token);
            } else if (scenario == 7) {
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
        factory.setPool(address(token), address(usdc), 500, address(deeper));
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
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(hook), true);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(bridge), false);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(bridge), false);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(hook), true);
        vm.stopPrank();
        assertEq(
            treasury.routingPermission(RoutedConversion.Permission.Intermediate, address(token)), bytes32(uint256(1))
        );
        assertEq(
            treasury.routingPermission(RoutedConversion.Permission.Intermediate, address(hook)), bytes32(uint256(1))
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
        factory.setPool(address(token), address(usdc), 500, address(executionPool));
        RoutedConversion.Path memory path = _path();
        path.fees[0] = 500;
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        plan.primary.data = abi.encode(path);
        assertFalse(_attempt(plan));
        _assertFailed();
    }

    function alternativePlan() internal returns (RoutedConversion.Plan memory plan) {
        factory.setPool(address(token), address(usdc), 500, address(new ConversionPool(address(token), address(usdc))));
        plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.UniswapV3);
        RoutedConversion.Path memory path = _path();
        path.fees[0] = 500;
        plan.primary.data = abi.encode(path);
    }

    function test_InactiveEndpointsMustBeZero() public {
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        integration.v2Factory = address(hook);
        vm.expectRevert(RoutedConversion.InvalidRoutingConfiguration.selector);
        treasury.setRoutingIntegration(integration);
        vm.stopPrank();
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
        harness.invalidBackend(_route(RoutedConversion.Backend.UniswapV2));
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

    function test_LegacyHookPermissionsCanBeRevoked() public {
        stdstore.target(address(treasury)).sig(treasury.routingPermission.selector)
            .with_key(uint256(RoutedConversion.Permission.V4Hook)).with_key(address(hook))
            .checked_write(address(hook).codehash);
        assertEq(treasury.routingPermission(RoutedConversion.Permission.V4Hook, address(hook)), address(hook).codehash);
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        treasury.setRoutingPermission(RoutedConversion.Permission.V4Hook, address(hook), false);
        vm.stopPrank();
        assertEq(treasury.routingPermission(RoutedConversion.Permission.V4Hook, address(hook)), bytes32(0));
    }

    function _installBridgePools() internal {
        ConversionPool first = new ConversionPool(address(token), address(bridge));
        ConversionPool second = new ConversionPool(address(bridge), address(usdc));
        factory.setPool(address(token), address(bridge), 500, address(first));
        factory.setPool(address(bridge), address(usdc), 10000, address(second));
    }

    function _path() internal view returns (RoutedConversion.Path memory path) {
        path.tokens = new address[](2);
        path.tokens[0] = address(token);
        path.tokens[1] = address(usdc);
        path.fees = new uint24[](1);
        path.fees[0] = 3000;
        path.tickSpacings = new int24[](0);
        path.hooks = new address[](path.tickSpacings.length);
        path.hookData = new bytes[](path.tickSpacings.length);
    }

    function _route(RoutedConversion.Backend backend) internal view returns (RoutedConversion.Route memory) {
        if (backend == RoutedConversion.Backend.OneInch) {
            return RoutedConversion.Route(backend, _aggregation(1000, 980));
        }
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
        config.permissions[0] =
            FoundationGrantTreasury.InitialRoutingPermission(RoutedConversion.Permission.Intermediate, address(hook));
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(new FoundationGrantTreasury()),
            abi.encodeCall(FoundationGrantTreasury.initialize, (safe, address(usdc), address(weth), config))
        );
        FoundationGrantTreasury fresh = FoundationGrantTreasury(address(proxy));

        assertTrue(fresh.conversionPaused());
        assertTrue(fresh.conversionOperators(operator));
        assertEq(fresh.getRoutingIntegration().oneInchRouter, address(oneInch));
        (,,, uint32 twapWindow,,,,) = fresh.safeguards();
        assertEq(twapWindow, limits.twapWindow);
        assertEq(fresh.routingPermission(RoutedConversion.Permission.Intermediate, address(hook)), bytes32(uint256(1)));
    }

    function test_CannotResumeLegacyProxyWithoutRoutedEndpoints() public {
        vm.prank(safe);
        treasury.setConversionPaused(true);

        // An earlier proxy could be initialized before its routing endpoints were installed.
        stdstore.target(address(treasury)).sig(treasury.getRoutingIntegration.selector).depth(1)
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

        config = _initialConfig();
        config.permissions[0].kind = RoutedConversion.Permission.Reserved;
        _expectInitializationRevert(implementation, config, RoutedConversion.InvalidRoutingConfiguration.selector);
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
        assertEq(treasury.availableUSDC(), portion * 99 / 100);
    }

    function _attempt(RoutedConversion.Plan memory _planValue) internal returns (bool) {
        vm.prank(operator);
        return treasury.attemptRoutedConversion(_planValue);
    }

    function _assertSettled(uint256 _proceeds) internal view {
        assertEq(treasury.availableUSDC(), _proceeds);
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

    function test_OneInchSucceedsWithoutExecutorApprovalAndCreditsActualProceeds() public {
        usdc.mint(address(treasury), 5000);
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV3);
        assertTrue(_attempt(plan));
        _assertSettled(1010);
        assertEq(usdc.balanceOf(address(treasury)), 6010);
        assertEq(oneInch.calls(), 1);
        assertEq(universal.calls(), 0);
        assertEq(oneInch.lastAllowance(), 1000);
        assertEq(token.allowance(address(treasury), address(oneInch)), 0);
        assertEq(usdc.allowance(address(treasury), address(oneInch)), 0);
    }

    function test_AggregatorSettlementAndReentrancyFailures() public {
        RoutingOneInch.Mode[5] memory modes = [
            RoutingOneInch.Mode.UnderSpend,
            RoutingOneInch.Mode.Misreport,
            RoutingOneInch.Mode.WrongSpent,
            RoutingOneInch.Mode.Reenter,
            RoutingOneInch.Mode.ExtraInput
        ];
        uint256 snapshot = vm.snapshotState();
        for (uint256 index; index < modes.length; ++index) {
            oneInch.setMode(modes[index]);
            assertFalse(_attempt(_plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.None)));
            _assertFailed();
            assertTrue(vm.revertToState(snapshot));
        }
    }

    function test_AggregationRejectsMalformedSelectorAndDescriptions() public {
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.None);
        bytes[3] memory invalidPayloads = [bytes(hex"01"), bytes(hex"12345678"), new bytes(8193)];
        for (uint256 index; index < invalidPayloads.length; ++index) {
            plan.primary.data = invalidPayloads[index];
            vm.expectRevert(OneInchConversion.InvalidAggregationCall.selector);
            _attempt(plan);
        }
        for (uint256 field; field < 7; ++field) {
            IOneInchRouter.SwapDescription memory description = IOneInchRouter.SwapDescription(
                address(token), address(usdc), address(executor), address(treasury), 1000, 980, 0
            );
            if (field == 0) description.srcToken = address(bridge);
            else if (field == 1) description.dstToken = address(bridge);
            else if (field == 2) description.srcReceiver = donor;
            else if (field == 3) description.dstReceiver = donor;
            else if (field == 4) description.amount = 999;
            else if (field == 5) description.flags = 1;
            else description.minReturnAmount = 979;
            plan.primary.data = abi.encodeCall(IOneInchRouter.swap, (address(executor), description, bytes("")));
            vm.expectRevert(OneInchConversion.InvalidAggregationCall.selector);
            _attempt(plan);
        }
    }

    function _aggregation(uint256 _amount, uint256 _minimum) internal view returns (bytes memory) {
        return abi.encodeCall(
            IOneInchRouter.swap,
            (
                address(executor),
                IOneInchRouter.SwapDescription(
                    address(token), address(usdc), address(executor), address(treasury), _amount, _minimum, 0
                ),
                hex"1234"
            )
        );
    }

    function test_OneInchFailureRollsBackAndUsesV3Fallback() public {
        oneInch.setMode(RoutingOneInch.Mode.RevertSwap);
        assertTrue(_attempt(_plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV3)));
        _assertSettled(990);
        assertEq(oneInch.calls(), 0);
        assertEq(universal.calls(), 1);
    }

    function test_OneInchIntakeQuoteSettlesAndFallbackCannotAggregate() public {
        (, uint256 key) = makeAddrAndKey("donor");
        FoundationGrantTreasury.IntakeQuote memory quote = _signedQuote(donor, address(token), 1000);
        quote.plan.primary = _route(RoutedConversion.Backend.OneInch);
        quote.signature = _signatureFor(quote, donor, address(token), 1000, key);
        vm.prank(donor);
        (, bool settled) = treasury.contribute(address(token), 1000, quote);
        assertTrue(settled);
        assertEq(treasury.availableUSDC(), 1010);
        vm.expectRevert(RoutedConversion.UnsupportedBackend.selector);
        _attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.OneInch));
    }

    function test_OneInchInnerOutOfGasPreservesV3FallbackBudget() public {
        oneInch.setMode(RoutingOneInch.Mode.BurnGas);
        assertTrue(_attempt(_plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV3)));
        _assertSettled(990);
    }

    function test_OneInchLowOutputRollsBackBeforeV3Fallback() public {
        usdc.mint(address(treasury), 5000);
        oneInch.setMode(RoutingOneInch.Mode.LowOutput);
        assertTrue(_attempt(_plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV3)));
        _assertSettled(990);
        assertEq(usdc.balanceOf(address(treasury)), 5990);
        assertEq(token.balanceOf(address(executor)), 0);
    }
}
