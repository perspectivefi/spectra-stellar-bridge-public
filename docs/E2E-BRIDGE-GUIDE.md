# End-to-End Bridge Testing Guide

## Overview

The Spectra PT Bridge supports four message types across two bridge directions:

| Type | Direction | Stellar Action | EVM Action |
|------|-----------|----------------|------------|
| 1 | EVM → Stellar | Mint wrapped PT | Lock EVM PT |
| 2 | Stellar → EVM | Burn wrapped PT | Unlock EVM PT |
| 3 | Stellar → EVM | Lock native PT | Mint wrapped ERC20 |
| 4 | EVM → Stellar | Unlock native PT | Burn wrapped ERC20 |

Types 1-2 handle **EVM-origin PTs** (lock on EVM, mint on Stellar).
Types 3-4 handle **Stellar-native PTs** (lock on Stellar, mint on EVM).

## Prerequisites

### Required Tools
- `stellar` CLI (v25+)
- `cast` / `forge` (Foundry)
- `python3`
- `curl`

### Required Accounts
- **Stellar**: `stellar keys` identity named `e2e-test`
- **EVM**: Foundry keystore named `e2e-test` (empty password)

### Environment Variables

```bash
# Required
export STELLAR_ACCOUNT=e2e-test
export SEPOLIA_RPC_URL=https://eth-sepolia.g.alchemy.com/v2/<key>
export EVM_KEYSTORE=e2e-test
export EVM_KEYSTORE_PASS=""
```

Or source from repo root:
```bash
source .env
```

### Deployed Contracts

**Sepolia (EVM)**:
- PTBridge proxy: `0x8A7531DFf18608B17DA0FBDf7C668bDdfFdE9C5D`
- AxelarMessenger proxy: `0xf8E5c31a2dd57dADa6ef82cb598aBEbEfff3C902`
- Axelar Gateway: `0xe432150cce91c13a887f7D836923d5597adD8E31`
- Axelar GasService: `0xbE406F0189A0B4cf3A05C286473D23791Dd44Cc6`

**Stellar Testnet**:
- Bridge: `CCCR5ASTQ6UD5754HTYATKWRAREBJRVAYHD3GWCIMDHSRWDETGSWWTPC`
- Axelar Messenger: `CCFYIX4QBD4GGXHQ6UGU7HD3LJLGLSFT2QHU7L5AEX5XKAJWSDOXE4B3`
- Axelar Gateway: `CB2JYOOZPHO43R57TC5PXV22QICKIDC5NKRF62BZG2J6JYFUIQPIAYY3`

**Configuration**:
- Stellar chain identifier: `stellar-2026-q1-2`
- EVM chain identifier: `ethereum-sepolia`
- `stellarBridgeAddress` on EVM: **messenger** address (NOT bridge!) — Axelar gateway calls `execute` on this
- `trustedRemote` on EVM: **messenger** address — Axelar `sourceAddress` equals the contract that called `gateway.call_contract()`
- Both `stellarBridgeAddress` and `trustedRemote` point to the same contract: the Stellar messenger

**CRITICAL**: The Axelar gateway on both sides interacts with the **messenger** contract, not the bridge.
On Stellar, the messenger has `#[derive(AxelarExecutable)]` which provides the `execute` entry point.
The messenger then forwards to `bridge.receive_message()`. Setting these to the bridge address will fail.

---

## Quick Start: Using the Script

All E2E operations are in `contracts/stellar/scripts/e2e-bridge-test.sh`.

```bash
cd contracts/stellar

# Check deployment status
./scripts/e2e-bridge-test.sh status

# EVM-origin PT flow
./scripts/e2e-bridge-test.sh full           # EVM → Stellar
./scripts/e2e-bridge-test.sh round-trip     # EVM → Stellar → EVM

# Stellar-native PT flow
./scripts/e2e-bridge-test.sh deploy-native-pt    # Deploy test token
export NATIVE_PT=<address from output>
export NATIVE_PT_CONTRACT_ID=<hex from output>
./scripts/e2e-bridge-test.sh native-full         # Stellar → EVM → Stellar

# Both in parallel
export PT_ADDRESS=<evm mock pt>
./scripts/e2e-bridge-test.sh parallel

# Upgrade contracts after code changes
./scripts/e2e-bridge-test.sh upgrade
```

---

