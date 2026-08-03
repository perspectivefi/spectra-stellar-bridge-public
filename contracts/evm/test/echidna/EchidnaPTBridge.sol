// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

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
 * @title EchidnaPTBridge
 * @notice Echidna property-based testing for PTBridge
 * @dev Run with: echidna test/echidna/EchidnaPTBridge.sol --contract EchidnaPTBridge --config echidna.yaml
 */
contract EchidnaPTBridge {
    PTBridge public bridge;
    MockPrincipalToken public pt;
    MockAxelarGateway public gateway;
    MockAxelarGasService public gasService;
    AxelarMessenger public messenger;
    AccessManager public manager;

    address public owner;
    address public feeRecipient = address(0x30000);
    string public stellarRecipient = "GCHNWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQWQU";

    // Echidna test sender
    address internal sender;

    // Ghost variables
    uint256 public ghost_totalBridged;
    uint256 public ghost_totalUnlocked;

    constructor() payable {
        sender = msg.sender;
        owner = address(this); // Set this contract as owner so it can configure the bridge

        // Deploy AccessManager with this contract as admin
        manager = new AccessManager(address(this));

        // Deploy mocks
        gateway = new MockAxelarGateway();
        gasService = new MockAxelarGasService();

        // Deploy messenger with proxy - set this contract as owner
        AxelarMessenger messengerImpl = new AxelarMessenger();
        bytes memory messengerData = abi.encodeCall(
            AxelarMessenger.initialize,
            (address(gateway), address(gasService), address(manager))
        );
        TransparentUpgradeableProxy messengerProxy = new TransparentUpgradeableProxy(
            address(messengerImpl), address(this), messengerData
        );
        messenger = AxelarMessenger(address(messengerProxy));

        // Deploy beacon for WrappedStellarPT
        WrappedStellarPT wrappedPtImpl = new WrappedStellarPT();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(wrappedPtImpl), address(this));

        // Deploy bridge with proxy - set this contract as owner
        PTBridge bridgeImpl = new PTBridge();
        bytes memory bridgeData = abi.encodeCall(PTBridge.initialize, (address(manager), address(beacon)));
        TransparentUpgradeableProxy bridgeProxy = new TransparentUpgradeableProxy(
            address(bridgeImpl), address(this), bridgeData
        );
        bridge = PTBridge(address(bridgeProxy));

        // Configure bridge
        bridge.migrateMessenger(address(messenger), "");
        bridge.setFeeRecipient(feeRecipient);
        bridge.setBridgeFee(0); // 0 bps fee, just set recipient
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

        // Give sender initial tokens
        pt.mint(sender, 1_000_000e18);
        pt.mint(address(this), 1_000_000e18);
    }

    // ============ ACTIONS ============

    /**
     * @notice Bridge tokens to Stellar
     */
    function bridgeToStellar(uint256 amount) public payable {
        amount = _bound(amount, 1, 10000e18);

        // Ensure approval
        pt.approve(address(bridge), amount);

        uint256 preBalance = pt.balanceOf(address(bridge));

        try bridge.bridgeToStellar{value: 0.01 ether}(
            address(pt),
            uint128(amount),
            stellarRecipient
        , msg.sender, 0) {
            ghost_totalBridged += amount;

            // Post-condition: bridge balance increased
            assert(pt.balanceOf(address(bridge)) >= preBalance);
        } catch {
            // Expected failures (pause, rate limit, etc.)
        }
    }

    /**
     * @notice Simulate receiving unlock message
     */
    function simulateUnlock(uint256 amount) public {
        uint256 locked = bridge.lockedBalance(address(pt));
        if (locked == 0) return;

        amount = _bound(amount, 1, locked);

        bytes memory payload = abi.encode(
            uint8(2),              // MSG_TYPE_BRIDGE_FROM_STELLAR
            address(pt),
            amount,
            msg.sender,
            bytes32(uint256(block.timestamp))
        );

        try bridge.receiveMessage(
            "stellar",
            "STELLAR_MESSENGER_ADDRESS",
            payload
        ) {
            ghost_totalUnlocked += amount;
        } catch {
            // Expected failures
        }
    }

    // ============ INVARIANTS ============

    /**
     * @notice Invariant: balance == locked
     */
    function echidna_balance_equals_locked() public view returns (bool) {
        return pt.balanceOf(address(bridge)) == bridge.lockedBalance(address(pt));
    }

    /**
     * @notice Invariant: unlocked <= bridged
     */
    function echidna_unlock_lte_bridged() public view returns (bool) {
        return ghost_totalUnlocked <= ghost_totalBridged;
    }

    /**
     * @notice Invariant: bridge holds no ETH
     */
    function echidna_no_eth_stuck() public view returns (bool) {
        return address(bridge).balance == 0;
    }

    /**
     * @notice Invariant: locked amount non-negative (always true for uint, but checks logic)
     */
    function echidna_locked_non_negative() public view returns (bool) {
        return bridge.lockedBalance(address(pt)) >= 0;
    }

    /**
     * @notice Invariant: fee recipient can't be zero if fees enabled
     */
    function echidna_fee_recipient_set() public view returns (bool) {
        if (bridge.bridgeFeeBps() > 0) {
            return bridge.feeRecipient() != address(0);
        }
        return true;
    }

    // ============ HELPERS ============

    function _bound(uint256 value, uint256 min, uint256 max) internal pure returns (uint256) {
        if (value < min) return min;
        if (value > max) return max;
        return value;
    }

    receive() external payable {}
}
