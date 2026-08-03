// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {
    MessagingParams,
    MessagingReceipt,
    MessagingFee
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

/**
 * @title MockLayerZeroEndpoint
 * @notice Mock implementation of ILayerZeroEndpointV2 for testing
 * @dev Only implements the methods needed by LayerZeroMessenger
 */
contract MockLayerZeroEndpoint {
    // =============================================================
    //                        TRACKING
    // =============================================================

    struct SendData {
        MessagingParams params;
        address refundAddress;
        uint256 value;
    }

    SendData[] private _sends;
    uint64 private _nonce;
    uint256 public quotedNativeFee;
    address public delegate;

    // =============================================================
    //                     CONFIGURATION
    // =============================================================

    constructor() {
        quotedNativeFee = 0.01 ether;
    }

    function setQuotedNativeFee(uint256 fee) external {
        quotedNativeFee = fee;
    }

    // =============================================================
    //                    ENDPOINT FUNCTIONS
    // =============================================================

    function send(
        MessagingParams calldata _params,
        address _refundAddress
    ) external payable returns (MessagingReceipt memory) {
        _nonce++;

        _sends.push();
        SendData storage data = _sends[_sends.length - 1];
        data.params.dstEid = _params.dstEid;
        data.params.receiver = _params.receiver;
        data.params.message = _params.message;
        data.params.options = _params.options;
        data.params.payInLzToken = _params.payInLzToken;
        data.refundAddress = _refundAddress;
        data.value = msg.value;

        bytes32 guid = keccak256(abi.encodePacked(block.chainid, address(this), _nonce, block.timestamp));

        return MessagingReceipt({guid: guid, nonce: _nonce, fee: MessagingFee({nativeFee: msg.value, lzTokenFee: 0})});
    }

    function quote(
        MessagingParams calldata, /* _params */
        address /* _sender */
    ) external view returns (MessagingFee memory) {
        return MessagingFee({nativeFee: quotedNativeFee, lzTokenFee: 0});
    }

    function setDelegate(address _delegate) external {
        delegate = _delegate;
    }

    // =============================================================
    //                     TEST HELPERS
    // =============================================================

    function getSendsCount() external view returns (uint256) {
        return _sends.length;
    }

    function getSend(uint256 index) external view returns (SendData memory) {
        return _sends[index];
    }

    function getLastSend() external view returns (SendData memory) {
        require(_sends.length > 0, "No sends");
        return _sends[_sends.length - 1];
    }
}