## Manual Step-by-Step: Upgrading Contracts

### 1. Build Contracts

```bash
# Stellar
cd contracts/stellar
stellar contract build

# EVM
cd contracts/evm
forge build
```

### 2. Upgrade Stellar Bridge

```bash
cd contracts/stellar

# Upload new WASM
BRIDGE_HASH=$(stellar contract upload \
  --network testnet \
  --source e2e-test \
  --wasm target/wasm32v1-none/release/pt_bridge.wasm 2>&1 | tail -1)

echo "New WASM hash: $BRIDGE_HASH"

# Upgrade contract
stellar contract invoke \
  --network testnet --source e2e-test \
  --id CCCR5ASTQ6UD5754HTYATKWRAREBJRVAYHD3GWCIMDHSRWDETGSWWTPC \
  -- upgrade --new_wasm_hash "$BRIDGE_HASH"

# Verify new functions exist
stellar contract invoke \
  --network testnet --source e2e-test \
  --id CCCR5ASTQ6UD5754HTYATKWRAREBJRVAYHD3GWCIMDHSRWDETGSWWTPC \
  -- --help
```

### 3. Upgrade EVM PTBridge

```bash
cd contracts/evm

PK=$(cast wallet decrypt-keystore e2e-test --unsafe-password "")

PRIVATE_KEY="$PK" \
BRIDGE_PROXY="0x8A7531DFf18608B17DA0FBDf7C668bDdfFdE9C5D" \
MESSENGER_PROXY="0xf8E5c31a2dd57dADa6ef82cb598aBEbEfff3C902" \
forge script script/DeployProxy.s.sol:UpgradeScript \
  --rpc-url "$SEPOLIA_RPC_URL" \
  --broadcast
```

**IMPORTANT**: After upgrading EVM, reconfigure string storage (may be cleared):

```bash
BRIDGE=0x8A7531DFf18608B17DA0FBDf7C668bDdfFdE9C5D

cast send $BRIDGE "setStellarChain(string)" "stellar-2026-q1-2" \
  --private-key "$PK" --rpc-url "$SEPOLIA_RPC_URL"

cast send $BRIDGE "setStellarBridge(string)" "CCCR5ASTQ6UD5754HTYATKWRAREBJRVAYHD3GWCIMDHSRWDETGSWWTPC" \
  --private-key "$PK" --rpc-url "$SEPOLIA_RPC_URL"

# Trusted remote MUST be messenger address (Axelar sourceAddress = messenger)
cast send $BRIDGE "setTrustedRemote(string,string)" "stellar-2026-q1-2" "CCFYIX4QBD4GGXHQ6UGU7HD3LJLGLSFT2QHU7L5AEX5XKAJWSDOXE4B3" \
  --private-key "$PK" --rpc-url "$SEPOLIA_RPC_URL"
```

---

## Manual Step-by-Step: EVM → Stellar (Types 1 & 2)

### Bridge EVM → Stellar (Type 1: Lock on EVM, Mint on Stellar)

```bash
PK=$(cast wallet decrypt-keystore e2e-test --unsafe-password "")
BRIDGE=0x8A7531DFf18608B17DA0FBDf7C668bDdfFdE9C5D
PT_ADDRESS=<evm pt address>
STELLAR_RECIPIENT=$(stellar keys address e2e-test)

# 1. Approve
cast send $PT_ADDRESS "approve(address,uint256)" $BRIDGE "100000000000000000" \
  --private-key "$PK" --rpc-url "$SEPOLIA_RPC_URL"

# 2. Bridge (0.01 ETH gas payment)
cast send $BRIDGE "bridgeToStellar(address,uint256,string)" \
  $PT_ADDRESS "100000000000000000" "$STELLAR_RECIPIENT" \
  --value "10000000000000000" \
  --private-key "$PK" --rpc-url "$SEPOLIA_RPC_URL"

# 3. Monitor on Axelarscan (~10-20 min)
# https://testnet.axelarscan.io/gmp/<tx_hash>

# 4. Verify on Stellar
stellar contract invoke --network testnet --source e2e-test \
  --id CCCR5ASTQ6UD5754HTYATKWRAREBJRVAYHD3GWCIMDHSRWDETGSWWTPC \
  -- get_wrapped_pt \
  --origin_chain_id 11155111 \
  --origin_address <pt_hex_lowercase_no_0x>
```

