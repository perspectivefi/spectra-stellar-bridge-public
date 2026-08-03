// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {Test} from "forge-std/Test.sol";
import {PTBridge} from "src/PTBridge.sol";
import {IPTBridge} from "src/interfaces/IPTBridge.sol";
import {WrappedStellarPT} from "src/WrappedStellarPT.sol";
import {AxelarMessenger} from "src/adapters/AxelarMessenger.sol";
import {BridgeMessages} from "src/libraries/BridgeMessages.sol";
import {MockAxelarGateway} from "./mocks/MockAxelarGateway.sol";
import {MockAxelarGasService} from "./mocks/MockAxelarGasService.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/**
 * @title E2ENativeStellarPtTest
 * @notice Tests for native Stellar PT -> EVM mint -> EVM burn -> Stellar unlock flow
 * @dev This tests the NEW bridge direction (message types 3 and 4):
 *      - Type 3: Stellar locks native PT, EVM mints wrapped ERC20
 *      - Type 4: EVM burns wrapped ERC20, Stellar unlocks native PT
 */
contract E2ENativeStellarPtTest is Test {
    PTBridge public evmBridge;
    AxelarMessenger public evmMessenger;
    MockAxelarGateway public evmGateway;
    MockAxelarGasService public evmGasService;
    AccessManager public manager;

    address public owner = address(0x1);
    address public evmUser = address(0x2);
    address public feeRecipient = address(0x4);

    string public stellarBridgeAddress = "CCSNWHMQSPTW4PS7L32OIMH7Z6NFNCKYZKNFSWRSYX7MK64KHBDZDT5I";
    string public stellarMessengerAddress = "CCSP2V4EMINVLKFGSBOTH56HO44SQDOTDL76UUL6QNRG5ZKDRBBG4N7D";
    string public stellarChain = "stellar-2026-q1-2";

    // Example Stellar PT contract address (56-char strkey)
    string public constant STELLAR_PT_ID = "CCSNWHMQSPTW4PS7L32OIMH7Z6NFNCKYZKNFSWRSYX7MK64KHBDZDT5I";
    uint64 public constant MATURITY = 1735689600;
    uint8 public constant DECIMALS = 7; // Stellar tokens typically use 7 decimals
    bytes32 public constant SYMBOL = bytes32("sPT-USDC");

    // Stellar recipient for burn+unlock (56-char strkey address)
    string public constant STELLAR_RECIPIENT = "GDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM";

    function setUp() public {
        vm.startPrank(owner);

        manager = new AccessManager(owner);

        evmGateway = new MockAxelarGateway();
        evmGasService = new MockAxelarGasService();

        // Deploy messenger with proxy
        AxelarMessenger messengerImpl = new AxelarMessenger();
        bytes memory messengerInitData = abi.encodeCall(
            AxelarMessenger.initialize,
            (address(evmGateway), address(evmGasService), address(manager))
        );
        TransparentUpgradeableProxy messengerProxy = new TransparentUpgradeableProxy(
            address(messengerImpl), owner, messengerInitData
        );
        evmMessenger = AxelarMessenger(address(messengerProxy));

        // Deploy WrappedStellarPT beacon
        WrappedStellarPT wrappedPtImpl = new WrappedStellarPT();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(wrappedPtImpl), owner);

        // Deploy bridge with proxy
        PTBridge bridgeImpl = new PTBridge();
        bytes memory bridgeInitData = abi.encodeCall(PTBridge.initialize, (address(manager), address(beacon)));
        TransparentUpgradeableProxy bridgeProxy = new TransparentUpgradeableProxy(
            address(bridgeImpl), owner, bridgeInitData
        );
        evmBridge = PTBridge(address(bridgeProxy));

        // Configure
        evmMessenger.setBridge(address(evmBridge));
        evmBridge.migrateMessenger(address(evmMessenger), "");
        evmBridge.setStellarChain(stellarChain);
        evmBridge.setTrustedRemote(stellarMessengerAddress);

        vm.deal(evmUser, 10 ether);
        vm.stopPrank();
    }

    // =============================================================
    //                         HELPERS
    // =============================================================

    /**
     * @notice Build a 288-byte type 3 payload matching Stellar's encode_stellar_pt_to_evm
     * @dev 9 × 32-byte slots: msgType, strkey(56 bytes in slots 1-2), amount, evmRecipient,
     *      maturity, decimals, txHash, symbol
     */
    function _buildType3Payload(
        string memory stellarPtAddr,
        uint128 amount,
        address evmRecipient,
        uint64 maturity_,
        uint8 decimals_,
        bytes32 txHash,
        bytes32 symbol_
    ) internal pure returns (bytes memory) {
        bytes memory payload = new bytes(288);

        // Slot 0: msgType = 3
        payload[31] = bytes1(uint8(3));

        // Slot 1-2: stellarPtAddress strkey (56 bytes at 32..87, zero-padded to 64)
        bytes memory strkey = bytes(stellarPtAddr);
        for (uint256 i = 0; i < strkey.length && i < 56; i++) {
            payload[32 + i] = strkey[i];
        }

        // Slot 3: amount (i128 big-endian in bytes 112..127)
        bytes16 amountBytes = bytes16(amount);
        for (uint256 i = 0; i < 16; i++) {
            payload[112 + i] = amountBytes[i];
        }

        // Slot 4: evmRecipient (right-aligned 20 bytes at 140..159)
        bytes20 recipient = bytes20(evmRecipient);
        for (uint256 i = 0; i < 20; i++) {
            payload[140 + i] = recipient[i];
        }

        // Slot 5: maturity (bytes 184..191)
        bytes8 maturityBytes = bytes8(maturity_);
        for (uint256 i = 0; i < 8; i++) {
            payload[184 + i] = maturityBytes[i];
        }

        // Slot 6: decimals (byte 223)
        payload[223] = bytes1(decimals_);

        // Slot 7: tx hash
        for (uint256 i = 0; i < 32; i++) {
            payload[224 + i] = txHash[i];
        }

        // Slot 8: symbol
        for (uint256 i = 0; i < 32; i++) {
            payload[256 + i] = symbol_[i];
        }

        return payload;
    }

    /**
     * @notice Simulate Axelar relay: gateway approve + messenger execute
     */
    function _simulateAxelarRelay(
        string memory sourceAddress,
        bytes memory payload,
        bytes32 commandId
    ) internal {
        evmGateway.approveContractCall(
            commandId,
            stellarChain,
            sourceAddress,
            keccak256(payload)
        );
        evmMessenger.execute(commandId, stellarChain, sourceAddress, payload);
    }

    /**
     * @notice Simulate a type 3 message delivery via messenger.receiveMessage prank
     */
    function _deliverType3(
        string memory stellarPtAddr,
        uint128 amount,
        address recipient,
        bytes32 txHash
    ) internal returns (bytes memory payload) {
        payload = _buildType3Payload(
            stellarPtAddr, amount,
            recipient, MATURITY, DECIMALS, txHash, SYMBOL
        );
        vm.prank(address(evmMessenger));
        evmBridge.receiveMessage(stellarChain, stellarMessengerAddress, payload);
    }

    // =============================================================
    //                    MINT (TYPE 3) TESTS
    // =============================================================

    function test_StellarNativePtToEvm_MintWrapped() public {
        uint128 amount = 100e7;
        bytes32 txHash = bytes32(uint256(0xBEEF01));

        _deliverType3(STELLAR_PT_ID, amount, evmUser, txHash);

        // Verify wrapped token was deployed
        address wrappedAddr = evmBridge.wrappedStellarPts(STELLAR_PT_ID);
        assertTrue(wrappedAddr != address(0), "Wrapped token not deployed");

        // Verify balance minted
        WrappedStellarPT wrapped = WrappedStellarPT(wrappedAddr);
        assertEq(wrapped.balanceOf(evmUser), uint256(amount));

        // Verify metadata
        assertEq(wrapped.maturity(), uint256(MATURITY));
        assertEq(keccak256(bytes(wrapped.stellarPtAddress())), keccak256(bytes(STELLAR_PT_ID)));
        assertEq(wrapped.decimals(), DECIMALS);
        assertEq(wrapped.bridge(), address(evmBridge));
        assertEq(wrapped.name(), "Wrapped Stellar sPT-USDC");
        assertEq(wrapped.symbol(), "wssPT-USDC");
    }

    function test_StellarNativePtToEvm_ExistingWrapped() public {
        uint128 amount1 = 100e7;
        uint128 amount2 = 50e7;

        // First mint deploys
        _deliverType3(STELLAR_PT_ID, amount1, evmUser, bytes32(uint256(0x01)));

        address wrappedAddr = evmBridge.wrappedStellarPts(STELLAR_PT_ID);

        // Second mint reuses existing
        _deliverType3(STELLAR_PT_ID, amount2, evmUser, bytes32(uint256(0x02)));

        // Same address
        assertEq(evmBridge.wrappedStellarPts(STELLAR_PT_ID), wrappedAddr);

        // Balance is sum
        assertEq(WrappedStellarPT(wrappedAddr).balanceOf(evmUser), uint256(amount1) + uint256(amount2));
    }

    // =============================================================
    //                    BURN (TYPE 4) TESTS
    // =============================================================

    function test_BridgeStellarPtBack_BurnAndSend() public {
        // First mint some wrapped tokens
        uint128 mintAmount = 100e7;
        _deliverType3(STELLAR_PT_ID, mintAmount, evmUser, bytes32(uint256(0x10)));

        address wrappedAddr = evmBridge.wrappedStellarPts(STELLAR_PT_ID);
        uint128 burnAmount = 40e7;

        // User approves and bridges back
        vm.startPrank(evmUser);
        IERC20(wrappedAddr).approve(address(evmBridge), burnAmount);
        evmBridge.bridgeStellarPtBack{value: 0.01 ether}(wrappedAddr, burnAmount, STELLAR_RECIPIENT, msg.sender, 0);
        vm.stopPrank();

        // Verify burn
        assertEq(WrappedStellarPT(wrappedAddr).balanceOf(evmUser), uint256(mintAmount) - burnAmount);

        // Verify message sent to gateway
        assertEq(evmGateway.getCallsCount(), 1);
    }

    function test_BridgeStellarPtBack_UnknownWrappedToken() public {
        // Deploy a wrapped token that is NOT registered in the bridge's mapping
        string memory unregisteredPtId = "CBUNREGISTEREDPTADDRESSXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX";
        BeaconProxy fakeProxy = new BeaconProxy(
            address(evmBridge.wrappedPtBeacon()),
            abi.encodeCall(
                WrappedStellarPT.initialize,
                ("Fake", "FAKE", 7, MATURITY, unregisteredPtId, address(evmBridge))
            )
        );

        vm.prank(evmUser);
        vm.expectRevert(IPTBridge.UnknownWrappedToken.selector);
        evmBridge.bridgeStellarPtBack{value: 0.01 ether}(address(fakeProxy), 50e7, STELLAR_RECIPIENT, msg.sender, 0);
    }

    function test_BridgeStellarPtBack_ZeroAmount() public {
        _deliverType3(STELLAR_PT_ID, 100e7, evmUser, bytes32(uint256(0x11)));
        address wrappedAddr = evmBridge.wrappedStellarPts(STELLAR_PT_ID);

        vm.prank(evmUser);
        vm.expectRevert(IPTBridge.ZeroAmount.selector);
        evmBridge.bridgeStellarPtBack{value: 0.01 ether}(wrappedAddr, 0, STELLAR_RECIPIENT, msg.sender, 0);
    }

    // =============================================================
    //                   ROUND-TRIP TESTS
    // =============================================================

    function test_StellarNativePt_RoundTrip() public {
        // Step 1: Stellar locks PT, EVM mints wrapped
        uint128 lockAmount = 200e7;
        _deliverType3(STELLAR_PT_ID, lockAmount, evmUser, bytes32(uint256(0x20)));

        address wrappedAddr = evmBridge.wrappedStellarPts(STELLAR_PT_ID);
        assertEq(WrappedStellarPT(wrappedAddr).balanceOf(evmUser), uint256(lockAmount));

        // Step 2: User burns half, sending back to Stellar
        uint128 burnAmount = 80e7;
        vm.startPrank(evmUser);
        IERC20(wrappedAddr).approve(address(evmBridge), burnAmount);
        evmBridge.bridgeStellarPtBack{value: 0.01 ether}(wrappedAddr, burnAmount, STELLAR_RECIPIENT, msg.sender, 0);
        vm.stopPrank();

        assertEq(WrappedStellarPT(wrappedAddr).balanceOf(evmUser), uint256(lockAmount) - burnAmount);

        // Step 3: Stellar locks more, EVM mints again
        uint128 lockAmount2 = 50e7;
        _deliverType3(STELLAR_PT_ID, lockAmount2, evmUser, bytes32(uint256(0x21)));

        assertEq(
            WrappedStellarPT(wrappedAddr).balanceOf(evmUser),
            uint256(lockAmount) - burnAmount + uint256(lockAmount2)
        );

        // Verify: 1 outgoing message (the burn)
        assertEq(evmGateway.getCallsCount(), 1);
    }

    // =============================================================
    //                  MANUAL PAYLOAD TESTS
    // =============================================================

    function test_StellarNativePt_ManualPayloadCompatibility() public {
        // Build 288-byte payload manually and verify it decodes correctly
        uint128 amount = 150e7;
        bytes memory payload = _buildType3Payload(
            STELLAR_PT_ID, amount,
            evmUser, MATURITY, DECIMALS, bytes32(uint256(0x30)), SYMBOL
        );

        // Verify length
        assertEq(payload.length, 288);

        // Verify message type at byte 31
        assertEq(uint8(payload[31]), 3);

        // Deliver through messenger
        vm.prank(address(evmMessenger));
        evmBridge.receiveMessage(stellarChain, stellarMessengerAddress, payload);

        // Verify mint
        address wrappedAddr = evmBridge.wrappedStellarPts(STELLAR_PT_ID);
        assertEq(WrappedStellarPT(wrappedAddr).balanceOf(evmUser), uint256(amount));
    }

    // =============================================================
    //                FULL AXELAR FLOW TESTS
    // =============================================================

    function test_StellarNativePt_AxelarFlow() public {
        uint128 amount = 100e7;
        bytes memory payload = _buildType3Payload(
            STELLAR_PT_ID, amount,
            evmUser, MATURITY, DECIMALS, bytes32(uint256(0x40)), SYMBOL
        );

        // Full Axelar relay: gateway approve -> messenger execute -> bridge receiveMessage
        _simulateAxelarRelay(stellarMessengerAddress, payload, bytes32(uint256(0x5001)));

        address wrappedAddr = evmBridge.wrappedStellarPts(STELLAR_PT_ID);
        assertEq(WrappedStellarPT(wrappedAddr).balanceOf(evmUser), uint256(amount));
    }

    function test_StellarNativePt_AxelarFlow_RoundTrip() public {
        // Step 1: Mint via full Axelar flow
        uint128 mintAmount = 300e7;
        bytes memory payload = _buildType3Payload(
            STELLAR_PT_ID, mintAmount,
            evmUser, MATURITY, DECIMALS, bytes32(uint256(0x41)), SYMBOL
        );
        _simulateAxelarRelay(stellarMessengerAddress, payload, bytes32(uint256(0x6001)));

        address wrappedAddr = evmBridge.wrappedStellarPts(STELLAR_PT_ID);
        assertEq(WrappedStellarPT(wrappedAddr).balanceOf(evmUser), uint256(mintAmount));

        // Step 2: Burn and send back
        uint128 burnAmount = 100e7;
        vm.startPrank(evmUser);
        IERC20(wrappedAddr).approve(address(evmBridge), burnAmount);
        evmBridge.bridgeStellarPtBack{value: 0.01 ether}(wrappedAddr, burnAmount, STELLAR_RECIPIENT, msg.sender, 0);
        vm.stopPrank();

        assertEq(WrappedStellarPT(wrappedAddr).balanceOf(evmUser), uint256(mintAmount) - burnAmount);

        // Verify outgoing message payload is type 4
        MockAxelarGateway.ContractCallData memory call = evmGateway.getCall(0);
        uint8 msgType = abi.decode(call.payload, (uint8));
        assertEq(msgType, BridgeMessages.MSG_TYPE_STELLAR_PT_FROM_EVM);
    }

    function test_StellarNativePt_AxelarFlow_UntrustedSource() public {
        uint128 amount = 100e7;
        bytes memory payload = _buildType3Payload(
            STELLAR_PT_ID, amount,
            evmUser, MATURITY, DECIMALS, bytes32(uint256(0x42)), SYMBOL
        );

        // Gateway approves with WRONG source address
        evmGateway.approveContractCall(
            bytes32(uint256(0x7001)),
            stellarChain,
            stellarBridgeAddress, // wrong: should be messenger
            keccak256(payload)
        );

        // With typed calls, UntrustedSource propagates directly
        vm.expectRevert(IPTBridge.UntrustedSource.selector);
        evmMessenger.execute(bytes32(uint256(0x7001)), stellarChain, stellarBridgeAddress, payload);
    }

    // =============================================================
    //                 MULTIPLE STELLAR PTs
    // =============================================================

    function test_StellarNativePt_MultiplePts() public {
        string memory ptId1 = STELLAR_PT_ID;
        string memory ptId2 = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC";
        bytes32 symbol2 = bytes32("sPT-XLM");

        // Mint two different Stellar PTs
        _deliverType3(ptId1, 100e7, evmUser, bytes32(uint256(0x50)));

        bytes memory payload2 = _buildType3Payload(
            ptId2, 200e7,
            evmUser, MATURITY + 86400, 7, bytes32(uint256(0x51)), symbol2
        );
        vm.prank(address(evmMessenger));
        evmBridge.receiveMessage(stellarChain, stellarMessengerAddress, payload2);

        // Verify separate wrapped tokens
        address wrapped1 = evmBridge.wrappedStellarPts(ptId1);
        address wrapped2 = evmBridge.wrappedStellarPts(ptId2);
        assertTrue(wrapped1 != wrapped2, "Should be different tokens");

        assertEq(WrappedStellarPT(wrapped1).balanceOf(evmUser), 100e7);
        assertEq(WrappedStellarPT(wrapped2).balanceOf(evmUser), 200e7);

        // Different metadata
        assertEq(WrappedStellarPT(wrapped1).maturity(), MATURITY);
        assertEq(WrappedStellarPT(wrapped2).maturity(), MATURITY + 86400);
    }
}
