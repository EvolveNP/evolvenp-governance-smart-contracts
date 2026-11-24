// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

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
    config.safeguards = AssetConversion.Safeguards(1e16, 2e16, 5e16, 1800, 120, 3600, 1500000, 1);
    config.integration =
        RoutedConversion.Integration(address(0), _endpoint, address(0), address(0), address(0), _endpoint, _endpoint);
    config.operators = new address[](0);
    config.permissions = new FoundationGrantTreasury.InitialRoutingPermission[](0);
}

/// @dev Returns the empty quote used by intake-only callers.
function emptyIntakeQuote() pure returns (FoundationGrantTreasury.IntakeQuote memory quote) {}
