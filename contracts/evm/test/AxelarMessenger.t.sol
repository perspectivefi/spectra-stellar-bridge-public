// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {Test} from "forge-std/Test.sol";
import {AxelarMessenger} from "src/adapters/AxelarMessenger.sol";
import {MockAxelarGateway} from "./mocks/MockAxelarGateway.sol";
import {MockAxelarGasService} from "./mocks/MockAxelarGasService.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {IAccessManaged} from "@openzeppelin/contracts/access/manager/IAccessManaged.sol";

contract AxelarMessengerTest is Test {
    AxelarMessenger public messenger;
    AxelarMessenger public messengerImpl;
    MockAxelarGateway public gateway;
    MockAxelarGasService public gasService;
    AccessManager public manager;

    address public admin = address(0x1);
    address public bridge = address(0x2);
    address public user = address(0x3);

    string public destinationChain = "stellar-2026-q1-2";
    string public destinationAddress = "CCSNWHMQSPTW4PS7L32OIMH7Z6NFNCKYZKNFSWRSYX7MK64KHBDZDT5I";

    function setUp() public {
        vm.startPrank(admin);

        manager = new AccessManager(admin);

        gateway = new MockAxelarGateway();
        gasService = new MockAxelarGasService();

        // Deploy messenger implementation and proxy
        messengerImpl = new AxelarMessenger();
        bytes memory initData = abi.encodeCall(
            AxelarMessenger.initialize,
            (address(gateway), address(gasService), address(manager))
        );
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(
            address(messengerImpl),
            admin,
            initData
        );
        messenger = AxelarMessenger(address(proxy));

        messenger.setBridge(bridge);

        vm.stopPrank();
    }

    function test_Initialize() public view {
        assertEq(address(messenger.gateway()), address(gateway));
        assertEq(address(messenger.gasService()), address(gasService));
    }

    function test_SetBridge() public {
        address newBridge = address(0x123);

        vm.prank(admin);
        messenger.setBridge(newBridge);

        assertEq(messenger.bridge(), newBridge);
    }

    function test_SetBridge_OnlyAuthorized() public {
        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessManaged.AccessManagedUnauthorized.selector,
                user
            )
        );
        messenger.setBridge(address(0x123));
    }

    function test_SendMessage() public {
        bytes memory payload = abi.encode("test message");

        vm.deal(bridge, 1 ether);
        vm.prank(bridge);
        messenger.sendMessage{value: 0.1 ether}(
            destinationChain,
            destinationAddress,
            payload,
            bridge
        );

        // Verify gateway was called
        assertEq(gateway.getCallsCount(), 1);
        MockAxelarGateway.ContractCallData memory call = gateway.getCall(0);
        assertEq(call.destinationChain, destinationChain);
        assertEq(call.destinationAddress, destinationAddress);
        assertEq(call.payload, payload);

        // Verify gas was paid
        assertEq(gasService.getPaymentsCount(), 1);
        MockAxelarGasService.GasPayment memory payment = gasService.getPayment(0);
        assertEq(payment.value, 0.1 ether);
    }

    function test_SendMessage_OnlyBridge() public {
        bytes memory payload = abi.encode("test");

        vm.deal(user, 1 ether);
        vm.prank(user);
        vm.expectRevert(AxelarMessenger.OnlyBridge.selector);
        messenger.sendMessage{value: 0.1 ether}(
            destinationChain,
            destinationAddress,
            payload,
            user
        );
    }

    function test_SendMessage_NoGasPayment() public {
        bytes memory payload = abi.encode("test");

        vm.prank(bridge);
        messenger.sendMessage(
            destinationChain,
            destinationAddress,
            payload,
            bridge
        );

        // Gateway should still be called
        assertEq(gateway.getCallsCount(), 1);

        // But no gas payment
        assertEq(gasService.getPaymentsCount(), 0);
    }

    function test_ProtocolName() public view {
        assertEq(messenger.protocolName(), "Axelar");
    }

    function test_EstimateGasCost() public view {
        bytes memory payload = abi.encode("test");

        uint256 cost = messenger.estimateGasCost(
            destinationChain,
            destinationAddress,
            payload
        );

        // Cost = base (0.005 ether) + per-byte cost (payload.length * 100 gwei)
        uint256 expectedCost = 0.005 ether + (payload.length * 100 gwei);
        assertEq(cost, expectedCost);
    }

    function test_Execute_ForwardsToBridge() public {
        // Deploy a mock bridge that tracks calls
        MockBridge mockBridge = new MockBridge();

        vm.prank(admin);
        messenger.setBridge(address(mockBridge));

        string memory sourceChain = "ethereum";
        string memory sourceAddress = "0x1234567890123456789012345678901234567890";
        bytes memory payload = abi.encode("test payload");

        // Approve the call in gateway
        bytes32 commandId = keccak256("command");
        gateway.approveContractCall(
            commandId,
            sourceChain,
            sourceAddress,
            keccak256(payload)
        );

        // Execute
        messenger.execute(commandId, sourceChain, sourceAddress, payload);

        // Verify bridge was called
        assertTrue(mockBridge.receiveCalled());
        assertEq(mockBridge.lastSourceChain(), sourceChain);
        assertEq(mockBridge.lastSourceAddress(), sourceAddress);
        assertEq(mockBridge.lastPayload(), payload);
    }

    function test_Execute_RevertsIfBridgeNotSet() public {
        // Deploy a fresh messenger without setting bridge
        AxelarMessenger freshMessengerImpl = new AxelarMessenger();
        bytes memory initData = abi.encodeCall(
            AxelarMessenger.initialize,
            (address(gateway), address(gasService), address(manager))
        );
        vm.prank(admin);
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(
            address(freshMessengerImpl),
            admin,
            initData
        );
        AxelarMessenger freshMessenger = AxelarMessenger(address(proxy));

        // Don't set bridge — it remains address(0)

        string memory sourceChain = "ethereum";
        string memory sourceAddress = "0x1234567890123456789012345678901234567890";
        bytes memory payload = abi.encode("test payload");

        bytes32 commandId = keccak256("command-no-bridge");
        gateway.approveContractCall(
            commandId,
            sourceChain,
            sourceAddress,
            keccak256(payload)
        );

        vm.expectRevert(AxelarMessenger.BridgeNotSet.selector);
        freshMessenger.execute(commandId, sourceChain, sourceAddress, payload);
    }

    // =============================================================
    //              sendMessage — ADDITIONAL CASES
    // =============================================================

    function test_SendMessage_NonceIncrementsSequentially() public {
        bytes memory payload = abi.encode("test");

        vm.startPrank(bridge);
        bytes32 id0 = messenger.sendMessage(destinationChain, destinationAddress, payload, bridge);
        bytes32 id1 = messenger.sendMessage(destinationChain, destinationAddress, payload, bridge);
        bytes32 id2 = messenger.sendMessage(destinationChain, destinationAddress, payload, bridge);
        vm.stopPrank();

        assertEq(id0, bytes32(uint256(0)));
        assertEq(id1, bytes32(uint256(1)));
        assertEq(id2, bytes32(uint256(2)));
    }

    function test_SendMessage_RefundAddressPassedToGasService() public {
        bytes memory payload = abi.encode("test");
        address refundAddr = address(0x777);

        vm.deal(bridge, 1 ether);
        vm.prank(bridge);
        messenger.sendMessage{value: 0.1 ether}(destinationChain, destinationAddress, payload, refundAddr);

        MockAxelarGasService.GasPayment memory payment = gasService.getPayment(0);
        assertEq(payment.refundAddress, refundAddr);
    }

    // =============================================================
    //              execute — ADDITIONAL CASES
    // =============================================================

    function test_Execute_RevertsOnUnapprovedCommandId() public {
        string memory sourceChain = "stellar";
        string memory sourceAddress = "0xABC";
        bytes memory payload = abi.encode("malicious");
        bytes32 commandId = keccak256("unapproved");

        // Do NOT approve the commandId
        vm.expectRevert("NOT_APPROVED_BY_GATEWAY");
        messenger.execute(commandId, sourceChain, sourceAddress, payload);
    }

    function test_Execute_ReplayRejected() public {
        MockBridge mockBridge = new MockBridge();
        vm.prank(admin);
        messenger.setBridge(address(mockBridge));

        string memory sourceChain = "stellar";
        string memory sourceAddress = "0xABC";
        bytes memory payload = abi.encode("once");
        bytes32 commandId = keccak256("replay-test");

        gateway.approveContractCall(commandId, sourceChain, sourceAddress, keccak256(payload));

        // First execution succeeds
        messenger.execute(commandId, sourceChain, sourceAddress, payload);
        assertTrue(mockBridge.receiveCalled());

        // Second execution with same commandId reverts (consumed)
        vm.expectRevert("NOT_APPROVED_BY_GATEWAY");
        messenger.execute(commandId, sourceChain, sourceAddress, payload);
    }

    function test_Execute_BridgeNotSet_ThenRetrySucceeds() public {
        // Deploy a fresh messenger without bridge set
        AxelarMessenger freshImpl = new AxelarMessenger();
        bytes memory initData = abi.encodeCall(
            AxelarMessenger.initialize,
            (address(gateway), address(gasService), address(manager))
        );
        vm.prank(admin);
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(
            address(freshImpl), admin, initData
        );
        AxelarMessenger freshMessenger = AxelarMessenger(address(proxy));

        MockBridge mockBridge = new MockBridge();

        string memory sourceChain = "stellar";
        string memory sourceAddress = "0xABC";
        bytes memory payload = abi.encode("retry");
        bytes32 commandId = keccak256("retry-test");

        gateway.approveContractCall(commandId, sourceChain, sourceAddress, keccak256(payload));

        // First attempt — bridge not set, reverts (commandId NOT consumed due to EVM atomicity)
        vm.expectRevert(AxelarMessenger.BridgeNotSet.selector);
        freshMessenger.execute(commandId, sourceChain, sourceAddress, payload);

        // Set bridge
        vm.prank(admin);
        freshMessenger.setBridge(address(mockBridge));

        // Re-approve since mock gateway also reverted its state change
        gateway.approveContractCall(commandId, sourceChain, sourceAddress, keccak256(payload));

        // Retry — should succeed now
        freshMessenger.execute(commandId, sourceChain, sourceAddress, payload);
        assertTrue(mockBridge.receiveCalled());
    }

    function test_Execute_AnyoneCanCall() public {
        MockBridge mockBridge = new MockBridge();
        vm.prank(admin);
        messenger.setBridge(address(mockBridge));

        string memory sourceChain = "stellar";
        string memory sourceAddress = "0xABC";
        bytes memory payload = abi.encode("from-random");
        bytes32 commandId = keccak256("anyone-test");

        gateway.approveContractCall(commandId, sourceChain, sourceAddress, keccak256(payload));

        // Random address can call execute — gateway validation is the gatekeeper
        vm.prank(address(0xDEAD));
        messenger.execute(commandId, sourceChain, sourceAddress, payload);
        assertTrue(mockBridge.receiveCalled());
    }
}

// Helper contract for testing execute
contract MockBridge {
    bool public receiveCalled;
    string public lastSourceChain;
    string public lastSourceAddress;
    bytes public lastPayload;

    function receiveMessage(
        string calldata sourceChain,
        string calldata sourceAddress,
        bytes calldata payload
    ) external {
        receiveCalled = true;
        lastSourceChain = sourceChain;
        lastSourceAddress = sourceAddress;
        lastPayload = payload;
    }
}
