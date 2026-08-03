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
 * @title E2EIntegrationTest
 * @notice End-to-end integration tests for the Spectra PT Bridge
 * @dev Simulates cross-chain flows with mocked Axelar infrastructure
 */
contract E2EIntegrationTest is Test {
    // EVM side contracts
    PTBridge public evmBridge;
    AxelarMessenger public evmMessenger;
    MockPrincipalToken public pt;
    MockAxelarGateway public evmGateway;
    MockAxelarGasService public evmGasService;
    AccessManager public manager;

    // Test addresses
    address public owner = address(0x1);
    address public evmUser = address(0x2);
    address public underlying = address(0x3);
    address public feeRecipient = address(0x4);

    // Stellar addresses (simulated)
    string public stellarMessengerAddress = "CCSNWHMQSPTW4PS7L32OIMH7Z6NFNCKYZKNFSWRSYX7MK64KHBDZDT5I";
    string public stellarUserAddress = "GDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM";

    // Constants
    uint256 public constant MATURITY = 1735689600; // Jan 1, 2025
    uint256 public constant INITIAL_BALANCE = 1000e18;

    function setUp() public {
        vm.startPrank(owner);

        manager = new AccessManager(owner);

        // Deploy EVM side
        evmGateway = new MockAxelarGateway();
        evmGasService = new MockAxelarGasService();

        pt = new MockPrincipalToken(
            "PT-aUSDC",
            "PT-aUSDC",
            18,
            MATURITY,
            underlying
        );

        // Deploy messenger with proxy
        AxelarMessenger messengerImpl = new AxelarMessenger();
        bytes memory messengerInitData = abi.encodeCall(
            AxelarMessenger.initialize,
            (address(evmGateway), address(evmGasService), address(manager))
        );
        TransparentUpgradeableProxy messengerProxy = new TransparentUpgradeableProxy(
            address(messengerImpl),
            owner,
            messengerInitData
        );
        evmMessenger = AxelarMessenger(address(messengerProxy));

        // Deploy beacon for WrappedStellarPT
        WrappedStellarPT wrappedPtImpl = new WrappedStellarPT();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(wrappedPtImpl), owner);

        // Deploy bridge with proxy
        PTBridge bridgeImpl = new PTBridge();
        bytes memory bridgeInitData = abi.encodeCall(
            PTBridge.initialize,
            (address(manager), address(beacon))
        );
        TransparentUpgradeableProxy bridgeProxy = new TransparentUpgradeableProxy(
            address(bridgeImpl),
            owner,
            bridgeInitData
        );
        evmBridge = PTBridge(address(bridgeProxy));

        // Configure EVM side
        evmMessenger.setBridge(address(evmBridge));
        evmBridge.migrateMessenger(address(evmMessenger), "");
        evmBridge.setStellarChain("stellar-2026-q1-2");
        evmBridge.setTrustedRemote(stellarMessengerAddress);

        // Configure fees (0.5%)
        evmBridge.setFeeRecipient(feeRecipient);
        evmBridge.setBridgeFee(50);

        // Configure rate limits
        evmBridge.setRateLimit(address(pt), int128(500e18));

        // Mint PT to user
        pt.mint(evmUser, INITIAL_BALANCE);

        // Give user ETH for gas
        vm.deal(evmUser, 10 ether);

        vm.stopPrank();
    }

    /**
     * @notice Test complete flow: EVM -> Stellar -> EVM
     * @dev Simulates a user bridging PT to Stellar and back
     */
    function test_E2E_BridgeRoundTrip() public {
        uint256 bridgeAmount = 100e18;

        // Step 1: Bridge from EVM to Stellar
        console2.log("=== Step 1: Bridge EVM -> Stellar ===");

        vm.startPrank(evmUser);
        pt.approve(address(evmBridge), bridgeAmount);

        uint256 userBalanceBefore = pt.balanceOf(evmUser);

        uint256 nonce = evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            bridgeAmount,
            stellarUserAddress
        , msg.sender, 0);

        vm.stopPrank();

        // Calculate expected amounts after fee
        uint256 feeAmount = (bridgeAmount * 50) / 10000; // 0.5%
        uint256 netAmount = bridgeAmount - feeAmount;

        // Verify EVM state
        assertEq(pt.balanceOf(evmUser), userBalanceBefore - bridgeAmount);
        assertEq(evmBridge.lockedBalance(address(pt)), netAmount);
        assertEq(evmBridge.feesCollected(address(pt)), feeAmount);

        // Verify cross-chain message was sent
        assertEq(evmGateway.getCallsCount(), 1);
        MockAxelarGateway.ContractCallData memory outgoingCall = evmGateway.getCall(0);
        assertEq(outgoingCall.destinationChain, "stellar-2026-q1-2");

        console2.log("Bridge nonce:", nonce);
        console2.log("Amount bridged (net):", netAmount);
        console2.log("Fee collected:", feeAmount);

        // Step 2: Simulate Stellar side receiving and processing
        console2.log("\n=== Step 2: Simulate Stellar Processing ===");
        // In a real scenario, Stellar would:
        // 1. Receive the Axelar GMP message
        // 2. Deploy or lookup wrapped PT
        // 3. Mint wrapped PT to the Stellar user

        console2.log("(Simulated) Stellar minted wrapped PT to user");

        // Step 3: Bridge back from Stellar to EVM
        console2.log("\n=== Step 3: Bridge Stellar -> EVM ===");

        // Create the return message (as if from Stellar)
        BridgeMessages.BridgeFromStellarMsg memory returnMsg = BridgeMessages.BridgeFromStellarMsg({
            msgType: BridgeMessages.MSG_TYPE_BRIDGE_FROM_STELLAR,
            ptAddress: address(pt),
            amount: netAmount / 2, // Bridge back half
            evmRecipient: evmUser,
            stellarTxHash: bytes32(uint256(12345))
        });

        bytes memory returnPayload = BridgeMessages.encodeBridgeFromStellar(returnMsg);

        // Simulate Axelar relaying the message
        vm.prank(address(evmMessenger));
        evmBridge.receiveMessage("stellar-2026-q1-2", stellarMessengerAddress, returnPayload);

        // Verify final state
        uint256 returnedAmount = netAmount / 2;
        assertEq(pt.balanceOf(evmUser), userBalanceBefore - bridgeAmount + returnedAmount);
        assertEq(evmBridge.lockedBalance(address(pt)), netAmount - returnedAmount);

        console2.log("Amount returned to EVM user:", returnedAmount);
        console2.log("Remaining locked balance:", evmBridge.lockedBalance(address(pt)));
    }

    /**
     * @notice Test multiple users bridging concurrently
     */
    function test_E2E_MultipleConcurrentBridges() public {
        address user1 = address(0x101);
        address user2 = address(0x102);
        address user3 = address(0x103);

        // Use the real Stellar addresses we know work (from other tests)
        string memory stellarUser1 = "GDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM";
        string memory stellarUser2 = "GDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM";
        string memory stellarUser3 = "GDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM";

        // Setup users
        pt.mint(user1, 100e18);
        pt.mint(user2, 200e18);
        pt.mint(user3, 150e18);

        vm.deal(user1, 1 ether);
        vm.deal(user2, 1 ether);
        vm.deal(user3, 1 ether);

        // User 1 bridges
        vm.startPrank(user1);
        pt.approve(address(evmBridge), 50e18);
        uint256 nonce1 = evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            50e18,
            stellarUser1
        , msg.sender, 0);
        vm.stopPrank();

        // User 2 bridges
        vm.startPrank(user2);
        pt.approve(address(evmBridge), 100e18);
        uint256 nonce2 = evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            100e18,
            stellarUser2
        , msg.sender, 0);
        vm.stopPrank();

        // User 3 bridges
        vm.startPrank(user3);
        pt.approve(address(evmBridge), 75e18);
        uint256 nonce3 = evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            75e18,
            stellarUser3
        , msg.sender, 0);
        vm.stopPrank();

        // Verify all nonces are unique
        assertTrue(nonce1 != nonce2);
        assertTrue(nonce2 != nonce3);
        assertTrue(nonce1 != nonce3);

        // Verify total locked
        // Total: (50 + 100 + 75) * 0.995 (after 0.5% fee)
        uint256 totalBridged = 50e18 + 100e18 + 75e18;
        uint256 totalFees = (totalBridged * 50) / 10000;
        uint256 totalLocked = totalBridged - totalFees;

        assertEq(evmBridge.lockedBalance(address(pt)), totalLocked);
        assertEq(evmBridge.feesCollected(address(pt)), totalFees);

        // Verify messages sent
        assertEq(evmGateway.getCallsCount(), 3);
    }

    /**
     * @notice Test rate limiting prevents excessive bridging
     */
    function test_E2E_RateLimitingProtection() public {
        // Rate limit is 500e18 per window
        int128 rateLimit = evmBridge.rateLimitPerWindow(address(pt));
        assertEq(rateLimit, int128(500e18));

        // First bridge: 300e18 (should succeed)
        vm.startPrank(evmUser);
        pt.approve(address(evmBridge), 300e18);
        evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            300e18,
            stellarUserAddress
        , msg.sender, 0);

        // Second bridge: 150e18 (should succeed, total 450e18)
        pt.approve(address(evmBridge), 150e18);
        evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            150e18,
            stellarUserAddress
        , msg.sender, 0);

        // Third bridge: 100e18 (should fail, would exceed 500e18 limit)
        pt.approve(address(evmBridge), 100e18);
        vm.expectRevert(IPTBridge.RateLimitExceeded.selector);
        evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            100e18,
            stellarUserAddress
        , msg.sender, 0);

        vm.stopPrank();

        // After rate limit window, should work
        vm.warp(block.timestamp + 3601);

        vm.startPrank(evmUser);
        evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            100e18,
            stellarUserAddress
        , msg.sender, 0);
        vm.stopPrank();
    }

    /**
     * @notice Test fee withdrawal by owner
     */
    function test_E2E_FeeCollection() public {
        // Bridge some tokens
        vm.startPrank(evmUser);
        pt.approve(address(evmBridge), 200e18);
        evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            200e18,
            stellarUserAddress
        , msg.sender, 0);
        vm.stopPrank();

        uint256 expectedFees = (200e18 * 50) / 10000; // 1e18

        // Verify fees collected
        assertEq(evmBridge.feesCollected(address(pt)), expectedFees);

        // Owner withdraws fees
        uint256 recipientBalanceBefore = pt.balanceOf(feeRecipient);

        vm.prank(owner);
        evmBridge.withdrawFees(address(pt));

        // Verify fee recipient received funds
        assertEq(pt.balanceOf(feeRecipient), recipientBalanceBefore + expectedFees);
        assertEq(evmBridge.feesCollected(address(pt)), 0);
    }

    /**
     * @notice Test pause/unpause functionality
     */
    function test_E2E_PauseUnpause() public {
        // Pause the bridge
        vm.prank(owner);
        evmBridge.pause();

        // Try to bridge (should fail)
        vm.startPrank(evmUser);
        pt.approve(address(evmBridge), 100e18);
        vm.expectRevert();
        evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            100e18,
            stellarUserAddress
        , msg.sender, 0);
        vm.stopPrank();

        // Unpause
        vm.prank(owner);
        evmBridge.unpause();

        // Bridge should work now
        vm.startPrank(evmUser);
        evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            100e18,
            stellarUserAddress
        , msg.sender, 0);
        vm.stopPrank();
    }

    /**
     * @notice Test gas estimation
     */
    function test_E2E_GasEstimation() public view {
        uint256 gasEstimate = evmBridge.estimateBridgeCost(
            address(pt),
            100e18,
            stellarUserAddress
        );

        // Should return non-zero estimate
        assertTrue(gasEstimate > 0);
        console2.log("Gas estimate for bridging 100e18:", gasEstimate);
    }

    /**
     * @notice Test calculating fees
     */
    function test_E2E_FeeCalculation() public view {
        (uint256 feeAmount, uint256 netAmount) = evmBridge.calculateBridgeFee(100e18);

        // 0.5% fee
        assertEq(feeAmount, 0.5e18);
        assertEq(netAmount, 99.5e18);
    }

    /**
     * @notice Test Stellar address validation in bridge flow
     */
    function test_E2E_StellarAddressValidation() public {
        vm.startPrank(evmUser);
        pt.approve(address(evmBridge), 100e18);

        // Invalid addresses should fail
        vm.expectRevert(IPTBridge.InvalidStellarAddress.selector);
        evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            100e18,
            "invalid_address"
        , msg.sender, 0);

        vm.expectRevert(IPTBridge.InvalidStellarAddress.selector);
        evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            100e18,
            "XDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM" // Wrong prefix
        , msg.sender, 0);

        // Valid G address should work
        evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            50e18,
            stellarUserAddress
        , msg.sender, 0);

        // Valid C address should work
        evmBridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            50e18,
            stellarMessengerAddress,
            msg.sender,
            0
        );

        vm.stopPrank();
    }
}