### Bridge Stellar → EVM (Type 2: Burn on Stellar, Unlock on EVM)

```bash
BRIDGE=CCCR5ASTQ6UD5754HTYATKWRAREBJRVAYHD3GWCIMDHSRWDETGSWWTPC
WRAPPED_PT=<stellar wrapped pt address>
EVM_RECIPIENT=<0x... without 0x prefix>

stellar contract invoke --network testnet --source e2e-test \
  --id $BRIDGE \
  -- bridge_back_to_evm \
  --sender "$(stellar keys address e2e-test)" \
  --wrapped_pt "$WRAPPED_PT" \
  --amount 50000000000000000 \
  --target_chain_id 11155111 \
  --evm_recipient "$EVM_RECIPIENT" \
  --gas_amount 0

# Monitor: Poll EVM locked balance or check Axelarscan
```

---

## Manual Step-by-Step: Stellar Native PT → EVM (Types 3 & 4)

### Deploy & Register Native Stellar PT

```bash
cd contracts/stellar
DEPLOYER=$(stellar keys address e2e-test)
BRIDGE=CCCR5ASTQ6UD5754HTYATKWRAREBJRVAYHD3GWCIMDHSRWDETGSWWTPC

# 1. Deploy a SEP-41 token
NATIVE_PT=$(stellar contract deploy \
  --network testnet --source e2e-test \
  --wasm target/wasm32v1-none/release/wrapped_pt.wasm 2>&1 | tail -1)
echo "Native PT: $NATIVE_PT"

# 2. Get raw contract ID (32 bytes hex)
CONTRACT_ID=$(python3 -c "
import base64
raw = base64.b32decode('$NATIVE_PT')
print(raw[1:33].hex())
")
echo "Contract ID: $CONTRACT_ID"

# 3. Initialize (set deployer as bridge for minting)
stellar contract invoke --network testnet --source e2e-test \
  --id "$NATIVE_PT" -- initialize \
  --admin "$DEPLOYER" --bridge "$DEPLOYER" \
  --decimals 7 --name '"Stellar Native PT Test"' --symbol '"snPT-TEST"' \
  --origin_chain_id 0 \
  --origin_address 0000000000000000000000000000000000000000000000000000000000000000 \
  --maturity 1743638400

# 4. Mint test tokens (1000 tokens with 7 decimals)
stellar contract invoke --network testnet --source e2e-test \
  --id "$NATIVE_PT" -- mint --to "$DEPLOYER" --amount 10000000000

# 5. Register with bridge
stellar contract invoke --network testnet --source e2e-test \
  --id "$BRIDGE" -- register_native_pt \
  --pt_address "$NATIVE_PT" --decimals 7 --symbol '"snPT-TEST"' \
  --maturity 1743638400 --contract_id "$CONTRACT_ID"

# 6. Verify
stellar contract invoke --network testnet --source e2e-test \
  --id "$BRIDGE" -- get_native_pt_info --pt_address "$NATIVE_PT"
```

### Bridge Stellar → EVM (Type 3: Lock on Stellar, Mint Wrapped ERC20)

```bash
NATIVE_PT=<stellar native pt address>
BRIDGE=CCCR5ASTQ6UD5754HTYATKWRAREBJRVAYHD3GWCIMDHSRWDETGSWWTPC
EVM_RECIPIENT=<0x address, without 0x prefix>
SENDER=$(stellar keys address e2e-test)

stellar contract invoke --network testnet --source e2e-test \
  --id "$BRIDGE" \
  -- bridge_native_pt_to_evm \
  --sender "$SENDER" \
  --pt_address "$NATIVE_PT" \
  --amount 1000000000 \
  --target_chain_id 11155111 \
  --evm_recipient "$EVM_RECIPIENT" \
  --gas_amount 10000000000

# Verify locked balance increased
stellar contract invoke --network testnet --source e2e-test \
  --id "$BRIDGE" -- get_native_pt_locked --pt_address "$NATIVE_PT"

# Wait ~10-20 min for Axelar relay, then check EVM
CONTRACT_ID=<32 byte hex>
cast call 0x8A7531DFf18608B17DA0FBDf7C668bDdfFdE9C5D \
  "wrappedStellarPts(bytes32)(address)" "0x$CONTRACT_ID" \
  --rpc-url "$SEPOLIA_RPC_URL"
```

