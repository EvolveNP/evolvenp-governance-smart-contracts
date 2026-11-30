// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {emptyIntakeQuote} from "./TreasuryInitialization.sol";
import {IV3Router} from "../src/interfaces/IUniswapV3.sol";
import {IOneInchRouter} from "../src/interfaces/IRouting.sol";
import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {AssetConversion} from "../src/libraries/AssetConversion.sol";
import {RoutedConversion} from "../src/libraries/RoutedConversion.sol";

contract ForkAggregationExecutor {
    using SafeERC20 for IERC20;
    address internal constant AGGREGATOR = 0x111111125421cA6dc452d289314280a0f8842A65;
    address internal constant V3_ROUTER = 0xE592427A0AEce92De3Edee1F18E0157C05861564;
    address private immutable asset;
    uint24 private immutable fee;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    constructor(address _asset, uint24 _fee) {
        asset = _asset;
        fee = _fee;
    }

    function execute(address) external payable returns (uint256 outputAmount) {
        require(msg.sender == AGGREGATOR, "router only");
        uint256 amount = IERC20(asset).balanceOf(address(this));
        IERC20(asset).forceApprove(V3_ROUTER, amount);
        outputAmount = IV3Router(V3_ROUTER)
            .exactInputSingle(
                IV3Router.ExactInputSingleParams(asset, USDC, fee, AGGREGATOR, block.timestamp, amount, 1, 0)
            );
        IERC20(asset).forceApprove(V3_ROUTER, 0);
    }
}

