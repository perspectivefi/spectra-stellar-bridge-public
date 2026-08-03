// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {Test} from "forge-std/Test.sol";
import {LayerZeroMessenger} from "src/adapters/LayerZeroMessenger.sol";
import {MockLayerZeroEndpoint} from "./mocks/MockLayerZeroEndpoint.sol";
import {Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {IAccessManaged} from "@openzeppelin/contracts/access/manager/IAccessManaged.sol";

contract LayerZeroMessengerTest is Test {
    LayerZeroMessenger public messenger;
    LayerZeroMessenger public messengerImpl;
    MockLayerZeroEndpoint public lzEndpoint;
    AccessManager public manager;

    address public admin = address(0x1);
    address public bridge = address(0x2);
    address public user = address(0x3);

    string public destinationChain = "stellar-2026-q1-2";
    string public destinationAddress = "CCSNWHMQSPTW4PS7L32OIMH7Z6NFNCKYZKNFSWRSYX7MK64KHBDZDT5I";

    uint32 public constant STELLAR_EID = 30_101; // Example Stellar endpoint ID
    bytes32 public constant STELLAR_PEER = bytes32(uint256(0xDEADBEEF));

    function setUp() public {
        vm.startPrank(admin);

        manager = new AccessManager(admin);

        lzEndpoint = new MockLayerZeroEndpoint();

        // Deploy messenger implementation and proxy
        messengerImpl = new LayerZeroMessenger();
        bytes memory initData = abi.encodeCall(LayerZeroMessenger.initialize, (address(lzEndpoint), address(manager)));
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(address(messengerImpl), admin, initData);
        messenger = LayerZeroMessenger(address(proxy));

        // Configure
        messenger.setBridge(bridge);
        messenger.setPeer(STELLAR_EID, STELLAR_PEER);
        messenger.setChainToEid(destinationChain, STELLAR_EID);

        vm.stopPrank();
    }

    // =============================================================
    //                    INITIALIZATION TESTS
    // =============================================================

    function test_Initialize() public view {
        assertEq(address(messenger.endpoint()), address(lzEndpoint));
        assertEq(messenger.defaultGasLimit(), 200_000);
    }

    function test_Initialize_SetsDelegate() public view {
        assertEq(lzEndpoint.delegate(), admin);
    }

    // =============================================================
    //                    ADMIN FUNCTION TESTS
    // =============================================================

    function test_SetBridge() public {
        address newBridge = address(0x123);
        vm.prank(admin);
        messenger.setBridge(newBridge);
        assertEq(messenger.bridge(), newBridge);
    }

    function test_SetBridge_OnlyAuthorized() public {
        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessManaged.AccessManagedUnauthorized.selector, user)
        );
        messenger.setBridge(address(0x123));
    }

    function test_SetPeer() public {
        uint32 eid = 12345;
        bytes32 peer = bytes32(uint256(0xCAFE));

        vm.prank(admin);
        messenger.setPeer(eid, peer);

        assertEq(messenger.peers(eid), peer);
    }

    function test_SetChainToEid() public {
        vm.prank(admin);
        messenger.setChainToEid("ethereum", 30_101);

        assertEq(messenger.chainToEid("ethereum"), 30_101);
    }

    function test_SetDefaultGasLimit() public {
        vm.prank(admin);
        messenger.setDefaultGasLimit(500_000);

        assertEq(messenger.defaultGasLimit(), 500_000);
    }

    // =============================================================
    //                    SEND MESSAGE TESTS
    // =============================================================

    function test_SendMessage() public {
        bytes memory payload = abi.encode("test message");

        vm.deal(bridge, 1 ether);
        vm.prank(bridge);
        bytes32 messageId = messenger.sendMessage{value: 0.1 ether}(destinationChain, destinationAddress, payload, user);

        // Verify message ID is not zero
        assertTrue(messageId != bytes32(0));

        // Verify endpoint was called
        assertEq(lzEndpoint.getSendsCount(), 1);
        MockLayerZeroEndpoint.SendData memory sendData = lzEndpoint.getSend(0);
        assertEq(sendData.params.dstEid, STELLAR_EID);
        assertEq(sendData.params.receiver, STELLAR_PEER);
        assertEq(sendData.params.message, payload);
        assertEq(sendData.value, 0.1 ether);
        assertEq(sendData.refundAddress, user);
    }

    function test_SendMessage_OnlyBridge() public {
        bytes memory payload = abi.encode("test");

        vm.deal(user, 1 ether);
        vm.prank(user);
        vm.expectRevert(LayerZeroMessenger.OnlyBridge.selector);
        messenger.sendMessage{value: 0.1 ether}(destinationChain, destinationAddress, payload, user);
    }

    function test_SendMessage_ChainNotSupported() public {
        bytes memory payload = abi.encode("test");

        vm.deal(bridge, 1 ether);
        vm.prank(bridge);
        vm.expectRevert(LayerZeroMessenger.ChainNotSupported.selector);
        messenger.sendMessage{value: 0.1 ether}("unknown-chain", destinationAddress, payload, bridge);
    }

    function test_SendMessage_NoPeerSet() public {
        // Set chain mapping but no peer
        vm.prank(admin);
        messenger.setChainToEid("new-chain", 99999);

        bytes memory payload = abi.encode("test");

        vm.deal(bridge, 1 ether);
        vm.prank(bridge);
        vm.expectRevert(LayerZeroMessenger.NoPeerSet.selector);
        messenger.sendMessage{value: 0.1 ether}("new-chain", destinationAddress, payload, bridge);
    }

    function test_SendMessage_NoGasPayment() public {
        bytes memory payload = abi.encode("test");

        vm.prank(bridge);
        bytes32 messageId = messenger.sendMessage(destinationChain, destinationAddress, payload, bridge);

        assertTrue(messageId != bytes32(0));
        assertEq(lzEndpoint.getSendsCount(), 1);
        MockLayerZeroEndpoint.SendData memory sendData = lzEndpoint.getSend(0);
        assertEq(sendData.value, 0);
    }

    // =============================================================
    //                    RECEIVE MESSAGE TESTS
    // =============================================================

    function test_LzReceive_ForwardsToBridge() public {
        MockBridge mockBridge = new MockBridge();

        vm.prank(admin);
        messenger.setBridge(address(mockBridge));

        bytes memory payload = abi.encode("test payload");
        Origin memory origin = Origin({srcEid: STELLAR_EID, sender: STELLAR_PEER, nonce: 1});
        bytes32 guid = keccak256("test-guid");

        // Call from the endpoint
        vm.prank(address(lzEndpoint));
        messenger.lzReceive(origin, guid, payload, address(0), "");

        // Verify bridge was called
        assertTrue(mockBridge.receiveCalled());
        assertEq(mockBridge.lastPayload(), payload);
    }

    function test_LzReceive_OnlyEndpoint() public {
        bytes memory payload = abi.encode("test");
        Origin memory origin = Origin({srcEid: STELLAR_EID, sender: STELLAR_PEER, nonce: 1});

        vm.prank(user);
        vm.expectRevert(LayerZeroMessenger.OnlyEndpoint.selector);
        messenger.lzReceive(origin, bytes32(0), payload, address(0), "");
    }

    function test_LzReceive_UntrustedPeer() public {
        bytes memory payload = abi.encode("test");
        bytes32 fakePeer = bytes32(uint256(0xBAD));
        Origin memory origin = Origin({srcEid: STELLAR_EID, sender: fakePeer, nonce: 1});

        vm.prank(address(lzEndpoint));
        vm.expectRevert(LayerZeroMessenger.UntrustedPeer.selector);
        messenger.lzReceive(origin, bytes32(0), payload, address(0), "");
    }

    function test_LzReceive_UnknownEid() public {
        bytes memory payload = abi.encode("test");
        Origin memory origin = Origin({srcEid: 99999, sender: STELLAR_PEER, nonce: 1});

        vm.prank(address(lzEndpoint));
        vm.expectRevert(LayerZeroMessenger.UntrustedPeer.selector);
        messenger.lzReceive(origin, bytes32(0), payload, address(0), "");
    }

    function test_LzReceive_RevertsIfBridgeNotSet() public {
        // Deploy a fresh messenger without setting bridge
        LayerZeroMessenger freshImpl = new LayerZeroMessenger();
        bytes memory initData = abi.encodeCall(LayerZeroMessenger.initialize, (address(lzEndpoint), address(manager)));
        vm.prank(admin);
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(address(freshImpl), admin, initData);
        LayerZeroMessenger freshMessenger = LayerZeroMessenger(address(proxy));

        // Set peer but don't set bridge
        vm.prank(admin);
        freshMessenger.setPeer(STELLAR_EID, STELLAR_PEER);

        bytes memory payload = abi.encode("test");
        Origin memory origin = Origin({srcEid: STELLAR_EID, sender: STELLAR_PEER, nonce: 1});

        vm.prank(address(lzEndpoint));
        vm.expectRevert(LayerZeroMessenger.BridgeNotSet.selector);
        freshMessenger.lzReceive(origin, bytes32(0), payload, address(0), "");
    }

    // =============================================================
    //                    VIEW FUNCTION TESTS
    // =============================================================

    function test_ProtocolName() public view {
        assertEq(messenger.protocolName(), "LayerZero");
    }

    function test_EstimateGasCost() public view {
        bytes memory payload = abi.encode("test");

        uint256 cost = messenger.estimateGasCost(destinationChain, destinationAddress, payload);

        assertEq(cost, 0.01 ether); // Default mock fee
    }

    function test_EstimateGasCost_UnsupportedChain() public view {
        bytes memory payload = abi.encode("test");

        uint256 cost = messenger.estimateGasCost("unknown-chain", destinationAddress, payload);

        assertEq(cost, 0); // Returns 0 for unsupported chain
    }

    function test_AllowInitializePath() public view {
        Origin memory origin = Origin({srcEid: STELLAR_EID, sender: STELLAR_PEER, nonce: 0});
        assertTrue(messenger.allowInitializePath(origin));
    }

    function test_AllowInitializePath_NoPeer() public view {
        Origin memory origin = Origin({srcEid: 99999, sender: bytes32(0), nonce: 0});
        assertFalse(messenger.allowInitializePath(origin));
    }

    function test_AllowInitializePath_WrongSender() public view {
        // Peer is configured for STELLAR_EID, but the sender in the origin
        // does not match it — reference OApp implementation returns false here.
        bytes32 wrongSender = bytes32(uint256(0xDEAD));
        Origin memory origin = Origin({srcEid: STELLAR_EID, sender: wrongSender, nonce: 0});
        assertFalse(messenger.allowInitializePath(origin));
    }

    function test_NextNonce() public view {
        assertEq(messenger.nextNonce(STELLAR_EID, STELLAR_PEER), 0);
    }

    // =============================================================
    //              sendMessage — ADDITIONAL CASES
    // =============================================================

    function test_SendMessage_IgnoresDestinationAddress() public {
        bytes memory payload = abi.encode("test");

        vm.deal(bridge, 1 ether);
        vm.prank(bridge);
        messenger.sendMessage{value: 0.1 ether}(destinationChain, "bogus-address-ignored", payload, bridge);

        // Verify message was sent to the configured peer, not the bogus address
        MockLayerZeroEndpoint.SendData memory sendData = lzEndpoint.getSend(0);
        assertEq(sendData.params.receiver, STELLAR_PEER);
    }

    function test_SetDefaultGasLimit_RevertsOnTooLow() public {
        vm.prank(admin);
        vm.expectRevert("Gas limit too low");
        messenger.setDefaultGasLimit(49_999); // below MIN_GAS_LIMIT (50_000)
    }

    function test_SetDefaultGasLimit_AcceptsMinimum() public {
        vm.prank(admin);
        messenger.setDefaultGasLimit(50_000);
        assertEq(messenger.defaultGasLimit(), 50_000);
    }

    // =============================================================
    //              lzReceive — ADDITIONAL CASES
    // =============================================================

    function test_LzReceive_EmptySourceChainFromMissingEidMapping() public {
        // Set peer but NOT the eidToChain reverse mapping for a new EID
        uint32 newEid = 55555;
        bytes32 newPeer = bytes32(uint256(0xCAFE));

        vm.prank(admin);
        messenger.setPeer(newEid, newPeer);
        // intentionally NOT calling setChainToEid

        MockBridge mockBridge = new MockBridge();
        vm.prank(admin);
        messenger.setBridge(address(mockBridge));

        bytes memory payload = abi.encode("test");
        Origin memory origin = Origin({srcEid: newEid, sender: newPeer, nonce: 1});

        // lzReceive succeeds (peer matches), but bridge receives empty sourceChain
        vm.prank(address(lzEndpoint));
        messenger.lzReceive(origin, bytes32(0), payload, address(0), "");

        assertTrue(mockBridge.receiveCalled());
        assertEq(mockBridge.lastSourceChain(), ""); // empty — bridge would reject this
    }

    function test_LzReceive_SourceAddressIsHexEncodedPeer() public {
        MockBridge mockBridge = new MockBridge();
        vm.prank(admin);
        messenger.setBridge(address(mockBridge));

        bytes memory payload = abi.encode("test");
        Origin memory origin = Origin({srcEid: STELLAR_EID, sender: STELLAR_PEER, nonce: 1});

        vm.prank(address(lzEndpoint));
        messenger.lzReceive(origin, bytes32(0), payload, address(0), "");

        // sourceAddress should be the hex-encoded STELLAR_PEER
        string memory expectedHex = _bytes32ToHexString(STELLAR_PEER);
        assertEq(mockBridge.lastSourceAddress(), expectedHex);
    }

    function test_LzReceive_SourceChainFromEidMapping() public {
        MockBridge mockBridge = new MockBridge();
        vm.prank(admin);
        messenger.setBridge(address(mockBridge));

        bytes memory payload = abi.encode("test");
        Origin memory origin = Origin({srcEid: STELLAR_EID, sender: STELLAR_PEER, nonce: 1});

        vm.prank(address(lzEndpoint));
        messenger.lzReceive(origin, bytes32(0), payload, address(0), "");

        assertEq(mockBridge.lastSourceChain(), destinationChain);
    }

    function test_LzReceive_AnyoneCannotCall() public {
        bytes memory payload = abi.encode("test");
        Origin memory origin = Origin({srcEid: STELLAR_EID, sender: STELLAR_PEER, nonce: 1});

        // Not the endpoint
        vm.prank(bridge);
        vm.expectRevert(LayerZeroMessenger.OnlyEndpoint.selector);
        messenger.lzReceive(origin, bytes32(0), payload, address(0), "");

        vm.prank(admin);
        vm.expectRevert(LayerZeroMessenger.OnlyEndpoint.selector);
        messenger.lzReceive(origin, bytes32(0), payload, address(0), "");
    }

    /// @dev Helper to replicate _bytes32ToHexString for assertions
    function _bytes32ToHexString(bytes32 _value) internal pure returns (string memory) {
        bytes memory alphabet = "0123456789abcdef";
        bytes memory str = new bytes(66);
        str[0] = "0";
        str[1] = "x";
        for (uint256 i = 0; i < 32; i++) {
            str[2 + i * 2] = alphabet[uint8(_value[i] >> 4)];
            str[3 + i * 2] = alphabet[uint8(_value[i] & 0x0f)];
        }
        return string(str);
    }

    // =============================================================
    //                        FUZZ TESTS
    // =============================================================

    function testFuzz_SendMessage(uint256 gasAmount, bytes memory payload) public {
        gasAmount = bound(gasAmount, 0, 10 ether);
        vm.assume(payload.length > 0 && payload.length < 10000);

        vm.deal(bridge, gasAmount + 1 ether);
        vm.prank(bridge);
        bytes32 messageId = messenger.sendMessage{value: gasAmount}(destinationChain, destinationAddress, payload, bridge);

        assertTrue(messageId != bytes32(0));
        assertEq(lzEndpoint.getSendsCount(), 1);
    }
}

// Helper contract for testing lzReceive forwarding
contract MockBridge {
    bool public receiveCalled;
    string public lastSourceChain;
    string public lastSourceAddress;
    bytes public lastPayload;

    function receiveMessage(string calldata sourceChain, string calldata sourceAddress, bytes calldata payload)
        external
    {
        receiveCalled = true;
        lastSourceChain = sourceChain;
        lastSourceAddress = sourceAddress;
        lastPayload = payload;
    }
}
