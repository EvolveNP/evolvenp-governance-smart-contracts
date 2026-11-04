// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {AssetConversion} from "../src/libraries/AssetConversion.sol";
import {IV3Factory} from "../src/interfaces/IUniswapV3.sol";
import {IERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

/// @dev Optional real-contract integration test. No transactions are broadcast.
contract AssetConversionForkTest is Test {
    function testFork_WETHToUSDCThroughRealV3Contracts() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        vm.skip(bytes(rpc).length == 0);
        vm.createSelectFork(rpc, vm.envOr("MAINNET_FORK_BLOCK", uint256(21_000_000)));
        address usdc = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
        address weth = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
        address router = 0xE592427A0AEce92De3Edee1F18E0157C05861564;
        address quoter = 0x61fFE014bA17989E743c5F6cB21bF9697530B21e;
        address factory = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
        address pool = IV3Factory(factory).getPool(weth, usdc, 500);
        FoundationGrantTreasury treasury = new FoundationGrantTreasury(address(this), usdc, weth);
        treasury.setAssetAllowed(weth, true);
        treasury.setConversionIntegration(AssetConversion.Integration(router, quoter, factory));
        // Integration-test settings, not approved production limits.
        treasury.setSafeguards(AssetConversion.Safeguards(1e16, 5e16, 2e17, 1800, 120, 3600, 2000000, 1));
        treasury.setConversionPool(weth, pool, true);
        treasury.setConversionPaused(false);
        address donor = makeAddr("forkDonor");
        vm.deal(donor, 1 ether);
        vm.prank(donor);
        uint256 id = treasury.contributeETH{value: 0.01 ether}();
        assertTrue(treasury.attemptConversion(id, pool, 0.01 ether, block.timestamp + 60));
        uint256 proceeds = IERC20(usdc).balanceOf(address(treasury));
        assertGt(proceeds, 0);
        assertEq(treasury.availableUSDC(), proceeds);
        assertEq(treasury.pendingBalances(weth), 0);
        assertEq(IERC20(weth).balanceOf(address(treasury)), 0);
        assertEq(IERC20(weth).allowance(address(treasury), router), 0);
        assertEq(IERC20(usdc).allowance(address(treasury), router), 0);
        (,,,,, uint256 remaining, uint256 cumulative,, FoundationGrantTreasury.Status status) =
            treasury.contributions(id);
        assertEq(remaining, 0);
        assertEq(cumulative, proceeds);
        assertEq(uint256(status), uint256(FoundationGrantTreasury.Status.Converted));
    }
}
