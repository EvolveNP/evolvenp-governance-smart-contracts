// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;
import {signedIntake, signApproval} from "./TreasuryInitialization.sol";

import {InitializationEndpoint, conversionConfig, emptyIntakePlan} from "./TreasuryInitialization.sol";
import {Test} from "forge-std/Test.sol";
import {FoundationGrantTreasury} from "../src/FoundationGrantTreasury.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {SafeERC20} from "../lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";

contract IntakeToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    enum Mode {
        Normal,
        NoReturn,
        FalseReturn,
        RevertTransfer,
        Tax,
        Reenter
    }
    Mode public mode;
    uint8 public immutable decimals;

    constructor(uint8 decimals_) {
        decimals = decimals_;
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (mode == Mode.FalseReturn) return false;
        require(mode != Mode.RevertTransfer, "transfer reverted");
        if (mode == Mode.Reenter) {
            FoundationGrantTreasury(to)
                .contribute(
                    address(this), 1, emptyIntakePlan(), FoundationGrantTreasury.ScreeningAuthorization(0, 0, "")
                );
        }
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += mode == Mode.Tax ? amount - 1 : amount;
        if (mode == Mode.NoReturn) {
            assembly { return(0, 0) }
        }
        return true;
    }
}

contract IntakeWETH is IntakeToken {
    enum DepositMode {
        Normal,
        RevertDeposit,
        ShortMint,
        ReenterETH,
        ReenterERC20
    }
    DepositMode public depositMode;

    constructor() IntakeToken(18) {}

    function setDepositMode(DepositMode value) external {
        depositMode = value;
    }

    function deposit() external payable {
        require(depositMode != DepositMode.RevertDeposit, "deposit reverted");
        if (depositMode == DepositMode.ReenterETH) {
            FoundationGrantTreasury(msg.sender).contributeETH{value: 1}(
                emptyIntakePlan(), FoundationGrantTreasury.ScreeningAuthorization(0, 0, "")
            );
        }
        if (depositMode == DepositMode.ReenterERC20) {
            FoundationGrantTreasury(msg.sender)
                .contribute(
                    address(this), 1, emptyIntakePlan(), FoundationGrantTreasury.ScreeningAuthorization(0, 0, "")
                );
        }
        balanceOf[msg.sender] += depositMode == DepositMode.ShortMint ? msg.value - 1 : msg.value;
    }
}

contract FoundationGrantTreasuryV2 is FoundationGrantTreasury {
    uint256 public revision;

    function initializeV2() external reinitializer(2) onlyByFoundation {
        revision = 2;
    }
}

