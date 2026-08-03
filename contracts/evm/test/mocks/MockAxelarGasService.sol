// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

/**
 * @title MockAxelarGasService
 * @notice Mock Axelar Gas Service for testing
 */
contract MockAxelarGasService {
    struct GasPayment {
        address sender;
        string destinationChain;
        string destinationAddress;
        bytes payload;
        address refundAddress;
        uint256 value;
    }

    GasPayment[] public payments;

    event NativeGasPaidForContractCall(
        address indexed sourceAddress,
        string destinationChain,
        string destinationContractAddress,
        bytes32 indexed payloadHash,
        uint256 gasFeeAmount,
        address refundAddress
    );

    function payNativeGasForContractCall(
        address sender,
        string calldata destinationChain,
        string calldata destinationAddress,
        bytes calldata payload,
        address refundAddress
    ) external payable {
        payments.push(GasPayment({
            sender: sender,
            destinationChain: destinationChain,
            destinationAddress: destinationAddress,
            payload: payload,
            refundAddress: refundAddress,
            value: msg.value
        }));

        emit NativeGasPaidForContractCall(
            sender,
            destinationChain,
            destinationAddress,
            keccak256(payload),
            msg.value,
            refundAddress
        );
    }

    function getPaymentsCount() external view returns (uint256) {
        return payments.length;
    }

    function getPayment(uint256 index) external view returns (GasPayment memory) {
        return payments[index];
    }

    function clearPayments() external {
        delete payments;
    }
}
