// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {emptyIntakeQuote} from "./TreasuryInitialization.sol";
import {Test} from "forge-std/Test.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {IV3Pool} from "../src/interfaces/IUniswapV3.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {AssetConversion} from "../src/libraries/AssetConversion.sol";
import {PriceReference} from "../src/libraries/PriceReference.sol";
import {RoutedConversion} from "../src/libraries/RoutedConversion.sol";
import {OneInchConversion} from "../src/libraries/OneInchConversion.sol";
import {IOneInchRouter, IV4Routing} from "../src/interfaces/IRouting.sol";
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
    address public poolManager;
    bool public broken;
    bool public leaveDust;
    uint256 public output;
    uint256 public calls;
    bytes public lastCommands;
    uint256 public lastMinimum;

    constructor(address _manager) {
        poolManager = _manager;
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
        if (_commands[0] == 0x08) {
            (address receiver, uint256 exactInput, uint256 minOut, address[] memory tokens, bool payerIsUser) =
                abi.decode(_inputs[0], (address, uint256, uint256, address[], bool));
            require(receiver == msg.sender && !payerIsUser, "V2 recipients");
            input = tokens[0];
            outputToken = tokens[tokens.length - 1];
            amount = exactInput;
            minimum = minOut;
        } else if (_commands[0] == 0x00) {
            (address receiver, uint256 exactInput, uint256 minOut, bytes memory path, bool payerIsUser) =
                abi.decode(_inputs[0], (address, uint256, uint256, bytes, bool));
            require(receiver == msg.sender && !payerIsUser, "V3 recipients");
            input = _addressAt(path, 0);
            outputToken = _addressAt(path, path.length - 20);
            amount = exactInput;
            minimum = minOut;
        } else {
            require(_commands[0] == 0x10, "unsupported command");
            (bytes memory actions, bytes[] memory params) = abi.decode(_inputs[0], (bytes, bytes[]));
            require(keccak256(actions) == keccak256(hex"070b0f") && params.length == 3, "V4 actions");
            IV4Routing.ExactInputParams memory swap = abi.decode(params[0], (IV4Routing.ExactInputParams));
            (address currency, uint256 debt, bool payer) = abi.decode(params[1], (address, uint256, bool));
            (address receivedCurrency, uint256 minimumOutput) = abi.decode(params[2], (address, uint256));
            require(currency == swap.currencyIn && debt == swap.amountIn && !payer, "V4 settlement");
            input = currency;
            outputToken = swap.path[swap.path.length - 1].intermediateCurrency;
            amount = debt;
            minimum = minimumOutput;
            require(outputToken == receivedCurrency && minimum == swap.amountOutMinimum, "V4 minimum");
        }
        lastMinimum = minimum;
        require(IntakeToken(input).transfer(address(0xfeed), leaveDust ? amount - 1 : amount));
        // Intentionally ignores minOut so the treasury must verify the actual balance increase itself.
        IntakeToken(outputToken).mint(msg.sender, output == 0 ? amount * 99 / 100 : output);
    }

    function _addressAt(bytes memory _path, uint256 _offset) private pure returns (address result) {
        assembly { result := shr(96, mload(add(add(_path, 32), _offset))) }
    }
}

contract RoutingV2Factory {
    mapping(bytes32 => address) internal pairs;

    function setPair(address _first, address _second, address _pair) external {
        pairs[_key(_first, _second)] = _pair;
    }

    function getPair(address _first, address _second) external view returns (address) {
        return pairs[_key(_first, _second)];
    }

    function _key(address _first, address _second) private pure returns (bytes32) {
        return _first < _second ? keccak256(abi.encode(_first, _second)) : keccak256(abi.encode(_second, _first));
    }
}

