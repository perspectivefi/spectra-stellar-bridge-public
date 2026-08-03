// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

/**
 * @title MockAxelarGateway
 * @notice Mock Axelar Gateway for testing
 */
contract MockAxelarGateway {
    struct ContractCallData {
        string destinationChain;
        string destinationAddress;
        bytes payload;
    }

    ContractCallData[] public calls;
    mapping(bytes32 => bool) public approvedCalls;

    event ContractCall(
        address indexed sender,
        string destinationChain,
        string destinationContractAddress,
        bytes32 indexed payloadHash,
        bytes payload
    );

    function callContract(
        string calldata destinationChain,
        string calldata destinationContractAddress,
        bytes calldata payload
    ) external {
        calls.push(ContractCallData({
            destinationChain: destinationChain,
            destinationAddress: destinationContractAddress,
            payload: payload
        }));

        emit ContractCall(
            msg.sender,
            destinationChain,
            destinationContractAddress,
            keccak256(payload),
            payload
        );
    }

    function validateContractCall(
        bytes32 commandId,
        string calldata sourceChain,
        string calldata sourceAddress,
        bytes32 payloadHash
    ) external returns (bool) {
        bytes32 key = keccak256(abi.encode(commandId, sourceChain, sourceAddress, payloadHash));
        bool approved = approvedCalls[key];
        if (approved) {
            approvedCalls[key] = false;
        }
        return approved;
    }

    // Test helper functions

    function approveContractCall(
        bytes32 commandId,
        string calldata sourceChain,
        string calldata sourceAddress,
        bytes32 payloadHash
    ) external {
        bytes32 key = keccak256(abi.encode(commandId, sourceChain, sourceAddress, payloadHash));
        approvedCalls[key] = true;
    }

    function getCallsCount() external view returns (uint256) {
        return calls.length;
    }

    function getCall(uint256 index) external view returns (ContractCallData memory) {
        return calls[index];
    }

    function clearCalls() external {
        delete calls;
    }
}
