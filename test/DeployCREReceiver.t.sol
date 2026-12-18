// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {DeployCREReceiver} from "../script/DeployCREReceiver.s.sol";
import {TreasuryCREReceiver} from "../src/TreasuryCREReceiver.sol";

contract ReceiverScriptFixture is DeployCREReceiver {
    function _readConfig(bool staging) internal view override returns (string memory) {
        require(staging);
        return string.concat(
            '{"network":"ethereum-testnet-sepolia","treasury":"',
            vm.toString(msg.sender),
            '","receiver":"',
            vm.toString(vm.envAddress("TEST_CRE_EXPECTED")),
            '"}'
        );
    }
}

contract DeployCREReceiverTest is Test {
    DeployCREReceiver script;
    address expected;
    address public constant foundationAddress = address(0x5678);
    address public constant usdc = address(0xabcd);
    mapping(address => bool) public conversionOperators;

    function setUp() public {
        script = new DeployCREReceiver();
        expected = script.predict();
    }

    function deploy() internal returns (TreasuryCREReceiver) {
        return script.deploy(block.chainid, address(this), address(script), expected);
    }

    function testRunAndVerifyFromWorkflowConfig() public {
        vm.chainId(11155111);
        script = new ReceiverScriptFixture();
        expected = script.predict();
        vm.setEnv("TEST_CRE_EXPECTED", vm.toString(expected));
        vm.setEnv("CRE_FORWARDER", vm.toString(address(script)));
        assertEq(address(script.run()), expected);
        assertEq(TreasuryCREReceiver(expected).forwarder(), address(script));
        assertFalse(script.verify());
        conversionOperators[expected] = true;
        assertTrue(script.verify());
        vm.setEnv("TEST_CRE_EXPECTED", vm.toString(address(0)));
        vm.expectRevert("Receiver verification failed");
        script.verify();
    }

    function testRunRejectsUnsupportedNetwork() public {
        vm.chainId(31337);
        vm.expectRevert("Unsupported network");
        script.run();
    }

    function testDeployReceiverOnly() public {
        TreasuryCREReceiver receiver = deploy();
        assertEq(address(receiver), expected);
        assertEq(address(receiver.treasury()), address(this));
        assertEq(receiver.forwarder(), address(script));
        assertEq(receiver.workflowOwner(), address(this));
        assertEq(receiver.workflowId(), bytes32(uint256(1)));
        assertFalse(conversionOperators[expected]);
    }

    function testDeployBeforeWorkflowRegistration() public {
        assertEq(address(script.deploy(block.chainid, address(this), address(script), address(0))), expected);
    }

    function testWrongChainAndNonce() public {
        vm.expectRevert("Wrong chain");
        script.deploy(block.chainid + 1, address(this), address(script), expected);
        vm.setNonce(address(this), vm.getNonce(address(this)) + 1);
        vm.expectRevert("Check sender and nonce");
        deploy();
    }

    function testInvalidInputs() public {
        vm.expectRevert("Invalid treasury");
        script.deploy(block.chainid, address(1), address(script), expected);
        conversionOperators[expected] = true;
        vm.expectRevert("Receiver already authorized");
        deploy();
    }
}