contract RoutingV2Pair {
    address public token0;
    address public token1;
    uint112 public reserve0 = 1e18;
    uint112 public reserve1 = 1e18;

    constructor(address _first, address _second) {
        token0 = _first < _second ? _first : _second;
        token1 = _first < _second ? _second : _first;
    }

    function setReserves(uint112 _first, uint112 _second) external {
        reserve0 = _first;
        reserve1 = _second;
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (reserve0, reserve1, 0);
    }
}

contract RoutingV4View {
    address public poolManager;
    uint160 public sqrtPrice = uint160(1 << 96);
    uint128 public liquidity = 1e18;

    constructor(address _manager) {
        poolManager = _manager;
    }

    function setPrice(uint160 _price) external {
        sqrtPrice = _price;
    }

    function setLiquidity(uint128 _liquidity) external {
        liquidity = _liquidity;
    }

    function getSlot0(bytes32) external view returns (uint160, int24, uint24, uint24) {
        return (sqrtPrice, 0, 0, 3000);
    }

    function getLiquidity(bytes32) external view returns (uint128) {
        return liquidity;
    }
}

contract RoutingV4Quoter {
    address public poolManager;
    uint256 public output;

    constructor(address _manager) {
        poolManager = _manager;
    }

    function setOutput(uint256 _output) external {
        output = _output;
    }

    function quoteExactInput(IV4Routing.QuoteExactParams calldata _params) external view returns (uint256, uint256) {
        return (output == 0 ? uint256(_params.exactAmount) * 99 / 100 : output, 100000);
    }
}

