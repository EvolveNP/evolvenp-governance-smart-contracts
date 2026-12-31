// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;
import {signedIntake} from "./TreasuryInitialization.sol";

import {InitializationEndpoint, conversionConfig, emptyIntakePlan} from "./TreasuryInitialization.sol";
import {Test} from "forge-std/Test.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IntakeWETH} from "./FoundationGrantTreasury.t.sol";
import {SafeERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";

contract TicketUSDC {
    enum Mode {
        Normal,
        FalseReturn,
        RevertTransfer,
        NoReturn,
        Callback
    }
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    Mode public mode;
    address public callbackTarget;
    bytes public callbackData;

    function mint(address _account, uint256 _amount) external {
        balanceOf[_account] += _amount;
    }

    function burn(address _account, uint256 _amount) external {
        balanceOf[_account] -= _amount;
    }

    function setMode(Mode _mode) external {
        mode = _mode;
    }

    function setCallback(address _target, bytes calldata _data) external {
        callbackTarget = _target;
        callbackData = _data;
    }

    function approve(address _spender, uint256 _amount) external returns (bool) {
        allowance[msg.sender][_spender] = _amount;
        return true;
    }

    function transferFrom(address _from, address _to, uint256 _amount) external returns (bool) {
        allowance[_from][msg.sender] -= _amount;
        balanceOf[_from] -= _amount;
        balanceOf[_to] += _amount;
        return true;
    }

    function transfer(address _recipient, uint256 _amount) external returns (bool) {
        if (mode == Mode.FalseReturn) return false;
        require(mode != Mode.RevertTransfer, "USDC transfer blocked");
        if (mode == Mode.Callback) {
            (bool success,) = callbackTarget.call(callbackData);
            require(success, "callback failed");
        }
        balanceOf[msg.sender] -= _amount;
        balanceOf[_recipient] += _amount;
        if (mode == Mode.NoReturn) {
            assembly { return(0, 0) }
        }
        return true;
    }
}

contract TicketSafeCallback {
    bool public reentrySucceeded;
    bytes public reentryResult;
    uint256 public observedAvailable;
    FoundationGrantTreasury.TicketStatus public observedStatus;

    function callback(FoundationGrantTreasury _treasury, uint256 _ticketId, bytes calldata _reentry) external {
        (,,, observedStatus) = _treasury.tickets(_ticketId);
        observedAvailable = _treasury.availableUSDC();
        (reentrySucceeded, reentryResult) = address(_treasury).call(_reentry);
    }
}

contract GrantTicketsTest is Test {
    FoundationGrantTreasury internal treasury;
    TicketUSDC internal usdc;
    IntakeWETH internal weth;
    TicketSafeCallback internal safe;
    address internal recipient = makeAddr("recipient");
    address internal donor = makeAddr("donor");
    bytes32 internal applicationHash = keccak256("screened application / award 1");

    event TicketCreated(uint256 indexed ticketId, address indexed recipient, uint256 amount, bytes32 applicationHash);
    event TicketCancelled(uint256 indexed ticketId);
    event GrantPaid(uint256 indexed ticketId, address indexed recipient, uint256 amount);

    function setUp() public {
        usdc = new TicketUSDC();
        weth = new IntakeWETH();
        safe = new TicketSafeCallback();
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(new FoundationGrantTreasury()),
            abi.encodeCall(
                FoundationGrantTreasury.initialize,
                (address(safe), address(usdc), address(weth), conversionConfig(address(new InitializationEndpoint())))
            )
        );
        treasury = FoundationGrantTreasury(address(proxy));
        vm.prank(address(safe));
        treasury.setAssetAllowed(address(usdc), true);
    }

    function test_FeeTransferFailureRollsBackIntakeAndNonce() public {
        usdc.mint(donor, 1000);
        usdc.setMode(TicketUSDC.Mode.FalseReturn);
        vm.startPrank(donor);
        usdc.approve(address(treasury), 1000);
        FoundationGrantTreasury.ScreeningAuthorization memory auth = signedIntake(treasury, address(usdc), 1000);
        vm.expectRevert();
        treasury.contribute(address(usdc), 1000, emptyIntakePlan(), auth);
        assertEq(usdc.balanceOf(donor), 1000);
        assertEq(treasury.contributionCount(), 0);
        assertFalse(treasury.usedScreeningNonces(donor, auth.nonce));
        usdc.setMode(TicketUSDC.Mode.Normal);
        treasury.contribute(address(usdc), 1000, emptyIntakePlan(), auth);
        vm.stopPrank();
        assertEq(treasury.availableUSDC(), 975);
        assertEq(usdc.balanceOf(address(0xfee)), 25);
    }

    function test_CreateStoresImmutableTicketAndEvent() public {
        vm.expectEmit(true, true, false, true, address(treasury));
        emit TicketCreated(1, recipient, 10e6, applicationHash);
        uint256 id = _create(10e6);
        assertEq(id, 1);
        assertEq(treasury.ticketCount(), 1);
        _assertTicket(id, recipient, 10e6, applicationHash, FoundationGrantTreasury.TicketStatus.Pending);
        assertEq(treasury.availableUSDC(), 0);
        assertEq(treasury.contributionCount(), 0);
    }

    function test_CreateTicketsUsesSharedSequenceAndEmitsEventForEachTicket() public {
        _fund(10e6);
        assertEq(_create(1), 1);
        FoundationGrantTreasury.TicketInput[] memory batch = new FoundationGrantTreasury.TicketInput[](2);
        bytes32 otherHash = keccak256("screened application / award 2");
        batch[0] = FoundationGrantTreasury.TicketInput(recipient, 20e6, applicationHash);
        batch[1] = FoundationGrantTreasury.TicketInput(donor, 30e6, otherHash);

        vm.expectEmit(true, true, false, true, address(treasury));
        emit TicketCreated(2, recipient, 20e6, applicationHash);
        vm.expectEmit(true, true, false, true, address(treasury));
        emit TicketCreated(3, donor, 30e6, otherHash);
        vm.prank(address(safe));
        uint256[] memory ids = treasury.createTickets(batch);

        assertEq(ids.length, 2);
        assertEq(ids[0], 2);
        assertEq(ids[1], 3);
        _assertTicket(2, recipient, 20e6, applicationHash, FoundationGrantTreasury.TicketStatus.Pending);
        _assertTicket(3, donor, 30e6, otherHash, FoundationGrantTreasury.TicketStatus.Pending);
        assertEq(treasury.availableUSDC(), 10e6);
        assertEq(_create(1), 4);
    }

    function test_CreateTicketsRollsBackEarlierEntriesOnInvalidTicket() public {
        assertEq(_create(1), 1);
        FoundationGrantTreasury.TicketInput[] memory batch = new FoundationGrantTreasury.TicketInput[](2);
        batch[0] = FoundationGrantTreasury.TicketInput(recipient, 1, applicationHash);
        batch[1] = FoundationGrantTreasury.TicketInput(donor, 0, applicationHash);

        vm.prank(address(safe));
        vm.expectRevert(FoundationGrantTreasury.InvalidAmount.selector);
        treasury.createTickets(batch);

        assertEq(treasury.ticketCount(), 1);
        (address rolledBackRecipient,,,) = treasury.tickets(2);
        assertEq(rolledBackRecipient, address(0));
        assertEq(_create(1), 2);
    }

    function test_CreateTicketsRejectsEmptyBatch() public {
        FoundationGrantTreasury.TicketInput[] memory batch = new FoundationGrantTreasury.TicketInput[](0);
        vm.prank(address(safe));
        vm.expectRevert(FoundationGrantTreasury.EmptyTicketBatch.selector);
        treasury.createTickets(batch);
    }

    function test_TicketCreationDoesNotReserveFunds() public {
        _fund(10e6);
        _create(100e6);
        _create(200e6);
        assertEq(treasury.availableUSDC(), 10e6);
        assertEq(usdc.balanceOf(address(treasury)), 10e6);
        assertEq(treasury.ticketCount(), 2);
    }

    function test_SameApplicationHashCanRepresentSeparateAwards() public {
        assertEq(_create(1), 1);
        assertEq(_create(2), 2);
        _assertTicket(2, recipient, 2, applicationHash, FoundationGrantTreasury.TicketStatus.Pending);
    }

    function test_OnlySafeCanCreatePayOrCancel() public {
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.createTicket(recipient, 1, applicationHash);
        uint256 id = _create(1);
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.payGrant(id);
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.cancelTicket(id);
        assertEq(treasury.ticketCount(), 1);
    }

    function test_ContributionOperatorHasNoTicketAuthority() public {
        vm.prank(address(safe));
        treasury.setConversionOperator(donor, true);
        vm.startPrank(donor);
        FoundationGrantTreasury.TicketInput[] memory batch = new FoundationGrantTreasury.TicketInput[](1);
        batch[0] = FoundationGrantTreasury.TicketInput(recipient, 1, applicationHash);
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.createTickets(batch);
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.createTicket(recipient, 1, applicationHash);
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.payGrant(1);
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.cancelTicket(1);
        vm.stopPrank();
    }

    function test_RejectsZeroOrTreasuryRecipient() public {
        vm.startPrank(address(safe));
        vm.expectRevert(FoundationGrantTreasury.InvalidRecipient.selector);
        treasury.createTicket(address(0), 1, applicationHash);
        vm.expectRevert(FoundationGrantTreasury.InvalidRecipient.selector);
        treasury.createTicket(address(treasury), 1, applicationHash);
        vm.stopPrank();
        assertEq(treasury.ticketCount(), 0);
    }

    function test_RejectsZeroAmountAndApplicationHash() public {
        vm.startPrank(address(safe));
        vm.expectRevert(FoundationGrantTreasury.InvalidAmount.selector);
        treasury.createTicket(recipient, 0, applicationHash);
        vm.expectRevert(FoundationGrantTreasury.InvalidApplicationHash.selector);
        treasury.createTicket(recipient, 1, bytes32(0));
        vm.stopPrank();
        assertEq(treasury.ticketCount(), 0);
    }

    function test_PaysStoredDetailsAndEmitsEvent() public {
        _fund(30e6);
        uint256 id = _create(10e6);
        vm.expectEmit(true, true, false, true, address(treasury));
        emit GrantPaid(id, recipient, 10e6);
        vm.prank(address(safe));
        treasury.payGrant(id);
        _assertTicket(id, recipient, 10e6, applicationHash, FoundationGrantTreasury.TicketStatus.Paid);
        assertEq(usdc.balanceOf(recipient), 10e6);
        assertEq(usdc.balanceOf(address(treasury)), 20e6);
        assertEq(treasury.availableUSDC(), 20e6);
    }

    function test_PaysExactAvailableBalance() public {
        _fund(10e6);
        uint256 id = _create(10e6);
        vm.prank(address(safe));
        treasury.payGrant(id);
        assertEq(treasury.availableUSDC(), 0);
        assertEq(usdc.balanceOf(address(treasury)), 0);
        assertEq(usdc.balanceOf(recipient), 10e6);
    }

    function test_PaymentWorksWhileConversionsPausedAndUSDCIntakeDisabled() public {
        _fund(10e6);
        uint256 id = _create(10e6);
        vm.startPrank(address(safe));
        treasury.setAssetAllowed(address(usdc), false);
        assertTrue(treasury.conversionPaused());
        treasury.payGrant(id);
        vm.stopPrank();
        assertEq(usdc.balanceOf(recipient), 10e6);
    }

    function test_UnknownTicketIDsCannotBePaidOrCancelled() public {
        _create(1);
        uint256[3] memory invalidIds = [uint256(0), uint256(2), type(uint256).max];
        vm.startPrank(address(safe));
        for (uint256 index; index < invalidIds.length; index++) {
            vm.expectRevert(FoundationGrantTreasury.InvalidTicket.selector);
            treasury.payGrant(invalidIds[index]);
            vm.expectRevert(FoundationGrantTreasury.InvalidTicket.selector);
            treasury.cancelTicket(invalidIds[index]);
        }
        vm.stopPrank();
    }

    function test_CannotPayOrCancelPaidTicket() public {
        _fund(2);
        uint256 id = _create(1);
        vm.startPrank(address(safe));
        treasury.payGrant(id);
        vm.expectRevert(FoundationGrantTreasury.TicketNotPending.selector);
        treasury.payGrant(id);
        vm.expectRevert(FoundationGrantTreasury.TicketNotPending.selector);
        treasury.cancelTicket(id);
        vm.stopPrank();
        assertEq(usdc.balanceOf(recipient), 1);
    }

    function test_CancelPreservesFundsAndEmitsEvent() public {
        _fund(10e6);
        uint256 id = _create(10e6);
        vm.expectEmit(true, false, false, true, address(treasury));
        emit TicketCancelled(id);
        vm.prank(address(safe));
        treasury.cancelTicket(id);
        _assertTicket(id, recipient, 10e6, applicationHash, FoundationGrantTreasury.TicketStatus.Cancelled);
        assertEq(treasury.availableUSDC(), 10e6);
        assertEq(usdc.balanceOf(address(treasury)), 10e6);
        assertEq(usdc.balanceOf(recipient), 0);
    }

    function test_CannotPayOrCancelCancelledTicket() public {
        uint256 id = _create(1);
        vm.startPrank(address(safe));
        treasury.cancelTicket(id);
        vm.expectRevert(FoundationGrantTreasury.TicketNotPending.selector);
        treasury.payGrant(id);
        vm.expectRevert(FoundationGrantTreasury.TicketNotPending.selector);
        treasury.cancelTicket(id);
        vm.stopPrank();
    }

    function test_CorrectingTicketRequiresNewID() public {
        uint256 oldId = _create(10e6);
        vm.prank(address(safe));
        treasury.cancelTicket(oldId);
        address correctedRecipient = makeAddr("corrected recipient");
        vm.prank(address(safe));
        uint256 newId = treasury.createTicket(correctedRecipient, 20e6, applicationHash);
        assertEq(newId, 2);
        _assertTicket(oldId, recipient, 10e6, applicationHash, FoundationGrantTreasury.TicketStatus.Cancelled);
        _assertTicket(newId, correctedRecipient, 20e6, applicationHash, FoundationGrantTreasury.TicketStatus.Pending);
    }

    function test_UnsolicitedUSDCDoesNotFundTickets() public {
        uint256 id = _create(10e6);
        usdc.mint(address(treasury), 10e6);
        vm.prank(address(safe));
        vm.expectRevert(FoundationGrantTreasury.InsufficientAvailableUSDC.selector);
        treasury.payGrant(id);
        _assertPending(id, 10e6);
    }

    function test_InsufficientAccountedFundsCanBeRetriedAfterFunding() public {
        uint256 id = _create(10e6);
        _fund(5e6);
        vm.prank(address(safe));
        vm.expectRevert(FoundationGrantTreasury.InsufficientAvailableUSDC.selector);
        treasury.payGrant(id);
        _assertPending(id, 10e6);
        assertEq(treasury.availableUSDC(), 5e6);
        _fund(5e6);
        vm.prank(address(safe));
        treasury.payGrant(id);
        assertEq(usdc.balanceOf(recipient), 10e6);
    }

    function test_ActualBalanceCheckedSeparately() public {
        _fund(10e6);
        uint256 id = _create(10e6);
        usdc.burn(address(treasury), 1);
        vm.prank(address(safe));
        vm.expectRevert(FoundationGrantTreasury.InsufficientUSDCBalance.selector);
        treasury.payGrant(id);
        _assertPending(id, 10e6);
        assertEq(treasury.availableUSDC(), 10e6);
    }

    function test_FalseReturningTransferRollsBackAndCanRetry() public {
        _fund(10e6);
        uint256 id = _create(10e6);
        usdc.setMode(TicketUSDC.Mode.FalseReturn);
        vm.prank(address(safe));
        vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(usdc)));
        treasury.payGrant(id);
        _assertPending(id, 10e6);
        assertEq(treasury.availableUSDC(), 10e6);
        assertEq(usdc.balanceOf(recipient), 0);
        usdc.setMode(TicketUSDC.Mode.Normal);
        vm.prank(address(safe));
        treasury.payGrant(id);
        assertEq(usdc.balanceOf(recipient), 10e6);
    }

    function test_RevertingTransferRollsBack() public {
        _fund(10e6);
        uint256 id = _create(10e6);
        usdc.setMode(TicketUSDC.Mode.RevertTransfer);
        vm.prank(address(safe));
        vm.expectRevert(bytes("USDC transfer blocked"));
        treasury.payGrant(id);
        _assertPending(id, 10e6);
        assertEq(treasury.availableUSDC(), 10e6);
        assertEq(usdc.balanceOf(address(treasury)), 10e6);
    }

    function test_NoReturnTransferSucceeds() public {
        _fund(10e6);
        uint256 id = _create(10e6);
        usdc.setMode(TicketUSDC.Mode.NoReturn);
        vm.prank(address(safe));
        treasury.payGrant(id);
        assertEq(usdc.balanceOf(recipient), 10e6);
    }

    function test_PaymentUpdatesStateBeforeTransferAndBlocksReentry() public {
        _fund(20e6);
        uint256 id = _create(10e6);
        uint256 secondId = _create(10e6);
        bytes[4] memory attacks = [
            abi.encodeCall(treasury.payGrant, (id)),
            abi.encodeCall(treasury.payGrant, (secondId)),
            abi.encodeCall(treasury.cancelTicket, (secondId)),
            abi.encodeCall(treasury.createTicket, (recipient, 1, applicationHash))
        ];
        uint256 snapshot = vm.snapshotState();
        for (uint256 index; index < attacks.length; index++) {
            usdc.setCallback(address(safe), abi.encodeCall(safe.callback, (treasury, id, attacks[index])));
            usdc.setMode(TicketUSDC.Mode.Callback);
            vm.prank(address(safe));
            treasury.payGrant(id);
            assertFalse(safe.reentrySucceeded());
            assertEq(
                safe.reentryResult(),
                abi.encodeWithSelector(ReentrancyGuardUpgradeable.ReentrancyGuardReentrantCall.selector)
            );
            assertEq(uint256(safe.observedStatus()), uint256(FoundationGrantTreasury.TicketStatus.Paid));
            assertEq(safe.observedAvailable(), 10e6);
            assertEq(usdc.balanceOf(recipient), 10e6);
            _assertPending(secondId, 10e6);
            assertTrue(vm.revertToState(snapshot));
        }
    }

    function testFuzz_PayAndCancelPreserveFunding(uint96 _funding, uint96 _award) public {
        uint256 funding = bound(uint256(_funding), 1, 1e24);
        uint256 amount = bound(uint256(_award), 1, funding);
        _fund(funding);
        uint256 paidId = _create(amount);
        uint256 cancelledId = _create(funding);
        vm.startPrank(address(safe));
        treasury.cancelTicket(cancelledId);
        treasury.payGrant(paidId);
        vm.stopPrank();
        assertEq(treasury.availableUSDC(), funding - amount);
        assertEq(usdc.balanceOf(address(treasury)), funding - amount);
        assertEq(usdc.balanceOf(recipient), amount);
        assertEq(treasury.ticketCount(), 2);
    }

    function _fund(uint256 _amount) internal {
        // Gross up the fixture to fund exactly the requested net grant balance.
        _amount += (_amount - 1) / 39;
        usdc.mint(donor, _amount);
        vm.startPrank(donor);
        usdc.approve(address(treasury), _amount);
        treasury.contribute(address(usdc), _amount, emptyIntakePlan(), signedIntake(treasury, address(usdc), _amount));
        vm.stopPrank();
    }

    function _create(uint256 _amount) internal returns (uint256) {
        vm.prank(address(safe));
        return treasury.createTicket(recipient, _amount, applicationHash);
    }

    function _assertPending(uint256 _ticketId, uint256 _amount) internal view {
        _assertTicket(_ticketId, recipient, _amount, applicationHash, FoundationGrantTreasury.TicketStatus.Pending);
    }

    function _assertTicket(
        uint256 _id,
        address _recipient,
        uint256 _amount,
        bytes32 _hash,
        FoundationGrantTreasury.TicketStatus _status
    ) internal view {
        (
            address actualRecipient,
            uint256 actualAmount,
            bytes32 actualHash,
            FoundationGrantTreasury.TicketStatus actualStatus
        ) = treasury.tickets(_id);
        assertEq(actualRecipient, _recipient);
        assertEq(actualAmount, _amount);
        assertEq(actualHash, _hash);
        assertEq(uint256(actualStatus), uint256(_status));
    }
}
