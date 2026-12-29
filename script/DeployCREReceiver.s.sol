// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {TreasuryCREReceiver} from "../src/TreasuryCREReceiver.sol";

/// @notice Deploys only the receiver. The Foundation Safe grants operator access separately.
contract DeployCREReceiver is Script {
    struct Config {
        address proxy;
        address expected;
    }

    function predict() external view returns (address expected) {
        uint64 nonce = vm.getNonce(msg.sender);
        expected = vm.computeCreateAddress(msg.sender, nonce);
        console2.log("Chain ID", block.chainid);
        console2.log("Deployer", msg.sender);
        console2.log("Nonce", uint256(nonce));
        console2.log("Expected receiver", expected);
    }

    /// @notice Use the workflow configuration for the connected chain.
    function run() external returns (TreasuryCREReceiver) {
        Config memory c = _config();
        return deploy(block.chainid, c.proxy, vm.envAddress("CRE_FORWARDER"), c.expected);
    }

    /// @notice Check a confirmed deployment without sending a transaction or relying on the deployer nonce.
    function verify() external view returns (bool authorized) {
        Config memory c = _config();
        TreasuryCREReceiver receiver = TreasuryCREReceiver(c.expected);
        require(c.expected.code.length != 0 && address(receiver.treasury()) == c.proxy, "Receiver verification failed");
        console2.log("Forwarder", receiver.forwarder());
        console2.log("Workflow owner", receiver.workflowOwner());
        console2.log("Workflow ID");
        console2.logBytes32(receiver.workflowId());
        authorized = FoundationGrantTreasury(c.proxy).conversionOperators(c.expected);
        console2.log("Verified receiver", c.expected);
        console2.log("Authorized conversion operator", authorized);
    }

    function _readConfig(bool staging) internal view virtual returns (string memory) {
        return vm.readFile(
            staging ? "cre/conversion-workflow/config.staging.json" : "cre/conversion-workflow/config.production.json"
        );
    }

    function _config() internal view returns (Config memory c) {
        require(block.chainid == 11155111 || block.chainid == 1, "Unsupported network");
        bool staging = block.chainid == 11155111;
        string memory config = _readConfig(staging);
        string memory network = staging ? "ethereum-testnet-sepolia" : "ethereum-mainnet";
        require(keccak256(bytes(vm.parseJsonString(config, ".network"))) == keccak256(bytes(network)), "Wrong chain");
        c.expected = vm.parseJsonAddress(config, ".receiver");
        c.proxy = vm.parseJsonAddress(config, ".treasury");
    }

    function deploy(uint256 chainId, address proxy, address forwarder, address expected)
        public
        returns (TreasuryCREReceiver receiver)
    {
        require(block.chainid == chainId, "Wrong chain");
        address predicted = vm.computeCreateAddress(msg.sender, vm.getNonce(msg.sender));
        if (expected == address(0)) expected = predicted;
        require(expected == predicted, "Check sender and nonce");
        require(expected.code.length == 0, "Receiver already deployed");
        require(proxy.code.length != 0, "Invalid treasury");
        FoundationGrantTreasury treasury = FoundationGrantTreasury(proxy);
        address foundation = treasury.foundationAddress();
        require(foundation != address(0) && treasury.usdc() != address(0), "Uninitialized treasury");
        require(!treasury.conversionOperators(expected), "Receiver already authorized");
        vm.startBroadcast(msg.sender);
        receiver = new TreasuryCREReceiver(treasury, forwarder);
        vm.stopBroadcast();

        require(
            address(receiver) == expected && address(receiver.treasury()) == proxy && receiver.forwarder() == forwarder
                && receiver.workflowOwner() == msg.sender && receiver.workflowId() == receiver.PENDING_WORKFLOW_ID(),
            "Receiver verification failed"
        );
        console2.log("TreasuryCREReceiver", address(receiver));
        console2.log("Forwarder", forwarder);
        console2.log("Foundation Safe", foundation);
        console2.log("Safe transaction target", proxy);
        console2.log("Safe calldata to authorize AFTER verifying the forwarder, owner and workflow ID");
        console2.logBytes(abi.encodeCall(FoundationGrantTreasury.setConversionOperator, (expected, true)));
    }
}