contract RoutedConversionForkTest is Test {
    using SafeERC20 for IERC20;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    uint256 internal constant ETH_AMOUNT = 0.01 ether;
    uint256 internal constant USDT_AMOUNT = 1e6;
    address internal constant V3_FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    address internal constant V3_QUOTER = 0x61fFE014bA17989E743c5F6cB21bF9697530B21e;
    FoundationGrantTreasury internal treasury;
    event RouteSettled(uint256 indexed contributionId, RoutedConversion.Backend indexed backend, bool usedFallback);

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        vm.skip(bytes(rpc).length == 0);
        vm.createSelectFork(rpc, vm.envOr("MAINNET_FORK_BLOCK", uint256(26341493)));
        FoundationGrantTreasury.ConversionConfig memory config;
        config.safeguards = AssetConversion.Safeguards(1e16, 5e16, 1e17, 1800, 120, 3600, 4000000, 1);
        config.integration = RoutedConversion.Integration(
            0x111111125421cA6dc452d289314280a0f8842A65,
            0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af,
            address(0),
            address(0),
            address(0),
            V3_QUOTER,
            V3_FACTORY
        );
        config.operators = new address[](0);
        config.permissions = new FoundationGrantTreasury.InitialRoutingPermission[](0);
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(new FoundationGrantTreasury()),
            abi.encodeCall(FoundationGrantTreasury.initialize, (address(this), USDC, WETH, config))
        );
        treasury = FoundationGrantTreasury(address(proxy));
        treasury.setAssetAllowed(WETH, true);
        treasury.setAssetAllowed(USDT, true);
    }

    function testFork_AutomaticETH_UniswapV3() public {
        _assertAutomatic(WETH, ETH_AMOUNT, _v3(WETH, 500));
    }

    function testFork_AutomaticERC20_UniswapV3() public {
        _assertAutomatic(USDT, USDT_AMOUNT, _v3(USDT, 100));
    }

    function testFork_AutomaticHalfThenAttemptConversionRemainder() public {
        _assertAutomaticThenAttemptConversion(USDT_AMOUNT, USDT_AMOUNT / 2);
    }

    function testFuzz_ForkAutomaticPortionThenAttemptConversionRemainder(uint256 _amount, uint256 _intakeBps) public {
        uint256 amount = bound(_amount, 1e6, 100e6);
        uint256 intakeBps = bound(_intakeBps, 100, 9900);
        _assertAutomaticThenAttemptConversion(amount, amount * intakeBps / 10_000);
    }

    function _assertAutomaticThenAttemptConversion(uint256 _amount, uint256 _intakePortion) private {
        address donor = makeAddr("fork donor");
        uint256 remainder = _amount - _intakePortion;
        treasury.setConversionPaused(false);
        RoutedConversion.Plan memory intakePlan = _plan(0, _intakePortion, _v3(USDT, 100));
        FoundationGrantTreasury.IntakeQuote memory quote = _signIntake(donor, USDT, _amount, intakePlan);
        deal(USDT, donor, _amount);
        vm.prank(donor);
        IERC20(USDT).forceApprove(address(treasury), _amount);

        vm.expectEmit(true, true, false, true, address(treasury));
        emit RouteSettled(1, RoutedConversion.Backend.UniswapV3, false);
        vm.prank(donor);
        (uint256 id, bool converted) = treasury.contribute(USDT, _amount, quote);
        assertTrue(converted);
        assertEq(id, 1);

        uint256 firstProceeds = treasury.availableUSDC();
        assertGt(firstProceeds, 0);
        assertEq(firstProceeds, IERC20(USDC).balanceOf(address(treasury)));
        assertEq(treasury.pendingBalances(USDT), remainder);
        assertEq(IERC20(USDT).balanceOf(address(treasury)), remainder);
        _assertPartialRecord(id, _amount, remainder, firstProceeds, FoundationGrantTreasury.Status.Pending);

        vm.expectEmit(true, true, false, true, address(treasury));
        emit RouteSettled(id, RoutedConversion.Backend.UniswapV3, false);
        assertTrue(treasury.attemptRoutedConversion(_plan(id, remainder, _v3(USDT, 100))));

        uint256 totalProceeds = treasury.availableUSDC();
        assertGt(totalProceeds, firstProceeds);
        assertEq(totalProceeds, IERC20(USDC).balanceOf(address(treasury)));
        assertEq(treasury.pendingBalances(USDT), 0);
        assertEq(IERC20(USDT).balanceOf(address(treasury)), 0);
        assertEq(treasury.contributionCount(), 1);
        assertEq(treasury.failedAttempts(id), 0);
        _assertPartialRecord(id, _amount, 0, totalProceeds, FoundationGrantTreasury.Status.Converted);
    }

    function _assertPartialRecord(
        uint256 _id,
        uint256 _expectedAmount,
        uint256 _expectedRemaining,
        uint256 _expectedProceeds,
        FoundationGrantTreasury.Status _expectedStatus
    ) private view {
        (,,, uint256 amount,, uint256 remaining, uint256 cumulative,, FoundationGrantTreasury.Status status) =
            treasury.contributions(_id);
        assertEq(amount, _expectedAmount);
        assertEq(remaining, _expectedRemaining);
        assertEq(cumulative, _expectedProceeds);
        assertEq(uint256(status), uint256(_expectedStatus));
    }

    function _assertAutomatic(address _asset, uint256 _amount, RoutedConversion.Route memory _route) private {
        address donor = makeAddr("fork donor");
        treasury.setConversionPaused(false);
        FoundationGrantTreasury.IntakeQuote memory quote =
            _signIntake(donor, _asset, _amount, _plan(0, _amount, _route));
        bool nativeETH = _asset == WETH;
        if (nativeETH) {
            vm.deal(donor, _amount);
        } else {
            deal(_asset, donor, _amount);
            vm.prank(donor);
            IERC20(_asset).forceApprove(address(treasury), _amount);
        }

        vm.expectEmit(true, true, false, true, address(treasury));
        emit RouteSettled(1, _route.backend, false);
        vm.prank(donor);
        (uint256 id, bool converted) =
            nativeETH ? treasury.contributeETH{value: _amount}(quote) : treasury.contribute(_asset, _amount, quote);

        assertTrue(converted, "expected settlement during intake");
        assertEq(id, 1);
        assertEq(treasury.pendingBalances(_asset), 0);
        assertEq(IERC20(_asset).balanceOf(address(treasury)), 0);
        assertEq(treasury.failedAttempts(id), 0);
        assertGt(treasury.availableUSDC(), 0);
        assertEq(treasury.availableUSDC(), IERC20(USDC).balanceOf(address(treasury)));
        (, address contributor, address asset, uint256 amount,, uint256 remaining, uint256 settled,,) =
            treasury.contributions(id);
        assertEq(contributor, donor);
        assertEq(asset, _asset);
        assertEq(amount, _amount);
        assertEq(remaining, 0);
        assertEq(settled, treasury.availableUSDC());
    }

    function _signIntake(address _donor, address _asset, uint256 _amount, RoutedConversion.Plan memory _intakePlan)
        private
        returns (FoundationGrantTreasury.IntakeQuote memory quote)
    {
        (address signer, uint256 key) = makeAddrAndKey("fork conversion operator");
        treasury.setConversionOperator(signer, true);
        quote.signer = signer;
        quote.salt = keccak256("fork intake");
        quote.plan = _intakePlan;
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

    function _plan(uint256 _id, uint256 _amount, RoutedConversion.Route memory _route)
        private
        view
        returns (RoutedConversion.Plan memory)
    {
        return RoutedConversion.Plan(
            _id,
            _amount,
            block.timestamp + 60,
            1,
            _route,
            RoutedConversion.Route(RoutedConversion.Backend.None, bytes(""))
        );
    }

    function _v3(address asset, uint24 fee) private pure returns (RoutedConversion.Route memory) {
        RoutedConversion.Path memory path;
        path.tokens = new address[](2);
        path.tokens[0] = asset;
        path.tokens[1] = USDC;
        path.fees = new uint24[](1);
        path.fees[0] = fee;
        return RoutedConversion.Route(RoutedConversion.Backend.UniswapV3, abi.encode(path));
    }

    function testFork_RealOneInchGenericSwapWithReviewedTestExecutor() public {
        RoutedConversion.Route memory route = _oneInch(WETH, 500, ETH_AMOUNT);
        vm.deal(address(this), 1 ether);
        (uint256 id,) = treasury.contributeETH{value: ETH_AMOUNT}(emptyIntakeQuote());
        treasury.setConversionPaused(false);
        assertTrue(treasury.attemptRoutedConversion(_plan(id, ETH_AMOUNT, route)));
        assertEq(IERC20(WETH).allowance(address(treasury), 0x111111125421cA6dc452d289314280a0f8842A65), 0);
        assertEq(treasury.availableUSDC(), IERC20(USDC).balanceOf(address(treasury)));
    }

    function testFork_AutomaticETH_OneInch() public {
        _assertAutomatic(WETH, ETH_AMOUNT, _oneInch(WETH, 500, ETH_AMOUNT));
    }

    function testFork_AutomaticERC20_OneInch() public {
        _assertAutomatic(USDT, USDT_AMOUNT, _oneInch(USDT, 100, USDT_AMOUNT));
    }

    function _oneInch(address _asset, uint24 _fee, uint256 _amount) private returns (RoutedConversion.Route memory) {
        ForkAggregationExecutor executor = new ForkAggregationExecutor(_asset, _fee);
        (uint256 quotedOut,,,) =
            IQuoteSingle(V3_QUOTER).quoteExactInputSingle(IQuoteSingle.Params(_asset, USDC, _amount, _fee, 0));
        bytes memory data = abi.encodeCall(
            IOneInchRouter.swap,
            (
                address(executor),
                IOneInchRouter.SwapDescription(
                    _asset, USDC, address(executor), address(treasury), _amount, quotedOut * 99 / 100, 0
                ),
                bytes("")
            )
        );
        return RoutedConversion.Route(RoutedConversion.Backend.OneInch, data);
    }
}

interface IQuoteSingle {
    struct Params {
        address input;
        address output;
        uint256 amount;
        uint24 fee;
        uint160 limit;
    }
    function quoteExactInputSingle(Params calldata) external returns (uint256, uint160, uint32, uint256);
}