contract RoutingDefenseHarness {
    RoutedConversion.Policy private policy;

    function checkReference(ConversionPool _pool, uint32 _window, uint128 _minimum) external view returns (uint160) {
        (uint160 price,) = PriceReference.sqrtPrice(IV3Pool(address(_pool)), _window, _minimum);
        return price;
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
    RoutingOneInch internal oneInch;
    RoutingUniversal internal universal;
    RoutingV2Factory internal v2Factory;
    RoutingV2Pair internal v2Pair;
    RoutingV4View internal stateView;
    RoutingV4Quoter internal v4Quoter;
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
        RoutingCode manager = new RoutingCode();
        executor = new RoutingCode();
        hook = new RoutingCode();
        oneInch = new RoutingOneInch();
        universal = new RoutingUniversal(address(manager));
        v2Factory = new RoutingV2Factory();
        v2Pair = new RoutingV2Pair(address(token), address(usdc));
        v2Factory.setPair(address(token), address(usdc), address(v2Pair));
        stateView = new RoutingV4View(address(manager));
        v4Quoter = new RoutingV4Quoter(address(manager));
        integration = RoutedConversion.Integration(
            address(oneInch),
            address(universal),
            address(v2Factory),
            address(stateView),
            address(v4Quoter),
            address(quoter),
            address(factory)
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

    function test_SignedIntakeChoosesOneInchAndPreventsReplay() public {
        FoundationGrantTreasury.IntakeQuote memory quote = _signedQuote(donor, address(token), 1000);
        vm.prank(donor);
        (uint256 id, bool converted) = treasury.contribute(address(token), 1000, quote);
        assertTrue(converted);
        assertEq(id, 2);
        assertEq(treasury.availableUSDC(), 1010);
        assertEq(universal.calls(), 0);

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

    function test_SignedETHIntakeUsesUniswapFallback() public {
        factory.setPool(address(weth), address(usdc), 3000, address(new ConversionPool(address(weth), address(usdc))));
        vm.prank(safe);
        treasury.setAssetAllowed(address(weth), true);
        oneInch.setMode(RoutingOneInch.Mode.RevertSwap);
        FoundationGrantTreasury.IntakeQuote memory quote = _signedQuote(donor, address(weth), 1000);
        vm.deal(donor, 1 ether);
        vm.prank(donor);
        (, bool converted) = treasury.contributeETH{value: 1000}(quote);
        assertTrue(converted);
        assertEq(treasury.availableUSDC(), 990);
        assertEq(treasury.pendingBalances(address(weth)), 0);
    }

    function test_SignedIntakeRejectsUnauthorizedAndNonzeroContributionId() public {
        FoundationGrantTreasury.IntakeQuote memory quote = _signedQuote(donor, address(token), 1000);
        quote.plan.contributionId = 1;
        vm.prank(donor);
        (, bool converted) = treasury.contribute(address(token), 1000, quote);
        assertFalse(converted);

        quote.plan.contributionId = 0;
        vm.prank(safe);
        treasury.setConversionOperator(quote.signer, false);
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
        (address signer, uint256 key) = makeAddrAndKey("intake signer");
        vm.prank(safe);
        treasury.setConversionOperator(signer, true);
        quote.signer = signer;
        quote.salt = keccak256("unique quote");
        quote.plan = _plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV3);
        quote.plan.contributionId = 0;
        quote.plan.primary.data = abi.encodeCall(
            IOneInchRouter.swap,
            (
                address(executor),
                IOneInchRouter.SwapDescription(
                    _asset, address(usdc), address(executor), address(treasury), 1000, 980, 0
                ),
                bytes("")
            )
        );
        RoutedConversion.Path memory path = _path(RoutedConversion.Backend.UniswapV3);
        path.tokens[0] = _asset;
        quote.plan.fallbackRoute.data = abi.encode(path);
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
                signer,
                _donor,
                _asset,
                _amount,
                keccak256(abi.encode(quote.plan)),
                quote.salt
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, keccak256(abi.encodePacked(hex"1901", domain, structHash)));
        quote.signature = abi.encodePacked(r, s, v);
    }

    function test_EmptyQuoteRecordsContributionWithoutRouting() public {
        vm.prank(donor);
        (uint256 id, bool converted) = treasury.contribute(address(token), 1000, emptyIntakeQuote());

        assertFalse(converted);
        assertEq(treasury.pendingBalances(address(token)), 2000);
        assertEq(treasury.failedAttempts(id), 0);
        assertEq(universal.calls(), 0);
        assertEq(oneInch.calls(), 0);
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

    function test_StandaloneV3RouteSucceeds() public {
        assertTrue(_attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None)));
        _assertSettled(990);
        assertEq(universal.lastCommands(), hex"00");
    }

    function test_V2Direct() public {
        assertTrue(_attempt(_plan(RoutedConversion.Backend.UniswapV2, RoutedConversion.Backend.None)));
        _assertSettled(990);
        assertEq(universal.lastCommands(), hex"08");
    }

    function test_V4DirectWithoutHook() public {
        assertTrue(_attempt(_plan(RoutedConversion.Backend.UniswapV4, RoutedConversion.Backend.None)));
        _assertSettled(990);
        assertEq(universal.lastCommands(), hex"10");
    }

    function test_PrimaryRevertRollsBackAndUsesFallbackOnce() public {
        oneInch.setMode(RoutingOneInch.Mode.RevertSwap);
        assertTrue(_attempt(_plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV3)));
        _assertSettled(990);
        assertEq(treasury.failedAttempts(1), 0);
        assertEq(oneInch.calls(), 0);
        assertEq(token.balanceOf(address(executor)), 0);
        assertEq(universal.calls(), 1);
    }

    function test_PrimaryLowOutputCannotUseOldUSDCToPassMinimum() public {
        usdc.mint(address(treasury), 5000);
        oneInch.setMode(RoutingOneInch.Mode.LowOutput);
        assertTrue(_attempt(_plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV2)));
        _assertSettled(990);
        assertEq(usdc.balanceOf(address(treasury)), 5990);
        assertEq(token.balanceOf(address(executor)), 0);
    }

    function test_InnerOutOfGasPreservesGasForFallback() public {
        oneInch.setMode(RoutingOneInch.Mode.BurnGas);
        assertTrue(_attempt(_plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV4)));
        _assertSettled(990);
    }

    function test_BothFailuresRecordOneCooldown() public {
        oneInch.setMode(RoutingOneInch.Mode.RevertSwap);
        universal.setBroken(true);
        assertFalse(_attempt(_plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV3)));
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
        oneInch.setMode(RoutingOneInch.Mode.RevertSwap);
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV3);
        plan.minimumUSDC = 1000;
        plan.primary.data = _aggregation(1000, 1000);
        assertFalse(_attempt(plan));
        _assertFailed();
    }

    function test_RouterCannotIgnoreQuoteSlippageFloorWithOldBalances() public {
        usdc.mint(address(treasury), 10000);
        universal.setOutput(980);
        // V2 quote rounds to 996; its 1% slippage floor is 986, above the common 980 floor.
        assertFalse(_attempt(_plan(RoutedConversion.Backend.UniswapV2, RoutedConversion.Backend.None)));
        _assertFailed();
    }

    function test_UnconsumedRouterInputRollsBack() public {
        universal.setLeaveDust(true);
        assertFalse(_attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None)));
        _assertFailed();
        assertEq(token.balanceOf(address(universal)), 0);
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

    function test_ReferenceFailureCannotTriggerFallbackOrCooldown() public {
        referencePool.setOracleBroken(true);
        vm.expectRevert(PriceReference.InvalidReference.selector);
        _attempt(_plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV3));
        assertEq(universal.calls(), 0);
        assertEq(oneInch.calls(), 0);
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

    function test_FallbackMustBeIndependentUniswap() public {
        vm.expectRevert(RoutedConversion.UnsupportedBackend.selector);
        _attempt(_plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.OneInch));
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
        treasury.setRoutingPermission(RoutedConversion.Permission.V4Hook, address(hook), true);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(bridge), false);
        treasury.setRoutingPermission(RoutedConversion.Permission.V4Hook, address(hook), false);
        vm.stopPrank();
        assertEq(treasury.routingPermission(RoutedConversion.Permission.Intermediate, address(bridge)), bytes32(0));
        assertEq(treasury.routingPermission(RoutedConversion.Permission.V4Hook, address(hook)), bytes32(0));
    }

    function test_V3AndV2MultiHopAcrossFeeTiers() public {
        _installBridgePools();
        RoutedConversion.Path memory path = _path(RoutedConversion.Backend.UniswapV3);
        path.tokens = new address[](3);
        path.tokens[0] = address(token);
        path.tokens[1] = address(bridge);
        path.tokens[2] = address(usdc);
        path.fees = new uint24[](2);
        path.fees[0] = 500;
        path.fees[1] = 10000;
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        plan.primary.data = abi.encode(path);
        uint256 snapshot = vm.snapshotState();
        assertTrue(_attempt(plan));
        _assertSettled(990);
        assertTrue(vm.revertToState(snapshot));
        path.fees = new uint24[](0);
        plan.primary = RoutedConversion.Route(RoutedConversion.Backend.UniswapV2, abi.encode(path));
        assertTrue(_attempt(plan));
        _assertSettled(990);
    }

    function test_V4MultiHopWithReviewedHookAndDiscoveredReference() public {
        _installBridgePools();
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        treasury.setRoutingPermission(RoutedConversion.Permission.V4Hook, address(hook), true);
        treasury.setConversionPaused(false);
        vm.stopPrank();
        referencePool.setOracleBroken(true);
        RoutedConversion.Path memory path;
        path.tokens = new address[](3);
        path.tokens[0] = address(token);
        path.tokens[1] = address(bridge);
        path.tokens[2] = address(usdc);
        path.fees = new uint24[](2);
        path.fees[0] = 500;
        path.fees[1] = 10000;
        path.tickSpacings = new int24[](2);
        path.tickSpacings[0] = 10;
        path.tickSpacings[1] = 200;
        path.hooks = new address[](2);
        path.hooks[0] = address(hook);
        path.hookData = new bytes[](2);
        path.hookData[0] = hex"01";
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV4, RoutedConversion.Backend.None);
        plan.primary.data = abi.encode(path);
        assertTrue(_attempt(plan));
        _assertSettled(990);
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
            RoutedConversion.Path memory path = _path(RoutedConversion.Backend.UniswapV3);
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
                backend = RoutedConversion.Backend.UniswapV2;
            } else if (scenario == 5) {
                backend = RoutedConversion.Backend.UniswapV4;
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
        RoutedConversion.Path memory path = _path(RoutedConversion.Backend.UniswapV3);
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

    function test_V4HookAndKeyPoliciesRejected() public {
        RoutedConversion.Path memory path = _path(RoutedConversion.Backend.UniswapV4);
        path.hooks[0] = address(hook);
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV4, RoutedConversion.Backend.None);
        plan.primary.data = abi.encode(path);
        vm.expectRevert(RoutedConversion.InvalidPath.selector);
        _attempt(plan);
        path.hooks[0] = address(0);
        path.tickSpacings[0] = 0;
        plan.primary.data = abi.encode(path);
        vm.expectRevert(RoutedConversion.InvalidPath.selector);
        _attempt(plan);
        path.tickSpacings[0] = 60;
        path.fees[0] = 1000001;
        plan.primary.data = abi.encode(path);
        vm.expectRevert(RoutedConversion.InvalidPath.selector);
        _attempt(plan);
        path.fees[0] = 3000;
        path.hookData[0] = new bytes(257);
        plan.primary.data = abi.encode(path);
        vm.expectRevert(RoutedConversion.InvalidPath.selector);
        _attempt(plan);
    }

    function test_MissingPoolsAndLiquidityFailures() public {
        uint256 snapshot = vm.snapshotState();
        v2Factory.setPair(address(token), address(usdc), address(0));
        assertFalse(_attempt(_plan(RoutedConversion.Backend.UniswapV2, RoutedConversion.Backend.None)));
        _assertFailed();
        assertTrue(vm.revertToState(snapshot));
        v2Pair.setReserves(0, 1e18);
        assertFalse(_attempt(_plan(RoutedConversion.Backend.UniswapV2, RoutedConversion.Backend.None)));
        _assertFailed();
        assertTrue(vm.revertToState(snapshot));
        RoutedConversion.Path memory path = _path(RoutedConversion.Backend.UniswapV3);
        path.fees[0] = 500;
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        plan.primary.data = abi.encode(path);
        assertFalse(_attempt(plan));
        _assertFailed();
        assertTrue(vm.revertToState(snapshot));
        v4Quoter.setOutput(uint256(type(uint128).max) * 2);
        assertFalse(_attempt(_plan(RoutedConversion.Backend.UniswapV4, RoutedConversion.Backend.None)));
        _assertFailed();
        assertTrue(vm.revertToState(snapshot));
        stateView.setPrice(0);
        assertFalse(_attempt(_plan(RoutedConversion.Backend.UniswapV4, RoutedConversion.Backend.None)));
        _assertFailed();
    }

    function test_ReferencePrefersDirectPoolWithHighestHarmonicLiquidity() public {
        _installBridgePools();
        ConversionPool deeper = new ConversionPool(address(token), address(usdc));
        deeper.setLiquidityDelta(uint160((uint256(1800) << 128) / 2e18));
        deeper.setSpot(10000);
        factory.setPool(address(token), address(usdc), 500, address(deeper));
        vm.expectRevert(PriceReference.ReferenceDeviation.selector);
        _attempt(_plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV3));

        deeper.setOracleBroken(true);
        assertTrue(_attempt(_plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV3)));
    }

    function test_ReferenceRequiresApprovedCompleteIntermediatePath() public {
        referencePool.setOracleBroken(true);
        _installBridgePools();
        factory.setPool(address(bridge), address(usdc), 10000, address(0));
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.None);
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
        _attempt(_plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV3));
        referencePool.setUnlocked(true);
        referencePool.setSpot(10000);
        vm.expectRevert(PriceReference.ReferenceDeviation.selector);
        _attempt(_plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV3));
    }

    function test_InvalidIntegrationAndPermissions() public {
        vm.startPrank(safe);
        treasury.setConversionPaused(true);
        integration.oneInchRouter = address(0);
        vm.expectRevert(RoutedConversion.InvalidRoutingConfiguration.selector);
        treasury.setRoutingIntegration(integration);
        integration.oneInchRouter = address(oneInch);
        integration.v4StateView = address(new RoutingV4View(address(token)));
        vm.expectRevert(RoutedConversion.InvalidRoutingConfiguration.selector);
        treasury.setRoutingIntegration(integration);
        vm.expectRevert(RoutedConversion.InvalidRoutingConfiguration.selector);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, address(0), true);
        vm.expectRevert(RoutedConversion.InvalidRoutingConfiguration.selector);
        treasury.setRoutingPermission(RoutedConversion.Permission.Intermediate, donor, true);
        vm.stopPrank();
    }

    function test_RoutedGasReserveRejectsUnderfundedOuterCall() public {
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.OneInch, RoutedConversion.Backend.UniswapV3);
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
        RoutedConversion.Path memory path = _path(RoutedConversion.Backend.UniswapV3);
        path.fees[0] = 500;
        RoutedConversion.Plan memory plan = _plan(RoutedConversion.Backend.UniswapV3, RoutedConversion.Backend.None);
        plan.primary.data = abi.encode(path);
        assertFalse(_attempt(plan));
        _assertFailed();
    }

    function _installBridgePools() internal {
        ConversionPool first = new ConversionPool(address(token), address(bridge));
        ConversionPool second = new ConversionPool(address(bridge), address(usdc));
        factory.setPool(address(token), address(bridge), 500, address(first));
        factory.setPool(address(bridge), address(usdc), 10000, address(second));
        RoutingV2Pair firstPair = new RoutingV2Pair(address(token), address(bridge));
        RoutingV2Pair secondPair = new RoutingV2Pair(address(bridge), address(usdc));
        v2Factory.setPair(address(token), address(bridge), address(firstPair));
        v2Factory.setPair(address(bridge), address(usdc), address(secondPair));
    }

    function _path(RoutedConversion.Backend _backend) internal view returns (RoutedConversion.Path memory path) {
        path.tokens = new address[](2);
        path.tokens[0] = address(token);
        path.tokens[1] = address(usdc);
        path.fees = new uint24[](_backend == RoutedConversion.Backend.UniswapV2 ? 0 : 1);
        if (path.fees.length > 0) path.fees[0] = 3000;
        path.tickSpacings = new int24[](_backend == RoutedConversion.Backend.UniswapV4 ? 1 : 0);
        path.hooks = new address[](path.tickSpacings.length);
        path.hookData = new bytes[](path.tickSpacings.length);
        if (path.tickSpacings.length > 0) path.tickSpacings[0] = 60;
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

    function _route(RoutedConversion.Backend _backend) internal view returns (RoutedConversion.Route memory) {
        return RoutedConversion.Route(
            _backend,
            _backend == RoutedConversion.Backend.OneInch
                ? _aggregation(1000, 980)
                : _backend == RoutedConversion.Backend.None ? bytes("") : abi.encode(_path(_backend))
        );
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
            FoundationGrantTreasury.InitialRoutingPermission(RoutedConversion.Permission.V4Hook, address(hook));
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
        assertEq(fresh.routingPermission(RoutedConversion.Permission.V4Hook, address(hook)), address(hook).codehash);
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
        config.integration.oneInchRouter = address(0);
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
        assertEq(token.allowance(address(treasury), address(oneInch)), 0);
        (,,,,,,, uint256 nextAttempt,) = treasury.contributions(1);
        assertEq(nextAttempt, block.timestamp + 3600);
    }
}
