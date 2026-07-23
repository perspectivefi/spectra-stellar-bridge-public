// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {Test, console} from "forge-std/Test.sol";
import {PTBridge} from "src/PTBridge.sol";
import {AxelarMessenger} from "src/adapters/AxelarMessenger.sol";
import {MockPrincipalToken} from "../mocks/MockPrincipalToken.sol";
import {MockAxelarGateway} from "../mocks/MockAxelarGateway.sol";
import {MockAxelarGasService} from "../mocks/MockAxelarGasService.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {WrappedStellarPT} from "src/WrappedStellarPT.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";

/**
 * @title PTBridgeHandler
 * @notice Handler contract for Foundry invariant testing
 * @dev Exposes bridge operations with bounded inputs for fuzzing
 */
contract PTBridgeHandler is Test {
    PTBridge public bridge;
    MockPrincipalToken public pt;
    address public owner;
    address public user;
    string public stellarRecipient = "GCHNWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQU";

    // Ghost variables to track invariants
    uint256 public ghost_totalBridged;
    uint256 public ghost_totalUnlocked;
    uint256 public ghost_bridgeCallCount;
    uint256 public ghost_unlockCallCount;

    constructor(PTBridge _bridge, MockPrincipalToken _pt, address _owner, address _user) {
        bridge = _bridge;
        pt = _pt;
        owner = _owner;
        user = _user;
    }

    /**
     * @notice Bridge tokens to Stellar with bounded amount
     */
    function bridgeToStellar(uint256 amount) external {
        // Bound amount to reasonable values
        amount = bound(amount, 1, 1000e18);

        // Ensure user has enough tokens
        uint256 balance = pt.balanceOf(user);
        if (balance < amount) {
            vm.prank(owner);
            pt.mint(user, amount - balance + 1e18);
        }

        vm.startPrank(user);
        pt.approve(address(bridge), amount);

        try bridge.bridgeToStellar{value: 0.01 ether}(address(pt), uint128(amount), stellarRecipient, msg.sender, 0) {
            ghost_totalBridged += amount;
            ghost_bridgeCallCount++;
        } catch {
            // Expected to fail sometimes (rate limit, pause, etc.)
        }
        vm.stopPrank();
    }

    /**
     * @notice Simulate unlock from Stellar (admin only)
     */
    function simulateUnlock(uint256 amount) external {
        amount = bound(amount, 1, ghost_totalBridged > 0 ? ghost_totalBridged : 1);

        // Only unlock if we have locked tokens
        uint256 locked = bridge.lockedBalance(address(pt));
        if (locked == 0 || amount > locked) return;

        // Simulate receiving message from Stellar
        bytes memory payload = _encodeUnlockPayload(amount);

        vm.prank(address(bridge.messenger()));
        try bridge.receiveMessage("stellar", bridge.trustedRemote(), payload) {
            ghost_totalUnlocked += amount;
            ghost_unlockCallCount++;
        } catch {
            // May fail due to rate limit or other checks
        }
    }

    /**
     * @notice Pause/unpause the bridge (owner only)
     */
    function togglePause() external {
        vm.startPrank(owner);
        if (bridge.paused()) {
            bridge.unpause();
        } else {
            bridge.pause();
        }
        vm.stopPrank();
    }

    function _encodeUnlockPayload(uint256 amount) internal view returns (bytes memory) {
        // MSG_TYPE_BRIDGE_FROM_STELLAR = 2
        return abi.encode(
            uint8(2),           // msgType
            address(pt),        // ptAddress
            amount,             // amount
            user,               // evmRecipient
            bytes32(uint256(block.timestamp)) // stellarTxHash
        );
    }
}

/**
 * @title PTBridgeInvariantTest
 * @notice Foundry invariant tests for PTBridge
 */
