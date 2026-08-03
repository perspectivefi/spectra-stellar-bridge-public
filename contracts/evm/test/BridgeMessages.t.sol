// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {Test} from "forge-std/Test.sol";
import {BridgeMessages} from "src/libraries/BridgeMessages.sol";

/// @dev Wrapper to expose internal library functions for testing.
/// decodeStellarPtToEvm requires calldata, so we use `this.` external calls.
contract BridgeMessagesHarness {
    function encodeBridgeToStellar(
        BridgeMessages.BridgeToStellarMsg memory msg_
    ) external pure returns (bytes memory) {
        return BridgeMessages.encodeBridgeToStellar(msg_);
    }

    /// @dev Manual partial decode to avoid stack-too-deep in decodeBridgeToStellar (9 fields)
    function decodeBridgeToStellar_part1(
        bytes memory data
    ) external pure returns (uint8 msgType, address ptAddress, uint256 amount, uint32 sourceChainId) {
        (msgType, ptAddress, amount, sourceChainId,,,,, ) =
            abi.decode(data, (uint8, address, uint256, uint32, string, uint256, address, uint8, string));
    }

    function decodeBridgeToStellar_part2(
        bytes memory data
    ) external pure returns (string memory stellarRecipient, uint256 maturity, address underlying) {
        (,,,, stellarRecipient, maturity, underlying,, ) =
            abi.decode(data, (uint8, address, uint256, uint32, string, uint256, address, uint8, string));
    }

    function decodeBridgeToStellar_part3(
        bytes memory data
    ) external pure returns (uint8 decimals, string memory ptSymbol) {
        (,,,,,,, decimals, ptSymbol) =
            abi.decode(data, (uint8, address, uint256, uint32, string, uint256, address, uint8, string));
    }

    function encodeBridgeFromStellar(
        BridgeMessages.BridgeFromStellarMsg memory msg_
    ) external pure returns (bytes memory) {
        return BridgeMessages.encodeBridgeFromStellar(msg_);
    }

    function decodeBridgeFromStellar(
        bytes memory data
    ) external pure returns (BridgeMessages.BridgeFromStellarMsg memory) {
        return BridgeMessages.decodeBridgeFromStellar(data);
    }

    function decodeStellarPtToEvm(
        bytes calldata data
    ) external pure returns (BridgeMessages.StellarPtToEvmMsg memory) {
        return BridgeMessages.decodeStellarPtToEvm(data);
    }

    function encodeStellarPtFromEvm(
        BridgeMessages.StellarPtFromEvmMsg memory msg_
    ) external pure returns (bytes memory) {
        return BridgeMessages.encodeStellarPtFromEvm(msg_);
    }

    function getMessageType(bytes memory data) external pure returns (uint8) {
        return BridgeMessages.getMessageType(data);
    }
}

