// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {emptyIntakeQuote} from "./TreasuryInitialization.sol";
import {Test} from "forge-std/Test.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {AssetConversion} from "../src/libraries/AssetConversion.sol";
import {RoutedConversion} from "../src/libraries/RoutedConversion.sol";
import {IV3Factory, IV3Pool, IV3Router} from "../src/interfaces/IUniswapV3.sol";
import {IOneInchRouter, IV4StateView} from "../src/interfaces/IRouting.sol";
import {IERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";

/// @dev Test-only executor: validates the real V6 generic-swap ABI without requiring a commercial API key.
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
    address internal constant STATE_VIEW = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
    address internal constant V3_FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    address internal constant V3_QUOTER = 0x61fFE014bA17989E743c5F6cB21bF9697530B21e;
    uint256 internal constant ETH_AMOUNT = 0.01 ether;
    uint256 internal constant USDT_AMOUNT = 1e6;
    uint24 internal constant FIXTURE_V4_FEE = 1234;
    int24 internal constant FIXTURE_V4_SPACING = 1000;

    event RouteSettled(uint256 indexed contributionId, RoutedConversion.Backend indexed backend, bool usedFallback);

    FoundationGrantTreasury internal treasury;

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        vm.skip(bytes(rpc).length == 0);
        vm.createSelectFork(rpc, vm.envOr("MAINNET_FORK_BLOCK", uint256(26341493)));
        FoundationGrantTreasury.ConversionConfig memory config;
        config.safeguards = AssetConversion.Safeguards(1e16, 5e16, 1e17, 1800, 120, 3600, 4000000, 1);
        config.integration = RoutedConversion.Integration(
            0x111111125421cA6dc452d289314280a0f8842A65,
            0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af,
            0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f,
            STATE_VIEW,
            0x99bd42B2B22e531f283b7F8a86dFf631EB16A9D1,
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

    function testFork_RoutedV2AndV3UseRealUniversalRouter() public {
        treasury.setConversionPaused(false);
        for (uint256 index; index < 2; ++index) {
            vm.deal(address(this), 1 ether);
            (uint256 id,) = treasury.contributeETH{value: 0.01 ether}(emptyIntakeQuote());
            RoutedConversion.Backend backend =
                index == 0 ? RoutedConversion.Backend.UniswapV2 : RoutedConversion.Backend.UniswapV3;
            RoutedConversion.Route memory route = _native(backend, WETH, index == 0 ? uint24(0) : uint24(500), 0);
            assertTrue(treasury.attemptRoutedConversion(_plan(id, 0.01 ether, route)));
        }
        assertEq(treasury.pendingBalances(WETH), 0);
        assertGt(treasury.availableUSDC(), 0);
    }

    function testFork_RoutedV4StablecoinUsesRealQuoterAndSettlementActions() public {
        RoutedConversion.Route memory route = _liveV4StablecoinRoute();
        deal(USDT, address(this), 100e6);
        IERC20(USDT).forceApprove(address(treasury), 10e6);
        (uint256 ticket,) = treasury.contribute(USDT, 10e6, emptyIntakeQuote());
        treasury.setConversionPaused(false);
        assertTrue(treasury.attemptRoutedConversion(_plan(ticket, 10e6, route)));
        assertEq(treasury.pendingBalances(USDT), 0);
        assertGt(treasury.availableUSDC(), 0);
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

    function testFork_AutomaticETH_UniswapV2() public {
        _assertAutomatic(WETH, ETH_AMOUNT, _native(RoutedConversion.Backend.UniswapV2, WETH, 0, 0));
    }

    function testFork_AutomaticETH_UniswapV3() public {
        _assertAutomatic(WETH, ETH_AMOUNT, _native(RoutedConversion.Backend.UniswapV3, WETH, 500, 0));
    }

    function testFork_AutomaticETH_UniswapV4() public {
        _seedWrappedEthV4Pool();
        _assertAutomatic(
            WETH, ETH_AMOUNT, _native(RoutedConversion.Backend.UniswapV4, WETH, FIXTURE_V4_FEE, FIXTURE_V4_SPACING)
        );
    }

    function testFork_AutomaticETH_OneInch() public {
        _assertAutomatic(WETH, ETH_AMOUNT, _oneInch(WETH, 500, ETH_AMOUNT));
    }

    function testFork_AutomaticERC20_UniswapV2() public {
        _assertAutomatic(USDT, USDT_AMOUNT, _native(RoutedConversion.Backend.UniswapV2, USDT, 0, 0));
    }

    function testFork_AutomaticERC20_UniswapV3() public {
        _assertAutomatic(USDT, USDT_AMOUNT, _native(RoutedConversion.Backend.UniswapV3, USDT, 100, 0));
    }

    function testFork_AutomaticERC20_UniswapV4() public {
        _assertAutomatic(USDT, USDT_AMOUNT, _liveV4StablecoinRoute());
    }

    function testFork_AutomaticERC20_OneInch() public {
        _assertAutomatic(USDT, USDT_AMOUNT, _oneInch(USDT, 100, USDT_AMOUNT));
    }

    function testFork_AutomaticHalfThenAttemptConversionRemainder() public {
        _assertAutomaticThenAttemptConversion(USDT_AMOUNT, USDT_AMOUNT / 2);
    }

    /// forge-config: default.fuzz.runs = 32
    function testFuzz_ForkAutomaticPortionThenAttemptConversionRemainder(uint256 _amount, uint256 _intakeBps) public {
        uint256 amount = bound(_amount, 1e6, 100e6);
        uint256 intakeBps = bound(_intakeBps, 100, 9900);
        _assertAutomaticThenAttemptConversion(amount, amount * intakeBps / 10_000);
    }

    function _assertAutomaticThenAttemptConversion(uint256 _amount, uint256 _intakePortion) private {
        address donor = makeAddr("fork donor");
        uint256 remainder = _amount - _intakePortion;
        treasury.setConversionPaused(false);
        RoutedConversion.Plan memory intakePlan =
            _plan(0, _intakePortion, _native(RoutedConversion.Backend.UniswapV3, USDT, 100, 0));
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
        emit RouteSettled(id, RoutedConversion.Backend.UniswapV2, false);
        assertTrue(
            treasury.attemptRoutedConversion(
                _plan(id, remainder, _native(RoutedConversion.Backend.UniswapV2, USDT, 0, 0))
            )
        );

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

    function _liveV4StablecoinRoute() private view returns (RoutedConversion.Route memory) {
        uint24[4] memory fees = [uint24(100), 500, 3000, 10000];
        int24[4] memory spacings = [int24(1), 10, 60, 200];
        for (uint256 index; index < fees.length; ++index) {
            bytes32 id = keccak256(abi.encode(USDC, USDT, fees[index], spacings[index], address(0)));
            (uint160 price,,,) = IV4StateView(STATE_VIEW).getSlot0(id);
            if (price > 0 && IV4StateView(STATE_VIEW).getLiquidity(id) > 1) {
                return _native(RoutedConversion.Backend.UniswapV4, USDT, fees[index], spacings[index]);
            }
        }
        revert("No eligible hookless USDC/USDT fixture pool");
    }

    function _seedWrappedEthV4Pool() private {
        IForkV4PoolManager manager = IForkV4PoolManager(IV4StateView(STATE_VIEW).poolManager());
        IForkV4PoolManager.PoolKey memory key =
            IForkV4PoolManager.PoolKey(USDC, WETH, FIXTURE_V4_FEE, FIXTURE_V4_SPACING, address(0));
        bytes32 id = keccak256(abi.encode(key));
        (uint160 v4Price,,,) = IV4StateView(STATE_VIEW).getSlot0(id);
        if (v4Price == 0) {
            address v3Pool = IV3Factory(V3_FACTORY).getPool(USDC, WETH, 500);
            (uint160 price,,,,,,) = IV3Pool(v3Pool).slot0();
            manager.initialize(key, price);
        }
        deal(USDC, address(this), 1_000_000e6);
        deal(WETH, address(this), 100 ether);
        manager.unlock(abi.encode(key));
    }

    function unlockCallback(bytes calldata _data) external returns (bytes memory) {
        IForkV4PoolManager manager = IForkV4PoolManager(IV4StateView(STATE_VIEW).poolManager());
        require(msg.sender == address(manager), "pool manager only");
        IForkV4PoolManager.PoolKey memory key = abi.decode(_data, (IForkV4PoolManager.PoolKey));
        (int256 delta,) = manager.modifyLiquidity(
            key, IForkV4PoolManager.ModifyLiquidityParams(-800_000, 800_000, 1e15, bytes32(0)), ""
        );
        _settleLiquidityDebt(manager, key.currency0, int128(delta >> 128));
        _settleLiquidityDebt(manager, key.currency1, int128(delta));
        return "";
    }

    function _settleLiquidityDebt(IForkV4PoolManager _manager, address _token, int128 _delta) private {
        uint256 owed = uint256(-int256(_delta));
        _manager.sync(_token);
        IERC20(_token).safeTransfer(address(_manager), owed);
        assertEq(_manager.settle(), owed);
    }

    function _native(RoutedConversion.Backend _backend, address _asset, uint24 _fee, int24 _spacing)
        private
        pure
        returns (RoutedConversion.Route memory)
    {
        RoutedConversion.Path memory path;
        path.tokens = new address[](2);
        path.tokens[0] = _asset;
        path.tokens[1] = USDC;
        path.fees = new uint24[](_backend == RoutedConversion.Backend.UniswapV2 ? 0 : 1);
        if (path.fees.length > 0) path.fees[0] = _fee;
        if (_backend == RoutedConversion.Backend.UniswapV4) {
            path.tickSpacings = new int24[](1);
            path.tickSpacings[0] = _spacing;
            path.hooks = new address[](1);
            path.hookData = new bytes[](1);
        }
        return RoutedConversion.Route(_backend, abi.encode(path));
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

interface IForkV4PoolManager {
    struct PoolKey {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
    }

    struct ModifyLiquidityParams {
        int24 tickLower;
        int24 tickUpper;
        int256 liquidityDelta;
        bytes32 salt;
    }

    function initialize(PoolKey calldata key, uint160 sqrtPriceX96) external returns (int24);
    function unlock(bytes calldata data) external returns (bytes memory);
    function modifyLiquidity(PoolKey calldata key, ModifyLiquidityParams calldata params, bytes calldata hookData)
        external
        returns (int256 callerDelta, int256 feesAccrued);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
}
