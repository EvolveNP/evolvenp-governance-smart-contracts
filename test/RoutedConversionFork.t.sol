// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {AssetConversion} from "../src/libraries/AssetConversion.sol";
import {PriceReference} from "../src/libraries/PriceReference.sol";
import {RoutedConversion} from "../src/libraries/RoutedConversion.sol";
import {IV3Router} from "../src/interfaces/IUniswapV3.sol";
import {IOneInchRouter, IV4StateView} from "../src/interfaces/IRouting.sol";
import {IERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";

/// @dev Test-only executor: validates the real V6 generic-swap ABI without requiring a commercial API key.
contract ForkAggregationExecutor {
    using SafeERC20 for IERC20;
    address internal constant AGGREGATOR = 0x111111125421cA6dc452d289314280a0f8842A65;
    address internal constant V3_ROUTER = 0xE592427A0AEce92De3Edee1F18E0157C05861564;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    function execute(address) external payable returns (uint256 outputAmount) {
        require(msg.sender == AGGREGATOR, "router only");
        uint256 amount = IERC20(WETH).balanceOf(address(this));
        IERC20(WETH).forceApprove(V3_ROUTER, amount);
        outputAmount = IV3Router(V3_ROUTER)
            .exactInputSingle(
                IV3Router.ExactInputSingleParams(WETH, USDC, 500, AGGREGATOR, block.timestamp, amount, 1, 0)
            );
        IERC20(WETH).forceApprove(V3_ROUTER, 0);
    }
}

contract RoutedConversionForkTest is Test {
    using SafeERC20 for IERC20;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address internal constant STATE_VIEW = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
    FoundationGrantTreasury internal treasury;

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        vm.skip(bytes(rpc).length == 0);
        vm.createSelectFork(rpc, vm.envOr("MAINNET_FORK_BLOCK", uint256(26341493)));
        treasury = new FoundationGrantTreasury(address(this), USDC, WETH);
        treasury.setConversionIntegration(
            AssetConversion.Integration(
                0xE592427A0AEce92De3Edee1F18E0157C05861564,
                0x61fFE014bA17989E743c5F6cB21bF9697530B21e,
                0x1F98431c8aD98523631AE4a59f267346ea31F984
            )
        );
        treasury.setSafeguards(AssetConversion.Safeguards(1e16, 5e16, 1e17, 1800, 120, 3600, 4000000, 1));
        treasury.setRoutingIntegration(
            RoutedConversion.Integration(
                0x111111125421cA6dc452d289314280a0f8842A65,
                0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af,
                0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f,
                STATE_VIEW,
                0x99bd42B2B22e531f283b7F8a86dFf631EB16A9D1
            )
        );
        treasury.setAssetAllowed(WETH, true);
        treasury.setAssetAllowed(USDT, true);
        _reference(WETH, 500);
        _reference(USDT, 100);
    }

    function testFork_RoutedV2AndV3UseRealUniversalRouter() public {
        treasury.setConversionPaused(false);
        for (uint256 index; index < 2; ++index) {
            vm.deal(address(this), 1 ether);
            uint256 id = treasury.contributeETH{value: 0.01 ether}();
            RoutedConversion.Backend backend =
                index == 0 ? RoutedConversion.Backend.UniswapV2 : RoutedConversion.Backend.UniswapV3;
            RoutedConversion.Route memory route = _native(backend, WETH, index == 0 ? uint24(0) : uint24(500), 0);
            assertTrue(treasury.attemptRoutedConversion(_plan(id, 0.01 ether, route)));
        }
        assertEq(treasury.pendingBalances(WETH), 0);
        assertGt(treasury.availableUSDC(), 0);
    }

    function testFork_RoutedV4StablecoinUsesRealQuoterAndSettlementActions() public {
        uint24[4] memory fees = [uint24(100), uint24(500), uint24(3000), uint24(10000)];
        int24[4] memory spacings = [int24(1), int24(10), int24(60), int24(200)];
        uint256 selected = type(uint256).max;
        for (uint256 index; index < fees.length; ++index) {
            bytes32 id = keccak256(abi.encode(USDC, USDT, fees[index], spacings[index], address(0)));
            (uint160 price,,,) = IV4StateView(STATE_VIEW).getSlot0(id);
            if (selected == type(uint256).max && price > 0 && IV4StateView(STATE_VIEW).getLiquidity(id) > 1) {
                selected = index;
            }
        }
        assertLt(selected, fees.length, "No eligible hookless USDC/USDT fixture pool");
        treasury.setConversionPaused(false);
        deal(USDT, address(this), 100e6);
        IERC20(USDT).forceApprove(address(treasury), 10e6);
        uint256 ticket = treasury.contribute(USDT, 10e6);
        assertTrue(
            treasury.attemptRoutedConversion(
                _plan(
                    ticket, 10e6, _native(RoutedConversion.Backend.UniswapV4, USDT, fees[selected], spacings[selected])
                )
            )
        );
        assertEq(treasury.pendingBalances(USDT), 0);
        assertGt(treasury.availableUSDC(), 0);
    }

    function testFork_RealOneInchGenericSwapWithReviewedTestExecutor() public {
        ForkAggregationExecutor executor = new ForkAggregationExecutor();
        treasury.setRoutingPermission(RoutedConversion.Permission.OneInchExecutor, address(executor), true);
        treasury.setConversionPaused(false);
        vm.deal(address(this), 1 ether);
        uint256 id = treasury.contributeETH{value: 0.01 ether}();
        bytes memory data = abi.encodeCall(
            IOneInchRouter.swap,
            (
                address(executor),
                IOneInchRouter.SwapDescription(WETH, USDC, address(executor), address(treasury), 0.01 ether, 1e6, 0),
                bytes("")
            )
        );
        // The calldata must carry at least the independently enforced TWAP floor, obtained from a conservative live quote.
        (uint256 quote,,,) = IQuoteSingle(0x61fFE014bA17989E743c5F6cB21bF9697530B21e)
            .quoteExactInputSingle(IQuoteSingle.Params(WETH, USDC, 0.01 ether, 500, 0));
        data = abi.encodeCall(
            IOneInchRouter.swap,
            (
                address(executor),
                IOneInchRouter.SwapDescription(
                    WETH, USDC, address(executor), address(treasury), 0.01 ether, quote * 99 / 100, 0
                ),
                bytes("")
            )
        );
        assertTrue(
            treasury.attemptRoutedConversion(
                _plan(id, 0.01 ether, RoutedConversion.Route(RoutedConversion.Backend.OneInch, data))
            )
        );
        assertEq(IERC20(WETH).allowance(address(treasury), 0x111111125421cA6dc452d289314280a0f8842A65), 0);
        assertEq(treasury.availableUSDC(), IERC20(USDC).balanceOf(address(treasury)));
    }

    function _reference(address _asset, uint24 _fee) private {
        PriceReference.Path memory path;
        path.tokens = new address[](2);
        path.tokens[0] = _asset;
        path.tokens[1] = USDC;
        path.fees = new uint24[](1);
        path.fees[0] = _fee;
        treasury.setPriceReference(_asset, path);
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