contract BridgeMessagesTest is Test {
    BridgeMessagesHarness harness;

    function setUp() public {
        harness = new BridgeMessagesHarness();
    }

    // =========================================================================
    //                     Type 1: BridgeToStellar round-trip
    // =========================================================================

    function test_BridgeToStellar_RoundTrip() public view {
        BridgeMessages.BridgeToStellarMsg memory original = BridgeMessages.BridgeToStellarMsg({
            msgType: 1,
            ptAddress: address(0xABCD),
            amount: 1000e18,
            sourceChainId: 11155111,
            stellarRecipient: "GBZH7E6KPSJGPQ6NNWLKP5HOQBINQFHZQJDPAZV2HGFMHQWQ7CPOZRV",
            maturity: 1700000000,
            underlying: address(0x1234),
            decimals: 18,
            ptSymbol: "PT-stETH-2024"
        });

        bytes memory encoded = harness.encodeBridgeToStellar(original);

        (uint8 msgType, address ptAddr, uint256 amount, uint32 chainId) =
            harness.decodeBridgeToStellar_part1(encoded);
        (string memory recipient, uint256 maturity, address underlying_) =
            harness.decodeBridgeToStellar_part2(encoded);
        (uint8 decimals, string memory symbol) =
            harness.decodeBridgeToStellar_part3(encoded);

        assertEq(msgType, original.msgType);
        assertEq(ptAddr, original.ptAddress);
        assertEq(amount, original.amount);
        assertEq(chainId, original.sourceChainId);
        assertEq(recipient, original.stellarRecipient);
        assertEq(maturity, original.maturity);
        assertEq(underlying_, original.underlying);
        assertEq(decimals, original.decimals);
        assertEq(symbol, original.ptSymbol);
    }

    function test_BridgeToStellar_ZeroAmount() public view {
        BridgeMessages.BridgeToStellarMsg memory original = BridgeMessages.BridgeToStellarMsg({
            msgType: 1,
            ptAddress: address(0x1),
            amount: 0,
            sourceChainId: 1,
            stellarRecipient: "GABC",
            maturity: 0,
            underlying: address(0),
            decimals: 0,
            ptSymbol: ""
        });

        bytes memory encoded = harness.encodeBridgeToStellar(original);

        (, , uint256 amount, ) = harness.decodeBridgeToStellar_part1(encoded);
        (uint8 decimals, string memory symbol) = harness.decodeBridgeToStellar_part3(encoded);

        assertEq(amount, 0);
        assertEq(decimals, 0);
        assertEq(symbol, "");
    }

    function test_BridgeToStellar_MaxValues() public view {
        BridgeMessages.BridgeToStellarMsg memory original = BridgeMessages.BridgeToStellarMsg({
            msgType: 1,
            ptAddress: address(type(uint160).max),
            amount: type(uint256).max,
            sourceChainId: type(uint32).max,
            stellarRecipient: "GBZH7E6KPSJGPQ6NNWLKP5HOQBINQFHZQJDPAZV2HGFMHQWQ7CPOZRV",
            maturity: type(uint256).max,
            underlying: address(type(uint160).max),
            decimals: type(uint8).max,
            ptSymbol: "PT-MAX-TEST-SYMBOL-LONG"
        });

        bytes memory encoded = harness.encodeBridgeToStellar(original);

        (, , uint256 amount, uint32 chainId) = harness.decodeBridgeToStellar_part1(encoded);
        (uint8 decimals, ) = harness.decodeBridgeToStellar_part3(encoded);

        assertEq(amount, type(uint256).max);
        assertEq(chainId, type(uint32).max);
        assertEq(decimals, type(uint8).max);
    }

    // =========================================================================
    //                     Type 2: BridgeFromStellar round-trip
    // =========================================================================

    function test_BridgeFromStellar_RoundTrip() public view {
        BridgeMessages.BridgeFromStellarMsg memory original = BridgeMessages.BridgeFromStellarMsg({
            msgType: 2,
            ptAddress: address(0xDEAD),
            amount: 500e18,
            evmRecipient: address(0xBEEF),
            stellarTxHash: bytes32(uint256(0x123456))
        });

        bytes memory encoded = harness.encodeBridgeFromStellar(original);
        BridgeMessages.BridgeFromStellarMsg memory decoded = harness.decodeBridgeFromStellar(encoded);

        assertEq(decoded.msgType, original.msgType);
        assertEq(decoded.ptAddress, original.ptAddress);
        assertEq(decoded.amount, original.amount);
        assertEq(decoded.evmRecipient, original.evmRecipient);
        assertEq(decoded.stellarTxHash, original.stellarTxHash);
    }

    function test_BridgeFromStellar_ZeroHash() public view {
        BridgeMessages.BridgeFromStellarMsg memory original = BridgeMessages.BridgeFromStellarMsg({
            msgType: 2,
            ptAddress: address(0x1),
            amount: 1,
            evmRecipient: address(0x2),
            stellarTxHash: bytes32(0)
        });

        bytes memory encoded = harness.encodeBridgeFromStellar(original);
        BridgeMessages.BridgeFromStellarMsg memory decoded = harness.decodeBridgeFromStellar(encoded);

        assertEq(decoded.stellarTxHash, bytes32(0));
    }

    // =========================================================================
    //                Type 3: StellarPtToEvm (fixed 288-byte decode)
    // =========================================================================

    /// @dev Build a 288-byte payload matching the Stellar encoding format
    function _buildType3Payload(
        uint8 msgType,
        string memory stellarPtAddress,
        uint128 amount,
        address evmRecipient,
        uint64 maturity,
        uint8 decimals,
        bytes32 txHash,
        bytes32 symbol
    ) internal pure returns (bytes memory) {
        bytes memory payload = new bytes(288);

        // Slot 0: msgType at byte 31
        payload[31] = bytes1(msgType);

        // Slot 1-2: strkey (56 bytes starting at byte 32)
        bytes memory strkey = bytes(stellarPtAddress);
        for (uint256 i = 0; i < 56 && i < strkey.length; i++) {
            payload[32 + i] = strkey[i];
        }

        // Slot 3: amount as i128 big-endian at bytes 112..127
        bytes16 amountBytes = bytes16(amount);
        for (uint256 i = 0; i < 16; i++) {
            payload[112 + i] = amountBytes[i];
        }

        // Slot 4: evmRecipient right-aligned at bytes 140..159
        bytes20 recipientBytes = bytes20(evmRecipient);
        for (uint256 i = 0; i < 20; i++) {
            payload[140 + i] = recipientBytes[i];
        }

        // Slot 5: maturity at bytes 184..191
        bytes8 maturityBytes = bytes8(maturity);
        for (uint256 i = 0; i < 8; i++) {
            payload[184 + i] = maturityBytes[i];
        }

        // Slot 6: decimals at byte 223
        payload[223] = bytes1(decimals);

        // Slot 7: tx hash at bytes 224..255
        for (uint256 i = 0; i < 32; i++) {
            payload[224 + i] = txHash[i];
        }

        // Slot 8: symbol at bytes 256..287
        for (uint256 i = 0; i < 32; i++) {
            payload[256 + i] = symbol[i];
        }

        return payload;
    }

    function test_StellarPtToEvm_Decode() public view {
        string memory strkey = "CAXMG3N7E5ELQ7B3Q2REP4ZQUZ4ERZ33OZJN6MO26DFW4LT4OJHC7ZOO";
        bytes32 txHash = keccak256("test-tx");
        bytes32 symbol = bytes32("PT-XLM-2024");

        bytes memory payload = _buildType3Payload(
            3,
            strkey,
            1000e7,  // 7 decimals like Stellar
            address(0xBEEF),
            1700000000,
            7,
            txHash,
            symbol
        );

        BridgeMessages.StellarPtToEvmMsg memory decoded = harness.decodeStellarPtToEvm(payload);

        assertEq(decoded.msgType, 3);
        assertEq(decoded.stellarPtAddress, strkey);
        assertEq(decoded.amount, 1000e7);
        assertEq(decoded.evmRecipient, address(0xBEEF));
        assertEq(decoded.maturity, 1700000000);
        assertEq(decoded.decimals, 7);
        assertEq(decoded.stellarTxHash, txHash);
        assertEq(decoded.ptSymbol, symbol);
    }

    function test_StellarPtToEvm_MaxAmount() public view {
        bytes memory payload = _buildType3Payload(
            3,
            "CAXMG3N7E5ELQ7B3Q2REP4ZQUZ4ERZ33OZJN6MO26DFW4LT4OJHC7ZOO",
            type(uint128).max,
            address(0x1),
            type(uint64).max,
            18,
            bytes32(type(uint256).max),
            bytes32("SYM")
        );

        BridgeMessages.StellarPtToEvmMsg memory decoded = harness.decodeStellarPtToEvm(payload);

        assertEq(decoded.amount, uint256(type(uint128).max));
        assertEq(decoded.maturity, type(uint64).max);
    }

    function test_StellarPtToEvm_ZeroAmount() public view {
        bytes memory payload = _buildType3Payload(
            3,
            "CAXMG3N7E5ELQ7B3Q2REP4ZQUZ4ERZ33OZJN6MO26DFW4LT4OJHC7ZOO",
            0,
            address(0x1),
            0,
            0,
            bytes32(0),
            bytes32(0)
        );

        BridgeMessages.StellarPtToEvmMsg memory decoded = harness.decodeStellarPtToEvm(payload);

        assertEq(decoded.amount, 0);
        assertEq(decoded.maturity, 0);
        assertEq(decoded.decimals, 0);
    }

    function test_StellarPtToEvm_RevertsOnShortPayload() public {
        bytes memory shortPayload = new bytes(287);
        vm.expectRevert("Invalid payload length");
        harness.decodeStellarPtToEvm(shortPayload);
    }

    function test_StellarPtToEvm_AcceptsOversizedPayload() public view {
        bytes memory payload = _buildType3Payload(
            3,
            "CAXMG3N7E5ELQ7B3Q2REP4ZQUZ4ERZ33OZJN6MO26DFW4LT4OJHC7ZOO",
            100,
            address(0x1),
            1000,
            7,
            bytes32(uint256(1)),
            bytes32("SYM")
        );

        // Append extra bytes — should still decode fine (>= 288)
        bytes memory oversized = abi.encodePacked(payload, bytes32(0));
        BridgeMessages.StellarPtToEvmMsg memory decoded = harness.decodeStellarPtToEvm(oversized);
        assertEq(decoded.amount, 100);
    }

    // =========================================================================
    //                    Type 4: StellarPtFromEvm encode
    // =========================================================================

    function test_StellarPtFromEvm_Encode() public view {
        BridgeMessages.StellarPtFromEvmMsg memory original = BridgeMessages.StellarPtFromEvmMsg({
            msgType: 4,
            amount: 500e7,
            stellarPtAddress: "CAXMG3N7E5ELQ7B3Q2REP4ZQUZ4ERZ33OZJN6MO26DFW4LT4OJHC7ZOO",
            stellarRecipient: "GBZH7E6KPSJGPQ6NNWLKP5HOQBINQFHZQJDPAZV2HGFMHQWQ7CPOZRV"
        });

        bytes memory encoded = harness.encodeStellarPtFromEvm(original);

        // Decode manually to verify
        (uint8 msgType, uint256 amount, string memory ptAddr, string memory recipient) =
            abi.decode(encoded, (uint8, uint256, string, string));

        assertEq(msgType, 4);
        assertEq(amount, 500e7);
        assertEq(ptAddr, original.stellarPtAddress);
        assertEq(recipient, original.stellarRecipient);
    }

    function test_StellarPtFromEvm_EmptyStrings() public view {
        BridgeMessages.StellarPtFromEvmMsg memory original = BridgeMessages.StellarPtFromEvmMsg({
            msgType: 4,
            amount: 1,
            stellarPtAddress: "",
            stellarRecipient: ""
        });

        bytes memory encoded = harness.encodeStellarPtFromEvm(original);
        (,, string memory ptAddr, string memory recipient) =
            abi.decode(encoded, (uint8, uint256, string, string));

        assertEq(ptAddr, "");
        assertEq(recipient, "");
    }

    // =========================================================================
    //                         getMessageType
    // =========================================================================

    function test_GetMessageType_AllTypes() public view {
        for (uint8 i = 1; i <= 4; i++) {
            bytes memory data = abi.encode(i);
            assertEq(harness.getMessageType(data), i);
        }
    }

    function test_GetMessageType_FromRealPayload() public view {
        BridgeMessages.BridgeToStellarMsg memory msg1 = BridgeMessages.BridgeToStellarMsg({
            msgType: 1,
            ptAddress: address(0x1),
            amount: 100,
            sourceChainId: 1,
            stellarRecipient: "GABC",
            maturity: 1000,
            underlying: address(0x2),
            decimals: 18,
            ptSymbol: "PT"
        });
        bytes memory encoded1 = harness.encodeBridgeToStellar(msg1);
        assertEq(harness.getMessageType(encoded1), 1);

        BridgeMessages.BridgeFromStellarMsg memory msg2 = BridgeMessages.BridgeFromStellarMsg({
            msgType: 2,
            ptAddress: address(0x1),
            amount: 100,
            evmRecipient: address(0x2),
            stellarTxHash: bytes32(uint256(1))
        });
        bytes memory encoded2 = harness.encodeBridgeFromStellar(msg2);
        assertEq(harness.getMessageType(encoded2), 2);
    }

    // =========================================================================
    //                         Fuzz tests
    // =========================================================================

    function testFuzz_BridgeToStellar_RoundTrip_Part1(
        address ptAddr,
        uint256 amount,
        uint32 chainId
    ) public view {
        BridgeMessages.BridgeToStellarMsg memory original = BridgeMessages.BridgeToStellarMsg({
            msgType: 1,
            ptAddress: ptAddr,
            amount: amount,
            sourceChainId: chainId,
            stellarRecipient: "GBZH",
            maturity: 1000,
            underlying: address(0x1),
            decimals: 18,
            ptSymbol: "PT"
        });

        bytes memory encoded = harness.encodeBridgeToStellar(original);
        (uint8 msgType, address decodedPt, uint256 decodedAmt, uint32 decodedChain) =
            harness.decodeBridgeToStellar_part1(encoded);

        assertEq(msgType, 1);
        assertEq(decodedPt, ptAddr);
        assertEq(decodedAmt, amount);
        assertEq(decodedChain, chainId);
    }

    function testFuzz_BridgeToStellar_RoundTrip_Part2(
        uint256 maturity,
        address underlying_,
        uint8 decimals
    ) public view {
        BridgeMessages.BridgeToStellarMsg memory original = BridgeMessages.BridgeToStellarMsg({
            msgType: 1,
            ptAddress: address(0x1),
            amount: 100,
            sourceChainId: 1,
            stellarRecipient: "GBZH",
            maturity: maturity,
            underlying: underlying_,
            decimals: decimals,
            ptSymbol: "PT"
        });

        bytes memory encoded = harness.encodeBridgeToStellar(original);
        (, uint256 decodedMat, address decodedUnderlying) =
            harness.decodeBridgeToStellar_part2(encoded);
        (uint8 decodedDec, ) = harness.decodeBridgeToStellar_part3(encoded);

        assertEq(decodedMat, maturity);
        assertEq(decodedUnderlying, underlying_);
        assertEq(decodedDec, decimals);
    }

    function testFuzz_BridgeFromStellar_RoundTrip(
        address ptAddr,
        uint256 amount,
        address recipient,
        bytes32 txHash
    ) public view {
        BridgeMessages.BridgeFromStellarMsg memory original = BridgeMessages.BridgeFromStellarMsg({
            msgType: 2,
            ptAddress: ptAddr,
            amount: amount,
            evmRecipient: recipient,
            stellarTxHash: txHash
        });

        bytes memory encoded = harness.encodeBridgeFromStellar(original);
        BridgeMessages.BridgeFromStellarMsg memory decoded = harness.decodeBridgeFromStellar(encoded);

        assertEq(decoded.ptAddress, ptAddr);
        assertEq(decoded.amount, amount);
        assertEq(decoded.evmRecipient, recipient);
        assertEq(decoded.stellarTxHash, txHash);
    }

    function testFuzz_StellarPtToEvm_Decode(
        uint128 amount,
        address recipient,
        uint64 maturity,
        uint8 decimals,
        bytes32 txHash,
        bytes32 symbol
    ) public view {
        bytes memory payload = _buildType3Payload(
            3,
            "CAXMG3N7E5ELQ7B3Q2REP4ZQUZ4ERZ33OZJN6MO26DFW4LT4OJHC7ZOO",
            amount,
            recipient,
            maturity,
            decimals,
            txHash,
            symbol
        );

        BridgeMessages.StellarPtToEvmMsg memory decoded = harness.decodeStellarPtToEvm(payload);

        assertEq(decoded.amount, uint256(amount));
        assertEq(decoded.evmRecipient, recipient);
        assertEq(decoded.maturity, maturity);
        assertEq(decoded.decimals, decimals);
        assertEq(decoded.stellarTxHash, txHash);
        assertEq(decoded.ptSymbol, symbol);
    }
}
