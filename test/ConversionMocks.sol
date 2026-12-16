// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {IV3Quoter} from "../src/interfaces/IUniswapV3.sol";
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

    function setFee(uint24 value) external {
        fee = value;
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
        if (pool != address(0)) ConversionPool(pool).setFee(fee);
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
