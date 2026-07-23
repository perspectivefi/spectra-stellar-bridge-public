// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {IBridgeMessenger} from "../interfaces/IBridgeMessenger.sol";
import {IPTBridge} from "../interfaces/IPTBridge.sol";
import {ILayerZeroEndpointV2, MessagingParams, MessagingReceipt, MessagingFee, Origin} from
    "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {ILayerZeroReceiver} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroReceiver.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {AccessManagedUpgradeable} from "@openzeppelin/contracts-upgradeable/access/manager/AccessManagedUpgradeable.sol";

/**
 * @title LayerZeroMessenger
 * @author Spectra Finance
 * @notice LayerZero V2 implementation of the bridge messenger interface
 * @dev Uses Transparent proxy pattern and AccessManager for permissions.
 *
 * @custom:security-contact security@spectra.finance
 */
contract LayerZeroMessenger is IBridgeMessenger, ILayerZeroReceiver, Initializable, AccessManagedUpgradeable {
    // =============================================================
    //                           STORAGE
    // =============================================================

    ILayerZeroEndpointV2 public endpoint;
    address public bridge;

    mapping(uint32 => bytes32) public peers;
    mapping(string => uint32) public chainToEid;
    mapping(uint32 => string) public eidToChain;

    uint128 public defaultGasLimit;
    uint128 public constant DEFAULT_GAS_LIMIT = 200_000;

    // =============================================================
    //                    LZ OPTIONS CONSTANTS
    // =============================================================

    uint16 private constant OPTIONS_TYPE_3 = 3;
    uint8 private constant EXECUTOR_WORKER_ID = 1;
    uint8 private constant OPTION_TYPE_LZRECEIVE = 1;

    // =============================================================
    //                           ERRORS
    // =============================================================

    error OnlyBridge();
    error OnlyEndpoint();
    error UntrustedPeer();
    error ChainNotSupported();
    error NoPeerSet();
    error BridgeNotSet();

    // =============================================================
    //                           EVENTS
    // =============================================================

    event BridgeUpdated(address indexed oldBridge, address indexed newBridge);
    event PeerSet(uint32 indexed eid, bytes32 peer);
    event ChainToEidSet(string indexed chainName, uint32 eid);
    event DefaultGasLimitUpdated(uint128 oldLimit, uint128 newLimit);

    // =============================================================
    //                         MODIFIERS
    // =============================================================

    modifier onlyBridge() {
        if (msg.sender != bridge) revert OnlyBridge();
        _;
    }

    // =============================================================
    //                       INITIALIZATION
    // =============================================================

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @notice Initializes the LayerZeroMessenger contract
     * @param endpoint_ The LayerZero Endpoint V2 contract address
     * @param authority_ The AccessManager contract address
     */
    function initialize(address endpoint_, address authority_) external initializer {
        __AccessManaged_init(authority_);

        endpoint = ILayerZeroEndpointV2(endpoint_);
        defaultGasLimit = DEFAULT_GAS_LIMIT;

        ILayerZeroEndpointV2(endpoint_).setDelegate(msg.sender);
    }

    // =============================================================
    //                      ADMIN FUNCTIONS
    // =============================================================

    function setBridge(address bridge_) external restricted {
        emit BridgeUpdated(bridge, bridge_);
        bridge = bridge_;
    }

    function setPeer(uint32 eid, bytes32 peer) external restricted {
        peers[eid] = peer;
        emit PeerSet(eid, peer);
    }

    function setChainToEid(string calldata chainName, uint32 eid) external restricted {
        chainToEid[chainName] = eid;
        eidToChain[eid] = chainName;
        emit ChainToEidSet(chainName, eid);
    }

    uint128 public constant MIN_GAS_LIMIT = 50_000;

    function setDefaultGasLimit(uint128 gasLimit) external restricted {
        require(gasLimit >= MIN_GAS_LIMIT, "Gas limit too low");
        emit DefaultGasLimitUpdated(defaultGasLimit, gasLimit);
        defaultGasLimit = gasLimit;
    }

    // =============================================================
    //                    MESSAGING FUNCTIONS
    // =============================================================

    /// @inheritdoc IBridgeMessenger
    function sendMessage(
        string calldata destinationChain,
        string calldata /*destinationAddress*/,
        bytes calldata payload,
        address refundAddress
    ) external payable onlyBridge returns (bytes32 messageId) {
        uint32 dstEid = chainToEid[destinationChain];
        if (dstEid == 0) revert ChainNotSupported();

        bytes32 peer = peers[dstEid];
        if (peer == bytes32(0)) revert NoPeerSet();

        bytes memory options = abi.encodePacked(
            OPTIONS_TYPE_3,
            EXECUTOR_WORKER_ID,
            uint16(17),
            OPTION_TYPE_LZRECEIVE,
            defaultGasLimit
        );

        MessagingParams memory params = MessagingParams({
            dstEid: dstEid,
            receiver: peer,
            message: payload,
            options: options,
            payInLzToken: false
        });

        MessagingReceipt memory receipt = endpoint.send{value: msg.value}(params, refundAddress);
        messageId = receipt.guid;


    }

    /// @inheritdoc IBridgeMessenger
    function estimateGasCost(
        string calldata destinationChain,
        string calldata, /* destinationAddress */
        bytes calldata payload
    ) external view returns (uint256) {
        uint32 dstEid = chainToEid[destinationChain];
        if (dstEid == 0) return 0;

        bytes32 peer = peers[dstEid];
        if (peer == bytes32(0)) return 0;

        bytes memory options = abi.encodePacked(
            OPTIONS_TYPE_3,
            EXECUTOR_WORKER_ID,
            uint16(17),
            OPTION_TYPE_LZRECEIVE,
            defaultGasLimit
        );

        MessagingParams memory params = MessagingParams({
            dstEid: dstEid,
            receiver: peer,
            message: payload,
            options: options,
            payInLzToken: false
        });

        MessagingFee memory fee = endpoint.quote(params, address(this));
        return fee.nativeFee;
    }

    /// @inheritdoc IBridgeMessenger
    function protocolName() external pure returns (string memory) {
        return "LayerZero";
    }

    // =============================================================
    //                    RECEIVE FUNCTIONS
    // =============================================================

    function lzReceive(
        Origin calldata _origin,
        bytes32 /*_guid*/,
        bytes calldata _message,
        address, /* _executor */
        bytes calldata /* _extraData */
    ) external payable {
        if (msg.sender != address(endpoint)) revert OnlyEndpoint();

        bytes32 peer = peers[_origin.srcEid];
        if (peer == bytes32(0) || peer != _origin.sender) revert UntrustedPeer();

        if (bridge == address(0)) revert BridgeNotSet();

        string memory sourceChain = eidToChain[_origin.srcEid];
        string memory sourceAddress = _bytes32ToHexString(_origin.sender);


        IPTBridge(bridge).receiveMessage(sourceChain, sourceAddress, _message);
    }

    /// @dev Matches the canonical LayerZero OAppReceiver: a path may only be
    ///      initialised when the configured peer matches the message sender.
    ///      `lzReceive` enforces the same check at runtime; aligning here keeps
    ///      OApp behaviour consistent with tooling and indexer expectations.
    function allowInitializePath(Origin calldata _origin) external view returns (bool) {
        bytes32 peer = peers[_origin.srcEid];
        return peer != bytes32(0) && peer == _origin.sender;
    }

    function nextNonce(uint32, /* _eid */ bytes32 /* _sender */ ) external pure returns (uint64) {
        return 0;
    }

    // =============================================================
    //                       INTERNAL HELPERS
    // =============================================================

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
}
