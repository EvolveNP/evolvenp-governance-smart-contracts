// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {IERC20} from "../../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {FullMath} from "../../lib/uniswap-math/FullMath.sol";
import {IV3Factory, IV3Pool, IV3Quoter} from "../interfaces/IUniswapV3.sol";
import {IUniversalRouter, IV3PathQuoter, IOneInchRouter} from "../interfaces/IRouting.sol";
import {AssetConversion} from "./AssetConversion.sol";
import {PriceReference} from "./PriceReference.sol";
import {OneInchConversion} from "./OneInchConversion.sol";

/// @notice Validated 1inch and V3 execution behind an upgrade-compatible route format.
library RoutedConversion {
    using SafeERC20 for IERC20;
    uint256 internal constant SCALE = 1e18;

    uint256 internal constant MAX_INTERMEDIATES = 4;

    enum Backend {
        None,
        OneInch,
        UniswapV2, // Reserved historical ID; execution is disabled.
        UniswapV3,
        UniswapV4 // Reserved historical ID; execution is disabled.
    }
    enum Permission {
        Intermediate,
        Reserved, // Preserves the V4Hook permission ID.
        V4Hook
    }

    // Keep inline integration/policy sizes stable. New protocol state should use a new storage namespace.
    struct Integration {
        address oneInchRouter;
        address universalRouter;
        address v2Factory;
        address v4StateView;
        address v4Quoter;
        address v3Quoter;
        address v3Factory;
    }

    struct Policy {
        Integration integration;
        mapping(address => bytes32) endpointHashes;
        mapping(address => uint256) intermediateIndexes;
        address[] intermediates;
        mapping(address => bytes32) hooks;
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

    /// @notice Configures 1inch and V3 endpoints while preserving the integration tuple's storage layout.
    function configure(Policy storage _policy, Integration calldata _integration) public {
        if (
            _integration.v2Factory != address(0) || _integration.v4StateView != address(0)
                || _integration.v4Quoter != address(0)
        ) revert InvalidRoutingConfiguration();
        address[4] memory endpoints =
            [_integration.oneInchRouter, _integration.universalRouter, _integration.v3Quoter, _integration.v3Factory];
        for (uint256 index; index < endpoints.length; ++index) {
            if (endpoints[index].code.length == 0) revert InvalidRoutingConfiguration();
            _policy.endpointHashes[endpoints[index]] = endpoints[index].codehash;
        }
        if (IV3Quoter(_integration.v3Quoter).factory() != _integration.v3Factory) revert InvalidRoutingConfiguration();
        _policy.integration = _integration;
    }

    /// @notice Manages V3 intermediate tokens and permits revocation of historical hook permissions.
    /// @param _policy Treasury policy.
    /// @param _kind Permission class.
    /// @param _target Token or hook address.
    /// @param _allowed Whether to allow it; revocation remains possible after code disappears.
    function setPermission(Policy storage _policy, Permission _kind, address _target, bool _allowed) public {
        if (_target == address(0) || (_allowed && _target.code.length == 0)) revert InvalidRoutingConfiguration();
        if (_kind == Permission.Intermediate) {
            uint256 index = _policy.intermediateIndexes[_target];
            if (_allowed && index == 0) {
                if (_policy.intermediates.length == MAX_INTERMEDIATES) revert InvalidRoutingConfiguration();
                _policy.intermediates.push(_target);
                _policy.intermediateIndexes[_target] = _policy.intermediates.length;
            } else if (!_allowed && index != 0) {
                address last = _policy.intermediates[_policy.intermediates.length - 1];
                _policy.intermediates[index - 1] = last;
                _policy.intermediateIndexes[last] = index;
                _policy.intermediates.pop();
                delete _policy.intermediateIndexes[_target];
            }
        } else if (_kind == Permission.V4Hook && !_allowed) {
            // Existing hook permissions can be revoked after upgrading a previously configured proxy.
            delete _policy.hooks[_target];
        } else {
            revert InvalidRoutingConfiguration();
        }
    }

    /// @notice Computes the common minimum independently of either execution candidate.
    /// @param _policy V3 factory and approved intermediate tokens.
    /// @param _request Input token, fixed USDC, and exact portion.
    /// @param _limits Shared TWAP, liquidity, impact and deviation limits.
    /// @param _planMinimum Caller-specified minimum, which may only tighten oracle floors.
    /// @return minimum Shared floor that primary and fallback must both satisfy.
    function minimumOutput(
        Policy storage _policy,
        AssetConversion.Request memory _request,
        AssetConversion.Safeguards memory _limits,
        uint256 _planMinimum
    ) public view returns (uint256 minimum) {
        address factory = _policy.integration.v3Factory;
        _assertEndpoint(_policy, factory);
        uint256 referenceOut = PriceReference.quote(
            factory, _policy.intermediates, _request.asset, _request.usdc, _request.amountIn, _limits
        );
        minimum = referenceOut - FullMath.mulDiv(referenceOut, _limits.maxDeviation, SCALE);
        uint256 impactFloor = referenceOut - FullMath.mulDiv(referenceOut, _limits.maxPriceImpact, SCALE);
        if (impactFloor > minimum) minimum = impactFloor;
        if (_planMinimum > minimum) minimum = _planMinimum;
    }

    /// @notice Validates 1inch full-fill calldata or a typed V3 path.
    function validate(
        Policy storage _policy,
        Route calldata _route,
        address _asset,
        address _usdc,
        uint256 _amount,
        uint256 _minimum
    ) public view {
        if (_route.backend == Backend.OneInch) {
            _assertEndpoint(_policy, _policy.integration.oneInchRouter);
            OneInchConversion.validate(_route.data, _asset, _usdc, _amount, _minimum);
        } else if (_route.backend == Backend.UniswapV3) {
            _assertEndpoint(_policy, _policy.integration.universalRouter);
            if (_route.data.length > 8192) revert InvalidPath();
            Path memory path = abi.decode(_route.data, (Path));
            _validatePath(_policy, path, _asset, _usdc);
        } else {
            revert UnsupportedBackend();
        }
    }

    /// @notice Executes one atomic route and verifies exact input consumption plus measured USDC proceeds.
    /// @param _policy Treasury policy storage.
    /// @param _route Validated candidate.
    /// @param _limits Shared 18-decimal percentages and liquidity limits.
    /// @param _request Input, USDC, amount and deadline.
    /// @param _minimum Independently determined output floor common to primary and fallback.
    /// @return proceeds Measured USDC increase, excluding pre-existing funds.
    function execute(
        Policy storage _policy,
        Route calldata _route,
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
            _executeUniswap(_policy, _route, _limits, _request, _minimum);
        }
        uint256 inputAfter = input.balanceOf(address(this));
        uint256 outputAfter = output.balanceOf(address(this));
        if (inputAfter > inputBefore || inputBefore - inputAfter != _request.amountIn || outputAfter < outputBefore) {
            revert InvalidRoutedSettlement();
        }
        proceeds = outputAfter - outputBefore;
        if (proceeds < _minimum) revert InvalidRoutedSettlement();
    }

    /// @dev Executes a full-fill aggregation swap and reconciles router reports with measured output.
    function _executeOneInch(
        Policy storage _policy,
        bytes calldata _data,
        AssetConversion.Request memory _request,
        uint256 _minimum,
        uint256 _outputBefore
    ) private {
        (address executor, IOneInchRouter.SwapDescription memory description, bytes memory program) =
            OneInchConversion.validate(_data, _request.asset, _request.usdc, _request.amountIn, _minimum);
        address router = _policy.integration.oneInchRouter;
        IERC20(_request.asset).forceApprove(router, _request.amountIn);
        (uint256 reported, uint256 spent) = IOneInchRouter(router).swap(executor, description, program);
        IERC20(_request.asset).forceApprove(router, 0);
        uint256 outputAfter = IERC20(_request.usdc).balanceOf(address(this));
        if (spent != _request.amountIn || outputAfter < _outputBefore || outputAfter - _outputBefore != reported) {
            revert InvalidRoutedSettlement();
        }
    }

    /// @dev Executes a V3 command and verifies that no new input dust remains at the router.
    /// @param _policy Governance policy.
    /// @param _route Candidate path and protocol.
    /// @param _limits Shared limits.
    /// @param _request Input-bound conversion details.
    /// @param _minimum Common output floor.
    function _executeUniswap(
        Policy storage _policy,
        Route calldata _route,
        AssetConversion.Safeguards memory _limits,
        AssetConversion.Request memory _request,
        uint256 _minimum
    ) private {
        uint256 outputBefore = IERC20(_request.usdc).balanceOf(address(this));
        NativeSwap memory swap = _buildSwap(_policy, _route, _limits, _request, _minimum);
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

    /// @dev Quotes and encodes a V3 exact-input command with the independent minimum floor.
    function _buildSwap(
        Policy storage _policy,
        Route calldata _route,
        AssetConversion.Safeguards memory _limits,
        AssetConversion.Request memory _request,
        uint256 _minimum
    ) private returns (NativeSwap memory swap) {
        Path memory path = abi.decode(_route.data, (Path));
        _assertEndpoint(_policy, _policy.integration.v3Quoter);
        bytes memory packedPath = _v3Path(path, _policy.integration.v3Factory, _limits.minLiquidity);
        (uint256 quote,,,) = IV3PathQuoter(_policy.integration.v3Quoter).quoteExactInput(packedPath, _request.amountIn);
        if (quote == 0) revert InvalidRouteQuote();
        swap.minimum = FullMath.mulDiv(quote, SCALE - _limits.slippage, SCALE);
        if (swap.minimum < _minimum) swap.minimum = _minimum;
        swap.commands = hex"00";
        swap.inputs = new bytes[](1);
        // Universal Router 2.1.2 requires a per-hop price array. The treasury enforces swap.minimum.
        swap.inputs[0] = abi.encode(address(this), _request.amountIn, swap.minimum, packedPath, false, new uint256[](0));
    }

    /// @dev Enforces bounded, acyclic V3 token paths and approved intermediate tokens.
    function _validatePath(Policy storage _policy, Path memory _path, address _asset, address _usdc) private view {
        uint256 length = _path.tokens.length;
        if (length < 2 || length > 4 || _path.tokens[0] != _asset || _path.tokens[length - 1] != _usdc) {
            revert InvalidPath();
        }
        uint256 hops = length - 1;
        if (
            _path.fees.length != hops || _path.tickSpacings.length != 0 || _path.hooks.length != 0
                || _path.hookData.length != 0
        ) revert InvalidPath();
        for (uint256 index; index < length; ++index) {
            address token = _path.tokens[index];
            if (token.code.length == 0 || (index > 0 && index < hops && _policy.intermediateIndexes[token] == 0)) {
                revert InvalidPath();
            }
            for (uint256 previous; previous < index; ++previous) {
                if (token == _path.tokens[previous]) revert InvalidPath();
            }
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

    /// @dev Rejects disabled endpoints or runtime code changes since governance configuration.
    /// @param _policy Approved endpoint hashes.
    /// @param _endpoint Router, factory, lens or quoter to check.
    function _assertEndpoint(Policy storage _policy, address _endpoint) private view {
        bytes32 expected = _policy.endpointHashes[_endpoint];
        if (expected == bytes32(0) || _endpoint.codehash != expected) revert EndpointChanged();
    }
}
