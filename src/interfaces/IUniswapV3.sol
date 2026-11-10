// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

/// @dev Minimal ABI for the original V3 SwapRouter (not SwapRouter02/UniversalRouter).
interface IV3Router {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }
    /// @notice Returns the V3 factory associated with this exchange endpoint.
    /// @return Address of the factory used to resolve V3 pools.
    function factory() external view returns (address);
    /// @notice Swaps an exact input amount through one V3 pool.
    /// @dev Uses the original SwapRouter ABI including deadline; incompatible router ABIs are unsupported.
    /// @param params Input/output tokens, fee, recipient, deadline, amount, minimum output, and price limit.
    /// @return amountOut Output amount delivered by the swap, in output-token base units.
    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

interface IV3Quoter {
    struct QuoteExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint24 fee;
        uint160 sqrtPriceLimitX96;
    }
    /// @notice Returns the V3 factory associated with this exchange endpoint.
    /// @return Address of the factory used to resolve V3 pools.
    function factory() external view returns (address);
    /// @notice Simulates an exact-input swap through one V3 pool without settling the trade.
    /// @dev Intentionally non-view: QuoterV2 obtains its quote through reverted pool-swap simulation.
    /// @param params Token pair, input amount, fee tier, and optional sqrt price limit.
    /// @return amountOut Simulated output amount in output-token base units.
    /// @return sqrtPriceX96After Simulated post-swap sqrt price encoded as Q64.96.
    /// @return initializedTicksCrossed Number of initialized ticks crossed by the simulated swap.
    /// @return gasEstimate Estimated gas consumed by the simulated pool swap.
    function quoteExactInputSingle(QuoteExactInputSingleParams calldata params)
        external
        returns (uint256 amountOut, uint160 sqrtPriceX96After, uint32 initializedTicksCrossed, uint256 gasEstimate);
}

interface IV3Factory {
    /// @notice Looks up the registered V3 pool for a token pair and fee tier.
    /// @param tokenA Address of either token in the pair; ordering does not matter.
    /// @param tokenB Address of the other token in the pair.
    /// @param fee Fee tier in Uniswap fee units, where 500 represents 0.05%.
    /// @return Registered pool address, or address zero when no matching pool exists.
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

interface IV3Pool {
    /// @notice Returns the pool's lower-address token.
    /// @return ERC-20 address sorted before token1.
    function token0() external view returns (address);
    /// @notice Returns the pool's higher-address token.
    /// @return ERC-20 address sorted after token0.
    function token1() external view returns (address);
    /// @notice Returns the pool's swap fee in Uniswap fee units.
    /// @return Fee in hundredths of a basis point; this is not an 18-decimal safeguard percentage.
    function fee() external view returns (uint24);
    /// @notice Returns the liquidity currently active at the pool's price.
    /// @dev This is V3 liquidity, not total token balances or USD pool value.
    /// @return Current in-range liquidity in V3 liquidity units.
    function liquidity() external view returns (uint128);
    /// @notice Returns the pool's current price, tick, oracle metadata, and lock state.
    /// @return Current sqrt price encoded as Q64.96.
    /// @return Current tick.
    /// @return Index of the latest stored oracle observation.
    /// @return Current observation buffer cardinality.
    /// @return Target observation buffer cardinality.
    /// @return Encoded protocol fee configuration.
    /// @return True when the pool is unlocked.
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
    /// @notice Returns historical oracle cumulatives for each requested lookback.
    /// @dev Insufficient observation history reverts; cumulative values can wrap at their fixed widths.
    /// @param secondsAgos Lookbacks in seconds from now; zero requests the current cumulative values.
    /// @return Tick cumulative values corresponding to each requested lookback.
    /// @return Seconds-per-liquidity cumulative values encoded as Q128 corresponding to each lookback.
    function observe(uint32[] calldata secondsAgos) external view returns (int56[] memory, uint160[] memory);
}
