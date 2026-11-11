// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

interface IOneInchRouter {
    struct SwapDescription {
        address srcToken;
        address dstToken;
        address srcReceiver;
        address dstReceiver;
        uint256 amount;
        uint256 minReturnAmount;
        uint256 flags;
    }
    /// @notice Executes a full-fill aggregation swap using a reviewed executor program.
    /// @param _executor Aggregation executor supplied in the swap calldata.
    /// @param _description Bound token, amount, receiver and minimum-return parameters.
    /// @param _data Executor-specific route program.
    /// @return returnAmount Output reported by the router.
    /// @return spentAmount Input reported spent by the router.
    function swap(address _executor, SwapDescription calldata _description, bytes calldata _data)
        external
        payable
        returns (uint256 returnAmount, uint256 spentAmount);
}

interface IUniversalRouter {
    /// @notice Executes treasury-constructed commands before a bounded deadline.
    /// @param _commands Supported swap command bytes; no caller-supplied commands are forwarded.
    /// @param _inputs Structured command payloads.
    /// @param _deadline Latest execution timestamp.
    function execute(bytes calldata _commands, bytes[] calldata _inputs, uint256 _deadline) external payable;
    /// @notice Returns the V4 manager attached to this router.
    /// @return Canonical PoolManager address.
    function poolManager() external view returns (address);
}

interface IV2Factory {
    /// @notice Resolves a canonical V2 pair for two token addresses.
    /// @param _first First token.
    /// @param _second Second token.
    /// @return Pair address or zero.
    function getPair(address _first, address _second) external view returns (address);
}

interface IV2Pair {
    /// @notice Returns sorted token zero.
    /// @return Lower-address token.
    function token0() external view returns (address);
    /// @notice Returns sorted token one.
    /// @return Higher-address token.
    function token1() external view returns (address);
    /// @notice Reads constant-product reserves.
    /// @return Reserve of token zero.
    /// @return Reserve of token one.
    /// @return Last reserve update timestamp.
    function getReserves() external view returns (uint112, uint112, uint32);
}

interface IV3PathQuoter {
    /// @notice Simulates a full V3 path using QuoterV2.
    /// @param _path Packed tokens and fees.
    /// @param _amountIn Exact input amount.
    /// @return Output amount.
    /// @return Post-swap sqrt prices.
    /// @return Initialized ticks crossed per pool.
    /// @return Estimated gas.
    function quoteExactInput(bytes calldata _path, uint256 _amountIn)
        external
        returns (uint256, uint160[] memory, uint32[] memory, uint256);
}

interface IV4StateView {
    /// @notice Returns the manager read by this lens or quoter.
    /// @return PoolManager address.
    function poolManager() external view returns (address);
    /// @notice Returns current V4 pool price/state.
    /// @param _poolId Hash of the canonical pool key.
    /// @return Sqrt price in Q64.96.
    /// @return Current tick.
    /// @return Protocol fee.
    /// @return Liquidity-provider fee.
    function getSlot0(bytes32 _poolId) external view returns (uint160, int24, uint24, uint24);
    /// @notice Returns active V4 pool liquidity.
    /// @param _poolId Hash of the canonical pool key.
    /// @return In-range liquidity units.
    function getLiquidity(bytes32 _poolId) external view returns (uint128);
}

/// @dev ABI pinned to Universal Router 2.0.0's V4 exact-input parameters, without newer minHopPrice fields.
interface IV4Routing {
    struct PathKey {
        address intermediateCurrency;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
        bytes hookData;
    }

    struct ExactInputParams {
        address currencyIn;
        PathKey[] path;
        uint128 amountIn;
        uint128 amountOutMinimum;
    }

    struct QuoteExactParams {
        address exactCurrency;
        PathKey[] path;
        uint128 exactAmount;
    }
    /// @notice Simulates a V4 exact-input path.
    /// @param _params Input currency, path, and exact portion.
    /// @return Output quote.
    /// @return Estimated gas.
    function quoteExactInput(QuoteExactParams calldata _params) external returns (uint256, uint256);
}
