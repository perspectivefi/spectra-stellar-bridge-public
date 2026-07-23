// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {Test, Vm} from "forge-std/Test.sol";
import {PTBridge} from "src/PTBridge.sol";
import {IPTBridge} from "src/interfaces/IPTBridge.sol";
import {AxelarMessenger} from "src/adapters/AxelarMessenger.sol";
import {BridgeMessages} from "src/libraries/BridgeMessages.sol";
import {MockPrincipalToken} from "./mocks/MockPrincipalToken.sol";
import {MockAxelarGateway} from "./mocks/MockAxelarGateway.sol";
import {MockAxelarGasService} from "./mocks/MockAxelarGasService.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {IAccessManaged} from "@openzeppelin/contracts/access/manager/IAccessManaged.sol";
import {WrappedStellarPT} from "src/WrappedStellarPT.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";

contract PTBridgeTest is Test {
    PTBridge public bridge;
    PTBridge public bridgeImpl;
    AxelarMessenger public messenger;
    AxelarMessenger public messengerImpl;
    MockPrincipalToken public pt;
    MockAxelarGateway public gateway;
    MockAxelarGasService public gasService;
    AccessManager public manager;

    address public admin = address(0x1);
    address public user = address(0x2);
    address public underlying = address(0x3);
    address public feeRecipient = address(0x4);
    string public stellarMessengerAddress = "CCSNWHMQSPTW4PS7L32OIMH7Z6NFNCKYZKNFSWRSYX7MK64KHBDZDT5I";
    string public stellarRecipient = "GDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM";

    uint256 public constant MATURITY = 1735689600; // Jan 1, 2025
    uint256 public constant INITIAL_BALANCE = 1000e18;
    uint256 public constant BRIDGE_AMOUNT = 100e18;

    function setUp() public {
        vm.startPrank(admin);

        // Deploy AccessManager
        manager = new AccessManager(admin);

        // Deploy mocks
        gateway = new MockAxelarGateway();
        gasService = new MockAxelarGasService();

        // Deploy PT
        pt = new MockPrincipalToken(
            "PT-aUSDC",
            "PT-aUSDC",
            18,
            MATURITY,
            underlying
        );

        // Deploy messenger implementation and proxy
        messengerImpl = new AxelarMessenger();
        bytes memory messengerInitData = abi.encodeCall(
            AxelarMessenger.initialize,
            (address(gateway), address(gasService), address(manager))
        );
        TransparentUpgradeableProxy messengerProxy = new TransparentUpgradeableProxy(
            address(messengerImpl),
            admin,
            messengerInitData
        );
        messenger = AxelarMessenger(address(messengerProxy));

        // Deploy beacon for WrappedStellarPT
        WrappedStellarPT wrappedPtImpl = new WrappedStellarPT();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(wrappedPtImpl), admin);

        // Deploy bridge implementation and proxy
        bridgeImpl = new PTBridge();
        bytes memory bridgeInitData = abi.encodeCall(
            PTBridge.initialize,
            (address(manager), address(beacon))
        );
        TransparentUpgradeableProxy bridgeProxy = new TransparentUpgradeableProxy(
            address(bridgeImpl),
            admin,
            bridgeInitData
        );
        bridge = PTBridge(address(bridgeProxy));

        // Configure messenger and bridge
        messenger.setBridge(address(bridge));
        bridge.migrateMessenger(address(messenger), "");
        bridge.setTrustedRemote(stellarMessengerAddress);
        bridge.setStellarChain("stellar-2026-q1-2");

        // Mint PT to user
        pt.mint(user, INITIAL_BALANCE);

        // Give user ETH for gas payments
        vm.deal(user, 10 ether);

        vm.stopPrank();
    }

    function test_Initialize() public view {
        assertEq(bridge.rateLimitWindow(), 3600);
    }

    function test_BridgeToStellar() public {
        vm.startPrank(user);

        // Approve bridge to spend PT
        pt.approve(address(bridge), BRIDGE_AMOUNT);

        // Get initial balances
        uint256 userBalanceBefore = pt.balanceOf(user);
        uint256 bridgeBalanceBefore = pt.balanceOf(address(bridge));

        // Bridge PT to Stellar
        uint256 nonce = bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            stellarRecipient
        , msg.sender, 0);

        vm.stopPrank();

        // Verify balances
        assertEq(pt.balanceOf(user), userBalanceBefore - BRIDGE_AMOUNT);
        assertEq(pt.balanceOf(address(bridge)), bridgeBalanceBefore + BRIDGE_AMOUNT);
        assertEq(bridge.lockedBalance(address(pt)), BRIDGE_AMOUNT);

        // Verify nonce is valid
        assertEq(nonce, 0);

        // Verify cross-chain call made
        assertEq(gateway.getCallsCount(), 1);
        MockAxelarGateway.ContractCallData memory call = gateway.getCall(0);
        assertEq(call.destinationChain, "stellar-2026-q1-2");
        assertEq(call.destinationAddress, stellarMessengerAddress);
    }

    function test_BridgeToStellar_ZeroAmount() public {
        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);

        vm.expectRevert(IPTBridge.ZeroAmount.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            0,
            stellarRecipient
        , msg.sender, 0);
        vm.stopPrank();
    }

    function test_BridgeToStellar_EmptyRecipient() public {
        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);

        vm.expectRevert(IPTBridge.EmptyRecipient.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            ""
        , msg.sender, 0);
        vm.stopPrank();
    }

    function test_BridgeToStellar_InvalidStellarAddress() public {
        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);

        // Invalid address (wrong prefix)
        vm.expectRevert(IPTBridge.InvalidStellarAddress.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            "XDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM"
        , msg.sender, 0);

        // Invalid address (wrong length)
        vm.expectRevert(IPTBridge.InvalidStellarAddress.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            "GDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFU"
        , msg.sender, 0);

        // Invalid address (invalid characters)
        vm.expectRevert(IPTBridge.InvalidStellarAddress.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            "GDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREO!M"
        , msg.sender, 0);
        vm.stopPrank();
    }

    function test_BridgeToStellar_ContractAddress() public {
        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);

        // Valid contract address starting with 'C'
        uint256 nonce = bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            stellarMessengerAddress, // This starts with 'C'
            user,
            0
        );

        vm.stopPrank();

        // Should succeed - nonce is valid
        assertEq(nonce, 0);
    }

    function test_BridgeToStellar_MessengerNotSet() public {
        vm.prank(admin);
        bridge.migrateMessenger(address(0), "");

        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);

        vm.expectRevert(IPTBridge.MessengerNotSet.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            stellarRecipient
        , msg.sender, 0);
        vm.stopPrank();
    }

    function test_BridgeToStellar_TrustedRemoteNotSet() public {
        vm.prank(admin);
        bridge.setTrustedRemote("");

        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);

        vm.expectRevert(IPTBridge.TrustedRemoteNotSet.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            stellarRecipient
        , msg.sender, 0);
        vm.stopPrank();
    }

    function test_BridgeToStellar_WhenPaused() public {
        vm.prank(admin);
        bridge.pause();

        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);

        vm.expectRevert();
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            stellarRecipient
        , msg.sender, 0);
        vm.stopPrank();
    }

    function test_BridgeToStellar_WithFee() public {
        // Set 1% bridge fee (100 bps)
        vm.startPrank(admin);
        bridge.setFeeRecipient(feeRecipient);
        bridge.setBridgeFee(100);
        vm.stopPrank();

        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);

        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            stellarRecipient
        , msg.sender, 0);
        vm.stopPrank();

        // Fee should be 1% of BRIDGE_AMOUNT = 1e18
        uint256 expectedFee = BRIDGE_AMOUNT / 100;
        uint256 expectedBridgeAmount = BRIDGE_AMOUNT - expectedFee;

        // Verify fees collected
        assertEq(bridge.feesCollected(address(pt)), expectedFee);

        // Verify locked balance is the net amount
        assertEq(bridge.lockedBalance(address(pt)), expectedBridgeAmount);
    }

    function test_BridgeToStellar_RevertsWhenAmountOutBelowMin() public {
        // 1% bridge fee → net 99% of BRIDGE_AMOUNT
        vm.startPrank(admin);
        bridge.setFeeRecipient(feeRecipient);
        bridge.setBridgeFee(100);
        vm.stopPrank();

        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);

        // Caller demands the full amount net — the 1% fee makes that impossible.
        vm.expectRevert(IPTBridge.MinAmountOutNotMet.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            stellarRecipient,
            msg.sender,
            BRIDGE_AMOUNT // strictly more than net of fee
        );
        vm.stopPrank();
    }

    function test_BridgeToStellar_PassesWhenAmountOutAtFloor() public {
        // 1% bridge fee → net = 99% of BRIDGE_AMOUNT; floor exactly at that net.
        vm.startPrank(admin);
        bridge.setFeeRecipient(feeRecipient);
        bridge.setBridgeFee(100);
        vm.stopPrank();

        uint256 expectedNet = BRIDGE_AMOUNT - BRIDGE_AMOUNT / 100;

        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);
        // Floor exactly at expected net → must not revert.
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            stellarRecipient,
            msg.sender,
            expectedNet
        );
        vm.stopPrank();

        assertEq(bridge.lockedBalance(address(pt)), expectedNet);
    }

    function test_BridgeStellarPtBack_RevertsWhenAmountOutBelowMin() public {
        address wrappedAddr = _deployWrappedStellarPt(VALID_STELLAR_PT, 100e7, user);

        vm.startPrank(admin);
        bridge.setFeeRecipient(feeRecipient);
        bridge.setBridgeBackFee(200); // 2%
        vm.stopPrank();

        vm.startPrank(user);
        WrappedStellarPT(wrappedAddr).approve(address(bridge), 50e7);
        vm.expectRevert(IPTBridge.MinAmountOutNotMet.selector);
        bridge.bridgeStellarPtBack{value: 0.01 ether}(
            wrappedAddr,
            50e7,
            VALID_STELLAR_RECIPIENT,
            msg.sender,
            50e7 // expect full amount despite 2% fee
        );
        vm.stopPrank();
    }

    function test_SetBridgeFee() public {
        vm.startPrank(admin);

        bridge.setFeeRecipient(feeRecipient);
        bridge.setBridgeFee(50); // 0.5%
        assertEq(bridge.bridgeFeeBps(), 50);
        assertEq(bridge.feeRecipient(), feeRecipient);

        vm.stopPrank();
    }

    function test_SetFeeAndRecipient_Independent() public {
        vm.startPrank(admin);
        // Set recipient first, fee later
        bridge.setFeeRecipient(feeRecipient);
        assertEq(bridge.feeRecipient(), feeRecipient);
        assertEq(bridge.bridgeFeeBps(), 0);

        bridge.setBridgeFee(100);
        assertEq(bridge.bridgeFeeBps(), 100);

        // Change recipient without touching fee
        address newRecipient = makeAddr("newRecipient");
        bridge.setFeeRecipient(newRecipient);
        assertEq(bridge.feeRecipient(), newRecipient);
        assertEq(bridge.bridgeFeeBps(), 100); // unchanged

        // Change fee without touching recipient
        bridge.setBridgeFee(200);
        assertEq(bridge.bridgeFeeBps(), 200);
        assertEq(bridge.feeRecipient(), newRecipient); // unchanged
        vm.stopPrank();
    }

    function test_SetBridgeFee_TooHigh() public {
        vm.startPrank(admin);
        bridge.setFeeRecipient(feeRecipient);
        vm.expectRevert(IPTBridge.FeeTooHigh.selector);
        bridge.setBridgeFee(1001); // >10%
        vm.stopPrank();
    }

    function test_CalculateBridgeFee() public {
        vm.startPrank(admin);
        bridge.setFeeRecipient(feeRecipient);
        bridge.setBridgeFee(100); // 1%
        vm.stopPrank();

        (uint256 feeAmount, uint256 netAmount) = bridge.calculateBridgeFee(BRIDGE_AMOUNT);

        assertEq(feeAmount, BRIDGE_AMOUNT / 100);
        assertEq(netAmount, BRIDGE_AMOUNT - feeAmount);
    }

    function test_WithdrawFees() public {
        // Set fee and bridge some tokens
        vm.startPrank(admin);
        bridge.setFeeRecipient(feeRecipient);
        bridge.setBridgeFee(100);
        vm.stopPrank();

        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            stellarRecipient
        , msg.sender, 0);
        vm.stopPrank();

        uint256 expectedFee = BRIDGE_AMOUNT / 100;
        assertEq(bridge.feesCollected(address(pt)), expectedFee);

        // Withdraw fees
        vm.prank(admin);
        bridge.withdrawFees(address(pt));

        assertEq(bridge.feesCollected(address(pt)), 0);
        assertEq(pt.balanceOf(feeRecipient), expectedFee);
    }

    function test_RateLimit() public {
        // Set rate limit of 50e18 per window
        vm.prank(admin);
        bridge.setRateLimit(address(pt), int128(50e18));

        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);

        // First bridge should succeed (50e18 <= 50e18)
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            50e18,
            stellarRecipient
        , msg.sender, 0);

        // Second bridge should fail (50e18 + 50e18 > 50e18)
        pt.approve(address(bridge), 50e18);
        vm.expectRevert(IPTBridge.RateLimitExceeded.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            50e18,
            stellarRecipient
        , msg.sender, 0);

        vm.stopPrank();
    }

    function test_RateLimit_WindowReset() public {
        vm.prank(admin);
        bridge.setRateLimit(address(pt), int128(50e18));

        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT * 2);

        // First bridge
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            50e18,
            stellarRecipient
        , msg.sender, 0);

        // Fast forward past the rate limit window (1 hour)
        vm.warp(block.timestamp + 3601);

        // Second bridge should succeed after window reset
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            50e18,
            stellarRecipient
        , msg.sender, 0);

        vm.stopPrank();
    }

    function test_RateLimit_WindowReset_ExceedsLimit() public {
        vm.prank(admin);
        bridge.setRateLimit(address(pt), int128(50e18));

        vm.startPrank(user);
        pt.approve(address(bridge), INITIAL_BALANCE);

        // Bridge within limit
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), 50e18, stellarRecipient, msg.sender, 0);

        // Fast forward past window
        vm.warp(block.timestamp + 3601);

        // Try to bridge more than limit in new window — should revert
        vm.expectRevert(IPTBridge.RateLimitExceeded.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), 51e18, stellarRecipient, msg.sender, 0);

        vm.stopPrank();
    }

    function test_GetRateLimitStatus() public {
        vm.prank(admin);
        bridge.setRateLimit(address(pt), int128(100e18));

        // Initial status
        (int128 limit, int128 used, uint256 windowEnd) = bridge.getRateLimitStatus(address(pt));
        assertEq(limit, int128(100e18));
        assertEq(used, 0);

        // After bridging (outbound = negative volume)
        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            50e18,
            stellarRecipient
        , msg.sender, 0);
        vm.stopPrank();

        (limit, used, windowEnd) = bridge.getRateLimitStatus(address(pt));
        assertEq(limit, int128(100e18));
        assertEq(used, -int128(50e18));
        assertTrue(windowEnd > block.timestamp);
    }

    function test_ReceiveMessage_UnlockPT() public {
        // First bridge some PT
        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            stellarRecipient
        , msg.sender, 0);
        vm.stopPrank();

        // Set trusted remote
        vm.prank(admin);
        bridge.setTrustedRemote(stellarMessengerAddress);

        // Create unlock message
        BridgeMessages.BridgeFromStellarMsg memory msg_ = BridgeMessages.BridgeFromStellarMsg({
            msgType: BridgeMessages.MSG_TYPE_BRIDGE_FROM_STELLAR,
            ptAddress: address(pt),
            amount: BRIDGE_AMOUNT / 2,
            evmRecipient: user,
            stellarTxHash: bytes32(uint256(1))
        });

        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(msg_);

        // Simulate receiving message from Axelar
        vm.prank(address(messenger));
        bridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, payload);

        // Verify unlock
        assertEq(pt.balanceOf(user), INITIAL_BALANCE - BRIDGE_AMOUNT + BRIDGE_AMOUNT / 2);
        assertEq(bridge.lockedBalance(address(pt)), BRIDGE_AMOUNT / 2);
    }

    function test_ReceiveMessage_UntrustedSource() public {
        vm.prank(admin);
        bridge.setTrustedRemote(stellarMessengerAddress);

        BridgeMessages.BridgeFromStellarMsg memory msg_ = BridgeMessages.BridgeFromStellarMsg({
            msgType: BridgeMessages.MSG_TYPE_BRIDGE_FROM_STELLAR,
            ptAddress: address(pt),
            amount: BRIDGE_AMOUNT,
            evmRecipient: user,
            stellarTxHash: bytes32(uint256(1))
        });

        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(msg_);

        // Try with wrong source address
        vm.prank(address(messenger));
        vm.expectRevert(IPTBridge.UntrustedSource.selector);
        bridge.receiveMessage("stellar-2026-q1-2", "wrong-address", payload);
    }

    function test_ReceiveMessage_OnlyMessenger() public {
        BridgeMessages.BridgeFromStellarMsg memory msg_ = BridgeMessages.BridgeFromStellarMsg({
            msgType: BridgeMessages.MSG_TYPE_BRIDGE_FROM_STELLAR,
            ptAddress: address(pt),
            amount: BRIDGE_AMOUNT,
            evmRecipient: user,
            stellarTxHash: bytes32(uint256(1))
        });

        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(msg_);

        vm.prank(user);
        vm.expectRevert(IPTBridge.OnlyMessenger.selector);
        bridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, payload);
    }

    function test_SetMessenger() public {
        address newMessenger = address(0x123);

        vm.prank(admin);
        bridge.migrateMessenger(newMessenger, "");

        assertEq(address(bridge.messenger()), newMessenger);
    }

    function test_SetMessenger_OnlyAuthorized() public {
        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessManaged.AccessManagedUnauthorized.selector,
                user
            )
        );
        bridge.migrateMessenger(address(0x123), "");
    }

    // =============================================================
    //              MESSENGER MIGRATION GRACE PERIOD TESTS
    // =============================================================

    function test_SetMessenger_SavesPreviousMessenger() public {
        address oldMessenger = address(messenger);
        address newMessenger = address(0x999);

        vm.prank(admin);
        bridge.migrateMessenger(newMessenger, "");

        assertEq(address(bridge.messenger()), newMessenger);
        assertEq(address(bridge.previousMessenger()), oldMessenger);
    }

    function test_ReceiveMessage_AcceptsPreviousMessenger() public {
        // Set up trusted remote
        vm.prank(admin);
        bridge.setTrustedRemote(stellarMessengerAddress);

        // Bridge some PT first so there's locked balance to unlock
        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), BRIDGE_AMOUNT, stellarRecipient, msg.sender, 0);
        vm.stopPrank();

        uint256 lockedBefore = bridge.lockedBalance(address(pt));

        // Swap messenger
        address newMessenger = address(0x999);
        vm.prank(admin);
        bridge.migrateMessenger(newMessenger, "");

        // Old messenger sends a message (simulating in-flight relay)
        BridgeMessages.BridgeFromStellarMsg memory msg_ = BridgeMessages.BridgeFromStellarMsg({
            msgType: BridgeMessages.MSG_TYPE_BRIDGE_FROM_STELLAR,
            ptAddress: address(pt),
            amount: lockedBefore,
            evmRecipient: user,
            stellarTxHash: bytes32(uint256(0xAA))
        });
        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(msg_);

        vm.prank(address(messenger)); // old messenger
        bridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, payload);

        assertEq(bridge.lockedBalance(address(pt)), 0);
    }

    function test_ReceiveMessage_RejectsUnknownMessenger() public {
        address unknown = address(0xBAD);

        BridgeMessages.BridgeFromStellarMsg memory msg_ = BridgeMessages.BridgeFromStellarMsg({
            msgType: BridgeMessages.MSG_TYPE_BRIDGE_FROM_STELLAR,
            ptAddress: address(pt),
            amount: 1,
            evmRecipient: user,
            stellarTxHash: bytes32(uint256(0xBB))
        });
        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(msg_);

        vm.prank(unknown);
        vm.expectRevert(IPTBridge.OnlyMessenger.selector);
        bridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, payload);
    }

    function test_ClearPreviousMessenger() public {
        address newMessenger = address(0x999);

        vm.startPrank(admin);
        bridge.migrateMessenger(newMessenger, "");
        assertEq(address(bridge.previousMessenger()), address(messenger));

        bridge.clearPreviousMessenger();
        assertEq(address(bridge.previousMessenger()), address(0));
        vm.stopPrank();
    }

    function test_ClearPreviousMessenger_ThenOldMessengerRejected() public {
        address oldMessenger = address(messenger);
        address newMessenger = address(0x999);

        vm.startPrank(admin);
        bridge.migrateMessenger(newMessenger, "");
        bridge.clearPreviousMessenger();
        vm.stopPrank();

        BridgeMessages.BridgeFromStellarMsg memory msg_ = BridgeMessages.BridgeFromStellarMsg({
            msgType: BridgeMessages.MSG_TYPE_BRIDGE_FROM_STELLAR,
            ptAddress: address(pt),
            amount: 1,
            evmRecipient: user,
            stellarTxHash: bytes32(uint256(0xCC))
        });
        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(msg_);

        vm.prank(oldMessenger);
        vm.expectRevert(IPTBridge.OnlyMessenger.selector);
        bridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, payload);
    }

    function test_DoubleMessengerSwap_OverwritesPrevious() public {
        address messenger2 = address(0x222);
        address messenger3 = address(0x333);

        vm.startPrank(admin);
        bridge.migrateMessenger(messenger2, "");
        assertEq(address(bridge.previousMessenger()), address(messenger));

        bridge.migrateMessenger(messenger3, "");
        assertEq(address(bridge.previousMessenger()), messenger2);
        assertEq(address(bridge.messenger()), messenger3);
        vm.stopPrank();

        // Original messenger should be rejected
        BridgeMessages.BridgeFromStellarMsg memory msg_ = BridgeMessages.BridgeFromStellarMsg({
            msgType: BridgeMessages.MSG_TYPE_BRIDGE_FROM_STELLAR,
            ptAddress: address(pt),
            amount: 1,
            evmRecipient: user,
            stellarTxHash: bytes32(uint256(0xDD))
        });
        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(msg_);

        vm.prank(address(messenger)); // original messenger
        vm.expectRevert(IPTBridge.OnlyMessenger.selector);
        bridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, payload);
    }

    // =============================================================
    //         migrateMessenger — TRUSTED REMOTE SNAPSHOTS (Q2.10)
    // =============================================================

    function test_MigrateMessenger_LengthMismatch() public {
        // (LengthMismatch test removed: single-string API can't mismatch.)
    }

    function test_MigrateMessenger_SnapshotsAndUpdatesTrustedRemote() public {
        string memory oldRemote = "OLD_ENCODING";
        string memory newRemote = "NEW_ENCODING";

        vm.startPrank(admin);
        bridge.setTrustedRemote(oldRemote);
        assertEq(bridge.trustedRemote(), oldRemote);
        assertEq(bridge.previousTrustedRemote(), "");

        bridge.migrateMessenger(address(0x999), newRemote);
        vm.stopPrank();

        assertEq(bridge.previousTrustedRemote(), oldRemote);
        assertEq(bridge.trustedRemote(), newRemote);
        assertEq(address(bridge.previousMessenger()), address(messenger));
        assertEq(address(bridge.messenger()), address(0x999));
    }

    function test_MigrateMessenger_ReceiveAcceptsPreviousTrustedRemote() public {
        string memory oldEncoding = stellarMessengerAddress;
        string memory newEncoding = "NEW_ENCODING_DIFFERENT_FORMAT";

        vm.prank(admin);
        bridge.setTrustedRemote(oldEncoding);

        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), BRIDGE_AMOUNT, stellarRecipient, user, 0);
        vm.stopPrank();

        uint256 locked = bridge.lockedBalance(address(pt));

        address newMessenger = address(0x999);
        vm.prank(admin);
        bridge.migrateMessenger(newMessenger, newEncoding);

        // In-flight inbound message from the OLD messenger, encoded in the OLD format.
        BridgeMessages.BridgeFromStellarMsg memory msg_ = BridgeMessages.BridgeFromStellarMsg({
            msgType: BridgeMessages.MSG_TYPE_BRIDGE_FROM_STELLAR,
            ptAddress: address(pt),
            amount: locked,
            evmRecipient: user,
            stellarTxHash: bytes32(uint256(0xEE))
        });
        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(msg_);

        vm.prank(address(messenger)); // previous messenger, still in grace period
        bridge.receiveMessage("stellar-2026-q1-2", oldEncoding, payload);

        assertEq(bridge.lockedBalance(address(pt)), 0);
    }


    function test_SetStellarBridge() public {
        string memory newAddress = "NEW_ADDRESS_567890123456789012345678901234567890123456";

        vm.prank(admin);
        bridge.setTrustedRemote(newAddress);

        assertEq(bridge.trustedRemote(), newAddress);
    }

    function test_SetTrustedRemote() public {
        vm.prank(admin);
        bridge.setTrustedRemote("0x123");

        assertEq(bridge.trustedRemote(), "0x123");
    }

    function test_PauseUnpause() public {
        vm.startPrank(admin);

        bridge.pause();
        // Can't verify paused state directly, but we can try to bridge and expect revert

        bridge.unpause();
        vm.stopPrank();

        // Should work after unpause
        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            stellarRecipient
        , msg.sender, 0);
        vm.stopPrank();
    }

    function test_EstimateBridgeCost() public view {
        uint256 cost = bridge.estimateBridgeCost(address(pt), BRIDGE_AMOUNT, stellarRecipient);
        // AxelarMessenger returns base cost + per-byte cost
        assertTrue(cost > 0);
    }

    // =============================================================
    //                    ACCESS CONTROL TESTS
    // =============================================================

    function test_NonAuthorizedCannotPause() public {
        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessManaged.AccessManagedUnauthorized.selector,
                user
            )
        );
        bridge.pause();
    }

    function test_NonAuthorizedCannotSetFeeRecipient() public {
        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessManaged.AccessManagedUnauthorized.selector,
                user
            )
        );
        bridge.setFeeRecipient(feeRecipient);
    }

    function test_NonAuthorizedCannotSetBridgeFee() public {
        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessManaged.AccessManagedUnauthorized.selector,
                user
            )
        );
        bridge.setBridgeFee(100);
    }

    // =============================================================
    //                        FUZZ TESTS
    // =============================================================

    function testFuzz_BridgeToStellar(uint256 amount) public {
        amount = bound(amount, 1, INITIAL_BALANCE);

        vm.startPrank(user);
        pt.approve(address(bridge), amount);

        uint256 nonce = bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            amount,
            stellarRecipient
        , msg.sender, 0);
        vm.stopPrank();

        assertEq(bridge.lockedBalance(address(pt)), amount);
        assertEq(nonce, 0);
    }

    // =============================================================
    //                    UINT128 EDGE CASE TESTS
    // =============================================================

    function test_BridgeToStellar_AmountAtInt128Max() public {
        // amount == type(int128).max should succeed (_safeToInt128 fits)
        uint256 maxSafe = uint256(uint128(type(int128).max));

        pt.mint(user, maxSafe);
        vm.startPrank(user);
        pt.approve(address(bridge), maxSafe);

        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), maxSafe, stellarRecipient, msg.sender, 0);
        vm.stopPrank();

        assertEq(bridge.lockedBalance(address(pt)), maxSafe);
    }

    function test_BridgeToStellar_AmountAboveInt128Max_RevertsWithRateLimit() public {
        // amount == type(int128).max + 1 should revert via _safeToInt128
        uint256 tooLarge = uint256(uint128(type(int128).max)) + 1;

        pt.mint(user, tooLarge);
        vm.prank(admin);
        bridge.setRateLimit(address(pt), type(int128).max);

        vm.startPrank(user);
        pt.approve(address(bridge), tooLarge);

        vm.expectRevert(abi.encodeWithSignature("AmountExceedsStellarMax()"));
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), tooLarge, stellarRecipient, msg.sender, 0);
        vm.stopPrank();
    }

    function test_BridgeToStellar_AmountAboveInt128Max_AlwaysReverts() public {
        // Amounts above int128.max always revert via _safeToInt128
        uint256 large = uint256(uint128(type(int128).max)) + 1;

        pt.mint(user, large);
        vm.startPrank(user);
        pt.approve(address(bridge), large);

        vm.expectRevert(abi.encodeWithSignature("AmountExceedsStellarMax()"));
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), large, stellarRecipient, msg.sender, 0);
        vm.stopPrank();
    }

    function test_BridgeStellarPtBack_AmountAboveInt128Max_RevertsWithRateLimit() public {
        // Deploy a wrapped token via receiveMessage, then try to bridge back > int128.max
        uint256 amount = uint256(uint128(type(int128).max)) + 1;

        // Set up trusted remote and rate limit
        vm.startPrank(admin);
        bridge.setTrustedRemote(stellarMessengerAddress);

        // Mint wrapped tokens by simulating an incoming message
        string memory stellarPt = "GABCDEFGHIJKLMNOPQRSTUVWXYZ234567ABCDEFGHIJKLMNOPQRSTUV";
        bytes memory mintPayload = _buildStellarPtToEvmPayload(stellarPt, uint128(type(int128).max), user);

        vm.stopPrank();

        vm.recordLogs();
        vm.prank(address(messenger));
        bridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, mintPayload);

        // Extract wrapped token address from WrappedStellarPTDeployed event
        address wrappedAddr;
        Vm.Log[] memory entries = vm.getRecordedLogs();
        for (uint256 i = 0; i < entries.length; i++) {
            if (entries[i].topics[0] == keccak256("WrappedStellarPTDeployed(address,string,uint256,string)")) {
                wrappedAddr = address(uint160(uint256(entries[i].topics[1])));
                break;
            }
        }
        require(wrappedAddr != address(0), "Wrapped token not deployed");

        // Mint extra to user so they have enough to attempt the bridge back
        vm.prank(address(bridge));
        WrappedStellarPT(wrappedAddr).mint(user, 1);

        // Set rate limit on the wrapped token
        vm.prank(admin);
        bridge.setRateLimit(wrappedAddr, type(int128).max);

        // Try to bridge back — should revert via _safeToInt128
        vm.startPrank(user);
        WrappedStellarPT(wrappedAddr).approve(address(bridge), amount);

        vm.expectRevert(abi.encodeWithSignature("AmountExceedsStellarMax()"));
        bridge.bridgeStellarPtBack{value: 0.01 ether}(wrappedAddr, amount, "GDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM", msg.sender, 0);
        vm.stopPrank();
    }

    function test_SetRateLimit_Boundaries() public {
        vm.startPrank(admin);

        // Large limit should succeed
        bridge.setRateLimit(address(pt), type(int128).max);
        assertEq(bridge.rateLimitPerWindow(address(pt)), type(int128).max);

        // 1 should succeed (minimum valid)
        bridge.setRateLimit(address(pt), 1);
        assertEq(bridge.rateLimitPerWindow(address(pt)), 1);

        // 0 blocks the PT
        bridge.setRateLimit(address(pt), 0);
        assertEq(bridge.rateLimitPerWindow(address(pt)), 0);

        vm.stopPrank();
    }

    function test_RateLimit_ExactBoundary_BothDirections() public {
        vm.prank(admin);
        bridge.setRateLimit(address(pt), int128(100e18));

        vm.startPrank(user);
        pt.approve(address(bridge), INITIAL_BALANCE);

        // Outbound exactly at limit should succeed
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), 100e18, stellarRecipient, msg.sender, 0);

        // 1 wei more should fail
        vm.expectRevert(IPTBridge.RateLimitExceeded.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), 1, stellarRecipient, msg.sender, 0);

        vm.stopPrank();
    }

    // =============================================================
    //          SYMMETRIC RATE-LIMIT SEMANTICS (regression)
    // =============================================================
    // Locks in the four-state rule shared with the Stellar bridge:
    //   unset            -> no limit (rateLimitSet[pt] == false)
    //   type(int128).max -> no limit (short-circuit)
    //   0                -> blocks the PT
    //   0 < v < max      -> enforced at ±v per window

    /// Walks all four states on the same PT to prove the operator-facing
    /// rule end-to-end. Equivalent of the Stellar
    /// `test_rate_limit_symmetric_rule` regression test.
    function test_RateLimit_SymmetricRule_AllFourStates() public {
        vm.startPrank(user);
        pt.approve(address(bridge), INITIAL_BALANCE);
        vm.stopPrank();

        // 1) unset → flag is false, bridges freely.
        assertFalse(bridge.rateLimitSet(address(pt)), "unset PT must not be flagged");
        vm.prank(user);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), 1e18, stellarRecipient, user, 0);

        // 2) max → still no limit; volume tracking is skipped.
        vm.prank(admin);
        bridge.setRateLimit(address(pt), type(int128).max);
        assertTrue(bridge.rateLimitSet(address(pt)), "setRateLimit must flip the flag");
        vm.prank(user);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), 1e18, stellarRecipient, user, 0);

        // 3) numeric → enforced at ±v.
        vm.prank(admin);
        bridge.setRateLimit(address(pt), int128(2e18));
        vm.prank(user);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), 2e18, stellarRecipient, user, 0);
        vm.prank(user);
        vm.expectRevert(IPTBridge.RateLimitExceeded.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), 1, stellarRecipient, user, 0);

        // 4) zero → blocks any amount.
        vm.prank(admin);
        bridge.setRateLimit(address(pt), 0);
        vm.prank(user);
        vm.expectRevert(IPTBridge.RateLimitExceeded.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), 1, stellarRecipient, user, 0);
    }

    function test_RateLimit_UnsetIsUnlimited() public {
        assertFalse(bridge.rateLimitSet(address(pt)));

        vm.startPrank(user);
        pt.approve(address(bridge), INITIAL_BALANCE);
        // The whole user balance must clear when no limit is configured.
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), INITIAL_BALANCE, stellarRecipient, user, 0);
        vm.stopPrank();
    }

    function test_RateLimit_ExplicitZeroBlocks() public {
        vm.prank(admin);
        bridge.setRateLimit(address(pt), 0);

        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);
        vm.expectRevert(IPTBridge.RateLimitExceeded.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), 1, stellarRecipient, user, 0);
        vm.stopPrank();
    }

    function test_RateLimit_ExplicitMaxIsUnlimited() public {
        vm.prank(admin);
        bridge.setRateLimit(address(pt), type(int128).max);

        vm.startPrank(user);
        pt.approve(address(bridge), INITIAL_BALANCE);
        // Two bridges in the same window summing to the full balance — proves
        // volume tracking is skipped (otherwise the second call would carry
        // the first one's contribution toward the cap).
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), INITIAL_BALANCE / 2, stellarRecipient, user, 0);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), INITIAL_BALANCE / 2, stellarRecipient, user, 0);
        vm.stopPrank();
    }

    function test_RateLimit_SetFlagFlipsOnFirstCall() public {
        assertFalse(bridge.rateLimitSet(address(pt)));
        vm.prank(admin);
        bridge.setRateLimit(address(pt), 42);
        assertTrue(bridge.rateLimitSet(address(pt)));
    }

    function test_GetRateLimitStatus_UnsetReturnsMaxNoTracking() public view {
        (int128 limit, int128 used, uint256 windowEnd) = bridge.getRateLimitStatus(address(pt));
        assertEq(limit, type(int128).max, "unset must report no limit");
        assertEq(used, 0);
        assertEq(windowEnd, 0);
    }

    function test_FeeCalculation_LargeAmount() public {
        vm.startPrank(admin);
        bridge.setFeeRecipient(feeRecipient);
        bridge.setBridgeFee(1000); // 10% max fee
        vm.stopPrank();

        // Large amount — verify no overflow in fee math
        uint256 largeAmount = uint256(uint128(type(int128).max));
        (uint256 feeAmount, uint256 netAmount) = bridge.calculateBridgeFee(largeAmount);

        assertEq(feeAmount + netAmount, largeAmount);
        assertEq(feeAmount, (largeAmount * 1000) / 10000);
    }

    // Helper to build a 288-byte StellarPtToEvm payload (9 × 32-byte slots)
    function _buildStellarPtToEvmPayload(
        string memory stellarPtAddr,
        uint128 amount,
        address recipient
    ) internal pure returns (bytes memory) {
        bytes memory payload = new bytes(288);
        // Slot 0: msgType = 3
        payload[31] = bytes1(uint8(3));
        // Slot 1-2: stellarPtAddress strkey (56 bytes at 32..87)
        bytes memory strkey = bytes(stellarPtAddr);
        for (uint256 i = 0; i < strkey.length && i < 56; i++) {
            payload[32 + i] = strkey[i];
        }
        // Slot 3: amount (i128 big-endian in bytes 112..127)
        bytes16 amountBytes = bytes16(amount);
        for (uint256 i = 0; i < 16; i++) payload[112 + i] = amountBytes[i];
        // Slot 4: evmRecipient (right-aligned 20 bytes at 140..159)
        bytes20 recipientBytes = bytes20(recipient);
        for (uint256 i = 0; i < 20; i++) payload[140 + i] = recipientBytes[i];
        // Slot 5: maturity (bytes 184..191) — use 1735689600
        payload[191] = bytes1(uint8(0x00));
        payload[190] = bytes1(uint8(0x80));
        payload[189] = bytes1(uint8(0x70));
        payload[188] = bytes1(uint8(0x67));
        // Slot 6: decimals (byte 223) — 18
        payload[223] = bytes1(uint8(18));
        // Slot 7: tx hash — arbitrary
        payload[224] = bytes1(uint8(0x01));
        // Slot 8: symbol — "sPT"
        payload[256] = "s";
        payload[257] = "P";
        payload[258] = "T";
        return payload;
    }

    // =============================================================
    //              bridgeStellarPtBack — TRIVIAL CASES
    // =============================================================

    string constant VALID_STELLAR_PT = "GABCDEFGHIJKLMNOPQRSTUVWXYZ234567ABCDEFGHIJKLMNOPQRSTUV";
    string constant VALID_STELLAR_RECIPIENT = "GDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM";

    /// @dev Deploys a wrapped Stellar PT via a type 3 message and returns the address
    function _deployWrappedStellarPt(string memory stellarPt, uint128 mintAmount, address to)
        internal
        returns (address wrappedAddr)
    {
        vm.prank(admin);
        bridge.setTrustedRemote(stellarMessengerAddress);

        bytes memory payload = _buildStellarPtToEvmPayload(stellarPt, mintAmount, to);
        vm.prank(address(messenger));

        vm.recordLogs();
        bridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, payload);

        // Extract wrapped token address from WrappedStellarPTDeployed event
        Vm.Log[] memory entries = vm.getRecordedLogs();
        for (uint256 i = 0; i < entries.length; i++) {
            // WrappedStellarPTDeployed(address indexed wrappedToken, ...)
            if (entries[i].topics[0] == keccak256("WrappedStellarPTDeployed(address,string,uint256,string)")) {
                wrappedAddr = address(uint160(uint256(entries[i].topics[1])));
                return wrappedAddr;
            }
        }
        revert("WrappedStellarPTDeployed event not found");
    }

    function test_BridgeStellarPtBack_RevertsWhenMessengerNotSet() public {
        address wrappedAddr = _deployWrappedStellarPt(VALID_STELLAR_PT, 100e7, user);

        // Clear messenger
        vm.prank(admin);
        bridge.migrateMessenger(address(0), "");

        vm.prank(user);
        vm.expectRevert(IPTBridge.MessengerNotSet.selector);
        bridge.bridgeStellarPtBack{value: 0.01 ether}(wrappedAddr, 50e7, VALID_STELLAR_RECIPIENT, msg.sender, 0);
    }

    function test_BridgeStellarPtBack_RevertsWhenTrustedRemoteNotSet() public {
        address wrappedAddr = _deployWrappedStellarPt(VALID_STELLAR_PT, 100e7, user);

        // Clear stellar bridge address
        vm.prank(admin);
        bridge.setTrustedRemote("");

        vm.prank(user);
        vm.expectRevert(IPTBridge.TrustedRemoteNotSet.selector);
        bridge.bridgeStellarPtBack{value: 0.01 ether}(wrappedAddr, 50e7, VALID_STELLAR_RECIPIENT, msg.sender, 0);
    }

    function test_BridgeStellarPtBack_RevertsWhenStellarChainNotSet() public {
        // Deploy a fresh bridge without stellarChain set
        PTBridge freshBridgeImpl = new PTBridge();
        WrappedStellarPT wptImpl = new WrappedStellarPT();
        UpgradeableBeacon freshBeacon = new UpgradeableBeacon(address(wptImpl), admin);
        bytes memory initData = abi.encodeCall(PTBridge.initialize, (address(manager), address(freshBeacon)));
        TransparentUpgradeableProxy freshProxy = new TransparentUpgradeableProxy(
            address(freshBridgeImpl), admin, initData
        );
        PTBridge freshBridge = PTBridge(address(freshProxy));

        vm.startPrank(admin);
        freshBridge.migrateMessenger(address(messenger), "");
        freshBridge.setTrustedRemote(stellarMessengerAddress);
        // stellarChain intentionally NOT set
        vm.stopPrank();

        vm.prank(user);
        vm.expectRevert(IPTBridge.EmptyStellarChain.selector);
        freshBridge.bridgeStellarPtBack{value: 0.01 ether}(address(0x1), 50e7, VALID_STELLAR_RECIPIENT, msg.sender, 0);
    }

    function test_BridgeStellarPtBack_RevertsOnZeroAmount() public {
        address wrappedAddr = _deployWrappedStellarPt(VALID_STELLAR_PT, 100e7, user);

        vm.prank(user);
        vm.expectRevert(IPTBridge.ZeroAmount.selector);
        bridge.bridgeStellarPtBack{value: 0.01 ether}(wrappedAddr, 0, VALID_STELLAR_RECIPIENT, msg.sender, 0);
    }

    function test_BridgeStellarPtBack_RevertsOnEmptyRecipient() public {
        address wrappedAddr = _deployWrappedStellarPt(VALID_STELLAR_PT, 100e7, user);

        vm.prank(user);
        vm.expectRevert(IPTBridge.EmptyRecipient.selector);
        bridge.bridgeStellarPtBack{value: 0.01 ether}(wrappedAddr, 50e7, "", msg.sender, 0);
    }

    function test_BridgeStellarPtBack_RevertsOnInvalidStellarAddress() public {
        address wrappedAddr = _deployWrappedStellarPt(VALID_STELLAR_PT, 100e7, user);

        vm.prank(user);
        vm.expectRevert(IPTBridge.InvalidStellarAddress.selector);
        bridge.bridgeStellarPtBack{value: 0.01 ether}(wrappedAddr, 50e7, "not-a-valid-address", msg.sender, 0);
    }

    function test_BridgeStellarPtBack_RevertsOnInvalidStellarAddress_WrongPrefix() public {
        address wrappedAddr = _deployWrappedStellarPt(VALID_STELLAR_PT, 100e7, user);

        // Valid length, invalid prefix (X instead of G/C)
        vm.prank(user);
        vm.expectRevert(IPTBridge.InvalidStellarAddress.selector);
        bridge.bridgeStellarPtBack{value: 0.01 ether}(
            wrappedAddr, 50e7, "XDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM"
        , msg.sender, 0);
    }

    function test_BridgeStellarPtBack_RevertsOnUnknownWrappedToken() public {
        _deployWrappedStellarPt(VALID_STELLAR_PT, 100e7, user);

        // Use an arbitrary address that's not a bridge-deployed wrapped token
        vm.prank(user);
        vm.expectRevert(); // Will revert either on stellarPtAddress() call or UnknownWrappedToken
        bridge.bridgeStellarPtBack{value: 0.01 ether}(address(0xDEAD), 50e7, VALID_STELLAR_RECIPIENT, msg.sender, 0);
    }

    function test_BridgeStellarPtBack_RevertsWhenPaused() public {
        address wrappedAddr = _deployWrappedStellarPt(VALID_STELLAR_PT, 100e7, user);

        vm.prank(admin);
        bridge.pause();

        vm.prank(user);
        vm.expectRevert(); // EnforcedPause
        bridge.bridgeStellarPtBack{value: 0.01 ether}(wrappedAddr, 50e7, VALID_STELLAR_RECIPIENT, msg.sender, 0);
    }

    function test_BridgeStellarPtBack_AcceptsValidGAddress() public {
        address wrappedAddr = _deployWrappedStellarPt(VALID_STELLAR_PT, 100e7, user);

        vm.startPrank(user);
        WrappedStellarPT(wrappedAddr).approve(address(bridge), 50e7);
        // Should not revert — valid G-address
        bridge.bridgeStellarPtBack{value: 0.01 ether}(wrappedAddr, 50e7, VALID_STELLAR_RECIPIENT, msg.sender, 0);
        vm.stopPrank();
    }

    function test_BridgeStellarPtBack_AcceptsValidCAddress() public {
        address wrappedAddr = _deployWrappedStellarPt(VALID_STELLAR_PT, 100e7, user);

        vm.startPrank(user);
        WrappedStellarPT(wrappedAddr).approve(address(bridge), 50e7);
        // Should not revert — valid C-address
        bridge.bridgeStellarPtBack{value: 0.01 ether}(
            wrappedAddr, 50e7, "CAXMG3N7E5ELQ7B3Q2REP4ZQUZ4ERZ33OZJN6MO26DFW4LT4OJHC7ZOO"
        , msg.sender, 0);
        vm.stopPrank();
    }

    // =============================================================
    //         REFUND ADDRESS OVERLOADS — Audit Q2.5
    // =============================================================

    function test_BridgeToStellar_WithRefundAddress() public {
        address customRefund = makeAddr("customRefund");

        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);

        uint256 nonce = bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            stellarRecipient,
            customRefund
        , 0);
        vm.stopPrank();

        assertEq(nonce, 0);
        assertEq(bridge.lockedBalance(address(pt)), BRIDGE_AMOUNT);

        // Gas service should record the explicit refund address rather than msg.sender
        MockAxelarGasService.GasPayment memory pmt = gasService.getPayment(0);
        assertEq(pmt.refundAddress, customRefund);
    }

    function test_BridgeToStellar_WithRefundAddress_RevertsOnZero() public {
        vm.startPrank(user);
        pt.approve(address(bridge), BRIDGE_AMOUNT);

        vm.expectRevert(IPTBridge.InvalidRefundAddress.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            BRIDGE_AMOUNT,
            stellarRecipient,
            address(0)
        , 0);
        vm.stopPrank();
    }

    function test_BridgeStellarPtBack_WithRefundAddress() public {
        address wrappedAddr = _deployWrappedStellarPt(VALID_STELLAR_PT, 100e7, user);
        address customRefund = makeAddr("customRefund");

        vm.startPrank(user);
        WrappedStellarPT(wrappedAddr).approve(address(bridge), 50e7);
        bridge.bridgeStellarPtBack{value: 0.01 ether}(
            wrappedAddr,
            50e7,
            VALID_STELLAR_RECIPIENT,
            customRefund
        , 0);
        vm.stopPrank();

        MockAxelarGasService.GasPayment memory pmt = gasService.getPayment(0);
        assertEq(pmt.refundAddress, customRefund);
    }

    function test_BridgeStellarPtBack_WithRefundAddress_RevertsOnZero() public {
        address wrappedAddr = _deployWrappedStellarPt(VALID_STELLAR_PT, 100e7, user);

        vm.startPrank(user);
        WrappedStellarPT(wrappedAddr).approve(address(bridge), 50e7);

        vm.expectRevert(IPTBridge.InvalidRefundAddress.selector);
        bridge.bridgeStellarPtBack{value: 0.01 ether}(
            wrappedAddr,
            50e7,
            VALID_STELLAR_RECIPIENT,
            address(0)
        , 0);
        vm.stopPrank();
    }

    function testFuzz_BridgeFeeCalculation(uint256 amount, uint256 feeBps) public {
        amount = bound(amount, 1e18, 1000000e18);
        feeBps = bound(feeBps, 0, 1000);

        vm.startPrank(admin);
        bridge.setFeeRecipient(feeRecipient);
        bridge.setBridgeFee(feeBps);
        vm.stopPrank();

        (uint256 feeAmount, uint256 netAmount) = bridge.calculateBridgeFee(amount);

        assertEq(feeAmount + netAmount, amount);
        if (feeBps > 0) {
            assertEq(feeAmount, (amount * feeBps) / 10000);
        } else {
            assertEq(feeAmount, 0);
        }
    }

    // =============================================================
    //              bridgeToStellar — TRIVIAL CASES
    // =============================================================

    function test_BridgeToStellar_RevertsWhenMessengerNotSet() public {
        vm.prank(admin);
        bridge.migrateMessenger(address(0), "");

        vm.prank(user);
        vm.expectRevert(IPTBridge.MessengerNotSet.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), BRIDGE_AMOUNT, stellarRecipient, msg.sender, 0);
    }

    function test_BridgeToStellar_RevertsWhenTrustedRemoteNotSet() public {
        vm.prank(admin);
        bridge.setTrustedRemote("");

        vm.prank(user);
        vm.expectRevert(IPTBridge.TrustedRemoteNotSet.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), BRIDGE_AMOUNT, stellarRecipient, msg.sender, 0);
    }

    function test_BridgeToStellar_RevertsWhenStellarChainNotSet() public {
        // Deploy a fresh bridge without stellarChain set
        PTBridge freshBridgeImpl = new PTBridge();
        WrappedStellarPT wptImpl = new WrappedStellarPT();
        UpgradeableBeacon freshBeacon = new UpgradeableBeacon(address(wptImpl), admin);
        bytes memory initData = abi.encodeCall(PTBridge.initialize, (address(manager), address(freshBeacon)));
        TransparentUpgradeableProxy freshProxy = new TransparentUpgradeableProxy(
            address(freshBridgeImpl), admin, initData
        );
        PTBridge freshBridge = PTBridge(address(freshProxy));

        vm.startPrank(admin);
        freshBridge.migrateMessenger(address(messenger), "");
        freshBridge.setTrustedRemote(stellarMessengerAddress);
        vm.stopPrank();

        vm.prank(user);
        vm.expectRevert(IPTBridge.EmptyStellarChain.selector);
        freshBridge.bridgeToStellar{value: 0.01 ether}(address(pt), BRIDGE_AMOUNT, stellarRecipient, msg.sender, 0);
    }

    function test_BridgeToStellar_RevertsOnZeroAmount() public {
        vm.prank(user);
        vm.expectRevert(IPTBridge.ZeroAmount.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), 0, stellarRecipient, msg.sender, 0);
    }

    function test_BridgeToStellar_RevertsOnEmptyRecipient() public {
        vm.prank(user);
        vm.expectRevert(IPTBridge.EmptyRecipient.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), BRIDGE_AMOUNT, "", msg.sender, 0);
    }

    function test_BridgeToStellar_RevertsOnInvalidStellarAddress() public {
        vm.prank(user);
        vm.expectRevert(IPTBridge.InvalidStellarAddress.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), BRIDGE_AMOUNT, "not-valid", msg.sender, 0);
    }

    function test_BridgeToStellar_RevertsOnInvalidStellarAddress_WrongPrefix() public {
        vm.prank(user);
        vm.expectRevert(IPTBridge.InvalidStellarAddress.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt), BRIDGE_AMOUNT, "XDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM"
        , msg.sender, 0);
    }

    function test_BridgeToStellar_RevertsWhenPaused() public {
        vm.prank(admin);
        bridge.pause();

        vm.prank(user);
        vm.expectRevert(); // EnforcedPause
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt), BRIDGE_AMOUNT, stellarRecipient, msg.sender, 0);
    }

    // =============================================================
    //              receiveMessage — TRIVIAL CASES
    // =============================================================

    function test_ReceiveMessage_RevertsWhenNotMessenger() public {
        vm.prank(admin);
        bridge.setTrustedRemote(stellarMessengerAddress);

        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(
            BridgeMessages.BridgeFromStellarMsg({
                msgType: 2, ptAddress: address(pt), amount: 1e18, evmRecipient: user, stellarTxHash: bytes32(uint256(1))
            })
        );

        vm.prank(user); // not messenger
        vm.expectRevert(IPTBridge.OnlyMessenger.selector);
        bridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, payload);
    }

    function test_ReceiveMessage_RevertsOnUntrustedSource_NoRemoteSet() public {
        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(
            BridgeMessages.BridgeFromStellarMsg({
                msgType: 2, ptAddress: address(pt), amount: 1e18, evmRecipient: user, stellarTxHash: bytes32(uint256(1))
            })
        );

        vm.prank(address(messenger));
        vm.expectRevert(IPTBridge.UntrustedSource.selector);
        bridge.receiveMessage("unknown-chain", stellarMessengerAddress, payload);
    }

    function test_ReceiveMessage_RevertsOnUntrustedSource_WrongAddress() public {
        vm.prank(admin);
        bridge.setTrustedRemote(stellarMessengerAddress);

        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(
            BridgeMessages.BridgeFromStellarMsg({
                msgType: 2, ptAddress: address(pt), amount: 1e18, evmRecipient: user, stellarTxHash: bytes32(uint256(1))
            })
        );

        vm.prank(address(messenger));
        vm.expectRevert(IPTBridge.UntrustedSource.selector);
        bridge.receiveMessage("stellar-2026-q1-2", "wrong-address", payload);
    }

    function test_ReceiveMessage_RevertsOnInvalidMessageType_Type1() public {
        vm.prank(admin);
        bridge.setTrustedRemote(stellarMessengerAddress);

        // Type 1 is outbound only (EVM→Stellar)
        bytes memory payload = abi.encode(uint8(1), address(pt), uint256(1e18), uint32(1), "GABC", uint256(1000), address(0x1), uint8(18), "PT");

        vm.prank(address(messenger));
        vm.expectRevert(IPTBridge.InvalidMessageType.selector);
        bridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, payload);
    }

    function test_ReceiveMessage_RevertsOnInvalidMessageType_Type0() public {
        vm.prank(admin);
        bridge.setTrustedRemote(stellarMessengerAddress);

        bytes memory payload = abi.encode(uint8(0));

        vm.prank(address(messenger));
        vm.expectRevert(IPTBridge.InvalidMessageType.selector);
        bridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, payload);
    }

    function test_ReceiveMessage_RevertsOnInvalidMessageType_Type5() public {
        vm.prank(admin);
        bridge.setTrustedRemote(stellarMessengerAddress);

        bytes memory payload = abi.encode(uint8(5));

        vm.prank(address(messenger));
        vm.expectRevert(IPTBridge.InvalidMessageType.selector);
        bridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, payload);
    }

    function test_ReceiveMessage_RevertsWhenPaused() public {
        vm.prank(admin);
        bridge.setTrustedRemote(stellarMessengerAddress);

        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(
            BridgeMessages.BridgeFromStellarMsg({
                msgType: 2, ptAddress: address(pt), amount: 1e18, evmRecipient: user, stellarTxHash: bytes32(uint256(1))
            })
        );

        vm.prank(admin);
        bridge.pause();

        vm.prank(address(messenger));
        vm.expectRevert(); // EnforcedPause
        bridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, payload);
    }

    function test_ReceiveMessage_Type2_RevertsOnInsufficientLockedBalance() public {
        vm.prank(admin);
        bridge.setTrustedRemote(stellarMessengerAddress);

        // No tokens locked, but try to unlock
        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(
            BridgeMessages.BridgeFromStellarMsg({
                msgType: 2, ptAddress: address(pt), amount: 1e18, evmRecipient: user, stellarTxHash: bytes32(uint256(1))
            })
        );

        vm.prank(address(messenger));
        vm.expectRevert(IPTBridge.InsufficientLockedBalance.selector);
        bridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, payload);
    }

    // =============================================================
    //              ADMIN FUNCTIONS — TRIVIAL CASES
    // =============================================================

    function test_SetMessenger_RevertsWhenNotAdmin() public {
        vm.prank(user);
        vm.expectRevert();
        bridge.migrateMessenger(address(0x123), "");
    }

    function test_SetMessenger_Success() public {
        address newMessenger = address(0x999);
        vm.prank(admin);
        bridge.migrateMessenger(newMessenger, "");
        assertEq(address(bridge.messenger()), newMessenger);
    }

    function test_ClearPreviousMessenger_RevertsWhenNotAdmin() public {
        vm.prank(user);
        vm.expectRevert();
        bridge.clearPreviousMessenger();
    }

    function test_SetStellarAdapterBridge_RevertsWhenNotAdmin() public {
        vm.prank(user);
        vm.expectRevert();
        bridge.setTrustedRemote("new-address");
    }

    function test_SetStellarChain_RevertsWhenNotAdmin() public {
        vm.prank(user);
        vm.expectRevert();
        bridge.setStellarChain("new-chain");
    }

    function test_SetStellarChain_RevertsOnEmptyString() public {
        vm.prank(admin);
        vm.expectRevert(IPTBridge.EmptyStellarChain.selector);
        bridge.setStellarChain("");
    }

    function test_SetTrustedRemote_RevertsWhenNotAdmin() public {
        vm.prank(user);
        vm.expectRevert();
        bridge.setTrustedRemote("addr");
    }

    function test_SetBridgeFee_RevertsWhenNotAdmin() public {
        vm.prank(user);
        vm.expectRevert();
        bridge.setBridgeFee(100);
    }

    function test_SetBridgeFee_RevertsWhenFeeTooHigh() public {
        vm.prank(admin);
        vm.expectRevert(IPTBridge.FeeTooHigh.selector);
        bridge.setBridgeFee(1001); // MAX_FEE_BPS = 1000
    }

    function test_SetFeeRecipient_RevertsWhenZeroAddress() public {
        vm.prank(admin);
        vm.expectRevert(IPTBridge.FeeRecipientNotSet.selector);
        bridge.setFeeRecipient(address(0));
    }

    function test_SetBridgeFee_AllowsZero() public {
        vm.prank(admin);
        bridge.setBridgeFee(0); // 0 fee
        assertEq(bridge.bridgeFeeBps(), 0);
    }

    function test_SetBridgeFee_MaxAllowed() public {
        vm.startPrank(admin);
        bridge.setFeeRecipient(feeRecipient);
        bridge.setBridgeFee(1000); // exactly MAX_FEE_BPS
        vm.stopPrank();
        assertEq(bridge.bridgeFeeBps(), 1000);
    }

    function test_SetBridgeBackFee_RevertsWhenNotAdmin() public {
        vm.prank(user);
        vm.expectRevert();
        bridge.setBridgeBackFee(100);
    }

    function test_SetBridgeBackFee_RevertsWhenFeeTooHigh() public {
        vm.prank(admin);
        vm.expectRevert(IPTBridge.FeeTooHigh.selector);
        bridge.setBridgeBackFee(1001);
    }

    function test_SetRateLimit_RevertsWhenNotAdmin() public {
        vm.prank(user);
        vm.expectRevert();
        bridge.setRateLimit(address(pt), 100);
    }

    function test_SetRateLimit_RevertsOnNegativeLimit() public {
        vm.prank(admin);
        vm.expectRevert("Limit must be non-negative");
        bridge.setRateLimit(address(pt), -1);
    }

    function test_SetRateLimitWindow_RevertsWhenNotAdmin() public {
        vm.prank(user);
        vm.expectRevert();
        bridge.setRateLimitWindow(7200);
    }

    function test_SetRateLimitWindow_RevertsOnZero() public {
        vm.prank(admin);
        vm.expectRevert("Zero window");
        bridge.setRateLimitWindow(0);
    }

    function test_SetRateLimitWindow_Success() public {
        vm.prank(admin);
        bridge.setRateLimitWindow(7200);
        assertEq(bridge.rateLimitWindow(), 7200);
    }

    function test_SetWrappedPtBeacon_RevertsWhenNotAdmin() public {
        vm.prank(user);
        vm.expectRevert();
        bridge.setWrappedPtBeacon(address(0x123));
    }

    function test_SetWrappedPtBeacon_RevertsOnZeroAddress() public {
        vm.prank(admin);
        vm.expectRevert("Zero address");
        bridge.setWrappedPtBeacon(address(0));
    }

    function test_WithdrawFees_RevertsWhenNotAdmin() public {
        vm.prank(user);
        vm.expectRevert();
        bridge.withdrawFees(address(pt));
    }

    function test_WithdrawFees_RevertsWhenFeeRecipientNotSet() public {
        vm.prank(admin);
        vm.expectRevert(IPTBridge.FeeRecipientNotSet.selector);
        bridge.withdrawFees(address(pt));
    }

    function test_WithdrawFees_NoOpWhenZeroBalance() public {
        vm.startPrank(admin);
        bridge.setFeeRecipient(feeRecipient);
        bridge.setBridgeFee(100);
        // No fees collected, should just return (no revert, no transfer)
        bridge.withdrawFees(address(pt));
        vm.stopPrank();
    }

    function test_Pause_RevertsWhenNotAdmin() public {
        vm.prank(user);
        vm.expectRevert();
        bridge.pause();
    }

    function test_Unpause_RevertsWhenNotAdmin() public {
        vm.prank(admin);
        bridge.pause();

        vm.prank(user);
        vm.expectRevert();
        bridge.unpause();
    }

    function test_Pause_DoublePauseReverts() public {
        vm.startPrank(admin);
        bridge.pause();
        vm.expectRevert(); // EnforcedPause
        bridge.pause();
        vm.stopPrank();
    }

    function test_Unpause_WhenNotPausedReverts() public {
        vm.prank(admin);
        vm.expectRevert(); // ExpectedPause
        bridge.unpause();
    }
}
