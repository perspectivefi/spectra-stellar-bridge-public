# Spectra PT Bridge Architecture

## Overview

The Spectra PT Bridge enables cross-chain transfer of Spectra Principal Tokens (PTs) between EVM chains and Stellar. The bridge uses a lock-and-mint mechanism with Axelar as the cross-chain messaging layer.

## System Components

```
┌─────────────────────────────────────────────────────────────────────┐
│                          EVM Chain(s)                               │
├─────────────────────────────────────────────────────────────────────┤
│                                                                     │
│  ┌──────────────┐     ┌───────────────────┐     ┌───────────────┐  │
│  │ Principal    │────▶│    PTBridge       │────▶│ Axelar        │  │
│  │ Token (PT)   │     │ (Lock/Unlock)     │     │ Messenger     │  │
│  └──────────────┘     └───────────────────┘     └───────┬───────┘  │
│                                                         │          │
└─────────────────────────────────────────────────────────┼──────────┘
                                                          │
                                          Axelar GMP      │
                                                          │
┌─────────────────────────────────────────────────────────┼──────────┐
│                          Stellar                        ▼          │
├─────────────────────────────────────────────────────────────────────┤
│                                                                     │
│  ┌───────────────┐     ┌───────────────────┐     ┌──────────────┐  │
│  │ Axelar        │────▶│    PtBridge       │────▶│  Wrapped PT  │  │
│  │ Gateway       │     │ (Mint/Burn)       │     │  (OZ fungible)│  │
│  └───────────────┘     └───────────────────┘     └──────────────┘  │
│                                                                     │
└─────────────────────────────────────────────────────────────────────┘
```

## Contract Descriptions

### EVM Contracts

#### PTBridge.sol
The main bridge contract on EVM chains. Responsibilities:
- **Lock PTs**: When bridging to Stellar, locks PT tokens in the contract
- **Unlock PTs**: When bridging back from Stellar, unlocks and returns PT tokens
- **Message Handling**: Encodes/decodes cross-chain messages
- **Security**: Pausable, reentrancy protection, trusted remote validation

#### AxelarMessenger.sol
Adapter for Axelar's General Message Passing. Implements `IBridgeMessenger` interface:
- Sends cross-chain messages via Axelar Gateway
- Handles gas payments via Axelar Gas Service
- Receives and forwards incoming messages to the bridge

#### IBridgeMessenger.sol
Abstract interface for cross-chain messaging. Allows swapping Axelar for LayerZero or other protocols without changing bridge logic.

### Stellar Contracts (Soroban)

#### pt-bridge
Main bridge contract on Stellar:
- **Mint Wrapped PTs**: When receiving from EVM, mints wrapped PT tokens
- **Burn Wrapped PTs**: When bridging back to EVM, burns wrapped PTs
- **Message Handling**: Processes Axelar GMP messages
- **Security**: Pausable, trusted remote validation, replay protection

#### wrapped-pt
SEP-41 compliant token representing bridged PTs on Stellar (OZ fungible):
- Standard token functionality (transfer, approve, etc.)
- Mint/burn controlled by bridge contract
- Stores origin chain ID, origin address, and maturity
- Deployed via `deploy_v2` with constructor args (no separate initialize call)

## Bridge Flow

### EVM → Stellar (Lock & Mint)

1. User approves PTBridge to spend their PT tokens
2. User calls `bridgeToStellar(pt, amount, stellarRecipient)`
3. PTBridge:
   - Transfers PT from user to bridge (locks)
   - Encodes bridge message with PT info
   - Sends message via AxelarMessenger
4. Axelar relays message to Stellar
5. Stellar PtBridge receives message:
   - Validates source and message integrity
   - Deploys wrapped PT if first time (via forward mapping `WrappedPt(origin_key)`)
   - Mints wrapped PT to recipient

### Stellar → EVM (Burn & Unlock)