/**
 * @title E2EMultiPTTest
 * @notice Tests with multiple Principal Tokens
 */
contract E2EMultiPTTest is Test {
    PTBridge public bridge;
    AxelarMessenger public messenger;
    MockAxelarGateway public gateway;
    MockAxelarGasService public gasService;
    AccessManager public manager;

    MockPrincipalToken public pt1;
    MockPrincipalToken public pt2;
    MockPrincipalToken public pt3;

    address public owner = address(0x1);
    address public user = address(0x2);
    string public stellarBridge = "CCSNWHMQSPTW4PS7L32OIMH7Z6NFNCKYZKNFSWRSYX7MK64KHBDZDT5I";
    string public stellarUser = "GDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM";

    function setUp() public {
        vm.startPrank(owner);

        manager = new AccessManager(owner);

        gateway = new MockAxelarGateway();
        gasService = new MockAxelarGasService();

        // Deploy multiple PTs with different maturities
        pt1 = new MockPrincipalToken("PT-aUSDC-Q1", "PT-aUSDC-Q1", 18, 1711929600, address(0x10)); // March 2024
        pt2 = new MockPrincipalToken("PT-aUSDC-Q2", "PT-aUSDC-Q2", 18, 1719792000, address(0x10)); // June 2024
        pt3 = new MockPrincipalToken("PT-aDAI-Q1", "PT-aDAI-Q1", 18, 1711929600, address(0x11)); // Different underlying

        // Deploy messenger with proxy
        AxelarMessenger messengerImpl = new AxelarMessenger();
        bytes memory messengerInitData = abi.encodeCall(
            AxelarMessenger.initialize,
            (address(gateway), address(gasService), address(manager))
        );
        TransparentUpgradeableProxy messengerProxy = new TransparentUpgradeableProxy(
            address(messengerImpl),
            owner,
            messengerInitData
        );
        messenger = AxelarMessenger(address(messengerProxy));

        // Deploy beacon for WrappedStellarPT
        WrappedStellarPT wrappedPtImpl2 = new WrappedStellarPT();
        UpgradeableBeacon beacon2 = new UpgradeableBeacon(address(wrappedPtImpl2), owner);

        // Deploy bridge with proxy
        PTBridge bridgeImpl = new PTBridge();
        bytes memory bridgeInitData = abi.encodeCall(
            PTBridge.initialize,
            (address(manager), address(beacon2))
        );
        TransparentUpgradeableProxy bridgeProxy = new TransparentUpgradeableProxy(
            address(bridgeImpl),
            owner,
            bridgeInitData
        );
        bridge = PTBridge(address(bridgeProxy));

        messenger.setBridge(address(bridge));
        bridge.migrateMessenger(address(messenger), "");
        bridge.setStellarChain("stellar-2026-q1-2");
        bridge.setTrustedRemote(stellarBridge);

        // Configure different rate limits for each PT
        bridge.setRateLimit(address(pt1), int128(1000e18));
        bridge.setRateLimit(address(pt2), int128(500e18));
        bridge.setRateLimit(address(pt3), int128(200e18));

        // Mint tokens to user
        pt1.mint(user, 1000e18);
        pt2.mint(user, 1000e18);
        pt3.mint(user, 1000e18);

        vm.deal(user, 10 ether);

        vm.stopPrank();
    }

    function test_MultiPT_IndependentRateLimits() public {
        vm.startPrank(user);

        // Bridge PT1 up to its limit
        pt1.approve(address(bridge), 1000e18);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt1), 900e18, stellarUser, msg.sender, 0);

        // PT2 should still be bridgeable (independent limit)
        pt2.approve(address(bridge), 500e18);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt2), 450e18, stellarUser, msg.sender, 0);

        // PT3 has lower limit - bridge up to its limit
        pt3.approve(address(bridge), 200e18);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt3), 180e18, stellarUser, msg.sender, 0);

        // PT3 exceeding limit should fail
        vm.expectRevert(IPTBridge.RateLimitExceeded.selector);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt3), 50e18, stellarUser, msg.sender, 0);

        vm.stopPrank();
    }

    function test_MultiPT_IndependentLocking() public {
        vm.startPrank(user);

        pt1.approve(address(bridge), 100e18);
        pt2.approve(address(bridge), 200e18);
        pt3.approve(address(bridge), 150e18);

        bridge.bridgeToStellar{value: 0.01 ether}(address(pt1), 100e18, stellarUser, msg.sender, 0);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt2), 200e18, stellarUser, msg.sender, 0);
        bridge.bridgeToStellar{value: 0.01 ether}(address(pt3), 150e18, stellarUser, msg.sender, 0);

        vm.stopPrank();

        // Verify independent locked balances
        assertEq(bridge.lockedBalance(address(pt1)), 100e18);
        assertEq(bridge.lockedBalance(address(pt2)), 200e18);
        assertEq(bridge.lockedBalance(address(pt3)), 150e18);
    }
}
