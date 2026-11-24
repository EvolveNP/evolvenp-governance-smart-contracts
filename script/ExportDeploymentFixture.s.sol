// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {DeployTreasury} from "../script/DeployTreasury.s.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {RoutedConversion} from "../src/libraries/RoutedConversion.sol";
import {AssetConversion} from "../src/libraries/AssetConversion.sol";
import {IntakeToken, IntakeWETH} from "../test/FoundationGrantTreasury.t.sol";
import {ConversionFactory} from "../test/ConversionMocks.sol";
import {
    RoutingCode,
    RoutingPathQuoter,
    RoutingOneInch,
    RoutingUniversal,
    RoutingV2Factory,
    RoutingV4View,
    RoutingV4Quoter
} from "../test/RoutedConversion.t.sol";

contract DeploymentSafeMock {
    function getOwners() external pure returns (address[] memory owners) {
        owners = new address[](1);
        owners[0] = address(0xA11CE);
    }

    function getThreshold() external pure returns (uint256) {
        return 1;
    }
}

contract ExportDeploymentFixture is Script {
    string private configPath = "deployments/local-integration-config.json";
    function run() public {
        vm.createDir("deployments", true);
        vm.writeFile(configPath, vm.readFile("config/deployment.example.json"));
        writeString(".chainId", vm.toString(block.chainid));
        writeAddress(".deployer", address(0xBEEF));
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
        vm.deal(address(0xBEEF), 100 ether);
        vm.dumpState("deployments/fixture-state.json");
    }

    function writeString(string memory key, string memory value) private {
        vm.writeJson(string.concat('"', value, '"'), configPath, key);
    }

    function writeAddress(string memory key, address value) private {
        writeString(key, vm.toString(value));
    }
}
