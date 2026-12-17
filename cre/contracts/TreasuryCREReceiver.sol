// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {FoundationGrantTreasury} from "../../src/FoundationGrantTreasury.sol";
import {RoutedConversion} from "../../src/libraries/RoutedConversion.sol";

/// @notice CRE consumer with a single purpose: retry a pending treasury conversion.
contract TreasuryCREReceiver {
    FoundationGrantTreasury public immutable treasury;
    address public immutable forwarder;
    address public immutable workflowOwner;
    bytes32 public immutable workflowId;
    mapping(bytes32 => bool) public consumed;

    error InvalidConfiguration();
    error UnauthorizedReport();
    error InvalidReport();
    error AlreadyConsumed();
    error StaleContribution();
    event ConversionReported(bytes32 indexed digest, uint256 indexed contributionId, bool converted);

    constructor(FoundationGrantTreasury target, address trustedForwarder, address owner, bytes32 id) {
        if (
            address(target).code.length == 0 || trustedForwarder.code.length == 0 || owner == address(0)
                || id == bytes32(0)
        ) {
            revert InvalidConfiguration();
        }
        treasury = target;
        forwarder = trustedForwarder;
        workflowOwner = owner;
        workflowId = id;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == this.onReport.selector || interfaceId == 0x01ffc9a7;
    }

    function onReport(bytes calldata metadata, bytes calldata report) external {
        // CRE metadata starts with the workflow ID, ten-byte name and owner.
        if (
            msg.sender != forwarder || metadata.length < 62 || bytes32(metadata[:32]) != workflowId
                || address(bytes20(metadata[42:62])) != workflowOwner
        ) revert UnauthorizedReport();

        (uint256 chain, address receiver, uint256 expectedRemaining, RoutedConversion.Plan memory plan) =
            abi.decode(report, (uint256, address, uint256, RoutedConversion.Plan));
        if (
            chain != block.chainid || receiver != address(this) || plan.deadline < block.timestamp
                || expectedRemaining == 0
        ) revert InvalidReport();
        bytes32 digest = keccak256(abi.encode(chain, receiver, expectedRemaining, plan));
        if (consumed[digest]) revert AlreadyConsumed();
        (,,,,, uint256 remaining,,,) = treasury.contributions(plan.contributionId);
        if (remaining != expectedRemaining) revert StaleContribution();
        consumed[digest] = true;
        // A false result records the treasury's cooldown. Do not revert that bookkeeping.
        bool converted = treasury.attemptRoutedConversion(plan);
        emit ConversionReported(digest, plan.contributionId, converted);
    }
}