contract FoundationGrantTreasuryTest is Test {
    FoundationGrantTreasury internal treasury;
    FoundationGrantTreasury internal implementation;
    address internal initializationEndpoint;
    IntakeToken internal token;
    IntakeToken internal usdc;
    IntakeWETH internal weth;
    address internal foundation = makeAddr("foundationSafe");
    address internal member = makeAddr("member");

    event ContributionReceived(
        uint256 indexed contributionId, address indexed contributor, address indexed asset, uint256 amount
    );
    event AssetAllowlistUpdated(address indexed token, bool allowed);

    function setUp() public {
        vm.warp(1_000);
        token = new IntakeToken(18);
        usdc = new IntakeToken(6);
        weth = new IntakeWETH();
        implementation = new FoundationGrantTreasury();
        initializationEndpoint = address(new InitializationEndpoint());
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(implementation),
            abi.encodeCall(
                FoundationGrantTreasury.initialize,
                (foundation, address(usdc), address(weth), conversionConfig(initializationEndpoint))
            )
        );
        treasury = FoundationGrantTreasury(address(proxy));
        vm.startPrank(foundation);
        treasury.setAssetAllowed(address(token), true);
        treasury.setAssetAllowed(address(usdc), true);
        vm.stopPrank();
        token.mint(member, 100 ether);
        usdc.mint(member, 100e6);
        vm.startPrank(member);
        token.approve(address(treasury), type(uint256).max);
        usdc.approve(address(treasury), type(uint256).max);
        vm.stopPrank();
    }

    function test_InvalidScreeningConfiguration() public {
        vm.startPrank(treasury.screeningAdmin());
        vm.expectRevert(FoundationGrantTreasury.InvalidAddress.selector);
        treasury.setScreeningSigner(address(0));
        vm.expectRevert(FoundationGrantTreasury.InvalidAddress.selector);
        treasury.setScreeningSigner(foundation);
        vm.stopPrank();
        vm.prank(foundation);
        vm.expectRevert(FoundationGrantTreasury.InvalidAddress.selector);
        treasury.setManagementFeeRecipient(address(treasury));
        FoundationGrantTreasury.ConversionConfig memory cfg = conversionConfig(initializationEndpoint);
        cfg.screeningAdmin = address(0);
        bytes memory data =
            abi.encodeCall(FoundationGrantTreasury.initialize, (foundation, address(usdc), address(weth), cfg));
        vm.expectRevert(FoundationGrantTreasury.InvalidAddress.selector);
        new ERC1967Proxy(address(implementation), data);
    }

    function test_ScreeningBindsAllFieldsAndDomain() public {
        FoundationGrantTreasury.ScreeningAuthorization memory auth =
            signApproval(address(treasury), member, address(usdc), 100, 9, 1100, 1, 1);
        vm.expectRevert(FoundationGrantTreasury.InvalidScreeningSignature.selector);
        treasury.contribute(address(usdc), 100, emptyIntakePlan(), auth);
        vm.startPrank(member);
        vm.expectRevert(FoundationGrantTreasury.InvalidScreeningSignature.selector);
        treasury.contribute(address(token), 100, emptyIntakePlan(), auth);
        vm.expectRevert(FoundationGrantTreasury.InvalidScreeningSignature.selector);
        treasury.contribute(address(usdc), 101, emptyIntakePlan(), auth);
        vm.expectRevert(FoundationGrantTreasury.InvalidScreeningSignature.selector);
        treasury.contribute(
            address(usdc),
            100,
            emptyIntakePlan(),
            signApproval(address(implementation), member, address(usdc), 100, 9, 1100, 1, 1)
        );
        uint256 chain = block.chainid;
        vm.chainId(chain + 1);
        vm.expectRevert(FoundationGrantTreasury.InvalidScreeningSignature.selector);
        treasury.contribute(address(usdc), 100, emptyIntakePlan(), auth);
        vm.chainId(chain);
        treasury.contribute(address(usdc), 100, emptyIntakePlan(), auth);
        vm.expectRevert(FoundationGrantTreasury.ScreeningNonceUsed.selector);
        treasury.contribute(address(usdc), 100, emptyIntakePlan(), auth);
        vm.stopPrank();
        assertEq(treasury.contributionCount(), 1);
    }

    function test_ScreeningETHRejectsWrappedApprovalAndMissingOrExpiredSignature() public {
        _enableETH();
        vm.startPrank(member);
        vm.expectRevert(FoundationGrantTreasury.InvalidScreeningSignature.selector);
        treasury.contributeETH{value: 1}(emptyIntakePlan(), signedIntake(treasury, address(weth), 1));
        vm.expectRevert(FoundationGrantTreasury.InvalidScreeningSignature.selector);
        treasury.contributeETH{value: 1}(emptyIntakePlan(), FoundationGrantTreasury.ScreeningAuthorization(1, 1100, ""));
        vm.expectRevert(FoundationGrantTreasury.ScreeningExpired.selector);
        treasury.contributeETH{value: 1}(
            emptyIntakePlan(), signApproval(address(treasury), member, address(0), 1, 1, 999, 1, 1)
        );
        vm.stopPrank();
        assertFalse(treasury.usedScreeningNonces(member, 1));
    }

    function test_ScreeningRoleSeparationAndRotation() public {
        address admin = treasury.screeningAdmin();
        address signer = treasury.screeningSigner();
        vm.prank(foundation);
        vm.expectRevert(FoundationGrantTreasury.OnlyScreeningAdmin.selector);
        treasury.revokeScreeningSigner();
        vm.startPrank(admin);
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.setManagementFeeRecipient(admin);
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.payGrant(1);
        treasury.revokeScreeningSigner();
        vm.stopPrank();
        vm.prank(member);
        vm.expectRevert(FoundationGrantTreasury.ScreeningDisabled.selector);
        treasury.contribute(address(usdc), 100, emptyIntakePlan(), signedIntake(treasury, address(usdc), 100));
        vm.prank(admin);
        treasury.setScreeningSigner(signer);
        vm.prank(member);
        vm.expectRevert(FoundationGrantTreasury.InvalidScreeningSignature.selector);
        treasury.contribute(address(usdc), 100, emptyIntakePlan(), signedIntake(treasury, address(usdc), 100));
        vm.prank(admin);
        treasury.setScreeningSigner(vm.addr(2));
        vm.prank(foundation);
        treasury.setManagementFeeRecipient(address(1234));
        vm.prank(member);
        treasury.contribute(
            address(usdc),
            100,
            emptyIntakePlan(),
            signApproval(address(treasury), member, address(usdc), 100, 1, 1100, 4, 2)
        );
        assertEq(usdc.balanceOf(address(1234)), 2);
    }

    function testFuzz_FeeConservation(uint96 input) public {
        uint256 amount = bound(input, 1, 100e6);
        vm.prank(member);
        treasury.contribute(address(usdc), amount, emptyIntakePlan(), signedIntake(treasury, address(usdc), amount));
        assertEq(usdc.balanceOf(address(0xfee)), amount / 40);
        assertEq(treasury.availableUSDC(), amount - amount / 40);
        assertEq(usdc.balanceOf(address(treasury)), treasury.availableUSDC());
    }

    function test_ProxyInitializationIsAtomicAndLocked() public {
        assertEq(treasury.foundationAddress(), foundation);
        assertEq(treasury.usdc(), address(usdc));
        assertEq(treasury.weth(), address(weth));
        assertTrue(treasury.conversionPaused());

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        treasury.initialize(member, address(usdc), address(weth), conversionConfig(initializationEndpoint));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(member, address(usdc), address(weth), conversionConfig(initializationEndpoint));
    }

    function test_OnlyFoundationCanUpgradeEvenWhenCallerIsConversionOperator() public {
        FoundationGrantTreasuryV2 nextImplementation = new FoundationGrantTreasuryV2();

        vm.prank(member);
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.upgradeToAndCall(address(nextImplementation), "");

        vm.prank(foundation);
        treasury.setConversionOperator(member, true);
        vm.prank(member);
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.upgradeToAndCall(address(nextImplementation), "");

        vm.prank(foundation);
        vm.expectRevert(UUPSUpgradeable.UUPSUnauthorizedCallContext.selector);
        implementation.upgradeToAndCall(address(nextImplementation), "");
    }

    function test_FoundationCannotUpgradeToIncompatibleImplementation() public {
        vm.prank(foundation);
        vm.expectRevert(abi.encodeWithSelector(ERC1967Utils.ERC1967InvalidImplementation.selector, address(token)));
        treasury.upgradeToAndCall(address(token), "");
        assertEq(treasury.foundationAddress(), foundation);
    }

    function test_FoundationUpgradePreservesBalancesAndTickets() public {
        vm.startPrank(member);
        treasury.contribute(address(usdc), 10e6, emptyIntakePlan(), signedIntake(treasury, address(usdc), 10e6));
        (uint256 pendingId,) = treasury.contribute(
            address(token), 1 ether, emptyIntakePlan(), signedIntake(treasury, address(token), 1 ether)
        );
        vm.stopPrank();
        vm.prank(foundation);
        uint256 ticketId = treasury.createTicket(member, 2e6, keccak256("application"));

        FoundationGrantTreasuryV2 nextImplementation = new FoundationGrantTreasuryV2();
        vm.prank(foundation);
        treasury.upgradeToAndCall(
            address(nextImplementation), abi.encodeCall(FoundationGrantTreasuryV2.initializeV2, ())
        );

        FoundationGrantTreasuryV2 upgraded = FoundationGrantTreasuryV2(address(treasury));
        assertEq(upgraded.revision(), 2);
        assertEq(upgraded.foundationAddress(), foundation);
        assertEq(upgraded.contributionCount(), 2);
        assertEq(upgraded.availableUSDC(), 9750000);
        assertEq(usdc.balanceOf(address(upgraded)), 9750000);
        assertEq(upgraded.pendingBalances(address(token)), 1 ether);
        (,,,,, uint256 remainingInput,,,) = upgraded.contributions(pendingId);
        assertEq(remainingInput, 1 ether);
        assertTrue(upgraded.assetAllowed(address(token)));
        assertTrue(upgraded.conversionPaused());

        vm.prank(foundation);
        upgraded.payGrant(ticketId);
        assertEq(upgraded.availableUSDC(), 7750000);
    }

    function test_ContributionRecordsPendingInputAndEvent() public {
        vm.expectEmit(true, true, true, true, address(treasury));
        emit ContributionReceived(1, member, address(token), 2 ether);
        vm.prank(member);
        (uint256 returnedId,) = treasury.contribute(
            address(token), 2 ether, emptyIntakePlan(), signedIntake(treasury, address(token), 2 ether)
        );
        assertEq(returnedId, 1);
        (
            uint256 id,
            address contributor,
            address asset,
            uint256 amount,
            uint256 timestamp,
            uint256 remaining,
            uint256 cumulative,
            uint256 nextAttempt,
            FoundationGrantTreasury.Status status
        ) = treasury.contributions(1);
        assertEq(id, 1);
        assertEq(contributor, member);
        assertEq(asset, address(token));
        assertEq(amount, 2 ether);
        assertEq(timestamp, block.timestamp);
        assertEq(remaining, amount);
        assertEq(cumulative, 0);
        assertEq(nextAttempt, block.timestamp);
        assertEq(uint256(status), uint256(FoundationGrantTreasury.Status.Pending));
        assertEq(token.balanceOf(member), 98 ether);
        assertEq(token.balanceOf(address(treasury)), amount);
        assertEq(treasury.pendingBalances(address(token)), amount);
        assertEq(treasury.availableUSDC(), 0);
    }

    function test_USDCSettlesImmediatelyInBaseUnits() public {
        vm.prank(member);
        treasury.contribute(
            address(usdc), 12_345_678, emptyIntakePlan(), signedIntake(treasury, address(usdc), 12_345_678)
        );
        (,,,,, uint256 remaining, uint256 cumulative, uint256 nextAttempt, FoundationGrantTreasury.Status status) =
            treasury.contributions(1);
        assertEq(remaining, 0);
        assertEq(cumulative, 12_345_678);
        assertEq(nextAttempt, 0);
        assertEq(uint256(status), uint256(FoundationGrantTreasury.Status.Converted));
        assertEq(treasury.availableUSDC(), 12_037_037);
        assertEq(usdc.balanceOf(address(treasury)), 12_037_037);
        assertEq(treasury.pendingBalances(address(usdc)), 0);
    }

    function testFuzz_MultipleContributionsAccumulate(uint96 first, uint96 second) public {
        uint256 a = bound(uint256(first), 1, 50 ether);
        uint256 b = bound(uint256(second), 1, 50 ether);
        vm.startPrank(member);
        (uint256 firstId,) =
            treasury.contribute(address(token), a, emptyIntakePlan(), signedIntake(treasury, address(token), a));
        assertEq(firstId, 1);
        (uint256 secondId,) =
            treasury.contribute(address(token), b, emptyIntakePlan(), signedIntake(treasury, address(token), b));
        assertEq(secondId, 2);
        vm.stopPrank();
        assertEq(treasury.contributionCount(), 2);
        assertEq(treasury.pendingBalances(address(token)), a + b);
        assertEq(token.balanceOf(address(treasury)), a + b);
    }

    function test_AnyWalletCanContribute() public {
        address other = makeAddr("other");
        token.mint(other, 1);
        vm.startPrank(other);
        token.approve(address(treasury), 1);
        treasury.contribute(address(token), 1, emptyIntakePlan(), signedIntake(treasury, address(token), 1));
        vm.stopPrank();
        (, address contributor,,,,,,,) = treasury.contributions(1);
        assertEq(contributor, other);
    }

    function test_RejectsZeroAmount() public {
        vm.expectRevert(FoundationGrantTreasury.InvalidAmount.selector);
        vm.prank(member);
        treasury.contribute(address(token), 0, emptyIntakePlan(), signedIntake(treasury, address(token), 0));
        assertEq(treasury.contributionCount(), 0);
    }

    function test_USDCMustBeAllowlisted() public {
        vm.prank(foundation);
        treasury.setAssetAllowed(address(usdc), false);
        vm.expectRevert(abi.encodeWithSelector(FoundationGrantTreasury.AssetNotAllowed.selector, address(usdc)));
        vm.prank(member);
        treasury.contribute(address(usdc), 1, emptyIntakePlan(), signedIntake(treasury, address(usdc), 1));
    }

    function test_RemovalPreservesPendingAndReenableAllowsIntake() public {
        vm.prank(member);
        treasury.contribute(address(token), 10, emptyIntakePlan(), signedIntake(treasury, address(token), 10));
        vm.prank(foundation);
        treasury.setAssetAllowed(address(token), false);
        vm.expectRevert(abi.encodeWithSelector(FoundationGrantTreasury.AssetNotAllowed.selector, address(token)));
        vm.prank(member);
        treasury.contribute(address(token), 10, emptyIntakePlan(), signedIntake(treasury, address(token), 10));
        assertEq(treasury.pendingBalances(address(token)), 10);
        assertEq(token.balanceOf(address(treasury)), 10);
        vm.prank(foundation);
        treasury.setAssetAllowed(address(token), true);
        vm.prank(member);
        treasury.contribute(address(token), 10, emptyIntakePlan(), signedIntake(treasury, address(token), 10));
        assertEq(treasury.pendingBalances(address(token)), 20);
    }

    function test_OnlyFoundationCanUpdateAllowlist() public {
        vm.expectRevert(FoundationGrantTreasury.OnlyFoundation.selector);
        treasury.setAssetAllowed(address(token), false);
        vm.expectEmit(true, false, false, true, address(treasury));
        emit AssetAllowlistUpdated(address(token), false);
        vm.prank(foundation);
        treasury.setAssetAllowed(address(token), false);
        assertFalse(treasury.assetAllowed(address(token)));
    }

    function test_RejectsInvalidTokenAddresses() public {
        vm.startPrank(foundation);
        vm.expectRevert(FoundationGrantTreasury.InvalidAddress.selector);
        treasury.setAssetAllowed(address(0), true);
        vm.expectRevert(FoundationGrantTreasury.InvalidAddress.selector);
        treasury.setAssetAllowed(member, true);
        vm.stopPrank();
    }

    function test_ProxyInitializationRejectsInvalidConfiguration() public {
        vm.expectRevert(FoundationGrantTreasury.InvalidAddress.selector);
        new ERC1967Proxy(
            address(implementation),
            abi.encodeCall(
                FoundationGrantTreasury.initialize,
                (address(0), address(usdc), address(weth), conversionConfig(initializationEndpoint))
            )
        );
        vm.expectRevert(FoundationGrantTreasury.InvalidAddress.selector);
        new ERC1967Proxy(
            address(implementation),
            abi.encodeCall(
                FoundationGrantTreasury.initialize,
                (foundation, address(0), address(weth), conversionConfig(initializationEndpoint))
            )
        );
        vm.expectRevert(FoundationGrantTreasury.InvalidAddress.selector);
        new ERC1967Proxy(
            address(implementation),
            abi.encodeCall(
                FoundationGrantTreasury.initialize,
                (foundation, member, address(weth), conversionConfig(initializationEndpoint))
            )
        );
    }

    function test_InsufficientAllowanceRollsBack() public {
        vm.prank(member);
        token.approve(address(treasury), 0);
        vm.expectRevert();
        vm.prank(member);
        treasury.contribute(address(token), 1, emptyIntakePlan(), signedIntake(treasury, address(token), 1));
        _assertNoContribution();
    }

    function test_InsufficientBalanceRollsBack() public {
        vm.expectRevert();
        vm.prank(member);
        treasury.contribute(
            address(token), 101 ether, emptyIntakePlan(), signedIntake(treasury, address(token), 101 ether)
        );
        _assertNoContribution();
    }

    function test_FalseReturnRejected() public {
        token.setMode(IntakeToken.Mode.FalseReturn);
        vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(token)));
        vm.prank(member);
        treasury.contribute(address(token), 1, emptyIntakePlan(), signedIntake(treasury, address(token), 1));
        _assertNoContribution();
    }

    function test_RevertingTransferRollsBack() public {
        token.setMode(IntakeToken.Mode.RevertTransfer);
        vm.expectRevert(bytes("transfer reverted"));
        vm.prank(member);
        treasury.contribute(address(token), 1, emptyIntakePlan(), signedIntake(treasury, address(token), 1));
        _assertNoContribution();
    }

    function test_NoReturnTokenAccepted() public {
        token.setMode(IntakeToken.Mode.NoReturn);
        vm.prank(member);
        treasury.contribute(address(token), 1, emptyIntakePlan(), signedIntake(treasury, address(token), 1));
        assertEq(treasury.pendingBalances(address(token)), 1);
    }

    function test_TransferTaxRejectedAtomically() public {
        token.setMode(IntakeToken.Mode.Tax);
        vm.expectRevert(FoundationGrantTreasury.UnsupportedTokenTransfer.selector);
        vm.prank(member);
        treasury.contribute(address(token), 10, emptyIntakePlan(), signedIntake(treasury, address(token), 10));
        _assertNoContribution();
        assertEq(token.balanceOf(member), 100 ether);
    }

    function test_ReentrantIntakeRejected() public {
        token.setMode(IntakeToken.Mode.Reenter);
        vm.expectRevert(ReentrancyGuardUpgradeable.ReentrancyGuardReentrantCall.selector);
        vm.prank(member);
        treasury.contribute(address(token), 1, emptyIntakePlan(), signedIntake(treasury, address(token), 1));
        _assertNoContribution();
    }

    function test_UnsolicitedTransfersExcludedFromOfficialAccounting() public {
        vm.startPrank(member);
        assertTrue(token.transfer(address(treasury), 7));
        assertTrue(usdc.transfer(address(treasury), 9));
        assertEq(treasury.contributionCount(), 0);
        assertEq(treasury.availableUSDC(), 0);
        assertEq(treasury.pendingBalances(address(token)), 0);
        treasury.contribute(address(token), 2, emptyIntakePlan(), signedIntake(treasury, address(token), 2));
        treasury.contribute(address(usdc), 3, emptyIntakePlan(), signedIntake(treasury, address(usdc), 3));
        vm.stopPrank();
        assertEq(treasury.pendingBalances(address(token)), 2);
        assertEq(treasury.availableUSDC(), 3);
        assertEq(token.balanceOf(address(treasury)), 9);
        assertEq(usdc.balanceOf(address(treasury)), 12);
    }

    function test_ERC20IntakeRejectsAttachedETH() public {
        vm.deal(member, 1 ether);
        vm.prank(member);
        (bool success,) = address(treasury).call{value: 1 ether}(
            abi.encodeCall(
                treasury.contribute, (address(token), 1, emptyIntakePlan(), signedIntake(treasury, address(token), 1))
            )
        );
        assertFalse(success);
        assertEq(treasury.contributionCount(), 0);
    }

    function test_ETHWrapsAndRecordsPendingContribution() public {
        _enableETH();
        vm.expectEmit(true, true, true, true, address(treasury));
        emit ContributionReceived(1, member, address(weth), 2 ether);
        vm.prank(member);
        (uint256 returnedId,) =
            treasury.contributeETH{value: 2 ether}(emptyIntakePlan(), signedIntake(treasury, address(0), 2 ether));
        assertEq(returnedId, 1);
        (
            uint256 id,
            address contributor,
            address asset,
            uint256 amount,
            uint256 timestamp,
            uint256 remaining,
            uint256 cumulative,
            uint256 nextAttempt,
            FoundationGrantTreasury.Status status
        ) = treasury.contributions(1);
        assertEq(id, 1);
        assertEq(contributor, member);
        assertEq(asset, address(weth));
        assertEq(amount, 2 ether);
        assertEq(timestamp, block.timestamp);
        assertEq(remaining, amount);
        assertEq(cumulative, 0);
        assertEq(nextAttempt, block.timestamp);
        assertEq(uint256(status), uint256(FoundationGrantTreasury.Status.Pending));
        assertEq(weth.balanceOf(address(treasury)), amount);
        assertEq(treasury.pendingBalances(address(weth)), amount);
        assertEq(treasury.availableUSDC(), 0);
        assertEq(address(treasury).balance, 0);
        assertEq(address(weth).balance, amount);
        assertEq(member.balance, 8 ether);
    }

    function test_ETHRequiresWETHAllowlist() public {
        vm.deal(member, 1 ether);
        vm.expectRevert(abi.encodeWithSelector(FoundationGrantTreasury.AssetNotAllowed.selector, address(weth)));
        vm.prank(member);
        treasury.contributeETH{value: 1 ether}(emptyIntakePlan(), signedIntake(treasury, address(0), 1 ether));
        _assertNoETHContribution();
        assertEq(member.balance, 1 ether);
    }

    function test_ETHRejectsZeroValue() public {
        _enableETH();
        vm.expectRevert(FoundationGrantTreasury.InvalidAmount.selector);
        vm.prank(member);
        treasury.contributeETH(emptyIntakePlan(), signedIntake(treasury, address(0), 0));
        _assertNoETHContribution();
    }

    function test_ETHDepositFailureRollsBack() public {
        _enableETH();
        weth.setDepositMode(IntakeWETH.DepositMode.RevertDeposit);
        vm.expectRevert(bytes("deposit reverted"));
        vm.prank(member);
        treasury.contributeETH{value: 1 ether}(emptyIntakePlan(), signedIntake(treasury, address(0), 1 ether));
        _assertNoETHContribution();
        assertEq(member.balance, 10 ether);
    }

    function test_ETHIncorrectMintRollsBack() public {
        _enableETH();
        weth.setDepositMode(IntakeWETH.DepositMode.ShortMint);
        vm.expectRevert(FoundationGrantTreasury.UnsupportedTokenTransfer.selector);
        vm.prank(member);
        treasury.contributeETH{value: 1 ether}(emptyIntakePlan(), signedIntake(treasury, address(0), 1 ether));
        _assertNoETHContribution();
        assertEq(member.balance, 10 ether);
    }

    function test_ETHReentrancyRejected() public {
        _enableETH();
        weth.setDepositMode(IntakeWETH.DepositMode.ReenterETH);
        vm.expectRevert(ReentrancyGuardUpgradeable.ReentrancyGuardReentrantCall.selector);
        vm.prank(member);
        treasury.contributeETH{value: 1 ether}(emptyIntakePlan(), signedIntake(treasury, address(0), 1 ether));
        _assertNoETHContribution();
    }

    function test_ETHCannotReenterERC20Intake() public {
        _enableETH();
        weth.setDepositMode(IntakeWETH.DepositMode.ReenterERC20);
        vm.expectRevert(ReentrancyGuardUpgradeable.ReentrancyGuardReentrantCall.selector);
        vm.prank(member);
        treasury.contributeETH{value: 1 ether}(emptyIntakePlan(), signedIntake(treasury, address(0), 1 ether));
        _assertNoETHContribution();
    }

    function test_PlainETHTransferRejected() public {
        _enableETH();
        vm.prank(member);
        (bool success,) = address(treasury).call{value: 1 ether}("");
        assertFalse(success);
        _assertNoETHContribution();
        assertEq(member.balance, 10 ether);
    }

    function test_ETHRemovalPreservesPendingAndReenableWorks() public {
        _enableETH();
        vm.prank(member);
        treasury.contributeETH{value: 1 ether}(emptyIntakePlan(), signedIntake(treasury, address(0), 1 ether));
        vm.prank(foundation);
        treasury.setAssetAllowed(address(weth), false);
        vm.expectRevert(abi.encodeWithSelector(FoundationGrantTreasury.AssetNotAllowed.selector, address(weth)));
        vm.prank(member);
        treasury.contributeETH{value: 1 ether}(emptyIntakePlan(), signedIntake(treasury, address(0), 1 ether));
        assertEq(treasury.pendingBalances(address(weth)), 1 ether);
        assertEq(weth.balanceOf(address(treasury)), 1 ether);
        vm.prank(foundation);
        treasury.setAssetAllowed(address(weth), true);
        vm.prank(member);
        (uint256 id,) =
            treasury.contributeETH{value: 1 ether}(emptyIntakePlan(), signedIntake(treasury, address(0), 1 ether));
        assertEq(id, 2);
        assertEq(treasury.pendingBalances(address(weth)), 2 ether);
    }

    function testFuzz_ETHAndERC20WETHShareAccounting(uint96 first, uint96 second) public {
        _enableETH();
        uint256 a = bound(uint256(first), 1, 5 ether);
        uint256 b = bound(uint256(second), 1, 5 ether);
        // Preexisting WETH must not be included in the new ETH contribution.
        weth.mint(address(treasury), 7);
        weth.mint(member, b);
        vm.startPrank(member);
        weth.approve(address(treasury), b);
        (uint256 erc20Id,) =
            treasury.contribute(address(weth), b, emptyIntakePlan(), signedIntake(treasury, address(weth), b));
        assertEq(erc20Id, 1);
        (uint256 ethId,) = treasury.contributeETH{value: a}(emptyIntakePlan(), signedIntake(treasury, address(0), a));
        assertEq(ethId, 2);
        vm.stopPrank();
        assertEq(treasury.pendingBalances(address(weth)), a + b);
        assertEq(weth.balanceOf(address(treasury)), a + b + 7);
        assertEq(treasury.availableUSDC(), 0);
    }

    function test_ETHFromAnotherWalletAndForcedBalanceExcluded() public {
        _enableETH();
        address other = makeAddr("ethContributor");
        vm.deal(other, 1 ether);
        // Simulate ETH arriving outside the payable entry point (e.g. forced ETH).
        vm.deal(address(treasury), 3 ether);
        vm.prank(other);
        treasury.contributeETH{value: 1 ether}(emptyIntakePlan(), signedIntake(treasury, address(0), 1 ether));
        (, address contributor,,,,,,,) = treasury.contributions(1);
        assertEq(contributor, other);
        assertEq(treasury.pendingBalances(address(weth)), 1 ether);
        assertEq(address(treasury).balance, 3 ether);
        assertEq(address(weth).balance, 1 ether);
    }

    function test_ProxyInitializationRejectsInvalidWETH() public {
        vm.expectRevert(FoundationGrantTreasury.InvalidAddress.selector);
        new ERC1967Proxy(
            address(implementation),
            abi.encodeCall(
                FoundationGrantTreasury.initialize,
                (foundation, address(usdc), address(0), conversionConfig(initializationEndpoint))
            )
        );
        vm.expectRevert(FoundationGrantTreasury.InvalidAddress.selector);
        new ERC1967Proxy(
            address(implementation),
            abi.encodeCall(
                FoundationGrantTreasury.initialize,
                (foundation, address(usdc), member, conversionConfig(initializationEndpoint))
            )
        );
        vm.expectRevert(FoundationGrantTreasury.InvalidAddress.selector);
        new ERC1967Proxy(
            address(implementation),
            abi.encodeCall(
                FoundationGrantTreasury.initialize,
                (foundation, address(usdc), address(usdc), conversionConfig(initializationEndpoint))
            )
        );
    }

    function _enableETH() internal {
        vm.prank(foundation);
        treasury.setAssetAllowed(address(weth), true);
        vm.deal(member, 10 ether);
    }

    function _assertNoETHContribution() internal view {
        assertEq(treasury.contributionCount(), 0);
        assertEq(treasury.pendingBalances(address(weth)), 0);
        assertEq(weth.balanceOf(address(treasury)), 0);
        assertEq(treasury.availableUSDC(), 0);
        assertEq(address(treasury).balance, 0);
        assertEq(address(weth).balance, 0);
    }

    function _assertNoContribution() internal view {
        assertEq(treasury.contributionCount(), 0);
        assertEq(treasury.pendingBalances(address(token)), 0);
        assertEq(treasury.availableUSDC(), 0);
        assertEq(token.balanceOf(address(treasury)), 0);
    }
}
