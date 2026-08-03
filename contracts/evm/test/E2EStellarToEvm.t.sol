// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {Test, console2} from "forge-std/Test.sol";
import {PTBridge} from "src/PTBridge.sol";
import {IPTBridge} from "src/interfaces/IPTBridge.sol";
import {AxelarMessenger} from "src/adapters/AxelarMessenger.sol";
import {BridgeMessages} from "src/libraries/BridgeMessages.sol";
import {MockPrincipalToken} from "./mocks/MockPrincipalToken.sol";
import {MockAxelarGateway} from "./mocks/MockAxelarGateway.sol";
import {MockAxelarGasService} from "./mocks/MockAxelarGasService.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {WrappedStellarPT} from "src/WrappedStellarPT.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";

/**
 * @title E2EStellarToEvmTest
 * @notice End-to-end tests for Stellar -> EVM -> Stellar bridge flow
 * @dev Simulates the reverse direction of E2EIntegrationTest:
 *      - PTs are first locked on EVM (pre-seeded via bridgeToStellar)
 *      - Stellar sends a BridgeFromStellar message to unlock PTs on EVM
 *      - PTs are then bridged back to Stellar
 */
contract E2EStellarToEvmTest is Test {
    PTBridge public evmBridge;
    AxelarMessenger public evmMessenger;
    MockPrincipalToken public pt;
    MockAxelarGateway public evmGateway;
    MockAxelarGasService public evmGasService;
    AccessManager public manager;

    address public owner = address(0x1);
    address public evmUser = address(0x2);
    address public underlying = address(0x3);
    address public feeRecipient = address(0x4);

    string public stellarBridgeAddress = "CCSNWHMQSPTW4PS7L32OIMH7Z6NFNCKYZKNFSWRSYX7MK64KHBDZDT5I";
    string public stellarMessengerAddress = "CCSP2V4EMINVLKFGSBOTH56HO44SQDOTDL76UUL6QNRG5ZKDRBBG4N7D";
    string public stellarUserAddress = "GDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM";
    string public stellarChain = "stellar-2026-q1-2";

    uint256 public constant MATURITY = 1735689600;
    uint256 public constant INITIAL_BALANCE = 1000e18;

    function setUp() public {
        vm.startPrank(owner);

        manager = new AccessManager(owner);

        evmGateway = new MockAxelarGateway();
        evmGasService = new MockAxelarGasService();

        pt = new MockPrincipalToken("PT-aUSDC", "PT-aUSDC", 18, MATURITY, underlying);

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

        // Deploy beacon for WrappedStellarPT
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
        evmBridge.setTrustedRemote(stellarBridgeAddress);
        evmBridge.setFeeRecipient(feeRecipient);
        evmBridge.setBridgeFee(50); // 0.5%
        evmBridge.setRateLimit(address(pt), 2000e18);

        // Mint PT to user
        pt.mint(evmUser, INITIAL_BALANCE);
        vm.deal(evmUser, 10 ether);

        vm.stopPrank();
    }

    /// @notice Helper to pre-seed the bridge with locked PTs via a bridgeToStellar call
    function _preSeedLockedPTs(uint256 amount) internal returns (uint256 lockedAmount, uint256 feeAmount) {
        vm.startPrank(evmUser);
        pt.approve(address(evmBridge), amount);
        evmBridge.bridgeToStellar{value: 0.01 ether}(address(pt), uint128(amount), stellarUserAddress, msg.sender, 0);
        vm.stopPrank();

        feeAmount = (amount * 50) / 10000;
        lockedAmount = amount - feeAmount;
    }

    /// @notice Helper to simulate Stellar sending a BridgeFromStellar message
    function _simulateStellarToEvm(
        address ptAddr,
        uint256 amount,
        address recipient,
        bytes32 stellarTxHash
    ) internal {
        BridgeMessages.BridgeFromStellarMsg memory msg_ = BridgeMessages.BridgeFromStellarMsg({
            msgType: BridgeMessages.MSG_TYPE_BRIDGE_FROM_STELLAR,
            ptAddress: ptAddr,
            amount: uint128(amount),
            evmRecipient: recipient,
            stellarTxHash: stellarTxHash
        });

        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(msg_);

        vm.prank(address(evmMessenger));
        evmBridge.receiveMessage(stellarChain, stellarBridgeAddress, payload);
    }

    /**
     * @notice Test complete Stellar -> EVM -> Stellar round-trip
     */
    function test_E2E_StellarToEvmToStellar_RoundTrip() public {
        uint256 preSeedAmount = 500e18;

        // Step 1: Pre-seed bridge with locked PTs
        console2.log("=== Step 1: Pre-seed locked PTs (EVM -> Stellar) ===");
        (uint256 lockedAmount, uint256 preSeedFee) = _preSeedLockedPTs(preSeedAmount);

        assertEq(evmBridge.lockedBalance(address(pt)), lockedAmount);
        assertEq(evmBridge.feesCollected(address(pt)), preSeedFee);
        assertEq(pt.balanceOf(evmUser), INITIAL_BALANCE - preSeedAmount);

        console2.log("Locked:", lockedAmount);
        console2.log("Fee:", preSeedFee);

        // Step 2: Stellar -> EVM (unlock PTs)
        console2.log("\n=== Step 2: Stellar -> EVM (unlock PTs) ===");
        uint256 unlockAmount = 200e18;

        uint256 userBalanceBefore = pt.balanceOf(evmUser);
        _simulateStellarToEvm(address(pt), unlockAmount, evmUser, bytes32(uint256(0xBEEF01)));

        // Verify PT unlocked to user
        assertEq(pt.balanceOf(evmUser), userBalanceBefore + unlockAmount);
        assertEq(evmBridge.lockedBalance(address(pt)), lockedAmount - unlockAmount);

        console2.log("Unlocked to user:", unlockAmount);
        console2.log("Remaining locked:", evmBridge.lockedBalance(address(pt)));

        // Step 3: Bridge back EVM -> Stellar
        console2.log("\n=== Step 3: EVM -> Stellar (bridge back) ===");
        uint256 bridgeBackAmount = 200e18;

        vm.startPrank(evmUser);
        pt.approve(address(evmBridge), bridgeBackAmount);
        uint256 returnNonce = evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt), uint128(bridgeBackAmount), stellarUserAddress
        , msg.sender, 0);
        vm.stopPrank();

        uint256 returnFee = (bridgeBackAmount * 50) / 10000;
        uint256 returnNet = bridgeBackAmount - returnFee;

        // Verify final state
        assertEq(
            evmBridge.lockedBalance(address(pt)),
            lockedAmount - unlockAmount + returnNet
        );
        assertEq(
            evmBridge.feesCollected(address(pt)),
            preSeedFee + returnFee
        );
        assertEq(
            pt.balanceOf(evmUser),
            INITIAL_BALANCE - preSeedAmount + unlockAmount - bridgeBackAmount
        );

        // 2 outgoing messages total (pre-seed + bridge back)
        assertEq(evmGateway.getCallsCount(), 2);

        console2.log("Return nonce:", returnNonce);
        console2.log("Final user balance:", pt.balanceOf(evmUser));
        console2.log("Final locked:", evmBridge.lockedBalance(address(pt)));
    }

    /**
     * @notice Test manual 160-byte payload compatibility with Stellar's encode_bridge_from_stellar
     * @dev Constructs the payload byte-by-byte matching the Stellar Rust encoder,
     *      then verifies the EVM side decodes and processes it correctly.
     */
    function test_E2E_ManualStellarPayloadCompatibility() public {
        // Pre-seed locked PTs
        (uint256 lockedAmount,) = _preSeedLockedPTs(500e18);

        uint256 unlockAmount = 100e18;
        uint256 userBalanceBefore = pt.balanceOf(evmUser);

        // Build 160-byte payload manually (matching Stellar's encode_bridge_from_stellar)
        bytes memory manualPayload = new bytes(160);

        // Slot 0 [0..31]: msgType = 2 (at byte 31)
        manualPayload[31] = bytes1(uint8(2));

        // Slot 1 [32..63]: PT address (right-aligned, 20 bytes at [44..64])
        bytes20 ptAddr = bytes20(address(pt));
        for (uint256 i = 0; i < 20; i++) {
            manualPayload[44 + i] = ptAddr[i];
        }

        // Slot 2 [64..95]: amount as i128 (big-endian at [80..96])
        bytes16 amountBytes = bytes16(uint128(unlockAmount));
        for (uint256 i = 0; i < 16; i++) {
            manualPayload[80 + i] = amountBytes[i];
        }

        // Slot 3 [96..127]: EVM recipient (right-aligned, 20 bytes at [108..128])
        bytes20 recipient = bytes20(evmUser);
        for (uint256 i = 0; i < 20; i++) {
            manualPayload[108 + i] = recipient[i];
        }

        // Slot 4 [128..159]: Stellar tx hash (32 bytes)
        bytes32 txHash = bytes32(uint256(0xCAFE));
        for (uint256 i = 0; i < 32; i++) {
            manualPayload[128 + i] = txHash[i];
        }

        // The manual payload should be processed by the EVM bridge
        vm.prank(address(evmMessenger));
        evmBridge.receiveMessage(stellarChain, stellarBridgeAddress, manualPayload);

        // Verify it worked
        assertEq(pt.balanceOf(evmUser), userBalanceBefore + unlockAmount);
        assertEq(evmBridge.lockedBalance(address(pt)), lockedAmount - unlockAmount);
    }

    /**
     * @notice Test that unlocking more than locked reverts
     */
    function test_E2E_StellarToEvm_InsufficientLocked() public {
        (uint256 lockedAmount,) = _preSeedLockedPTs(100e18);

        // Try to unlock more than locked
        BridgeMessages.BridgeFromStellarMsg memory msg_ = BridgeMessages.BridgeFromStellarMsg({
            msgType: BridgeMessages.MSG_TYPE_BRIDGE_FROM_STELLAR,
            ptAddress: address(pt),
            amount: uint128(lockedAmount + 1), // More than locked
            evmRecipient: evmUser,
            stellarTxHash: bytes32(uint256(0xDEAD))
        });

        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(msg_);

        vm.prank(address(evmMessenger));
        vm.expectRevert(IPTBridge.InsufficientLockedBalance.selector);
        evmBridge.receiveMessage(stellarChain, stellarBridgeAddress, payload);
    }

    /**
     * @notice Test multiple partial unlocks from Stellar
     */
    function test_E2E_StellarToEvm_MultiplePartialUnlocks() public {
        (uint256 lockedAmount,) = _preSeedLockedPTs(500e18);

        uint256 userBalanceBefore = pt.balanceOf(evmUser);
        uint256 totalUnlocked = 0;

        // Unlock in 4 batches
        uint256[4] memory amounts = [uint256(50e18), 75e18, 100e18, 25e18];

        for (uint256 i = 0; i < 4; i++) {
            _simulateStellarToEvm(
                address(pt),
                amounts[i],
                evmUser,
                bytes32(uint256(i + 1)) // Unique tx hash per unlock
            );
            totalUnlocked += amounts[i];

            assertEq(pt.balanceOf(evmUser), userBalanceBefore + totalUnlocked);
            assertEq(evmBridge.lockedBalance(address(pt)), lockedAmount - totalUnlocked);
        }

        // Verify final state
        assertEq(totalUnlocked, 250e18);
        assertEq(pt.balanceOf(evmUser), userBalanceBefore + 250e18);
        assertEq(evmBridge.lockedBalance(address(pt)), lockedAmount - 250e18);
    }

    // =============================================================
    //       FULL AXELAR FLOW TESTS (gateway -> messenger -> bridge)
    // =============================================================

    /**
     * @notice Helper to simulate the full Axelar relay flow via gateway approval + messenger.execute
     * @dev This matches what actually happens on testnet:
     *      1. Gateway approves the contract call (sourceAddress = Stellar messenger)
     *      2. Relayer calls AxelarMessenger.execute()
     *      3. Messenger forwards to bridge.receiveMessage(sourceChain, sourceAddress, payload)
     *      4. Bridge checks trustedRemotes[sourceChain] == sourceAddress
     */
    function _simulateAxelarRelay(
        string memory sourceAddress,
        bytes memory payload,
        bytes32 commandId
    ) internal {
        // Step 1: Gateway approves the call (as Axelar validators would)
        evmGateway.approveContractCall(
            commandId,
            stellarChain,
            sourceAddress,
            keccak256(payload)
        );

        // Step 2: Relayer calls messenger.execute (anyone can call this)
        evmMessenger.execute(commandId, stellarChain, sourceAddress, payload);
    }

    /**
     * @notice Test: trusted remote = bridge address, but Axelar delivers with messenger as source
     * @dev This reproduces the exact bug we hit on testnet:
     *      - trustedRemotes["stellar-2026-q1-2"] = stellarBridgeAddress
     *      - But Axelar sourceAddress = stellarMessengerAddress (the contract calling gateway.call_contract)
     *      - Result: UntrustedSource revert propagated from bridge
     */
    function test_E2E_AxelarFlow_UntrustedSourceWhenMessengerIsSender() public {
        _preSeedLockedPTs(500e18);

        BridgeMessages.BridgeFromStellarMsg memory msg_ = BridgeMessages.BridgeFromStellarMsg({
            msgType: BridgeMessages.MSG_TYPE_BRIDGE_FROM_STELLAR,
            ptAddress: address(pt),
            amount: uint128(100e18),
            evmRecipient: evmUser,
            stellarTxHash: bytes32(uint256(0xFACE01))
        });

        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(msg_);
        bytes32 commandId = bytes32(uint256(0x1001));

        // Gateway approves with stellarMessengerAddress as source (what Axelar actually does)
        evmGateway.approveContractCall(
            commandId,
            stellarChain,
            stellarMessengerAddress,
            keccak256(payload)
        );

        // The execute call will revert because bridge.receiveMessage checks
        // trustedRemotes[stellarChain] == sourceAddress, but trusted remote is
        // set to stellarBridgeAddress, not stellarMessengerAddress.
        // With typed calls, the UntrustedSource error propagates directly.
        vm.expectRevert(IPTBridge.UntrustedSource.selector);
        evmMessenger.execute(commandId, stellarChain, stellarMessengerAddress, payload);
    }

    /**
     * @notice Test: full Axelar flow succeeds when trusted remote = messenger address
     * @dev After fixing the trusted remote to point to the Stellar messenger
     *      (the contract that actually calls gateway.call_contract), the flow works.
     */
    function test_E2E_AxelarFlow_SucceedsWithMessengerAsTrustedRemote() public {
        (uint256 lockedAmount,) = _preSeedLockedPTs(500e18);

        // Fix: set trusted remote to the Stellar MESSENGER address
        vm.prank(owner);
        evmBridge.setTrustedRemote(stellarMessengerAddress);

        uint256 unlockAmount = 100e18;
        uint256 userBalanceBefore = pt.balanceOf(evmUser);

        BridgeMessages.BridgeFromStellarMsg memory msg_ = BridgeMessages.BridgeFromStellarMsg({
            msgType: BridgeMessages.MSG_TYPE_BRIDGE_FROM_STELLAR,
            ptAddress: address(pt),
            amount: uint128(unlockAmount),
            evmRecipient: evmUser,
            stellarTxHash: bytes32(uint256(0xFACE02))
        });

        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(msg_);

        // Simulate the full Axelar relay flow
        _simulateAxelarRelay(stellarMessengerAddress, payload, bytes32(uint256(0x2001)));

        // Verify PT unlocked to user
        assertEq(pt.balanceOf(evmUser), userBalanceBefore + unlockAmount);
        assertEq(evmBridge.lockedBalance(address(pt)), lockedAmount - unlockAmount);
    }

    /**
     * @notice Test: actual raw 160-byte Stellar payload through full Axelar flow
     * @dev Uses the exact payload format produced by Stellar's encode_bridge_from_stellar,
     *      delivered through gateway.approve -> messenger.execute -> bridge.receiveMessage
     */
    function test_E2E_AxelarFlow_RawStellarPayloadEndToEnd() public {
        (uint256 lockedAmount,) = _preSeedLockedPTs(500e18);

        // Fix trusted remote to messenger address
        vm.prank(owner);
        evmBridge.setTrustedRemote(stellarMessengerAddress);

        uint256 unlockAmount = 200e18;
        uint256 userBalanceBefore = pt.balanceOf(evmUser);

        // Build 160-byte payload manually (matching Stellar's encode_bridge_from_stellar)
        bytes memory rawPayload = new bytes(160);

        // Slot 0 [0..31]: msgType = 2
        rawPayload[31] = bytes1(uint8(2));

        // Slot 1 [32..63]: PT address (right-aligned)
        bytes20 ptAddr = bytes20(address(pt));
        for (uint256 i = 0; i < 20; i++) {
            rawPayload[44 + i] = ptAddr[i];
        }

        // Slot 2 [64..95]: amount as uint256 (big-endian)
        bytes16 amountBytes = bytes16(uint128(unlockAmount));
        for (uint256 i = 0; i < 16; i++) {
            rawPayload[80 + i] = amountBytes[i];
        }

        // Slot 3 [96..127]: EVM recipient (right-aligned)
        bytes20 recipient = bytes20(evmUser);
        for (uint256 i = 0; i < 20; i++) {
            rawPayload[108 + i] = recipient[i];
        }

        // Slot 4 [128..159]: Stellar tx hash
        bytes32 txHash = bytes32(uint256(0xBEEFCAFE));
        for (uint256 i = 0; i < 32; i++) {
            rawPayload[128 + i] = txHash[i];
        }

        // Full Axelar flow: gateway approve -> messenger execute -> bridge receiveMessage
        _simulateAxelarRelay(stellarMessengerAddress, rawPayload, bytes32(uint256(0x3001)));

        // Verify unlock succeeded
        assertEq(pt.balanceOf(evmUser), userBalanceBefore + unlockAmount);
        assertEq(evmBridge.lockedBalance(address(pt)), lockedAmount - unlockAmount);
    }

    /**
     * @notice Test: round-trip through full Axelar flow
     * @dev EVM->Stellar (lock) -> Stellar->EVM via Axelar relay (unlock) -> EVM->Stellar (lock again)
     */
    function test_E2E_AxelarFlow_FullRoundTrip() public {
        // Fix trusted remote to messenger address
        vm.prank(owner);
        evmBridge.setTrustedRemote(stellarMessengerAddress);

        // Step 1: Lock PTs (EVM -> Stellar)
        uint256 preSeedAmount = 500e18;
        (uint256 lockedAmount,) = _preSeedLockedPTs(preSeedAmount);

        // Step 2: Unlock via full Axelar relay (Stellar -> EVM)
        uint256 unlockAmount = 200e18;
        uint256 userBalanceBefore = pt.balanceOf(evmUser);

        BridgeMessages.BridgeFromStellarMsg memory msg_ = BridgeMessages.BridgeFromStellarMsg({
            msgType: BridgeMessages.MSG_TYPE_BRIDGE_FROM_STELLAR,
            ptAddress: address(pt),
            amount: uint128(unlockAmount),
            evmRecipient: evmUser,
            stellarTxHash: bytes32(uint256(0xAA01))
        });
        bytes memory payload = BridgeMessages.encodeBridgeFromStellar(msg_);
        _simulateAxelarRelay(stellarMessengerAddress, payload, bytes32(uint256(0x4001)));

        assertEq(pt.balanceOf(evmUser), userBalanceBefore + unlockAmount);
        assertEq(evmBridge.lockedBalance(address(pt)), lockedAmount - unlockAmount);

        // Step 3: Bridge back (EVM -> Stellar)
        uint256 bridgeBackAmount = 100e18;
        vm.startPrank(evmUser);
        pt.approve(address(evmBridge), bridgeBackAmount);
        evmBridge.bridgeToStellar{value: 0.01 ether}(address(pt), uint128(bridgeBackAmount), stellarUserAddress, msg.sender, 0);
        vm.stopPrank();

        uint256 bridgeBackFee = (bridgeBackAmount * 50) / 10000;
        uint256 bridgeBackNet = bridgeBackAmount - bridgeBackFee;

        // Verify final balances
        assertEq(
            evmBridge.lockedBalance(address(pt)),
            lockedAmount - unlockAmount + bridgeBackNet
        );
        assertEq(
            pt.balanceOf(evmUser),
            userBalanceBefore + unlockAmount - bridgeBackAmount
        );

        // 2 outgoing messages (pre-seed + bridge back)
        assertEq(evmGateway.getCallsCount(), 2);
    }
}
