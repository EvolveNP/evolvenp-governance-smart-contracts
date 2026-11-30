// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {RoutedConversion} from "../src/libraries/RoutedConversion.sol";
import {AssetConversion} from "../src/libraries/AssetConversion.sol";
import {IV3Quoter} from "../src/interfaces/IUniswapV3.sol";

interface IDeploymentSafe {
    function getOwners() external view returns (address[] memory);
    function getThreshold() external view returns (uint256);
}

/// @notice Foundry deploys and links RoutedConversion before executing this script.
/// @dev Run without --broadcast for simulation. Foundry broadcast receipts support --resume.
contract DeployTreasury is Script {
    bytes32 private constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    // OpenZeppelin Initializable ERC-7201 slot for the pinned upgradeable-contract dependency.
    bytes32 private constant INITIALIZABLE_STORAGE =
        0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;

    struct Config {
        uint256 chainId;
        address deployer;
        address foundationSafe;
        address usdc;
        address weth;
        FoundationGrantTreasury.ConversionConfig conversion;
    }

    function run(
        string calldata configPath
    )
        external
        returns (address libraryAddress, address implementation, address proxy)
    {
        Config memory config = readConfig(configPath);
        require(
            msg.sender == config.deployer,
            "Pass --sender matching configured deployer"
        );
        validate(config);
        libraryAddress = address(RoutedConversion);
        require(
            libraryAddress.code.length != 0,
            "Routing library is not deployed"
        );

        vm.startBroadcast(config.deployer);
        implementation = address(new FoundationGrantTreasury());
        bytes memory initialization = abi.encodeCall(
            FoundationGrantTreasury.initialize,
            (config.foundationSafe, config.usdc, config.weth, config.conversion)
        );
        proxy = address(new ERC1967Proxy(implementation, initialization));
        vm.stopBroadcast();

        verify(config, implementation, proxy);
        console2.log("RoutedConversion", libraryAddress);
        console2.log("FoundationGrantTreasury implementation", implementation);
        console2.log("Treasury proxy", proxy);
        console2.logBytes32(libraryAddress.codehash);
        console2.logBytes32(implementation.codehash);
        console2.logBytes32(proxy.codehash);
        console2.log(
            "Conversions start paused. Enable assets and unpause through the Foundation Safe."
        );
    }

    /// @notice Verify confirmed chain state and save actual transaction hashes and deployment blocks.
    /// @dev Run after broadcasting or resuming, without --broadcast, using the deployed addresses.
    function verifyAndRecord(
        string calldata configPath,
        address libraryAddress,
        address implementation,
        address proxy
    ) external {
        Config memory config = readConfig(configPath);
        validate(config);
        require(
            libraryAddress == address(RoutedConversion),
            "Pass --libraries matching the deployed routing library"
        );
        require(
            libraryAddress.code.length != 0,
            "Routing library is not deployed"
        );
        verify(config, implementation, proxy);
        string memory receipts = vm.readFile(
            string.concat(
                "broadcast/DeployTreasury.s.sol/",
                vm.toString(block.chainid),
                "/run-latest.json"
            )
        );
        require(
            vm.parseJsonUint(receipts, ".chain") == block.chainid,
            "Broadcast chain mismatch"
        );

        string memory key = "treasuryDeployment";
        vm.serializeUint(key, "chainId", block.chainid);
        vm.serializeAddress(key, "deployer", config.deployer);
        vm.serializeAddress(key, "foundationSafe", config.foundationSafe);
        vm.serializeAddress(key, "usdc", config.usdc);
        vm.serializeAddress(key, "weth", config.weth);
        vm.serializeBytes32(
            key,
            "configHash",
            keccak256(bytes(vm.readFile(configPath)))
        );
        vm.serializeBool(key, "conversionPaused", true);
        recordContract(
            key,
            "library",
            libraryAddress,
            receipts,
            config.deployer
        );
        recordContract(
            key,
            "implementation",
            implementation,
            receipts,
            config.deployer
        );
        recordContract(key, "proxy", proxy, receipts, config.deployer);
        string memory artifact = vm.readFile(
            "out/FoundationGrantTreasury.sol/FoundationGrantTreasury.json"
        );
        vm.serializeString(
            key,
            "compilerMetadata",
            vm.parseJsonString(artifact, ".rawMetadata")
        );
        string memory json = vm.serializeUint(
            key,
            "verifiedAtBlock",
            block.number
        );
        vm.createDir("deployments", true);
        string memory path = string.concat(
            "deployments/treasury-",
            vm.toString(block.chainid),
            ".json"
        );
        vm.writeJson(json, path);
        console2.log("Verified deployment report", path);
    }

    function readConfig(
        string memory path
    ) public view returns (Config memory config) {
        string memory json = vm.readFile(path);
        config.chainId = readUint(json, ".chainId");
        config.deployer = vm.parseJsonAddress(json, ".deployer");
        config.foundationSafe = vm.parseJsonAddress(json, ".foundationSafe");
        config.usdc = vm.parseJsonAddress(json, ".usdc");
        config.weth = vm.parseJsonAddress(json, ".weth");
        config.conversion.safeguards = AssetConversion.Safeguards({
            slippage: readUint(json, ".safeguards.slippage"),
            maxPriceImpact: readUint(json, ".safeguards.maxPriceImpact"),
            maxDeviation: readUint(json, ".safeguards.maxDeviation"),
            twapWindow: readUint32(json, ".safeguards.twapWindow"),
            maxDeadlineDelay: readUint32(json, ".safeguards.maxDeadlineDelay"),
            retryDelay: readUint32(json, ".safeguards.retryDelay"),
            executionGasLimit: readUint32(
                json,
                ".safeguards.executionGasLimit"
            ),
            minLiquidity: readUint128(json, ".safeguards.minLiquidity")
        });
        config.conversion.integration = RoutedConversion.Integration({
            oneInchRouter: vm.parseJsonAddress(
                json,
                ".integration.oneInchRouter"
            ),
            universalRouter: vm.parseJsonAddress(
                json,
                ".integration.universalRouter"
            ),
            v2Factory: reservedAddress(json, ".integration.v2Factory"),
            v4StateView: reservedAddress(json, ".integration.v4StateView"),
            v4Quoter: reservedAddress(json, ".integration.v4Quoter"),
            v3Quoter: vm.parseJsonAddress(json, ".integration.v3Quoter"),
            v3Factory: vm.parseJsonAddress(json, ".integration.v3Factory")
        });
        config.conversion.operators = vm.parseJsonAddressArray(
            json,
            ".operators"
        );
        config.conversion.permissions = abi.decode(
            vm.parseJson(json, ".permissions"),
            (FoundationGrantTreasury.InitialRoutingPermission[])
        );
    }

    function validate(Config memory config) public view {
        require(config.chainId == block.chainid, "Wrong deployment chain");
        require(config.deployer != address(0), "Zero deployer");
        require(
            config.foundationSafe.code.length != 0,
            "Foundation Safe must contain code"
        );
        //  address[] memory owners = IDeploymentSafe(config.foundationSafe).getOwners();
        //  uint256 threshold = IDeploymentSafe(config.foundationSafe).getThreshold();
        // require(threshold != 0 && threshold <= owners.length, "Invalid Safe threshold");
        require(
            config.usdc.code.length != 0 && config.weth.code.length != 0,
            "Tokens must contain code"
        );
        require(config.usdc != config.weth, "USDC and WETH must differ");
        AssetConversion.validateSafeguards(config.conversion.safeguards);
        RoutedConversion.Integration memory integration = config
            .conversion
            .integration;
        require(
            integration.v2Factory == address(0) &&
                integration.v4StateView == address(0) &&
                integration.v4Quoter == address(0),
            "Inactive protocol endpoints must be zero"
        );
        address[4] memory endpoints = [
            integration.oneInchRouter,
            integration.universalRouter,
            integration.v3Quoter,
            integration.v3Factory
        ];
        for (uint256 index; index < endpoints.length; ++index) {
            require(
                endpoints[index].code.length != 0,
                "Routing endpoint must contain code"
            );
        }
        require(
            IV3Quoter(integration.v3Quoter).factory() == integration.v3Factory,
            "V3 factory mismatch"
        );
        for (
            uint256 index;
            index < config.conversion.operators.length;
            ++index
        ) {
            require(
                config.conversion.operators[index] != address(0),
                "Zero conversion operator"
            );
        }
        uint256 intermediates;
        for (
            uint256 index;
            index < config.conversion.permissions.length;
            ++index
        ) {
            FoundationGrantTreasury.InitialRoutingPermission
                memory permission = config.conversion.permissions[index];
            require(
                permission.target.code.length != 0,
                "Permission target must contain code"
            );
            require(
                permission.kind == RoutedConversion.Permission.Intermediate,
                "Only V3 intermediate permissions supported"
            );
            for (uint256 prior; prior < index; ++prior) {
                require(
                    permission.kind !=
                        config.conversion.permissions[prior].kind ||
                        permission.target !=
                        config.conversion.permissions[prior].target,
                    "Duplicate routing permission"
                );
            }
            if (permission.kind == RoutedConversion.Permission.Intermediate)
                ++intermediates;
        }
        require(intermediates <= 4, "At most four intermediate tokens");
    }

    function verify(
        Config memory config,
        address implementation,
        address proxy
    ) public view {
        require(
            implementation.code.length != 0 && proxy.code.length != 0,
            "Missing deployed contracts"
        );
        require(
            address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT)))) ==
                implementation,
            "Wrong implementation"
        );
        FoundationGrantTreasury treasury = FoundationGrantTreasury(proxy);
        require(
            treasury.foundationAddress() == config.foundationSafe,
            "Wrong Foundation Safe"
        );
        require(
            treasury.usdc() == config.usdc && treasury.weth() == config.weth,
            "Wrong treasury tokens"
        );
        require(treasury.conversionPaused(), "Conversions must start paused");
        require(
            keccak256(abi.encode(treasury.getRoutingIntegration())) ==
                keccak256(abi.encode(config.conversion.integration)),
            "Wrong routing integration"
        );
        (bool ok, bytes memory limits) = proxy.staticcall(
            abi.encodeWithSelector(treasury.safeguards.selector)
        );
        require(
            ok &&
                keccak256(limits) ==
                keccak256(abi.encode(config.conversion.safeguards)),
            "Wrong safeguards"
        );
        for (
            uint256 index;
            index < config.conversion.operators.length;
            ++index
        ) {
            require(
                treasury.conversionOperators(
                    config.conversion.operators[index]
                ),
                "Missing conversion operator"
            );
        }
        for (
            uint256 index;
            index < config.conversion.permissions.length;
            ++index
        ) {
            FoundationGrantTreasury.InitialRoutingPermission
                memory permission = config.conversion.permissions[index];
            bytes32 expected = bytes32(uint256(1));
            require(
                treasury.routingPermission(
                    permission.kind,
                    permission.target
                ) == expected,
                "Wrong routing permission"
            );
        }
        require(
            treasury.availableUSDC() == 0 &&
                treasury.contributionCount() == 0 &&
                treasury.ticketCount() == 0,
            "Unexpected initial accounting"
        );
        require(
            !treasury.assetAllowed(config.usdc) &&
                !treasury.assetAllowed(config.weth),
            "Unexpected asset enablement"
        );
        // The implementation's own initializer is locked by its constructor.
        require(
            vm.load(implementation, INITIALIZABLE_STORAGE) ==
                bytes32(uint256(type(uint64).max)),
            "Unlocked implementation"
        );
    }

    function recordContract(
        string memory key,
        string memory name,
        address deployed,
        string memory broadcasts,
        address deployer
    ) private {
        vm.serializeAddress(key, name, deployed);
        vm.serializeBytes32(
            key,
            string.concat(name, "CodeHash"),
            deployed.codehash
        );
        uint256 count = arrayLength(broadcasts, ".transactions");
        for (uint256 index; index < count; ++index) {
            string memory item = string.concat(
                ".transactions[",
                vm.toString(index),
                "]"
            );
            string memory transactionType = vm.parseJsonString(
                broadcasts,
                string.concat(item, ".transactionType")
            );
            if (
                keccak256(bytes(transactionType)) != keccak256("CREATE") &&
                keccak256(bytes(transactionType)) != keccak256("CREATE2")
            ) continue;
            if (
                vm.parseJsonAddress(
                    broadcasts,
                    string.concat(item, ".contractAddress")
                ) == deployed
            ) {
                bytes32 transactionHash = vm.parseJsonBytes32(
                    broadcasts,
                    string.concat(item, ".hash")
                );
                recordReceipt(key, name, transactionHash, broadcasts, deployer);
                vm.serializeBool(
                    key,
                    string.concat(name, "DeploymentRecorded"),
                    true
                );
                return;
            }
        }
        require(
            keccak256(bytes(name)) == keccak256("library"),
            "Deployment transaction not found"
        );
        // A prelinked/reused library may have been deployed before this broadcast sequence.
        vm.serializeBool(key, "libraryDeploymentRecorded", false);
    }

    function recordReceipt(
        string memory key,
        string memory name,
        bytes32 transactionHash,
        string memory broadcasts,
        address deployer
    ) private {
        uint256 count = arrayLength(broadcasts, ".receipts");
        for (uint256 index; index < count; ++index) {
            string memory item = string.concat(
                ".receipts[",
                vm.toString(index),
                "]"
            );
            if (
                vm.parseJsonBytes32(
                    broadcasts,
                    string.concat(item, ".transactionHash")
                ) == transactionHash
            ) {
                require(
                    vm.parseJsonAddress(
                        broadcasts,
                        string.concat(item, ".from")
                    ) == deployer,
                    "Wrong receipt sender"
                );
                require(
                    readUint(broadcasts, string.concat(item, ".status")) == 1,
                    "Deployment receipt was unsuccessful"
                );
                vm.serializeBytes32(
                    key,
                    string.concat(name, "TransactionHash"),
                    transactionHash
                );
                vm.serializeUint(
                    key,
                    string.concat(name, "DeploymentBlock"),
                    readUint(broadcasts, string.concat(item, ".blockNumber"))
                );
                return;
            }
        }
        revert("Matching confirmed deployment receipt not found");
    }

    function arrayLength(
        string memory json,
        string memory key
    ) private pure returns (uint256 count) {
        // parseJson ABI-encodes a dynamic array as its offset, length, and elements.
        uint256 offset;
        (offset, count) = abi.decode(
            vm.parseJson(json, key),
            (uint256, uint256)
        );
        require(offset == 32, "Unexpected broadcast array encoding");
    }

    function reservedAddress(
        string memory json,
        string memory key
    ) private view returns (address) {
        if (!vm.keyExistsJson(json, key)) return address(0);
        address value = vm.parseJsonAddress(json, key);
        require(
            value == address(0),
            "Inactive protocol endpoints must be zero"
        );
        return value;
    }

    function readUint(
        string memory json,
        string memory key
    ) private pure returns (uint256) {
        return vm.parseUint(vm.parseJsonString(json, key));
    }

    function readUint32(
        string memory json,
        string memory key
    ) private pure returns (uint32) {
        uint256 value = readUint(json, key);
        require(value <= type(uint32).max, "Config exceeds uint32");
        return uint32(value);
    }

    function readUint128(
        string memory json,
        string memory key
    ) private pure returns (uint128) {
        uint256 value = readUint(json, key);
        require(value <= type(uint128).max, "Config exceeds uint128");
        return uint128(value);
    }
}