contract PTBridgeInvariantTest is Test {
    PTBridge public bridge;
    PTBridgeHandler public handler;
    MockPrincipalToken public pt;
    MockAxelarGateway public gateway;
    MockAxelarGasService public gasService;
    AxelarMessenger public messenger;
    AccessManager public manager;

    address public owner = address(0x1);
    address public user = address(0x2);
    address public feeRecipient = address(0x3);

    function setUp() public {
        vm.deal(user, 100 ether);

        vm.startPrank(owner);

        manager = new AccessManager(owner);

        // Deploy mocks
        gateway = new MockAxelarGateway();
        gasService = new MockAxelarGasService();

        // Deploy messenger with proxy
        AxelarMessenger messengerImpl = new AxelarMessenger();
        bytes memory messengerData = abi.encodeCall(
            AxelarMessenger.initialize,
            (address(gateway), address(gasService), address(manager))
        );
        TransparentUpgradeableProxy messengerProxy = new TransparentUpgradeableProxy(
            address(messengerImpl), owner, messengerData
        );
        messenger = AxelarMessenger(address(messengerProxy));

        // Deploy beacon for WrappedStellarPT
        WrappedStellarPT wrappedPtImpl = new WrappedStellarPT();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(wrappedPtImpl), owner);

        // Deploy bridge with proxy
        PTBridge bridgeImpl = new PTBridge();
        bytes memory bridgeData = abi.encodeCall(PTBridge.initialize, (address(manager), address(beacon)));
        TransparentUpgradeableProxy bridgeProxy = new TransparentUpgradeableProxy(
            address(bridgeImpl), owner, bridgeData
        );
        bridge = PTBridge(address(bridgeProxy));

        // Configure
        bridge.migrateMessenger(address(messenger), "");
        bridge.setFeeRecipient(feeRecipient);
        bridge.setBridgeFee(0);
        bridge.setTrustedRemote("STELLAR_MESSENGER_ADDRESS");
        messenger.setBridge(address(bridge));

        // Deploy mock PT (name, symbol, decimals, maturity, underlying)
        pt = new MockPrincipalToken(
            "PT-aUSDC-2025",
            "PT-aUSDC",
            18,
            block.timestamp + 365 days,
            address(0x999)
        );

        // Mint tokens to user
        pt.mint(user, 10000e18);

        vm.stopPrank();

        // Create handler
        handler = new PTBridgeHandler(bridge, pt, owner, user);

        // Target only the handler for invariant testing
        targetContract(address(handler));
    }

    /**
     * @notice Invariant: Locked amount >= bridged - unlocked
     * @dev The bridge should never have negative locked balance
     */
    function invariant_lockedAmountConsistency() public view {
        uint256 locked = bridge.lockedBalance(address(pt));
        uint256 netBridged = handler.ghost_totalBridged() - handler.ghost_totalUnlocked();

        // Locked should match net bridged (accounting for fees)
        // Allow small discrepancy for fees
        assertGe(
            locked + 1e18,
            (netBridged * 99) / 100,
            "Locked amount inconsistent with bridged amount"
        );
    }

    /**
     * @notice Invariant: Bridge PT balance == locked amount
     * @dev The contract should hold exactly what it claims to have locked
     */
    function invariant_balanceMatchesLocked() public view {
        uint256 locked = bridge.lockedBalance(address(pt));
        uint256 balance = pt.balanceOf(address(bridge));

        assertEq(balance, locked, "Balance must equal locked amount");
    }

    /**
     * @notice Invariant: Total unlocked <= total bridged
     * @dev Cannot unlock more than was ever bridged
     */
    function invariant_unlockLessThanBridged() public view {
        assertLe(
            handler.ghost_totalUnlocked(),
            handler.ghost_totalBridged(),
            "Cannot unlock more than bridged"
        );
    }

    /**
     * @notice Invariant: Contract should not hold excess ETH
     * @dev All ETH should be forwarded to gas service
     */
    function invariant_noExcessEth() public view {
        assertEq(
            address(bridge).balance,
            0,
            "Bridge should not hold ETH"
        );
    }

    /**
     * @notice Call summary for debugging
     */
    function invariant_callSummary() public view {
        console.log("Bridge calls:", handler.ghost_bridgeCallCount());
        console.log("Unlock calls:", handler.ghost_unlockCallCount());
        console.log("Total bridged:", handler.ghost_totalBridged());
        console.log("Total unlocked:", handler.ghost_totalUnlocked());
    }
}