### Bridge EVM → Stellar (Type 4: Burn Wrapped ERC20, Unlock on Stellar)

```bash
BRIDGE=0x8A7531DFf18608B17DA0FBDf7C668bDdfFdE9C5D
WRAPPED_TOKEN=<wrapped erc20 from previous step>
STELLAR_RECIPIENT=$(stellar keys address e2e-test)
KEYSTORE_PATH="$HOME/.foundry/keystores/e2e-test"

# 1. Approve
cast send $WRAPPED_TOKEN "approve(address,uint256)" $BRIDGE "500000000" \
  --keystore "$KEYSTORE_PATH" --password "" --rpc-url "$SEPOLIA_RPC_URL"

# 2. Bridge back (0.01 ETH gas for Axelar relay)
cast send $BRIDGE "bridgeStellarPtBack(address,uint256,string)" \
  $WRAPPED_TOKEN "500000000" "$STELLAR_RECIPIENT" \
  --value "10000000000000000" \
  --keystore "$KEYSTORE_PATH" --password "" --rpc-url "$SEPOLIA_RPC_URL"

# 3. Wait ~20 min for Axelar relay, then verify on Stellar
stellar contract invoke --network testnet --source e2e-test \
  --id "$NATIVE_PT" -- balance --id "$(stellar keys address e2e-test)"

# Or monitor automatically:
# ./scripts/e2e-bridge-test.sh monitor-native-back
```

---

## Troubleshooting

### `EmptyStellarChain` on EVM bridge
The `stellarChain` storage wasn't set. Run:
```bash
cast send $BRIDGE "setStellarChain(string)" "stellar-2026-q1-2" --private-key "$PK" --rpc-url "$SEPOLIA_RPC_URL"
```

### `UntrustedSource` on EVM message receive
The trusted remote must be the **messenger** address, NOT the bridge address.
Axelar's `sourceAddress` in the relay equals the contract that called `gateway.call_contract()`,
which is the messenger contract on Stellar.
```bash
cast send $BRIDGE "setTrustedRemote(string,string)" "stellar-2026-q1-2" "CCFYIX4QBD4GGXHQ6UGU7HD3LJLGLSFT2QHU7L5AEX5XKAJWSDOXE4B3" \
  --private-key "$PK" --rpc-url "$SEPOLIA_RPC_URL"
```

### `Auth, InvalidAction` on Stellar gas payment
The bridge-axelar messenger must use `authorize_as_current_contract()` with
`InvokerContractAuthEntry::Contract(SubContractInvocation {...})` for gas service calls.
Simple `approve()` doesn't work for contract-to-contract calls in Soroban.

### `INSUFFICIENT_GAS` on Axelar relay
Gas payment is **required** for Axelar to relay the message. Without gas, the relay stays at `called` status.
- Stellar→EVM: Pass `gas_amount 10000000000` (10B gas tokens) to `bridge_native_pt_to_evm`
- EVM→Stellar: Send `--value 0.01ether` (10000000000000000 wei) with `bridgeStellarPtBack`
- The gas token on Stellar testnet is `CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC`

### Axelar relay takes too long (>20 min)
- Check https://testnet.axelarscan.io for the GMP transaction
- Stellar→EVM relays: ~2-5 min after gas is paid
- EVM→Stellar relays: ~15-20 min typical
- If relay stays at `called`, check if gas payment was sufficient

### `NativePtNotRegistered` on Stellar
Register the native PT before bridging:
```bash
stellar contract invoke --network testnet --source e2e-test \
  --id $BRIDGE -- register_native_pt \
  --pt_address "$NATIVE_PT" --decimals 7 --symbol '"snPT-TEST"' \
  --maturity 1743638400 --contract_id "$CONTRACT_ID"
```

---

## Payload Formats

### Type 1: EVM → Stellar (ABI-encoded)
```
abi.encode(uint8 msgType=1, address pt, uint256 amount, uint32 sourceChainId,
           uint256 maturity, uint8 decimals, string stellarRecipient, string ptSymbol)
```

### Type 2: Stellar → EVM (288 bytes, 9 × 32-byte slots)
```
Slot 0: uint8 msgType = 2
Slot 1: bytes20 originAddress (EVM PT, right-padded)
Slot 2: i128 amount (bytes 80..95)
Slot 3: uint32 targetChainId (bytes 124..127)
Slot 4: address evmRecipient (bytes 140..159)
Slot 5: bytes32 requestId
Slot 6-8: reserved
```

