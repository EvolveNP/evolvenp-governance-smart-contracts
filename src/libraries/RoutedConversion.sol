// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {IERC20} from "../../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {FullMath} from "../../lib/uniswap-math/FullMath.sol";
import {IV3Factory, IV3Pool} from "../interfaces/IUniswapV3.sol";
import {
    IOneInchRouter,
    IUniversalRouter,
    IV2Factory,
    IV2Pair,
    IV3PathQuoter,
    IV4StateView,
    IV4Routing
} from "../interfaces/IRouting.sol";
import {AssetConversion} from "./AssetConversion.sol";
import {PriceReference} from "./PriceReference.sol";
import {OneInchConversion} from "./OneInchConversion.sol";

/// @notice Typed 1inch and Uniswap V2/V3/V4 execution, with governance-pinned references and bounded paths.
library RoutedConversion {
    using SafeERC20 for IERC20;
    uint256 internal constant SCALE = 1e18;
    enum Backend {
        None,
        OneInch,
        UniswapV2,
        UniswapV3,
        UniswapV4
    }
    enum Permission {
        Intermediate,
        OneInchExecutor,
        V4Hook
    }

    struct Integration {
        address oneInchRouter;
        address universalRouter;
        address v2Factory;
        address v4StateView;
        address v4Quoter;
    }

    struct Policy {
        Integration integration;
        mapping(address => bytes32) endpointHashes;
        mapping(address => bool) intermediates;
        mapping(address => bytes32) executors;
        mapping(address => bytes32) hooks;
        mapping(address => PriceReference.Path) references;
    }

    struct Path {
        address[] tokens;
        uint24[] fees;
        int24[] tickSpacings;
        address[] hooks;
        bytes[] hookData;
    }

    struct NativeSwap {
        bytes commands;
        bytes[] inputs;
        uint256 minimum;
    }

    struct Route {
        Backend backend;
        bytes data;
    }

    struct Plan {
        uint256 contributionId;
        uint256 amountIn;
        uint256 deadline;
        uint256 minimumUSDC;
        Route primary;
        Route fallbackRoute;
    }
    error InvalidRoutingConfiguration();
    error EndpointChanged();
    error InvalidPath();
    error UnsupportedBackend();
    error InsufficientRouteLiquidity();
    error InvalidRouteQuote();
    error InvalidRoutedSettlement();

    /// @notice Installs reviewed endpoints and records runtime hashes; the caller must require a governance pause.
    /// @param _policy Treasury routing policy storage.
    /// @param _integration Reviewed router, factory and V4 lens/quoter addresses.
    function configure(Policy storage _policy, Integration calldata _integration) public {
        address[5] memory endpoints = [
            _integration.oneInchRouter,
            _integration.universalRouter,
            _integration.v2Factory,
            _integration.v4StateView,
            _integration.v4Quoter
        ];
        for (uint256 index; index < endpoints.length; ++index) {
            if (endpoints[index].code.length == 0) revert InvalidRoutingConfiguration();
            _policy.endpointHashes[endpoints[index]] = endpoints[index].codehash;
        }
        address manager = IUniversalRouter(_integration.universalRouter).poolManager();
        if (
            manager.code.length == 0 || IV4StateView(_integration.v4StateView).poolManager() != manager
                || IV4StateView(_integration.v4Quoter).poolManager() != manager
        ) revert InvalidRoutingConfiguration();
        _policy.integration = _integration;
    }

    /// @notice Grants or revokes an intermediate-token, executor, or hook permission.
    /// @param _policy Treasury policy.
    /// @param _kind Permission class.
    /// @param _target Token, executor, or hook address.
    /// @param _allowed Whether to allow it; revocation remains possible after code disappears.
    function setPermission(Policy storage _policy, Permission _kind, address _target, bool _allowed) public {
        if (_target == address(0) || (_allowed && _target.code.length == 0)) revert InvalidRoutingConfiguration();
        if (_kind == Permission.Intermediate) {
            _policy.intermediates[_target] = _allowed;
        } else if (_kind == Permission.OneInchExecutor) {
            _policy.executors[_target] = _allowed ? _target.codehash : bytes32(0);
        } else {
            _policy.hooks[_target] = _allowed ? _target.codehash : bytes32(0);
        }
    }

    /// @notice Installs a Foundation-selected reference path after endpoint/factory validation.
    /// @param _policy Treasury policy storage.
    /// @param _asset Expected input token.
    /// @param _usdc Fixed USDC output.
    /// @param _factory Canonical V3 factory.
    /// @param _path Bounded execution-independent reference path.
    function setReference(
        Policy storage _policy,
        address _asset,
        address _usdc,
        address _factory,
        PriceReference.Path calldata _path
    ) public {
        PriceReference.validate(_path, _factory, _asset, _usdc);
        _policy.references[_asset] = _path;
    }

    /// @notice Computes the common minimum independently of either execution candidate.
    /// @param _policy Fixed reference configuration.
    /// @param _request Input token, fixed USDC, and exact portion.
    /// @param _factory Canonical V3 reference factory.
    /// @param _limits Shared TWAP, liquidity, impact and deviation limits.
    /// @param _planMinimum Caller-specified minimum, which may only tighten oracle floors.
    /// @return minimum Shared floor that primary and fallback must both satisfy.
    function minimumOutput(
        Policy storage _policy,
        AssetConversion.Request memory _request,
        address _factory,
        AssetConversion.Safeguards memory _limits,
        uint256 _planMinimum
    ) public view returns (uint256 minimum) {
        PriceReference.Path memory path = _policy.references[_request.asset];
        PriceReference.validate(path, _factory, _request.asset, _request.usdc);
        uint256 referenceOut = PriceReference.quote(
            path, _factory, _request.amountIn, _limits.twapWindow, _limits.minLiquidity, _limits.maxDeviation
        );
        minimum = referenceOut - FullMath.mulDiv(referenceOut, _limits.maxDeviation, SCALE);
        uint256 impactFloor = referenceOut - FullMath.mulDiv(referenceOut, _limits.maxPriceImpact, SCALE);
        if (impactFloor > minimum) minimum = impactFloor;
        if (_planMinimum > minimum) minimum = _planMinimum;
    }

    /// @notice Validates input-bound routes before execution, without accepting arbitrary Universal Router commands.
    /// @param _policy Treasury policy.
    /// @param _route Backend-specific raw 1inch calldata or ABI-encoded Path.
    /// @param _asset Contribution input token.
    /// @param _usdc Fixed settlement token.
    /// @param _amount Exact selected input portion.
    /// @param _minimum Common minimum USDC floor.
    function validate(
        Policy storage _policy,
        Route calldata _route,
        address _asset,
        address _usdc,
        uint256 _amount,
        uint256 _minimum
    ) public view {
        if (_route.backend == Backend.None) revert UnsupportedBackend();
        if (_route.backend == Backend.OneInch) {
            _assertEndpoint(_policy, _policy.integration.oneInchRouter);
            OneInchConversion.validate(_route.data, _policy.executors, _asset, _usdc, _amount, _minimum);
        } else {
            _assertEndpoint(_policy, _policy.integration.universalRouter);
            if (_route.data.length > 8192) revert InvalidPath();
            Path memory path = abi.decode(_route.data, (Path));
            _validatePath(_policy, path, _route.backend, _asset, _usdc);
        }
    }

    /// @notice Executes one atomic route and verifies exact input consumption plus measured USDC proceeds.
    /// @param _policy Treasury policy storage.
    /// @param _route Validated candidate.
    /// @param _v3Integration V3 factory and QuoterV2 endpoints.
    /// @param _limits Shared 18-decimal percentages and liquidity limits.
    /// @param _request Input, USDC, amount and deadline.
    /// @param _minimum Independently determined output floor common to primary and fallback.
    /// @return proceeds Measured USDC increase, excluding pre-existing funds.
    function execute(
        Policy storage _policy,
        Route calldata _route,
        AssetConversion.Integration memory _v3Integration,
        AssetConversion.Safeguards memory _limits,
        AssetConversion.Request memory _request,
        uint256 _minimum
    ) public returns (uint256 proceeds) {
        if (_request.amountIn == 0 || _request.amountIn > type(uint128).max || _minimum == 0) {
            revert InvalidRouteQuote();
        }
        validate(_policy, _route, _request.asset, _request.usdc, _request.amountIn, _minimum);
        IERC20 input = IERC20(_request.asset);
        IERC20 output = IERC20(_request.usdc);
        uint256 inputBefore = input.balanceOf(address(this));
        uint256 outputBefore = output.balanceOf(address(this));
        if (_route.backend == Backend.OneInch) {
            _executeOneInch(_policy, _route.data, _request, _minimum, outputBefore);
        } else {
            _executeUniswap(_policy, _route, _v3Integration, _limits, _request, _minimum);
        }
        uint256 inputAfter = input.balanceOf(address(this));
        uint256 outputAfter = output.balanceOf(address(this));
        if (inputAfter > inputBefore || inputBefore - inputAfter != _request.amountIn || outputAfter < outputBefore) {
            revert InvalidRoutedSettlement();
        }
        proceeds = outputAfter - outputBefore;
        if (proceeds < _minimum) revert InvalidRoutedSettlement();
    }

    /// @dev Executes a full-fill, code-pinned aggregator call and checks router-reported settlement.
    /// @param _policy Executor and endpoint policy.
    /// @param _data Generic swap calldata.
    /// @param _request Input-bound amount and output.
    /// @param _minimum Common output floor.
    /// @param _outputBefore Pre-swap USDC balance.
    function _executeOneInch(
        Policy storage _policy,
        bytes calldata _data,
        AssetConversion.Request memory _request,
        uint256 _minimum,
        uint256 _outputBefore
    ) private {
        (address executor, IOneInchRouter.SwapDescription memory description, bytes memory program) = OneInchConversion.validate(
            _data, _policy.executors, _request.asset, _request.usdc, _request.amountIn, _minimum
        );
        address router = _policy.integration.oneInchRouter;
        IERC20(_request.asset).forceApprove(router, _request.amountIn);
        (uint256 reported, uint256 spent) = IOneInchRouter(router).swap(executor, description, program);
        IERC20(_request.asset).forceApprove(router, 0);
        uint256 outputAfter = IERC20(_request.usdc).balanceOf(address(this));
        if (spent != _request.amountIn || outputAfter < _outputBefore || outputAfter - _outputBefore != reported) {
            revert InvalidRoutedSettlement();
        }
    }

    /// @dev Builds one swap command, with canonical settlement actions for V4, and verifies no new input dust remains.
    /// @param _policy Governance policy.
    /// @param _route Candidate path and protocol.
    /// @param _v3Integration V3 factory and QuoterV2.
    /// @param _limits Shared limits.
    /// @param _request Input-bound conversion details.
    /// @param _minimum Common output floor.
    function _executeUniswap(
        Policy storage _policy,
        Route calldata _route,
        AssetConversion.Integration memory _v3Integration,
        AssetConversion.Safeguards memory _limits,
        AssetConversion.Request memory _request,
        uint256 _minimum
    ) private {
        uint256 outputBefore = IERC20(_request.usdc).balanceOf(address(this));
        NativeSwap memory swap = _buildSwap(_policy, _route, _v3Integration, _limits, _request, _minimum);
        address router = _policy.integration.universalRouter;
        IERC20 input = IERC20(_request.asset);
        uint256 routerBalance = input.balanceOf(router);
        input.safeTransfer(router, _request.amountIn);
        IUniversalRouter(router).execute(swap.commands, swap.inputs, _request.deadline);
        if (input.balanceOf(router) != routerBalance) revert InvalidRoutedSettlement();
        // Router minima are not trusted as the sole protection, including in tests with adversarial endpoints.
        uint256 outputAfter = IERC20(_request.usdc).balanceOf(address(this));
        if (outputAfter < outputBefore || outputAfter - outputBefore < swap.minimum) revert InvalidRoutedSettlement();
    }

    /// @dev Quotes a typed path and constructs only the supported Universal Router command/action sequence.
    /// @param _policy Endpoint policy.
    /// @param _route Candidate protocol and path.
    /// @param _v3Integration V3 factory and quoter.
    /// @param _limits Shared quote-slippage and liquidity limits.
    /// @param _request Input-bound amount and output.
    /// @param _minimum Common output floor.
    /// @return swap Canonical command payload and independently enforced minimum.
    function _buildSwap(
        Policy storage _policy,
        Route calldata _route,
        AssetConversion.Integration memory _v3Integration,
        AssetConversion.Safeguards memory _limits,
        AssetConversion.Request memory _request,
        uint256 _minimum
    ) private returns (NativeSwap memory swap) {
        Path memory path = abi.decode(_route.data, (Path));
        bytes memory packedPath;
        IV4Routing.PathKey[] memory v4Path;
        uint256 quote;
        if (_route.backend == Backend.UniswapV2) {
            _assertEndpoint(_policy, _policy.integration.v2Factory);
            quote = _v2Quote(path, _policy.integration.v2Factory, _request.amountIn, _limits.minLiquidity);
            swap.commands = hex"08";
        } else if (_route.backend == Backend.UniswapV3) {
            packedPath = _v3Path(path, _v3Integration.factory, _limits.minLiquidity);
            (quote,,,) = IV3PathQuoter(_v3Integration.quoter).quoteExactInput(packedPath, _request.amountIn);
            swap.commands = hex"00";
        } else {
            _assertEndpoint(_policy, _policy.integration.v4StateView);
            _assertEndpoint(_policy, _policy.integration.v4Quoter);
            v4Path = _v4Path(path, _policy.integration.v4StateView, _limits.minLiquidity);
            (quote,) = IV4Routing(_policy.integration.v4Quoter)
                .quoteExactInput(IV4Routing.QuoteExactParams(_request.asset, v4Path, uint128(_request.amountIn)));
            swap.commands = hex"10";
        }
        if (quote == 0) revert InvalidRouteQuote();
        swap.minimum = FullMath.mulDiv(quote, SCALE - _limits.slippage, SCALE);
        if (swap.minimum < _minimum) swap.minimum = _minimum;
        swap.inputs = new bytes[](1);
        if (_route.backend == Backend.UniswapV2) {
            swap.inputs[0] = abi.encode(address(this), _request.amountIn, swap.minimum, path.tokens, false);
        } else if (_route.backend == Backend.UniswapV3) {
            swap.inputs[0] = abi.encode(address(this), _request.amountIn, swap.minimum, packedPath, false);
        } else {
            if (swap.minimum > type(uint128).max) revert InvalidRouteQuote();
            bytes[] memory actions = new bytes[](3);
            actions[0] = abi.encode(
                IV4Routing.ExactInputParams(_request.asset, v4Path, uint128(_request.amountIn), uint128(swap.minimum))
            );
            actions[1] = abi.encode(_request.asset, _request.amountIn, false);
            actions[2] = abi.encode(_request.usdc, swap.minimum);
            // SWAP_EXACT_IN, SETTLE from router balance, TAKE_ALL to msgSender (the treasury).
            swap.inputs[0] = abi.encode(hex"070b0f", actions);
        }
    }

    /// @dev Enforces bounded, acyclic token paths and protocol-specific fee/hook encodings.
    /// @param _policy Intermediate and hook permissions.
    /// @param _path Decoded candidate.
    /// @param _backend Uniswap version.
    /// @param _asset Expected input.
    /// @param _usdc Expected output.
    function _validatePath(Policy storage _policy, Path memory _path, Backend _backend, address _asset, address _usdc)
        private
        view
    {
        uint256 length = _path.tokens.length;
        if (length < 2 || length > 4 || _path.tokens[0] != _asset || _path.tokens[length - 1] != _usdc) {
            revert InvalidPath();
        }
        uint256 hops = length - 1;
        if (_backend == Backend.UniswapV2) {
            if (_path.fees.length != 0) revert InvalidPath();
        } else if (_path.fees.length != hops) {
            revert InvalidPath();
        }
        if (_backend == Backend.UniswapV4) {
            if (_path.tickSpacings.length != hops || _path.hooks.length != hops || _path.hookData.length != hops) {
                revert InvalidPath();
            }
        } else if (_path.tickSpacings.length != 0 || _path.hooks.length != 0 || _path.hookData.length != 0) {
            revert InvalidPath();
        }
        for (uint256 index; index < length; ++index) {
            address token = _path.tokens[index];
            if (token.code.length == 0 || (index > 0 && index < hops && !_policy.intermediates[token])) {
                revert InvalidPath();
            }
            for (uint256 previous; previous < index; ++previous) {
                if (token == _path.tokens[previous]) revert InvalidPath();
            }
            if (_backend == Backend.UniswapV4 && index < hops) {
                address hook = _path.hooks[index];
                if (hook != address(0) && (_policy.hooks[hook] == bytes32(0) || hook.codehash != _policy.hooks[hook])) {
                    revert InvalidPath();
                }
                if (
                    _path.hookData[index].length > 256 || _path.tickSpacings[index] <= 0
                        || _path.tickSpacings[index] > 32767
                        || (_path.fees[index] > 1_000_000 && _path.fees[index] != 0x800000)
                ) revert InvalidPath();
            }
        }
    }

    /// @dev Quotes canonical V2 pools using the standard 0.3% fee and validates their reserves/liquidity.
    /// @param _path Token path.
    /// @param _factory Reviewed V2 factory matching the configured Universal Router deployment.
    /// @param _amount Exact input.
    /// @param _minimum Minimum geometric reserve liquidity.
    /// @return quote Constant-product output quote.
    function _v2Quote(Path memory _path, address _factory, uint256 _amount, uint128 _minimum)
        private
        view
        returns (uint256 quote)
    {
        quote = _amount;
        for (uint256 index; index + 1 < _path.tokens.length; ++index) {
            address first = _path.tokens[index];
            address second = _path.tokens[index + 1];
            IV2Pair pair = IV2Pair(IV2Factory(_factory).getPair(first, second));
            if (
                address(pair).code.length == 0 || pair.token0() != (first < second ? first : second)
                    || pair.token1() != (first < second ? second : first)
            ) revert InvalidPath();
            (uint112 reserve0, uint112 reserve1,) = pair.getReserves();
            if (reserve0 == 0 || reserve1 == 0 || uint256(reserve0) * reserve1 < uint256(_minimum) * _minimum) {
                revert InsufficientRouteLiquidity();
            }
            (uint256 inputReserve, uint256 outputReserve) = first < second ? (reserve0, reserve1) : (reserve1, reserve0);
            uint256 withFee = quote * 997;
            quote = FullMath.mulDiv(withFee, outputReserve, inputReserve * 1000 + withFee);
        }
    }

    /// @dev Builds a canonical V3 exact-input path and verifies active liquidity in every factory-resolved pool.
    /// @param _path Token/fee path.
    /// @param _factory Canonical V3 factory.
    /// @param _minimum Minimum active liquidity.
    /// @return packed Packed V3 path.
    function _v3Path(Path memory _path, address _factory, uint128 _minimum) private view returns (bytes memory packed) {
        packed = abi.encodePacked(_path.tokens[0]);
        for (uint256 index; index < _path.fees.length; ++index) {
            address pool = IV3Factory(_factory).getPool(_path.tokens[index], _path.tokens[index + 1], _path.fees[index]);
            if (pool.code.length == 0) revert InvalidPath();
            if (IV3Pool(pool).liquidity() < _minimum) revert InsufficientRouteLiquidity();
            packed = abi.encodePacked(packed, _path.fees[index], _path.tokens[index + 1]);
        }
    }

    /// @dev Constructs V4 path keys and checks initialized pool state and active liquidity.
    /// @param _path Validated V4 path including reviewed hook data.
    /// @param _stateView Reviewed lens attached to the router's PoolManager.
    /// @param _minimum Minimum active V4 liquidity.
    /// @return keys Canonical V4 path keys.
    function _v4Path(Path memory _path, address _stateView, uint128 _minimum)
        private
        view
        returns (IV4Routing.PathKey[] memory keys)
    {
        keys = new IV4Routing.PathKey[](_path.fees.length);
        for (uint256 index; index < keys.length; ++index) {
            address first = _path.tokens[index];
            address second = _path.tokens[index + 1];
            bytes32 id = keccak256(
                abi.encode(
                    first < second ? first : second,
                    first < second ? second : first,
                    _path.fees[index],
                    _path.tickSpacings[index],
                    _path.hooks[index]
                )
            );
            (uint160 sqrtPrice,,,) = IV4StateView(_stateView).getSlot0(id);
            if (sqrtPrice == 0 || IV4StateView(_stateView).getLiquidity(id) < _minimum) {
                revert InsufficientRouteLiquidity();
            }
            keys[index] = IV4Routing.PathKey(
                second, _path.fees[index], _path.tickSpacings[index], _path.hooks[index], _path.hookData[index]
            );
        }
    }

    /// @dev Rejects disabled endpoints or runtime code changes since governance configuration.
    /// @param _policy Approved endpoint hashes.
    /// @param _endpoint Router, factory, lens or quoter to check.
    function _assertEndpoint(Policy storage _policy, address _endpoint) private view {
        bytes32 expected = _policy.endpointHashes[_endpoint];
        if (expected == bytes32(0) || _endpoint.codehash != expected) revert EndpointChanged();
    }
}
