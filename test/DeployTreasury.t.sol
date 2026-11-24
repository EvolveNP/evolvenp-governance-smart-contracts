// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {DeployTreasury} from "../script/DeployTreasury.s.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {RoutedConversion} from "../src/libraries/RoutedConversion.sol";
import {AssetConversion} from "../src/libraries/AssetConversion.sol";
import {IntakeToken, IntakeWETH} from "./FoundationGrantTreasury.t.sol";
import {ConversionFactory} from "./ConversionMocks.sol";
import {
    RoutingCode,
    RoutingPathQuoter,
    RoutingOneInch,
    RoutingUniversal,
    RoutingV2Factory,
    RoutingV4View,
    RoutingV4Quoter
} from "./RoutedConversion.t.sol";

contract DeploymentSafeMock {
    function getOwners() external pure returns (address[] memory owners) {
        owners = new address[](1);
        owners[0] = address(0xA11CE);
    }

    function getThreshold() external pure returns (uint256) {
        return 1;
    }
}

contract DeployTreasuryTest is Test {
    string private configPath = "deployments/test-deployment.json";
    string private initialConfig;
    DeployTreasury private script;

    function setUp() public {
        script = new DeployTreasury();
        vm.createDir("deployments", true);
        vm.writeFile(configPath, vm.readFile("config/deployment.example.json"));
        writeString(".chainId", vm.toString(block.chainid));
        writeAddress(".deployer", address(this));
        writeAddress(".foundationSafe", address(new DeploymentSafeMock()));
        address usdc = address(new IntakeToken(6));
        address weth = address(new IntakeWETH());
        writeAddress(".usdc", usdc);
        writeAddress(".weth", weth);
        address factory = address(new ConversionFactory());
        address manager = address(new RoutingCode());
        writeAddress(".integration.oneInchRouter", address(new RoutingOneInch()));
        writeAddress(".integration.universalRouter", address(new RoutingUniversal(manager)));
        writeAddress(".integration.v2Factory", address(new RoutingV2Factory()));
        writeAddress(".integration.v4StateView", address(new RoutingV4View(manager)));
        writeAddress(".integration.v4Quoter", address(new RoutingV4Quoter(manager)));
        writeAddress(".integration.v3Quoter", address(new RoutingPathQuoter(factory)));
        writeAddress(".integration.v3Factory", factory);
        vm.writeJson('["0x0000000000000000000000000000000000001234"]', configPath, ".operators");
        vm.writeJson(
            string.concat(
                '[{"kind":0,"target":"', vm.toString(usdc), '"},{"kind":2,"target":"', vm.toString(weth), '"}]'
            ),
            configPath,
            ".permissions"
        );
        vm.deal(address(this), 100 ether);
        initialConfig = vm.readFile(configPath);
    }

    function testDeploysLinkedImplementationAndAtomicallyInitializedProxy() public {
        useConfig("testDeploysLinkedImplementationAndAtomicallyInitializedProxy");
        DeployTreasury.Config memory config = script.readConfig(configPath);
        (address libraryAddress, address implementation, address proxy) = runDeployment();
        assertEq(libraryAddress, address(RoutedConversion));
        assertGt(libraryAddress.code.length, 0);
        assertGt(implementation.code.length, 0);
        assertLe(implementation.code.length, 24576);
        assertLe(libraryAddress.code.length, 24576);
        FoundationGrantTreasury treasury = FoundationGrantTreasury(proxy);
        assertEq(treasury.foundationAddress(), config.foundationSafe);
        assertEq(treasury.usdc(), config.usdc);
        assertEq(treasury.weth(), config.weth);
        assertTrue(treasury.conversionPaused());
        assertTrue(treasury.conversionOperators(address(0x1234)));
        assertEq(treasury.routingPermission(RoutedConversion.Permission.Intermediate, config.usdc), bytes32(uint256(1)));
        assertEq(treasury.routingPermission(RoutedConversion.Permission.V4Hook, config.weth), config.weth.codehash);
        vm.expectRevert(bytes4(keccak256("InvalidInitialization()")));
        treasury.initialize(config.foundationSafe, config.usdc, config.weth, config.conversion);
        vm.expectRevert(bytes4(keccak256("InvalidInitialization()")));
        FoundationGrantTreasury(implementation)
            .initialize(config.foundationSafe, config.usdc, config.weth, config.conversion);
    }

    function testSupportsEmptyOperatorAndPermissionLists() public {
        useConfig("testSupportsEmptyOperatorAndPermissionLists");
        vm.writeJson("[]", configPath, ".operators");
        vm.writeJson("[]", configPath, ".permissions");
        (,, address proxy) = runDeployment();
        assertFalse(FoundationGrantTreasury(proxy).conversionOperators(address(0x1234)));
    }

    function testRejectsSenderMismatch() public {
        useConfig("testRejectsSenderMismatch");
        writeAddress(".deployer", address(0xBEEF));
        vm.expectRevert("Pass --sender matching configured deployer");
        script.run(configPath);
    }

    function testRejectsWrongChainBeforeCreatingTreasury() public {
        useConfig("testRejectsWrongChainBeforeCreatingTreasury");
        writeString(".chainId", vm.toString(block.chainid + 1));
        uint64 beforeNonce = vm.getNonce(address(this));
        vm.expectRevert("Wrong deployment chain");
        runDeployment();
        assertEq(vm.getNonce(address(this)), beforeNonce);
    }

    function testRejectsNarrowIntegerOverflow() public {
        useConfig("testRejectsNarrowIntegerOverflow");
        writeString(".safeguards.twapWindow", "4294967296");
        vm.expectRevert("Config exceeds uint32");
        script.readConfig(configPath);
        writeString(".safeguards.twapWindow", "1800");
        writeString(".safeguards.minLiquidity", "340282366920938463463374607431768211456");
        vm.expectRevert("Config exceeds uint128");
        script.readConfig(configPath);
    }

    function testRejectsInvalidSafeguardsAndEOAFoundation() public {
        useConfig("testRejectsInvalidSafeguardsAndEOAFoundation");
        writeString(".safeguards.slippage", "1000000000000000000");
        vm.expectRevert(AssetConversion.InvalidConfiguration.selector);
        runDeployment();
        writeString(".safeguards.slippage", "10000000000000000");
        writeAddress(".foundationSafe", address(0x1234));
        vm.expectRevert("Foundation Safe must contain code");
        runDeployment();
    }

    function testRejectsIncompatibleRoutingEndpoints() public {
        useConfig("testRejectsIncompatibleRoutingEndpoints");
        DeployTreasury.Config memory config = script.readConfig(configPath);
        writeAddress(".integration.v3Factory", address(new ConversionFactory()));
        vm.expectRevert("V3 factory mismatch");
        runDeployment();
        writeAddress(".integration.v3Factory", config.conversion.integration.v3Factory);
        writeAddress(".integration.v4StateView", address(new RoutingV4View(address(new RoutingCode()))));
        vm.expectRevert("V4 PoolManager mismatch");
        runDeployment();
    }

    function testRejectsReservedAndDuplicatePermissions() public {
        useConfig("testRejectsReservedAndDuplicatePermissions");
        DeployTreasury.Config memory config = script.readConfig(configPath);
        config.conversion.permissions[0].kind = RoutedConversion.Permission.Reserved;
        vm.expectRevert("Reserved permission kind");
        script.validate(config);
        config.conversion.permissions[0].kind = RoutedConversion.Permission.Intermediate;
        config.conversion.permissions[1] = config.conversion.permissions[0];
        vm.expectRevert("Duplicate routing permission");
        script.validate(config);
    }

    function runDeployment() private returns (address libraryAddress, address implementation, address proxy) {
        return script.run(configPath);
    }

    function useConfig(string memory name) private {
        configPath = string.concat("deployments/", name, ".json");
        vm.writeFile(configPath, initialConfig);
    }

    function writeString(string memory key, string memory value) private {
        vm.writeJson(string.concat('"', value, '"'), configPath, key);
    }

    function writeAddress(string memory key, address value) private {
        writeString(key, vm.toString(value));
    }
}