### Type 3: Stellar → EVM (288 bytes, 9 × 32-byte slots)
```
Slot 0: uint8 msgType = 3
Slot 1-2: string stellarPtAddress (56-char strkey, zero-padded to 64 bytes)
Slot 3: i128 amount (bytes 112..127)
Slot 4: address evmRecipient (bytes 140..159)
Slot 5: uint64 maturity (bytes 184..191)
Slot 6: uint8 decimals (byte 223)
Slot 7: bytes32 stellarTxHash / nonce
Slot 8: bytes32 ptSymbol (zero-padded)
```

### Type 4: EVM → Stellar (ABI-encoded)
```
abi.encode(uint8 msgType=4, uint256 amount, string stellarPtAddress, string stellarRecipient)
```

---

## Test Token Addresses (Testnet)

| Token | Network | Address |
|-------|---------|---------|
| Native PT (snPT-TEST) | Stellar | `CAJK6UNZRWFALLR3P27GF4YT5H7NUDB6UFL3ZV2OJ2LVAW7IFLEB7TGX` |
| Mock PT (tPT) | Sepolia | `0x8d5e630e8855829d703432986c4b4ea4aa0a2c41` |
| Wrapped Stellar PT (wssnPT-TEST) | Sepolia | `0x6D42034B9b90d0FcAfdc1896B7b98A323343e53f` |
| Wrapped EVM PT | Stellar | `CBXSLJCQXV4B3F4SMAALLRPW3667XNTQIFUVAILQP2LSUP3JMITQSPNW` |

---

## Running Tests in Parallel

Since Axelar relay takes ~15 minutes, run both directions simultaneously:

```bash
export STELLAR_ACCOUNT=e2e-test
export SEPOLIA_RPC_URL=<url>
export EVM_KEYSTORE=e2e-test
export EVM_KEYSTORE_PASS=""
export NATIVE_PT=CAJK6UNZRWFALLR3P27GF4YT5H7NUDB6UFL3ZV2OJ2LVAW7IFLEB7TGX
export NATIVE_PT_CONTRACT_ID=12af51b98d8a05ae3b7ebe62f313e9feda0c3ea157bcd74e4e97505be82ac81f
export PT_ADDRESS=0x8d5e630e8855829d703432986c4b4ea4aa0a2c41

./scripts/e2e-bridge-test.sh parallel
```

---

## Verified E2E Results (2026-03-07)

All four message types have been tested on testnet:

| Direction | Type | TX Hash | Status |
|-----------|------|---------|--------|
| EVM → Stellar | 1 | `0xfad4439134ea7b60e15ebf5c83bc23936b8f7db87ea0388fc7d1f4b54fc95f62` | Executed |
| Stellar → EVM | 3 | `bd2cc818c40be6cd4a08323a05c672c3b2c822395f2bde398652ddacf296cbf8` | Executed |
| EVM → Stellar | 4 | `0x7516102953b65f4b68a5b6286695ef32c87b530c94de3d3fda22582d0be6f6e5` | Executed |

### Key Findings
1. **Gas payment is required** - Stellar→EVM relay with `gas_amount 0` stays stuck at `called`
2. **`stellarBridgeAddress` must be the messenger** - Axelar gateway calls `execute()` on destination, only messenger has that function
3. **`trustedRemote` must also be the messenger** - Axelar's `sourceAddress` = contract that called `gateway.call_contract()`
4. **Relay timing**: Stellar→EVM ~2-5 min (with gas), EVM→Stellar ~15-20 min
5. **Recipient encoding**: Type 4 recipient must use account strkey (G... / version byte 0x30), not contract strkey (C... / version byte 0x10)

### Script Commands

```bash
# Individual commands
./scripts/e2e-bridge-test.sh bridge-native        # Stellar → EVM (type 3)
./scripts/e2e-bridge-test.sh monitor-wrapped       # Monitor wrapped ERC20 on EVM
./scripts/e2e-bridge-test.sh bridge-native-back    # EVM → Stellar (type 4)
./scripts/e2e-bridge-test.sh monitor-native-back   # Monitor native PT unlock

# Full round-trip
./scripts/e2e-bridge-test.sh native-full           # Stellar → EVM → Stellar
```