1. User approves Stellar bridge to burn their wrapped PT
2. User calls `bridge_back_to_evm(wrapped_pt, amount, target_chain, evm_recipient)`
3. Stellar PtBridge:
   - Validates wrapped PT via forward mapping (`WrappedPt(origin_key) == wrapped_pt`)
   - Burns wrapped PT from user
   - Encodes unlock message with verified origin address
   - Sends message via Axelar Gateway
4. Axelar relays message to target EVM chain
5. EVM PTBridge receives message:
   - Validates source and message integrity
   - Unlocks and transfers PT to recipient

## Message Format

### Bridge to Stellar Message
```solidity
struct BridgeToStellarMsg {
    uint8 msgType;           // 1 = bridge to stellar
    address ptAddress;       // Original PT address
    uint256 amount;          // Amount to bridge
    uint32 sourceChainId;    // Source EVM chain ID
    string stellarRecipient; // Stellar address
    uint256 maturity;        // PT maturity timestamp
    address underlying;      // Underlying asset address
    string ptSymbol;         // PT symbol
}
```

### Bridge from Stellar Message
```solidity
struct BridgeFromStellarMsg {
    uint8 msgType;           // 2 = bridge from stellar
    address ptAddress;       // Original PT address on EVM
    uint256 amount;          // Amount to unlock
    uint32 targetChainId;    // Target EVM chain ID
    address evmRecipient;    // EVM recipient address
    bytes32 stellarTxHash;   // Stellar transaction reference
}
```

## Security Considerations

### Trust Assumptions
- Axelar network validators are honest (multi-party consensus)
- Admin keys are securely managed
- Smart contracts are correctly implemented

### Security Features
- **Trusted Remotes**: Only accept messages from verified bridge addresses
- **Replay Protection**: Message IDs prevent double-processing
- **Pausability**: Emergency pause functionality on both sides
- **Reentrancy Guards**: Protection against reentrancy attacks
- **Access Control**: Admin-only configuration functions
- **Per-PT Rate Limiting**: Volume limits enforced per-PT only (no global limit).
  Unset = unlimited (`i128::MAX`), `0` = block the PT, `v > 0` = enforce at `v`.
  Symmetric with EVM where `rateLimitPerWindow[pt] == 0` means no limit.
- **Slippage Protection**: Callers set `min_amount_out` on bridge entry points to
  guard against fee changes between submission and execution. The bridge reverts
  with `MinAmountOutNotMet` if the net amount after fees falls below the floor.

### Attack Vectors Mitigated
- **Fake Messages**: Validated via Axelar gateway
- **Replay Attacks**: Unique message IDs tracked
- **Cross-chain PT address collision**: `bridge_back_to_evm` only sends a wrapped
  PT back to its origin chain (`TargetChainMismatch` otherwise). The unlock message
  names the PT by address, and that address can hold another PT on another chain.
- **Reentrancy**: Guard modifiers on state-changing functions
- **Overflow**: Solidity 0.8+ native checks / Rust safe math

## Modularity for LayerZero Migration

The `IBridgeMessenger` interface allows swapping Axelar for LayerZero:

1. Implement `LayerZeroMessenger` contract with same interface
2. Deploy new messenger
3. Call `bridge.setMessenger(newMessenger)`
4. No changes needed to PTBridge logic

```solidity
interface IBridgeMessenger {
    function sendMessage(
        string calldata destinationChain,
        string calldata destinationAddress,
        bytes calldata payload
    ) external payable returns (bytes32 messageId);

    function estimateGasCost(...) external view returns (uint256);
    function protocolName() external pure returns (string memory);
}
```

## Deployment Addresses

### Stellar Testnet (stellar-2026-q1-2)
| Contract | Address |
|----------|---------|
| Axelar Gateway | `CCSNWHMQSPTW4PS7L32OIMH7Z6NFNCKYZKNFSWRSYX7MK64KHBDZDT5I` |
| Axelar Gas Service | `CAZUKAFB5XHZKFZR7B5HIKB6BBMYSZIV3V2VWFTQWKYEMONWK2ZLTZCT` |
| Gas Token | `CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC` |

### EVM Testnets
See deployment script for Axelar gateway addresses per chain.
