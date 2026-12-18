// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {FoundationGrantTreasury} from "./FoundationGrantTreasury.sol";
import {RoutedConversion} from "./libraries/RoutedConversion.sol";

/// @notice CRE consumer with a single purpose: retry a pending treasury conversion.
contract TreasuryCREReceiver {
    FoundationGrantTreasury public immutable treasury;
    bytes32 public constant PENDING_WORKFLOW_ID = bytes32(uint256(1));
    address public forwarder;
    address public workflowOwner;
    bytes32 public workflowId;
    mapping(bytes32 => bool) public consumed;

    error OnlyFoundation();
    error InvalidConfiguration();
    event ForwarderUpdated(address indexed previous, address indexed current);
    event WorkflowOwnerUpdated(address indexed previous, address indexed current);
    event WorkflowIdUpdated(bytes32 indexed previous, bytes32 indexed current);
    error UnauthorizedReport();
    error InvalidReport();
    error AlreadyConsumed();
    error StaleContribution();
    event ConversionReported(bytes32 indexed digest, uint256 indexed contributionId, bool converted);

    constructor(FoundationGrantTreasury target, address initialForwarder) {
        if (address(target).code.length == 0) revert InvalidConfiguration();
        treasury = target;
        _setForwarder(initialForwarder);
        workflowOwner = msg.sender;
        workflowId = PENDING_WORKFLOW_ID;
    }

    modifier onlyFoundation() {
        if (msg.sender != treasury.foundationAddress()) revert OnlyFoundation();
        _;
    }

    function setForwarder(address next) external onlyFoundation {
        _setForwarder(next);
    }

    function _setForwarder(address next) private {
        if (next.code.length == 0 || next == address(this) || next == address(treasury)) revert InvalidConfiguration();
        emit ForwarderUpdated(forwarder, next);
        forwarder = next;
    }

    function setWorkflowOwner(address next) external onlyFoundation {
        if (next == address(0)) revert InvalidConfiguration();
        emit WorkflowOwnerUpdated(workflowOwner, next);
        workflowOwner = next;
    }

    function setWorkflowId(bytes32 next) external onlyFoundation {
        if (next == bytes32(0) || next == PENDING_WORKFLOW_ID) revert InvalidConfiguration();
        emit WorkflowIdUpdated(workflowId, next);
        workflowId = next;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == this.onReport.selector || interfaceId == 0x01ffc9a7;
    }

    function onReport(bytes calldata metadata, bytes calldata report) external {
        // CRE metadata starts with the workflow ID, ten-byte name and owner.
        if (
            workflowId == PENDING_WORKFLOW_ID || forwarder == address(0) || msg.sender != forwarder
                || metadata.length < 62 || bytes32(metadata[:32]) != workflowId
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
