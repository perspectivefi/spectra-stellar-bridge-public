# Axelar GMP Integration Guide

This document explains the Axelar General Message Passing (GMP) integration in the Spectra PT Bridge, including how to monitor cross-chain transactions.

## Table of Contents

- [Overview](#overview)
- [GMP Architecture](#gmp-architecture)
- [Message Flow](#message-flow)
  - [EVM to Stellar](#evm-to-stellar)
  - [Stellar to EVM](#stellar-to-evm)
- [Gas Payment](#gas-payment)
- [Monitoring Transactions](#monitoring-transactions)
- [Troubleshooting](#troubleshooting)
- [Security Considerations](#security-considerations)

## Overview

[Axelar](https://axelar.network/) is a cross-chain communication protocol that enables secure message passing between different blockchain networks. The Spectra PT Bridge uses Axelar's General Message Passing (GMP) to relay bridge messages between EVM chains and Stellar.

### Key Components

| Component | Description |
|-----------|-------------|
| **Gateway** | Core Axelar contract that validates and routes messages |
| **Gas Service** | Handles cross-chain gas payments |
| **Relayer Network** | Decentralized network that relays messages |
| **Validators** | Axelar validators that sign and verify messages |

## GMP Architecture

```
EVM Chain                    Axelar Network                 Stellar
+-----------+               +---------------+               +-----------+
| PTBridge  |               |   Validators  |               | PTBridge  |
|     |     |               |   & Relayers  |               |     |     |
|     v     |               |       |       |               |     v     |
| Messenger |--[Gateway]---->      |      <----[Gateway]---| (Direct)  |
|     |     |               |       v       |               |           |
|     v     |               | Message Queue |               |           |
| Gateway   |               |       |       |               |           |
| GasService|               |       v       |               |           |
+-----------+               | Verification  |               +-----------+
                            +---------------+
```

## Message Flow

### EVM to Stellar

1. **User calls `bridgeToStellar()`**
   - PT tokens are locked in PTBridge contract
   - Bridge message is encoded with PT details

2. **PTBridge calls AxelarMessenger**
   - Message is prepared for cross-chain delivery
   - Gas is paid to Axelar Gas Service

3. **AxelarMessenger calls Gateway**
   ```solidity
   // Gas payment
   gasService.payNativeGasForContractCall{value: msg.value}(
       address(this),
       destinationChain,
       destinationAddress,
       payload,
       refundAddress
   );

   // Send message
   gateway.callContract(destinationChain, destinationAddress, payload);
   ```

4. **Axelar Network processes the message**
   - Validators verify the source transaction
   - Message is queued for destination chain
   - Relayers pick up and deliver the message

5. **Stellar receives the message**
   - Axelar Gateway on Stellar validates the message
   - Stellar PTBridge's `execute()` is called
   - Wrapped PT tokens are minted to recipient

### Stellar to EVM

1. **User calls `bridge_back_to_evm()` on Stellar**
   - Wrapped PT tokens are burned
   - Bridge message is encoded

2. **Stellar PTBridge calls Gateway**
   - Message is sent via Axelar Gateway
   - Gas tokens are transferred for relay payment

3. **Axelar Network processes**
   - Same validation and relay process

4. **EVM receives the message**
   - AxelarMessenger's `execute()` is called by Axelar
   - Message is forwarded to PTBridge's `receiveMessage()`
   - PT tokens are unlocked and sent to recipient

### Message Format

```solidity
// EVM to Stellar message
struct BridgeToStellarMsg {
    uint8 msgType;           // 1 = Bridge to Stellar
    address ptAddress;       // Source PT contract address
    uint256 amount;          // Amount to bridge
    uint32 sourceChainId;    // EVM chain ID
    string stellarRecipient; // Stellar address
    uint256 maturity;        // PT maturity timestamp
    address underlying;      // Underlying asset address
    string ptSymbol;         // PT symbol
}

// Stellar to EVM message
struct BridgeFromStellarMsg {
    uint8 msgType;           // 2 = Bridge from Stellar
    address ptAddress;       // Original PT contract address
    uint256 amount;          // Amount to bridge
    uint32 targetChainId;    // Destination EVM chain ID
    address evmRecipient;    // EVM recipient address
    bytes32 stellarTxHash;   // Stellar transaction hash
}
```

## Gas Payment

### How Gas Works

Cross-chain messages require gas payment on both source and destination chains:

1. **Source Chain Gas**: Paid by user via normal transaction
2. **Destination Chain Gas**: Prepaid to Axelar Gas Service

### Estimating Gas

```solidity
// Get gas estimate
uint256 estimatedGas = bridge.estimateBridgeCost(ptAddress, amount, stellarRecipient);

// Add 10-20% buffer for safety
uint256 gasPayment = estimatedGas * 120 / 100;

// Execute with gas payment
bridge.bridgeToStellar{value: gasPayment}(ptAddress, amount, stellarRecipient);
```

### Gas Estimation Strategy

`AxelarMessenger.estimateGasCost` resolves the cross-chain fee in three tiers:

1. **External `gasEstimator` contract** (preferred when available). If a non-zero
   address has been set via `setGasEstimator(...)`, the messenger calls
   `IAxelarGasEstimator(gasEstimator).estimateGasFee(destinationChain, destinationAddress, payload)`
   and returns whatever it gives back. Axelar deploys these per-route; for Soroban
   destinations there is **no on-chain estimator on Base** at the time of
   writing, so this tier is inactive.
2. **`baseGasCost[destinationChain]`** — operator-configurable flat fee per
   destination chain, set with `setBaseGasCost(chain, cost)`.
3. **`gasPerByte * payload.length`** — operator-configurable byte multiplier,
   set with `setGasPerByte(cost)`. Falls through to `DEFAULT_GAS_COST` (0.005
   ETH) and `DEFAULT_GAS_PER_BYTE` if neither has been configured.

#### Recommended operator policy

When no on-chain estimator is available for a given destination, set the
flat fallback **just low enough** to keep the on-chain estimate as a safe
*upper bound* — never a tight fit. The frontend then computes the real fee
off-chain via Axelar's REST API and passes that as `msg.value` directly,
bypassing `estimateBridgeCost`.

| Param                        | Suggested for Soroban dst | Why |
|------------------------------|---------------------------|-----|
| `baseGasCost["stellar"]`     | `0.0002 ETH` (200 µETH)   | Covers destination Soroban execution (≈1–2 XLM) + small relayer margin. Setting it lower risks relayers ignoring the message. |
| `gasPerByte`                 | `1e9` wei (1 gwei/byte)   | Keeps cost scaling honest as payload grows (e.g. for a 4 KB payload this adds ≈$0.01). |
| `gasEstimator`               | unset (`address(0)`)      | Re-enable as soon as Axelar deploys a real estimator for this route. |

#### Frontend flow

Production UIs **should not** rely on the on-chain heuristic for gas
sizing. The recommended sequence is:

1. The user constructs the bridge call client-side and obtains the encoded
   `payload` and `destinationChain` / `destinationAddress`.
2. The frontend queries Axelar's REST API:

   ```http
   GET https://api.axelarscan.io/gmp/estimateGasFee
       ?sourceChain=base
       &destinationChain=stellar
       &sourceTokenSymbol=ETH
       &gasLimit=<destinationExecutionGas>
   ```

3. The returned wei amount is passed as `msg.value` when calling
   `bridgeToStellar` / `bridgeStellarPtBack`.
4. `estimateBridgeCost` is used **only as a safety check** (assert that
   `msg.value >= estimateBridgeCost(...)`), so the on-chain estimate must
   remain a generous upper bound, never below the off-chain reality.

This keeps the on-chain code unchanged while reflecting live oracle prices.

### Gas Refunds

If you overpay for gas, the excess may be refunded:
- Refunds go to the `msg.sender` of the original transaction
- Refund timing depends on Axelar's processing

### Testnet Gas

On testnets, gas is relatively cheap. Use these defaults:
- Sepolia to Stellar: ~0.01 ETH
- Stellar to Sepolia: ~1000 XLM equivalent in gas tokens

## Monitoring Transactions

### Axelarscan

[Axelarscan](https://axelarscan.io/) is the primary tool for monitoring cross-chain transactions.

**Testnet**: https://testnet.axelarscan.io
**Mainnet**: https://axelarscan.io

#### Searching for Transactions

1. **By Transaction Hash**: Enter the source chain transaction hash
2. **By Address**: View all messages from/to an address
3. **By Message ID**: Use the internal Axelar message ID

#### Transaction States

| State | Description |
|-------|-------------|
| `source_chain_confirmed` | Source transaction confirmed |
| `express_executed` | Fast path execution (if available) |
| `voted` | Axelar validators approved |
| `approved` | Gateway approved for execution |
| `executing` | Relayer submitting to destination |
| `executed` | Successfully delivered |
| `insufficient_fee` | More gas payment needed |
| `error` | Execution failed |

### Querying via CLI

```bash
# Check message status using Axelar API
curl "https://testnet.api.axelarscan.io/gmp/searchGMP?txHash=0x..."

# Using cast to check EVM events
cast logs --rpc-url $RPC_URL \
  --address $BRIDGE_ADDRESS \
  "PTLocked(bytes32,address,address,uint256,string,uint32)"
```

### Event Monitoring

#### EVM Events

```solidity
// Bridge initiated
event PTLocked(
    bytes32 indexed requestId,
    address indexed pt,
    address indexed sender,
    uint256 amount,
    string stellarRecipient,
    uint32 sourceChainId
);

// Bridge completed (tokens unlocked)
event PTUnlocked(
    bytes32 indexed stellarTxHash,
    address indexed pt,
    address indexed recipient,
    uint256 amount
);

// Messenger events
event MessageSent(
    bytes32 indexed messageId,
    string destinationChain,
    string destinationAddress,
    bytes payload
);

event MessageReceived(
    bytes32 indexed messageId,
    string sourceChain,
    string sourceAddress,
    bytes payload
);
```

### Typical Timeline

| Stage | Testnet | Mainnet |
|-------|---------|---------|
| Source confirmation | ~15-30 sec | ~15-30 sec |
| Axelar validation | ~1-2 min | ~3-5 min |
| Destination relay | ~30-60 sec | ~1-2 min |
| **Total** | **2-4 min** | **5-10 min** |

## Troubleshooting

### Common Issues

#### "Insufficient fee" Status

The gas payment was too low for execution:

1. Check current gas prices on destination chain
2. Increase gas payment and retry
3. Contact Axelar support for stuck transactions

```bash
# Add more gas to pending transaction (if supported)
# Check Axelar documentation for addNativeGas function
```

#### "Error" Status

Execution failed on destination:

1. Check destination chain logs
2. Verify trusted remote is configured correctly
3. Check for rate limit issues
4. Verify sufficient locked balance (for return trips)

#### Transaction Not Found

If transaction isn't appearing on Axelarscan:

1. Verify source transaction was confirmed
2. Wait 1-2 minutes for indexing
3. Search by source transaction hash
4. Check correct network (testnet vs mainnet)

### Retry Mechanisms

If a message fails, it typically needs to be resent:

```solidity
// Messages are idempotent - same request will be rejected
// Need to initiate a new bridge request
bytes32 newRequestId = bridge.bridgeToStellar{value: gasPayment}(
    ptAddress,
    amount,
    stellarRecipient
);
```

### Getting Support

- **Axelar Discord**: https://discord.gg/axelar
- **Axelar Documentation**: https://docs.axelar.dev
- **Spectra Discord**: [Your Discord link]

## Canonical chain names

Axelar's relayer passes a per-chain `chain_name` string to the destination — **case-sensitive per chain**, inconsistent across chains. The destination bridge keys its trusted-remote table by this string, so a single-character mismatch produces `UntrustedSource (#3)`.

Look up the authoritative `chain_name` for any chain via:

```bash
curl -s https://api.axelarscan.io/api/getChains \
  | jq '[.[] | {id, chain_name, chain_id}]'
```

Mainnet samples (verified 2026-05-28):

| `id` (URL slug) | `chain_name` (passed to contracts) | Notes |
|---|---|---|
| `ethereum` | `Ethereum` | **capitalized E** |
| `base` | `base` | lowercase |
| `polygon` | `Polygon` | capitalized |
| `avalanche` | `Avalanche` | capitalized |
| `binance` | `binance` | lowercase |
| `stellar` | `stellar` | lowercase |

On the Stellar bridge, you must therefore `set_trusted_remote(chain_name, …)` with the chain_name exactly as Axelar will deliver it. The `EVM_CHAIN` env var in `make set-trusted-remote` is forwarded verbatim — pass `EVM_CHAIN=Ethereum` (capital E), `EVM_CHAIN=base` (lowercase), etc.

The corresponding `set_chain_name(chain_id, chain_name)` mapping on the Stellar bridge must use the same canonical strings — e.g. `set_chain_name(1, "Ethereum")`, `set_chain_name(8453, "base")` — so outbound Stellar→EVM messages target the right Axelar chain identifier.

## EIP-55 casing for trusted remotes

Axelar's Stellar gateway delivers EVM `source_address` in **EIP-55 checksum casing** (verified empirically against the Axelarscan GMP API): `0x442D81FBAa5dD71aDF3CDa4b8Ea945C25A63F36a`. The Stellar bridge does a byte-exact `strings_equal` comparison against the stored `TrustedRemote(chain)` value, so the stored string must match the delivered casing exactly.

- ❌ `0x442d81fbaa5dd71adf3cda4b8ea945c25a63f36a` (lowercase) — never matches; produces `UntrustedSource`
- ❌ `0x442D81FBAA5DD71ADF3CDA4B8EA945C25A63F36A` (uppercase) — never matches
- ✅ `0x442D81FBAa5dD71aDF3CDa4b8Ea945C25A63F36a` (EIP-55 mixed case) — matches

The dispatcher (`contracts/stellar/scripts/bridge`) passes whatever `EVM_MESSENGER` you supply through verbatim — no normalization. Make sure the address you paste is in EIP-55 form (Etherscan, ethers.js `getAddress()`, `cast wallet address --account` all return EIP-55).

## Common errors and fixes

| Symptom | Likely cause | Fix |
|---|---|---|
| `BridgeError::UntrustedSource (#3)` on Stellar bridge | (a) `TrustedRemote(chain)` not set for the canonical `chain_name` Axelar delivers; (b) stored address differs from delivered in case (must be EIP-55); (c) trusted remote stores the EVM bridge address instead of the EVM messenger | (a) verify via `get_trusted_remote(chain)` with the exact `chain_name` from Axelarscan API; (b) re-run `make set-trusted-remote` with EIP-55 casing; (c) `EVM_MESSENGER=` must point at the AxelarMessenger proxy, not the bridge |
| `BridgeError::UntrustedSource` on EVM bridge | EVM `trustedRemote` doesn't match the Stellar messenger address Axelar delivers, or `stellarChain` config doesn't match the canonical `chain_name` Axelar uses for Stellar (currently `"stellar"` lowercase) | `cast call <bridge> "trustedRemote()(string)"` and verify it equals the Stellar messenger strkey; `cast call <bridge> "stellarChain()(string)"` and verify it's `"stellar"` |
| `Error(Auth, InvalidAction)` on Stellar `bridge_back_to_evm` | Passed `refund_address` differs from `sender` but no signing key for `refund_address` is loaded — pay_gas calls `refund_address.require_auth()` and there's no auth entry to satisfy it | Pass `--refund-address null` (defaults to sender) or load the refund address's signing key as a stellar CLI identity |
| `TxInsufficientFee` on Stellar mainnet | The dispatcher's default `STELLAR_INCLUSION_FEE` is below current network fee floor | Bump via `STELLAR_INCLUSION_FEE=1000` (then 10000, 100000 if rejected); current mainnet sweet spot is ~1000 stroops |
| forge sim returns `NotActivated` on a PT call | `foundry.toml` `evm_version` is set to a pre-Shanghai value (e.g. `paris`), so REVM rejects PUSH0/MCOPY emitted by PT contracts compiled with solc ≥ 0.8.20 | Set `evm_version = "cancun"` in `foundry.toml` (both Ethereum and Base mainnet are post-Dencun). If verifying already-deployed contracts that were compiled under paris, override with `--evm-version paris` for verification only |
| Axelar destination call reverts but message marked `received` on Axelarscan | The bridge's destination logic reverted — possibly `PtNotRegistered`, `RateLimitExceeded`, or `InsufficientLockedBalance` | Read the Axelarscan execution event's revert reason, or replay the call via `stellar contract invoke` for the Stellar destination / `cast call --trace` for EVM destination |
| Bridge tx successful on source but message stuck `awaiting_gas` on Axelarscan | `gas_amount` paid by source was below Axelar's relayer threshold for the destination | Top up via Axelarscan's "Add Gas" button, or call `gas_service.add_native_gas` on the source chain |

## Canonical Chain Names

Axelar's relayer passes a chain identifier (`source_chain` on inbound, `destination_chain` on outbound) that contracts byte-compare against stored values. The canonical name is **case-sensitive and varies per chain** — there is no consistent convention. Always fetch the live list before wiring a new chain:

```bash
curl -s "https://api.axelarscan.io/api/getChains" \
  | jq '[.[] | {id, chain_name}]'
```

Use the `chain_name` field, NOT the `id` field. Examples currently in production:

| Chain | `chain_name` (passed to contracts) |
|---|---|
| Ethereum mainnet | `Ethereum` (capitalized) |
| Base mainnet | `base` (lowercase) |
| Polygon | `Polygon` (capitalized) |
| Avalanche | `Avalanche` (capitalized) |
| Stellar | `stellar` (lowercase) |

This applies to:
- Stellar `set_trusted_remote(chain, address)` — key must match `chain_name`
- Stellar `set_chain_name(chain_id, chain_name)` — value passed to outbound `gateway.call_contract` must match
- EVM `setStellarChain(chain)` — must match what Axelar's relayer puts in `sourceChain` for inbound Stellar messages

If you wire under the wrong casing, inbound messages revert with `BridgeError::UntrustedSource (#3)` and Axelar's relayer surfaces as `simplified_status: "failed"` on Axelarscan.

## Trusted Remote Source Address Format

The `sourceAddress` Axelar delivers to the destination contract is the **caller of `gateway.callContract()` on the source chain**:

- For EVM-source: the EVM `AxelarMessenger` proxy contract (NOT the bridge), formatted as **EIP-55 checksum hex** (e.g. `0x442D81FBAa5dD71aDF3CDa4b8Ea945C25A63F36a`).
- For Stellar-source: the Stellar `AxelarMessenger` Soroban contract, formatted as **strkey** (e.g. `CCKTCZMLA2YQTJ7OU77BXHVJZTN7IQF4LARYFIDZTMAVBX6K5BMMJBEX`).

Stellar's bridge does byte-exact `strings_equal` comparison (`contracts/stellar/contracts/bridge/src/lib.rs:1066`); EVM's bridge does `keccak256(bytes(stored)) == keccak256(bytes(delivered))`. Any case mismatch (lowercase vs EIP-55) breaks the check on both sides.

Verify with:
```bash
# Stellar
stellar contract invoke --id <bridge> --network mainnet --source-account <any> \
  -- get-trusted-remote --chain '"<chain_name>"'

# EVM
cast call <bridge> "trustedRemote()(string)" --rpc-url <rpc>

# What Axelar will actually deliver for a tx
curl -s "https://api.axelarscan.io/gmp/searchGMP?txHash=<tx>" \
  | jq '.data[0] | { approved_sourceChain: .approved.returnValues.sourceChain, approved_sourceAddress: .approved.returnValues.sourceAddress }'
```

## Common Errors

| Symptom | Cause | Fix |
|---|---|---|
| `BridgeError::UntrustedSource (Contract, #3)` on Stellar | Stored `TrustedRemote(source_chain)` doesn't match Axelar's delivered string byte-exact | Verify both the chain key (canonical `chain_name`) and address (EIP-55 for EVM, strkey for Stellar) via the get-trusted-remote query above |
| `keccak256(sourceChain) != keccak256(stellarChain)` revert on EVM | `setStellarChain()` value differs from Axelar's `chain_name` for Stellar | Re-set with the value from `api.axelarscan.io/api/getChains` for Stellar |
| Bridge tx reverts with `NotActivated` in forge simulation against PT | `evm_version` in `foundry.toml` predates Shanghai/Cancun, but the PT bytecode emits PUSH0/MCOPY | Set `evm_version = "cancun"` in `contracts/evm/foundry.toml` |
| Tx submits but Axelarscan shows `simplified_status: "failed"` | Destination call reverted; check `error.error.message` for the Soroban diagnostic event | Inspect the inner contract error; usually `UntrustedSource (#3)` per above |
| Stellar tx rejected with `TxInsufficientFee` | Network congestion above default 100-stroop inclusion bid | Bump `STELLAR_INCLUSION_FEE` (e.g. 1000 → 10000 → 100000) |
| `Error(Auth, InvalidAction)` on `bridge_back_to_evm` / `bridge_native_pt_to_evm` | `refund_address` ≠ `sender` and the refund address didn't sign | Pass `--refund-address null` (defaults to sender) or load the refund-address signing key into the stellar CLI |
| `wrong sender` / `accountId is invalid` from `stellar contract invoke` | The `--sender` parameter is set to an address whose signing key isn't in stellar CLI identity store | Match `--source-account` (CLI identity) to `--sender` (contract param) — both refer to the same key, just at different layers |
| Axelar message stuck at "Awaiting Gas" / "Insufficient Gas" | `gas_amount` passed in `bridge_*_to_evm` was below Axelar's relayer cost model | Top up via `addNativeGas` on Axelarscan, or simply broadcast a fresh test with higher `gas_amount` |

## Security Considerations

### Trust Model

1. **Axelar Validators**: Messages are validated by Axelar's proof-of-stake validator set
2. **Gateway Contracts**: Audited contracts deployed by Axelar
3. **Trusted Remotes**: Only messages from configured addresses are processed

### Attack Vectors & Mitigations

| Attack | Mitigation |
|--------|------------|
| Fake messages | Gateway signature verification |
| Replay attacks | Message ID tracking (`processedMessages`) |
| Source spoofing | Trusted remote address verification |
| Large drains | Per-PT rate limiting (no global limit, symmetric with EVM) |

### Best Practices

1. **Verify Gateway**: Always verify Axelar contract addresses from official sources
2. **Test Thoroughly**: Run integration tests on testnets before mainnet
3. **Monitor Actively**: Set up alerts for large transactions
4. **Rate Limits**: Configure per-PT rate limits via `set_rate_limit_for_pt` on Stellar / `setRateLimit` on EVM. Unset PTs have no limit.
5. **Pause Capability**: Ensure ability to pause bridge in emergencies

## Contract Addresses

### Testnet (Sepolia)

| Contract | Address |
|----------|---------|
| Axelar Gateway | `0xe432150cce91c13a887f7D836923d5597adD8E31` |
| Axelar Gas Service | `0xbE406F0189A0B4cf3A05C286473D23791Dd44Cc6` |

### Testnet (Stellar)

| Contract | Address |
|----------|---------|
| Axelar Gateway | `CCSNWHMQSPTW4PS7L32OIMH7Z6NFNCKYZKNFSWRSYX7MK64KHBDZDT5I` |
| Axelar Gas Service | `CAZUKAFB5XHZKFZR7B5HIKB6BBMYSZIV3V2VWFTQWKYEMONWK2ZLTZCT` |

### Mainnet

Refer to [Axelar's official documentation](https://docs.axelar.dev/resources/contract-addresses) for mainnet addresses.

## Additional Resources

- [Axelar GMP Documentation](https://docs.axelar.dev/dev/general-message-passing/overview)
- [Axelar SDK](https://github.com/axelarnetwork/axelarjs-sdk)
- [GMP Examples](https://github.com/axelarnetwork/axelar-examples)
- [Stellar Soroban Docs](https://developers.stellar.org/docs/smart-contracts)
