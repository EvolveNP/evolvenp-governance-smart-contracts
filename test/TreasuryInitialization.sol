// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Vm} from "forge-std/Vm.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {AssetConversion} from "../src/libraries/AssetConversion.sol";
import {RoutedConversion} from "../src/libraries/RoutedConversion.sol";

/// @dev Provides endpoint getters for tests that exercise treasury features outside routing.
contract InitializationEndpoint {
    function factory() external view returns (address) {
        return address(this);
    }

    function poolManager() external view returns (address) {
        return address(this);
    }
}

function conversionConfig(address _endpoint) pure returns (FoundationGrantTreasury.ConversionConfig memory config) {
    config.screeningSigner = 0x7E5F4552091A69125d5DfCb7b8C2659029395Bdf;
    config.screeningAdmin = _endpoint;
    config.managementFeeRecipient = address(0xfee);
    config.safeguards = AssetConversion.Safeguards(1e16, 2e16, 5e16, 1800, 120, 3600, 1500000, 1);
    config.integration = RoutedConversion.Integration(_endpoint, _endpoint, _endpoint);
    config.operators = new address[](0);
    config.permissions = new FoundationGrantTreasury.InitialRoutingPermission[](0);
}

/// @dev Returns the empty plan used by intake-only callers.
function emptyIntakePlan() pure returns (RoutedConversion.Plan memory plan) {}

function signedIntake(FoundationGrantTreasury target, address asset, uint256 amount)
    view
    returns (FoundationGrantTreasury.ScreeningAuthorization memory)
{
    Vm cheats = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    (, address sender,) = cheats.readCallers();
    return signApproval(address(target), sender, asset, amount, cheats.randomUint(), block.timestamp + 300, 1, 1);
}

function signApproval(
    address target,
    address sender,
    address asset,
    uint256 amount,
    uint256 nonce,
    uint256 deadline,
    uint256 version,
    uint256 key
) view returns (FoundationGrantTreasury.ScreeningAuthorization memory) {
    Vm cheats = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    bytes32 domain = keccak256(
        abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("FoundationGrantTreasury"),
            keccak256("1"),
            block.chainid,
            target
        )
    );
    bytes32 data = keccak256(
        abi.encode(
            keccak256(
                "ScreeningAuthorization(address contributor,address asset,uint256 amount,uint256 nonce,uint256 deadline,uint256 signerVersion)"
            ),
            sender,
            asset,
            amount,
            nonce,
            deadline,
            version
        )
    );
    (uint8 v, bytes32 r, bytes32 s) = cheats.sign(key, keccak256(abi.encodePacked(hex"1901", domain, data)));
    return FoundationGrantTreasury.ScreeningAuthorization(nonce, deadline, abi.encodePacked(r, s, v));
}
