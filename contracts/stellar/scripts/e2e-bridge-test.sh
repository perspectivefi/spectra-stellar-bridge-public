#!/bin/bash
#
# End-to-End Bridge Test: EVM (Sepolia) <-> Stellar (Testnet)
#
# Tests the full cross-chain flow using existing deployments:
#   1. Query both sides to verify configuration
#   2. Bridge EVM → Stellar (via Axelar GMP)
#   3. Poll Axelarscan for relay status
#   4. Verify wrapped PT minted on Stellar
#
# Prerequisites:
#   - Stellar CLI installed
#   - Foundry (cast/forge) installed
#   - Both sides deployed (see deployments/*.json)
#   - Funded accounts on both networks
#
# Usage:
#   ./scripts/e2e-bridge-test.sh [command]
#
# Commands:
#   status       Query both sides configuration
#   bridge-evm   Bridge from EVM to Stellar
#   bridge-back  Bridge from Stellar back to EVM
#   monitor      Monitor an Axelar GMP transaction
#   full         Run full E2E test (deploy mock PT, bridge, verify)
#
# Environment Variables:
#   STELLAR_ACCOUNT       Stellar account name
#   SEPOLIA_RPC_URL       Sepolia RPC endpoint
#   EVM_KEYSTORE          Forge keystore account name (e.g. "e2e-test")
#   EVM_KEYSTORE_PASS     Keystore password file path (or set ETH_PASSWORD)
#

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$SCRIPT_DIR/common.sh"

# Resolve EVM wallet flags for non-interactive keystore usage
# Uses --keystore <path> --password <pass> since --account prompts interactively
resolve_evm_wallet() {
    require_var EVM_KEYSTORE
    EVM_KEYSTORE_PATH="$HOME/.foundry/keystores/$EVM_KEYSTORE"
    if [ ! -f "$EVM_KEYSTORE_PATH" ]; then
        print_error "Keystore not found: $EVM_KEYSTORE_PATH"
        print_info "Create one: cast wallet import $EVM_KEYSTORE --interactive"
        exit 1
    fi
    WALLET_ARGS=(--keystore "$EVM_KEYSTORE_PATH" --password "${EVM_KEYSTORE_PASS:-}")
}

# Load deployment addresses
EVM_DEPLOY="$PROJECT_ROOT/deployments/sepolia.json"
STELLAR_DEPLOY="$SCRIPT_DIR/../deployment-testnet.json"

load_deployments() {
    if [ ! -f "$EVM_DEPLOY" ]; then
        print_error "EVM deployment not found: $EVM_DEPLOY"
        print_info "Deploy EVM side first: cd contracts/evm && forge script script/DeployProxy.s.sol --broadcast"
        exit 1
    fi
    if [ ! -f "$STELLAR_DEPLOY" ]; then
        print_error "Stellar deployment not found: $STELLAR_DEPLOY"
        print_info "Deploy Stellar side first: cd contracts/stellar && ./deploy-testnet.sh"
        exit 1
    fi

    # EVM addresses
    EVM_BRIDGE=$(python3 -c "import json; print(json.load(open('$EVM_DEPLOY'))['contracts']['PTBridge']['proxy'])")
    EVM_MESSENGER=$(python3 -c "import json; print(json.load(open('$EVM_DEPLOY'))['contracts']['AxelarMessenger']['proxy'])")
    AXELAR_GATEWAY_EVM=$(python3 -c "import json; print(json.load(open('$EVM_DEPLOY'))['axelar']['gateway'])")

    # Stellar addresses
    STELLAR_BRIDGE=$(python3 -c "import json; print(json.load(open('$STELLAR_DEPLOY'))['contracts']['bridge'])")
    AXELAR_GATEWAY_STELLAR=$(python3 -c "import json; print(json.load(open('$STELLAR_DEPLOY'))['axelar']['gateway'])")

    print_info "EVM Bridge:      $EVM_BRIDGE"
    print_info "EVM Messenger:   $EVM_MESSENGER"
    print_info "Stellar Bridge:  $STELLAR_BRIDGE"
    print_info "Stellar Gateway: $AXELAR_GATEWAY_STELLAR"
    echo ""
}

# ─── STATUS ───────────────────────────────────────────────

cmd_status() {
    print_info "=== E2E Bridge Status ==="
    echo ""
    load_deployments

    # EVM side
    print_info "--- EVM Side (Sepolia) ---"
    require_var SEPOLIA_RPC_URL

    local messenger
    messenger=$(cast call "$EVM_BRIDGE" "messenger()(address)" --rpc-url "$SEPOLIA_RPC_URL" 2>/dev/null || echo "error")
    print_info "  Messenger: $messenger"

    local stellar_addr
    stellar_addr=$(cast call "$EVM_BRIDGE" "stellarBridgeAddress()(string)" --rpc-url "$SEPOLIA_RPC_URL" 2>/dev/null || echo "error")
    print_info "  Stellar Bridge: $stellar_addr"

    local paused
    paused=$(cast call "$EVM_BRIDGE" "paused()(bool)" --rpc-url "$SEPOLIA_RPC_URL" 2>/dev/null || echo "error")
    print_info "  Paused: $paused"

    echo ""

    # Stellar side
    print_info "--- Stellar Side (Testnet) ---"

    local st_paused
    st_paused=$(invoke "$STELLAR_BRIDGE" is_paused 2>/dev/null || echo "error")
    print_info "  Paused: $st_paused"

    local st_admin
    st_admin=$(invoke "$STELLAR_BRIDGE" get_admin 2>/dev/null || echo "error")
    print_info "  Admin: $st_admin"

    local st_wasm
    st_wasm=$(invoke "$STELLAR_BRIDGE" get_wasm_hash 2>/dev/null || echo "not set")
    print_info "  WASM Hash: $st_wasm"

    local st_trusted
    st_trusted=$(invoke "$STELLAR_BRIDGE" get_trusted_remote --chain '"ethereum-sepolia"' 2>/dev/null || echo "not set")
    print_info "  Trusted Remote (ethereum-sepolia): $st_trusted"

    echo ""
    print_success "Status check complete"
}

# ─── BRIDGE EVM → STELLAR ────────────────────────────────

cmd_bridge_evm() {
    print_info "=== Bridge EVM → Stellar ==="
    echo ""
    load_deployments
    require_var SEPOLIA_RPC_URL
    resolve_evm_wallet

    local PT_ADDRESS="${PT_ADDRESS:?PT_ADDRESS env var is required}"
    local STELLAR_RECIPIENT="${STELLAR_RECIPIENT:?STELLAR_RECIPIENT env var is required}"
    local AMOUNT="${BRIDGE_AMOUNT:-1000000000000000000}" # 1e18 default
    local GAS_PAYMENT="${GAS_PAYMENT:-10000000000000000}" # 0.01 ETH default

    local sender
    sender=$(cast wallet address "${WALLET_ARGS[@]}")

    print_info "Sender:            $sender"
    print_info "PT Token:          $PT_ADDRESS"
    print_info "Amount:            $AMOUNT"
    print_info "Stellar Recipient: $STELLAR_RECIPIENT"
    print_info "Gas Payment:       $GAS_PAYMENT wei"
    echo ""

    # Check PT balance
    local balance
    balance=$(cast call "$PT_ADDRESS" "balanceOf(address)(uint256)" "$sender" --rpc-url "$SEPOLIA_RPC_URL")
    print_info "PT Balance: $balance"

    if [ "$balance" = "0" ]; then
        print_error "No PT balance. Mint some test PT tokens first."
        print_info "Deploy mock PT: forge script script/DeployMockPT.s.sol --rpc-url \$SEPOLIA_RPC_URL --broadcast"
        exit 1
    fi

    # Approve
    print_info "Approving PT tokens..."
    cast send "$PT_ADDRESS" "approve(address,uint256)" "$EVM_BRIDGE" "$AMOUNT" \
        --rpc-url "$SEPOLIA_RPC_URL" "${WALLET_ARGS[@]}" --json | python3 -c "import sys,json; d=json.load(sys.stdin); print(f'  tx: {d[\"transactionHash\"]}')"

    # Bridge
    print_info "Sending bridge transaction..."
    local result
    result=$(cast send "$EVM_BRIDGE" "bridgeToStellar(address,uint256,string)(bytes32)" \
        "$PT_ADDRESS" "$AMOUNT" "$STELLAR_RECIPIENT" \
        --value "$GAS_PAYMENT" \
        --rpc-url "$SEPOLIA_RPC_URL" "${WALLET_ARGS[@]}" --json)

    local tx_hash
    tx_hash=$(echo "$result" | python3 -c "import sys,json; print(json.load(sys.stdin)['transactionHash'])")
    print_success "Bridge transaction sent!"
    print_info "TX Hash: $tx_hash"
    echo ""

    print_info "Next steps:"
    print_info "  1. Monitor relay: $0 monitor $tx_hash"
    print_info "  2. Or check Axelarscan: https://testnet.axelarscan.io/gmp/$tx_hash"
    print_info "  3. After relay, check Stellar recipient balance"
}

# ─── MONITOR AXELAR GMP ──────────────────────────────────

cmd_monitor() {
    local TX_HASH="${1:?Usage: $0 monitor <tx_hash>}"

    print_info "=== Monitoring Axelar GMP ==="
    print_info "TX: $TX_HASH"
    echo ""

    local max_attempts=60
    local attempt=0

    while [ $attempt -lt $max_attempts ]; do
        local response
        response=$(curl -s "https://testnet.api.axelarscan.io/gmp/searchGMP?txHash=$TX_HASH" 2>/dev/null)

        local status
        status=$(echo "$response" | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    if 'data' in d and len(d['data']) > 0:
        msg = d['data'][0]
        status = msg.get('status', 'unknown')
        print(status)
    else:
        print('not_found')
except:
    print('error')
" 2>/dev/null || echo "error")

        case "$status" in
            executed)
                print_success "Message delivered successfully!"
                echo "$response" | python3 -c "
import sys, json
d = json.load(sys.stdin)['data'][0]
print(f\"  Source Chain: {d.get('call', {}).get('chain', 'N/A')}\")
print(f\"  Dest Chain:   {d.get('call', {}).get('returnValues', {}).get('destinationChain', 'N/A')}\")
print(f\"  Status:       {d.get('status', 'N/A')}\")
" 2>/dev/null
                return 0
                ;;
            error)
                print_error "Message execution failed!"
                return 1
                ;;
            not_found)
                print_info "[$attempt/$max_attempts] Not indexed yet... waiting 10s"
                ;;
            *)
                print_info "[$attempt/$max_attempts] Status: $status ... waiting 10s"
                ;;
        esac

        attempt=$((attempt + 1))
        sleep 10
    done

    print_warning "Timeout after $max_attempts attempts. Check manually:"
    print_info "https://testnet.axelarscan.io/gmp/$TX_HASH"
}

# ─── BRIDGE STELLAR → EVM ────────────────────────────────

cmd_bridge_back() {
    print_info "=== Bridge Stellar → EVM ==="
    echo ""
    load_deployments

    local WRAPPED_PT="${WRAPPED_PT:?WRAPPED_PT env var is required (Stellar wrapped PT address)}"
    local EVM_RECIPIENT="${EVM_RECIPIENT:?EVM_RECIPIENT env var is required (20-byte hex)}"
    local AMOUNT="${BRIDGE_AMOUNT:-1000000000000000000}"
    local TARGET_CHAIN_ID="${TARGET_CHAIN_ID:-11155111}" # Sepolia
    local GAS_AMOUNT="${GAS_AMOUNT:-10000000000}" # 10B gas tokens (covers Axelar relay)

    # Remove 0x prefix from EVM recipient for BytesN<20>
    local recipient_hex="${EVM_RECIPIENT#0x}"

    print_info "Wrapped PT:    $WRAPPED_PT"
    print_info "Amount:        $AMOUNT"
    print_info "EVM Recipient: $EVM_RECIPIENT"
    print_info "Target Chain:  $TARGET_CHAIN_ID"
    echo ""

    local sender_address
    sender_address=$(stellar keys address "$SOURCE")

    print_info "Sending bridge_back_to_evm transaction..."
    local result
    result=$(invoke "$STELLAR_BRIDGE" bridge_back_to_evm \
        --sender "$sender_address" \
        --wrapped_pt "$WRAPPED_PT" \
        --amount "$AMOUNT" \
        --target_chain_id "$TARGET_CHAIN_ID" \
        --evm_recipient "$recipient_hex" \
        --gas_amount "$GAS_AMOUNT" 2>&1)

    print_success "Bridge transaction sent!"
    print_info "Result: $result"
    echo ""
    print_info "Monitor on Axelarscan for relay to EVM"
}

# ─── FULL E2E TEST ────────────────────────────────────────

cmd_full() {
    print_info "=== Full E2E Test ==="
    echo ""
    load_deployments
    require_var SEPOLIA_RPC_URL
    resolve_evm_wallet

    local sender
    sender=$(cast wallet address "${WALLET_ARGS[@]}")
    local stellar_recipient
    stellar_recipient=$(stellar keys address "$SOURCE")

    print_info "EVM Sender:        $sender"
    print_info "Stellar Recipient: $stellar_recipient"
    echo ""

    # Step 1: Deploy mock PT if not provided
    local PT_ADDRESS="${PT_ADDRESS:-}"
    if [ -z "$PT_ADDRESS" ]; then
        print_info "Step 1: Deploying mock PT on Sepolia..."
        # DeployMockPT.s.sol reads PRIVATE_KEY via vm.envUint — decrypt from keystore
        local pk
        pk=$(cast wallet decrypt-keystore "$EVM_KEYSTORE" --unsafe-password "${EVM_KEYSTORE_PASS:-}" 2>&1 | grep -oP '0x[a-fA-F0-9]+')
        if [ -z "$pk" ]; then
            print_error "Failed to decrypt keystore"
            exit 1
        fi
        local deploy_result
        deploy_result=$(cd "$PROJECT_ROOT/contracts/evm" && \
            PRIVATE_KEY="$pk" \
            forge script script/DeployMockPT.s.sol:DeployMockPTScript \
                --rpc-url "$SEPOLIA_RPC_URL" \
                --broadcast 2>&1)

        PT_ADDRESS=$(echo "$deploy_result" | grep -oP '"contractAddress":"0x[a-fA-F0-9]+"' | head -1 | grep -oP '0x[a-fA-F0-9]+')

        if [ -z "$PT_ADDRESS" ]; then
            print_error "Failed to deploy mock PT. Output:"
            echo "$deploy_result"
            exit 1
        fi
        print_success "Mock PT deployed: $PT_ADDRESS"
    else
        print_info "Step 1: Using existing PT: $PT_ADDRESS"
    fi
    echo ""

    # Step 2: Bridge to Stellar
    print_info "Step 2: Bridging EVM → Stellar..."
    BRIDGE_AMOUNT="${BRIDGE_AMOUNT:-100000000000000000}" # 0.1 token
    GAS_PAYMENT="${GAS_PAYMENT:-10000000000000000}" # 0.01 ETH

    # Approve
    cast send "$PT_ADDRESS" "approve(address,uint256)" "$EVM_BRIDGE" "$BRIDGE_AMOUNT" \
        --rpc-url "$SEPOLIA_RPC_URL" "${WALLET_ARGS[@]}" > /dev/null 2>&1
    print_info "  Approved PT tokens"

    # Bridge
    local bridge_result
    bridge_result=$(cast send "$EVM_BRIDGE" "bridgeToStellar(address,uint256,string)" \
        "$PT_ADDRESS" "$BRIDGE_AMOUNT" "$stellar_recipient" \
        --value "$GAS_PAYMENT" \
        --rpc-url "$SEPOLIA_RPC_URL" "${WALLET_ARGS[@]}" --json 2>&1)

    local tx_hash
    tx_hash=$(echo "$bridge_result" | python3 -c "import sys,json; print(json.load(sys.stdin)['transactionHash'])" 2>/dev/null)

    if [ -z "$tx_hash" ]; then
        print_error "Bridge transaction failed. Output:"
        echo "$bridge_result"
        exit 1
    fi

    print_success "Bridge TX: $tx_hash"
    echo ""

    # Step 3: Monitor relay
    print_info "Step 3: Monitoring Axelar relay..."
    print_info "  Track at: https://testnet.axelarscan.io/gmp/$tx_hash"
    cmd_monitor "$tx_hash"

    echo ""
    print_success "=== E2E Test Complete ==="
}

# ─── QUERY WRAPPED PT ─────────────────────────────────────

cmd_query_wrapped_pt() {
    print_info "=== Query Wrapped PT on Stellar ==="
    echo ""
    load_deployments

    local PT_ADDRESS="${PT_ADDRESS:?PT_ADDRESS env var is required (EVM PT address, 0x...)}"
    local CHAIN_ID="${SOURCE_CHAIN_ID:-11155111}" # Sepolia

    # Remove 0x prefix and pad to 20 bytes
    local pt_hex="${PT_ADDRESS#0x}"
    pt_hex=$(echo "$pt_hex" | tr '[:upper:]' '[:lower:]')

    print_info "Looking up wrapped PT for EVM PT: $PT_ADDRESS (chain: $CHAIN_ID)"

    local result
    result=$(invoke "$STELLAR_BRIDGE" get_wrapped_pt \
        --origin_chain_id "$CHAIN_ID" \
        --origin_address "$pt_hex" 2>&1) || true

    if [ -z "$result" ] || echo "$result" | grep -qi "error\|none\|null"; then
        print_warning "No wrapped PT found. Bridge EVM→Stellar first to create one."
        return 1
    fi

    # Clean the result (remove quotes if present)
    result=$(echo "$result" | tr -d '"' | tr -d ' ')
    print_success "Wrapped PT address: $result"

    # Query balance for the current account
    local account_address
    account_address=$(stellar keys address "$SOURCE")

    local balance
    balance=$(stellar contract invoke \
        --network "$NETWORK" \
        --source "$SOURCE" \
        --id "$result" \
        -- balance --id "$account_address" 2>/dev/null) || balance="0"

    print_info "Balance for $account_address: $balance"
    echo "$result"
}

# ─── FULL ROUND-TRIP: EVM → STELLAR → EVM → STELLAR ──────

cmd_round_trip() {
    print_info "========================================="
    print_info "  Full Round-Trip E2E Test"
    print_info "  EVM → Stellar → EVM → Stellar"
    print_info "========================================="
    echo ""
    load_deployments
    require_var SEPOLIA_RPC_URL
    resolve_evm_wallet

    local evm_sender
    evm_sender=$(cast wallet address "${WALLET_ARGS[@]}")
    local stellar_address
    stellar_address=$(stellar keys address "$SOURCE")

    print_info "EVM Sender:     $evm_sender"
    print_info "Stellar Account: $stellar_address"
    echo ""

    # ── Step 1: Deploy or reuse mock PT on Sepolia ─────────
    local PT_ADDRESS="${PT_ADDRESS:-}"
    if [ -z "$PT_ADDRESS" ]; then
        print_info "Step 1: Deploying mock PT on Sepolia..."
        local pk
        pk=$(cast wallet decrypt-keystore "$EVM_KEYSTORE" --unsafe-password "${EVM_KEYSTORE_PASS:-}" 2>&1 | grep -oP '0x[a-fA-F0-9]+')
        if [ -z "$pk" ]; then
            print_error "Failed to decrypt keystore"
            exit 1
        fi
        local deploy_result
        deploy_result=$(cd "$PROJECT_ROOT/contracts/evm" && \
            PRIVATE_KEY="$pk" \
            forge script script/DeployMockPT.s.sol:DeployMockPTScript \
                --rpc-url "$SEPOLIA_RPC_URL" \
                --broadcast 2>&1)

        PT_ADDRESS=$(echo "$deploy_result" | grep -oP '"contractAddress":"0x[a-fA-F0-9]+"' | head -1 | grep -oP '0x[a-fA-F0-9]+')

        if [ -z "$PT_ADDRESS" ]; then
            print_error "Failed to deploy mock PT. Output:"
            echo "$deploy_result"
            exit 1
        fi
        print_success "Mock PT deployed: $PT_ADDRESS"
    else
        print_info "Step 1: Using existing PT: $PT_ADDRESS"
    fi

    # Check initial EVM balance
    local evm_balance_start
    evm_balance_start=$(cast call "$PT_ADDRESS" "balanceOf(address)(uint256)" "$evm_sender" --rpc-url "$SEPOLIA_RPC_URL")
    print_info "EVM PT balance: $evm_balance_start"
    echo ""

    # ── Step 2: Bridge EVM → Stellar (seed wrapped PT) ─────
    BRIDGE_AMOUNT="${BRIDGE_AMOUNT:-100000000000000000}" # 0.1 token
    GAS_PAYMENT="${GAS_PAYMENT:-10000000000000000}" # 0.01 ETH

    print_info "Step 2: Bridging EVM → Stellar ($BRIDGE_AMOUNT wei)..."

    cast send "$PT_ADDRESS" "approve(address,uint256)" "$EVM_BRIDGE" "$BRIDGE_AMOUNT" \
        --rpc-url "$SEPOLIA_RPC_URL" "${WALLET_ARGS[@]}" > /dev/null 2>&1
    print_info "  Approved PT tokens"

    local bridge1_result
    bridge1_result=$(cast send "$EVM_BRIDGE" "bridgeToStellar(address,uint256,string)" \
        "$PT_ADDRESS" "$BRIDGE_AMOUNT" "$stellar_address" \
        --value "$GAS_PAYMENT" \
        --rpc-url "$SEPOLIA_RPC_URL" "${WALLET_ARGS[@]}" --json 2>&1)

    local tx1_hash
    tx1_hash=$(echo "$bridge1_result" | python3 -c "import sys,json; print(json.load(sys.stdin)['transactionHash'])" 2>/dev/null)

    if [ -z "$tx1_hash" ]; then
        print_error "EVM→Stellar bridge failed. Output:"
        echo "$bridge1_result"
        exit 1
    fi

    print_success "EVM→Stellar TX: $tx1_hash"
    print_info "  Track: https://testnet.axelarscan.io/gmp/$tx1_hash"
    echo ""

    # Wait for Axelar relay
    print_info "Step 2b: Waiting for Axelar relay (EVM→Stellar)..."
    if ! cmd_monitor "$tx1_hash"; then
        print_error "Relay failed or timed out. Check Axelarscan manually."
        exit 1
    fi
    echo ""

    # ── Step 3: Query wrapped PT on Stellar ────────────────
    print_info "Step 3: Querying wrapped PT on Stellar..."

    local pt_hex="${PT_ADDRESS#0x}"
    pt_hex=$(echo "$pt_hex" | tr '[:upper:]' '[:lower:]')

    local wrapped_pt
    wrapped_pt=$(invoke "$STELLAR_BRIDGE" get_wrapped_pt \
        --origin_chain_id 11155111 \
        --origin_address "$pt_hex" 2>&1) || true

    wrapped_pt=$(echo "$wrapped_pt" | tr -d '"' | tr -d ' ')

    if [ -z "$wrapped_pt" ] || echo "$wrapped_pt" | grep -qi "error\|none"; then
        print_error "Wrapped PT not found on Stellar. Relay may not have completed."
        print_info "Check Axelarscan: https://testnet.axelarscan.io/gmp/$tx1_hash"
        exit 1
    fi

    print_success "Wrapped PT: $wrapped_pt"

    # Query wrapped PT balance
    local stellar_balance
    stellar_balance=$(stellar contract invoke \
        --network "$NETWORK" \
        --source "$SOURCE" \
        --id "$wrapped_pt" \
        -- balance --id "$stellar_address" 2>/dev/null) || stellar_balance="0"

    print_info "Stellar wrapped PT balance: $stellar_balance"

    if [ "$stellar_balance" = "0" ] || [ "$stellar_balance" = "\"0\"" ]; then
        print_error "Zero wrapped PT balance. Minting may have failed."
        exit 1
    fi
    echo ""

    # ── Step 4: Bridge Stellar → EVM ──────────────────────
    # Bridge back half of what was received
    local bridge_back_amount
    bridge_back_amount=$(echo "$stellar_balance" | tr -d '"')
    # Use half the balance
    bridge_back_amount=$((bridge_back_amount / 2))

    print_info "Step 4: Bridging Stellar → EVM ($bridge_back_amount units)..."

    local recipient_hex="${evm_sender#0x}"

    local bridge_back_result
    bridge_back_result=$(invoke "$STELLAR_BRIDGE" bridge_back_to_evm \
        --sender "$stellar_address" \
        --wrapped_pt "$wrapped_pt" \
        --amount "$bridge_back_amount" \
        --target_chain_id 11155111 \
        --evm_recipient "$recipient_hex" \
        --gas_amount 0 2>&1)

    print_success "Stellar→EVM bridge sent!"
    print_info "Result: $bridge_back_result"
    echo ""

    # The Axelar relay for Stellar→EVM may take time
    # We cannot easily get the Axelar GMP tx hash from the Stellar side,
    # so we poll the EVM locked balance to detect when unlock happens
    print_info "Step 4b: Waiting for Axelar relay (Stellar→EVM)..."
    print_info "  Monitoring EVM locked balance for changes..."

    local locked_before
    locked_before=$(cast call "$EVM_BRIDGE" "lockedBalance(address)(uint256)" "$PT_ADDRESS" --rpc-url "$SEPOLIA_RPC_URL")
    print_info "  Locked before: $locked_before"

    local attempt=0
    local max_attempts=60
    while [ $attempt -lt $max_attempts ]; do
        local locked_now
        locked_now=$(cast call "$EVM_BRIDGE" "lockedBalance(address)(uint256)" "$PT_ADDRESS" --rpc-url "$SEPOLIA_RPC_URL")

        if [ "$locked_now" != "$locked_before" ]; then
            print_success "Unlock detected! Locked balance changed: $locked_before → $locked_now"
            break
        fi

        # Also check EVM user balance
        local evm_balance_now
        evm_balance_now=$(cast call "$PT_ADDRESS" "balanceOf(address)(uint256)" "$evm_sender" --rpc-url "$SEPOLIA_RPC_URL")

        if [ "$evm_balance_now" != "$evm_balance_start" ]; then
            print_success "PT tokens received on EVM! Balance: $evm_balance_now"
            break
        fi

        print_info "  [$attempt/$max_attempts] Waiting... (locked=$locked_now)"
        attempt=$((attempt + 1))
        sleep 15
    done

    if [ $attempt -ge $max_attempts ]; then
        print_warning "Timeout waiting for Stellar→EVM relay. Check Axelarscan manually."
        print_info "You can resume from Step 5 once the relay completes."
    fi

    local evm_balance_after_return
    evm_balance_after_return=$(cast call "$PT_ADDRESS" "balanceOf(address)(uint256)" "$evm_sender" --rpc-url "$SEPOLIA_RPC_URL")
    print_info "EVM PT balance after return: $evm_balance_after_return"
    echo ""

    # ── Step 5: Bridge EVM → Stellar again (complete round-trip) ──
    print_info "Step 5: Bridging EVM → Stellar again (completing round-trip)..."

    # Bridge the returned amount back to Stellar
    local return_amount="$bridge_back_amount"

    cast send "$PT_ADDRESS" "approve(address,uint256)" "$EVM_BRIDGE" "$return_amount" \
        --rpc-url "$SEPOLIA_RPC_URL" "${WALLET_ARGS[@]}" > /dev/null 2>&1

    local bridge3_result
    bridge3_result=$(cast send "$EVM_BRIDGE" "bridgeToStellar(address,uint256,string)" \
        "$PT_ADDRESS" "$return_amount" "$stellar_address" \
        --value "$GAS_PAYMENT" \
        --rpc-url "$SEPOLIA_RPC_URL" "${WALLET_ARGS[@]}" --json 2>&1)

    local tx3_hash
    tx3_hash=$(echo "$bridge3_result" | python3 -c "import sys,json; print(json.load(sys.stdin)['transactionHash'])" 2>/dev/null)

    if [ -z "$tx3_hash" ]; then
        print_error "Return EVM→Stellar bridge failed. Output:"
        echo "$bridge3_result"
        exit 1
    fi

    print_success "EVM→Stellar return TX: $tx3_hash"
    print_info "  Track: https://testnet.axelarscan.io/gmp/$tx3_hash"
    echo ""

    print_info "Step 5b: Waiting for Axelar relay (EVM→Stellar return)..."
    if ! cmd_monitor "$tx3_hash"; then
        print_warning "Relay timed out. Check Axelarscan manually."
    fi
    echo ""

    # ── Step 6: Final verification ─────────────────────────
    print_info "Step 6: Final verification..."

    local final_evm_balance
    final_evm_balance=$(cast call "$PT_ADDRESS" "balanceOf(address)(uint256)" "$evm_sender" --rpc-url "$SEPOLIA_RPC_URL")

    local final_stellar_balance
    final_stellar_balance=$(stellar contract invoke \
        --network "$NETWORK" \
        --source "$SOURCE" \
        --id "$wrapped_pt" \
        -- balance --id "$stellar_address" 2>/dev/null) || final_stellar_balance="error"

    local final_locked
    final_locked=$(cast call "$EVM_BRIDGE" "lockedBalance(address)(uint256)" "$PT_ADDRESS" --rpc-url "$SEPOLIA_RPC_URL")

    echo ""
    print_info "========================================="
    print_info "  Round-Trip Results"
    print_info "========================================="
    print_info "EVM PT:           $PT_ADDRESS"
    print_info "Stellar Wrapped:  $wrapped_pt"
    echo ""
    print_info "EVM balance start:  $evm_balance_start"
    print_info "EVM balance final:  $final_evm_balance"
    print_info "Stellar balance:    $final_stellar_balance"
    print_info "EVM locked:         $final_locked"
    echo ""
    print_success "========================================="
    print_success "  Round-Trip E2E Test Complete!"
    print_success "========================================="
}

# ─── NATIVE STELLAR PT: DEPLOY & REGISTER ────────────────

cmd_deploy_native_pt() {
    print_info "=== Deploy & Register Native Stellar PT ==="
    echo ""
    load_deployments

    local WASM_PATH="$PROJECT_ROOT/contracts/stellar/target/wasm32v1-none/release/wrapped_pt.wasm"
    if [ ! -f "$WASM_PATH" ]; then
        print_error "WASM not found: $WASM_PATH"
        print_info "Build first: cd contracts/stellar && stellar contract build"
        exit 1
    fi

    local deployer
    deployer=$(stellar keys address "$SOURCE")

    local MATURITY="${MATURITY:-1743638400}"  # Apr 3 2025 default
    local DECIMALS="${NATIVE_PT_DECIMALS:-7}"
    local SYMBOL="${NATIVE_PT_SYMBOL:-snPT-TEST}"

    print_info "Deployer:  $deployer"
    print_info "Decimals:  $DECIMALS"
    print_info "Symbol:    $SYMBOL"
    print_info "Maturity:  $MATURITY"
    echo ""

    # Deploy token contract
    print_info "Step 1: Deploying native PT token..."
    local native_pt
    native_pt=$(stellar contract deploy \
        --network "$NETWORK" \
        --source "$SOURCE" \
        --wasm "$WASM_PATH" 2>&1 | tail -1)

    if [ -z "$native_pt" ] || echo "$native_pt" | grep -qi "error"; then
        print_error "Deploy failed: $native_pt"
        exit 1
    fi
    print_success "Native PT deployed: $native_pt"

    # Get raw 32-byte contract ID
    local contract_id
    contract_id=$(python3 -c "
import base64
raw = base64.b32decode('$native_pt')
print(raw[1:33].hex())
")
    print_info "Contract ID (hex): $contract_id"

    # Initialize token (set deployer as both admin and bridge so we can mint)
    print_info "Step 2: Initializing token..."
    invoke "$native_pt" initialize \
        --admin "$deployer" \
        --bridge "$deployer" \
        --decimals "$DECIMALS" \
        --name "\"Stellar Native PT Test\"" \
        --symbol "\"$SYMBOL\"" \
        --origin_chain_id 0 \
        --origin_address 0000000000000000000000000000000000000000000000000000000000000000 \
        --maturity "$MATURITY" > /dev/null 2>&1
    print_success "Token initialized"

    # Mint test tokens
    local MINT_AMOUNT="${MINT_AMOUNT:-10000000000}"  # 1000 tokens (7 dec)
    print_info "Step 3: Minting $MINT_AMOUNT units..."
    invoke "$native_pt" mint \
        --to "$deployer" \
        --amount "$MINT_AMOUNT" > /dev/null 2>&1
    print_success "Minted $MINT_AMOUNT to $deployer"

    echo ""
    print_success "=== Native PT Ready ==="
    print_info "Address: $native_pt"
    print_info "Contract ID: $contract_id"
    print_info ""
    print_info "Export for next steps:"
    print_info "  export NATIVE_PT=$native_pt"
    print_info "  export NATIVE_PT_CONTRACT_ID=$contract_id"
}

# ─── NATIVE STELLAR PT → EVM ─────────────────────────────

cmd_bridge_native_to_evm() {
    print_info "=== Bridge Native Stellar PT → EVM (Type 3) ==="
    echo ""
    load_deployments

    local NATIVE_PT="${NATIVE_PT:?NATIVE_PT env var is required}"
    local EVM_RECIPIENT="${EVM_RECIPIENT:?EVM_RECIPIENT env var is required (0x...)}"
    local AMOUNT="${BRIDGE_AMOUNT:-1000000000}" # 100 tokens (7 dec) default
    local TARGET_CHAIN_ID="${TARGET_CHAIN_ID:-11155111}" # Sepolia
    local GAS_AMOUNT="${GAS_AMOUNT:-10000000000}" # 10B gas tokens (covers Axelar relay)

    local sender
    sender=$(stellar keys address "$SOURCE")

    # Remove 0x prefix for BytesN<20>
    local recipient_hex="${EVM_RECIPIENT#0x}"

    print_info "Sender:        $sender"
    print_info "Native PT:     $NATIVE_PT"
    print_info "Amount:        $AMOUNT"
    print_info "EVM Recipient: $EVM_RECIPIENT"
    print_info "Target Chain:  $TARGET_CHAIN_ID"
    echo ""

    # Check balance
    local balance
    balance=$(invoke "$NATIVE_PT" balance --id "$sender" 2>/dev/null) || balance="0"
    balance=$(echo "$balance" | tr -d '"')
    print_info "Current balance: $balance"

    if [ "$balance" = "0" ]; then
        print_error "No native PT balance. Deploy one first: $0 deploy-native-pt"
        exit 1
    fi

    # Bridge
    print_info "Calling bridge_native_pt_to_evm..."
    local result
    result=$(invoke "$STELLAR_BRIDGE" bridge_native_pt_to_evm \
        --sender "$sender" \
        --pt_address "$NATIVE_PT" \
        --amount "$AMOUNT" \
        --target_chain_id "$TARGET_CHAIN_ID" \
        --evm_recipient "$recipient_hex" \
        --gas_amount "$GAS_AMOUNT" 2>&1)

    if echo "$result" | grep -qi "error\|failed"; then
        print_error "Bridge failed: $result"
        exit 1
    fi

    print_success "Bridge transaction sent!"
    print_info "Result: $result"
    echo ""

    # Verify locked balance
    local locked
    locked=$(invoke "$STELLAR_BRIDGE" get_native_pt_locked \
        --pt_address "$NATIVE_PT" 2>/dev/null) || locked="error"
    print_info "Locked balance: $locked"

    echo ""
    print_info "Next steps:"
    print_info "  1. Monitor Axelar relay on https://testnet.axelarscan.io"
    print_info "  2. After relay, check EVM for wrapped token:"
    print_info "     cast call \$BRIDGE 'wrappedStellarPts(string)(address)' \$NATIVE_PT --rpc-url \$SEPOLIA_RPC_URL"
}

# ─── MONITOR EVM WRAPPED STELLAR PT ──────────────────────

cmd_monitor_evm_wrapped() {
    print_info "=== Monitor Wrapped Stellar PT on EVM ==="
    echo ""
    load_deployments
    require_var SEPOLIA_RPC_URL

    local NATIVE_PT_ADDR="${NATIVE_PT:?NATIVE_PT env var required (56-char strkey)}"

    print_info "Checking wrappedStellarPts for: $NATIVE_PT_ADDR"

    local max_attempts="${MONITOR_ATTEMPTS:-60}"
    local attempt=0

    while [ $attempt -lt $max_attempts ]; do
        local wrapped
        wrapped=$(cast call "$EVM_BRIDGE" "wrappedStellarPts(string)(address)" "$NATIVE_PT_ADDR" \
            --rpc-url "$SEPOLIA_RPC_URL" 2>/dev/null)

        if [ "$wrapped" != "0x0000000000000000000000000000000000000000" ] && [ -n "$wrapped" ]; then
            print_success "Wrapped token deployed: $wrapped"

            # Query balance
            local evm_sender
            evm_sender=$(cast wallet address --keystore "$HOME/.foundry/keystores/$EVM_KEYSTORE" --password "${EVM_KEYSTORE_PASS:-}" 2>/dev/null)

            if [ -n "$evm_sender" ]; then
                local balance
                balance=$(cast call "$wrapped" "balanceOf(address)(uint256)" "$evm_sender" --rpc-url "$SEPOLIA_RPC_URL")
                print_info "Balance for $evm_sender: $balance"

                local name
                name=$(cast call "$wrapped" "name()(string)" --rpc-url "$SEPOLIA_RPC_URL")
                local symbol
                symbol=$(cast call "$wrapped" "symbol()(string)" --rpc-url "$SEPOLIA_RPC_URL")
                local decimals
                decimals=$(cast call "$wrapped" "decimals()(uint8)" --rpc-url "$SEPOLIA_RPC_URL")
                print_info "Token: $name ($symbol) - $decimals decimals"
            fi
            return 0
        fi

        print_info "[$attempt/$max_attempts] No wrapped token yet... waiting 15s"
        attempt=$((attempt + 1))
        sleep 15
    done

    print_warning "Timeout. Check Axelarscan manually."
}

# ─── BRIDGE WRAPPED STELLAR PT BACK (EVM → STELLAR) ──────

cmd_bridge_native_back() {
    print_info "=== Bridge Wrapped Stellar PT Back to Stellar (Type 4) ==="
    echo ""
    load_deployments
    require_var SEPOLIA_RPC_URL
    resolve_evm_wallet

    local NATIVE_PT_ADDR="${NATIVE_PT:?NATIVE_PT env var required (56-char strkey)}"
    local STELLAR_RECIPIENT="${STELLAR_RECIPIENT:-$(stellar keys address "$SOURCE")}"
    local AMOUNT="${BRIDGE_AMOUNT:-500000000}" # 50 tokens default
    local GAS_PAYMENT="${GAS_PAYMENT:-10000000000000000}" # 0.01 ETH

    # Get wrapped token address
    local wrapped
    wrapped=$(cast call "$EVM_BRIDGE" "wrappedStellarPts(string)(address)" "$NATIVE_PT_ADDR" \
        --rpc-url "$SEPOLIA_RPC_URL")

    if [ "$wrapped" = "0x0000000000000000000000000000000000000000" ]; then
        print_error "No wrapped token found for contract ID: $CONTRACT_ID"
        exit 1
    fi

    local evm_sender
    evm_sender=$(cast wallet address "${WALLET_ARGS[@]}")

    print_info "Wrapped Token: $wrapped"
    print_info "EVM Sender:    $evm_sender"
    print_info "Amount:        $AMOUNT"
    print_info "Stellar Recipient: $STELLAR_RECIPIENT"
    echo ""

    # Check balance
    local balance
    balance=$(cast call "$wrapped" "balanceOf(address)(uint256)" "$evm_sender" --rpc-url "$SEPOLIA_RPC_URL")
    print_info "Wrapped token balance: $balance"

    if [ "$balance" = "0" ]; then
        print_error "No wrapped token balance."
        exit 1
    fi

    # Approve
    print_info "Approving wrapped tokens..."
    cast send "$wrapped" "approve(address,uint256)" "$EVM_BRIDGE" "$AMOUNT" \
        --rpc-url "$SEPOLIA_RPC_URL" "${WALLET_ARGS[@]}" > /dev/null 2>&1

    # Bridge back
    print_info "Calling bridgeStellarPtBack..."
    local result
    result=$(cast send "$EVM_BRIDGE" "bridgeStellarPtBack(address,uint256,string)" \
        "$wrapped" "$AMOUNT" "$STELLAR_RECIPIENT" \
        --value "$GAS_PAYMENT" \
        --rpc-url "$SEPOLIA_RPC_URL" "${WALLET_ARGS[@]}" --json 2>&1)

    local tx_hash
    tx_hash=$(echo "$result" | python3 -c "import sys,json; print(json.load(sys.stdin)['transactionHash'])" 2>/dev/null)

    if [ -z "$tx_hash" ]; then
        print_error "Bridge back failed: $result"
        exit 1
    fi

    print_success "Bridge back TX: $tx_hash"
    print_info "Track: https://testnet.axelarscan.io/gmp/$tx_hash"
    echo ""
    print_info "After relay, check Stellar native PT balance:"
    print_info "  stellar contract invoke --network testnet --source \$STELLAR_ACCOUNT --id \$NATIVE_PT -- balance --id \$(stellar keys address \$STELLAR_ACCOUNT)"
    print_info ""
    print_info "Or monitor automatically:"
    print_info "  $0 monitor-native-back"
}

# ─── MONITOR NATIVE PT UNLOCK ON STELLAR ─────────────────

cmd_monitor_native_back() {
    print_info "=== Monitor Native PT Unlock on Stellar (Type 4) ==="
    echo ""
    load_deployments

    local NATIVE_PT="${NATIVE_PT:?NATIVE_PT env var required}"
    local stellar_address
    stellar_address=$(stellar keys address "$SOURCE")

    # Get current balances
    local balance_start
    balance_start=$(invoke "$NATIVE_PT" balance --id "$stellar_address" 2>/dev/null | tr -d '"')
    local locked_start
    locked_start=$(invoke "$STELLAR_BRIDGE" get_native_pt_locked --pt_address "$NATIVE_PT" 2>/dev/null | tr -d '"')

    print_info "Starting balances:"
    print_info "  User balance: $balance_start"
    print_info "  Bridge locked: $locked_start"
    echo ""

    local max_attempts="${MONITOR_ATTEMPTS:-80}"
    local attempt=0

    while [ $attempt -lt $max_attempts ]; do
        local balance_now
        balance_now=$(invoke "$NATIVE_PT" balance --id "$stellar_address" 2>/dev/null | tr -d '"')
        local locked_now
        locked_now=$(invoke "$STELLAR_BRIDGE" get_native_pt_locked --pt_address "$NATIVE_PT" 2>/dev/null | tr -d '"')

        if [ "$locked_now" != "$locked_start" ] || [ "$balance_now" != "$balance_start" ]; then
            print_success "Unlock detected!"
            print_info "  User balance: $balance_start → $balance_now"
            print_info "  Bridge locked: $locked_start → $locked_now"
            return 0
        fi

        print_info "[$attempt/$max_attempts] Waiting... (balance=$balance_now, locked=$locked_now)"
        attempt=$((attempt + 1))
        sleep 15
    done

    print_warning "Timeout. Check Axelarscan manually."
}

# ─── NATIVE STELLAR PT FULL E2E ──────────────────────────

cmd_native_full() {
    print_info "========================================="
    print_info "  Native Stellar PT Full E2E Test"
    print_info "  Stellar → EVM → Stellar"
    print_info "========================================="
    echo ""
    load_deployments
    require_var SEPOLIA_RPC_URL
    resolve_evm_wallet

    local evm_sender
    evm_sender=$(cast wallet address "${WALLET_ARGS[@]}")
    local stellar_address
    stellar_address=$(stellar keys address "$SOURCE")

    # ── Step 1: Deploy native PT if not provided ─────────
    local NATIVE_PT="${NATIVE_PT:-}"
    local NATIVE_PT_CONTRACT_ID="${NATIVE_PT_CONTRACT_ID:-}"

    if [ -z "$NATIVE_PT" ]; then
        print_info "Step 1: Deploying native PT..."
        cmd_deploy_native_pt
        # Re-read from the output (user should export)
        print_error "Export NATIVE_PT and NATIVE_PT_CONTRACT_ID, then rerun with native-full"
        exit 1
    fi

    print_info "Step 1: Using existing Native PT: $NATIVE_PT"
    print_info "  Contract ID: $NATIVE_PT_CONTRACT_ID"

    # Check starting balances
    local stellar_balance_start
    stellar_balance_start=$(invoke "$NATIVE_PT" balance --id "$stellar_address" 2>/dev/null | tr -d '"')
    print_info "  Stellar balance: $stellar_balance_start"
    echo ""

    # ── Step 2: Bridge Stellar → EVM ─────────────────────
    local BRIDGE_AMOUNT="${BRIDGE_AMOUNT:-1000000000}" # 100 tokens
    print_info "Step 2: Bridging Stellar → EVM ($BRIDGE_AMOUNT units)..."

    local recipient_hex="${evm_sender#0x}"
    invoke "$STELLAR_BRIDGE" bridge_native_pt_to_evm \
        --sender "$stellar_address" \
        --pt_address "$NATIVE_PT" \
        --amount "$BRIDGE_AMOUNT" \
        --target_chain_id 11155111 \
        --evm_recipient "$recipient_hex" \
        --gas_amount "${GAS_AMOUNT:-10000000000}" > /dev/null 2>&1

    print_success "Stellar → EVM bridge sent!"

    # Verify lock
    local locked
    locked=$(invoke "$STELLAR_BRIDGE" get_native_pt_locked --pt_address "$NATIVE_PT" 2>/dev/null | tr -d '"')
    print_info "  Locked balance: $locked"
    echo ""

    # ── Step 3: Wait for Axelar relay ────────────────────
    print_info "Step 3: Waiting for Axelar relay (Stellar → EVM)..."
    print_info "  Polling for wrapped token deployment on EVM..."

    local attempt=0
    local max_attempts=60
    local wrapped=""

    while [ $attempt -lt $max_attempts ]; do
        wrapped=$(cast call "$EVM_BRIDGE" "wrappedStellarPts(string)(address)" "$NATIVE_PT" \
            --rpc-url "$SEPOLIA_RPC_URL" 2>/dev/null)

        if [ "$wrapped" != "0x0000000000000000000000000000000000000000" ] && [ -n "$wrapped" ]; then
            local evm_balance
            evm_balance=$(cast call "$wrapped" "balanceOf(address)(uint256)" "$evm_sender" --rpc-url "$SEPOLIA_RPC_URL")
            if [ "$evm_balance" != "0" ]; then
                print_success "Wrapped token minted! Address: $wrapped"
                print_info "  EVM balance: $evm_balance"
                break
            fi
        fi

        print_info "  [$attempt/$max_attempts] Waiting... (15s)"
        attempt=$((attempt + 1))
        sleep 15
    done

    if [ $attempt -ge $max_attempts ]; then
        print_warning "Timeout waiting for Stellar→EVM relay."
        print_info "Check Axelarscan. Rerun with NATIVE_PT and NATIVE_PT_CONTRACT_ID set."
        exit 1
    fi
    echo ""

    # ── Step 4: Bridge back EVM → Stellar ────────────────
    local bridge_back_amount=$((BRIDGE_AMOUNT / 2))
    print_info "Step 4: Bridging back EVM → Stellar ($bridge_back_amount units)..."

    # Approve
    cast send "$wrapped" "approve(address,uint256)" "$EVM_BRIDGE" "$bridge_back_amount" \
        --rpc-url "$SEPOLIA_RPC_URL" "${WALLET_ARGS[@]}" > /dev/null 2>&1

    local result
    result=$(cast send "$EVM_BRIDGE" "bridgeStellarPtBack(address,uint256,string)" \
        "$wrapped" "$bridge_back_amount" "$stellar_address" \
        --value "10000000000000000" \
        --rpc-url "$SEPOLIA_RPC_URL" "${WALLET_ARGS[@]}" --json 2>&1)

    local tx_hash
    tx_hash=$(echo "$result" | python3 -c "import sys,json; print(json.load(sys.stdin)['transactionHash'])" 2>/dev/null)

    if [ -z "$tx_hash" ]; then
        print_error "Bridge back failed: $result"
        exit 1
    fi

    print_success "EVM → Stellar bridge TX: $tx_hash"
    print_info "  Track: https://testnet.axelarscan.io/gmp/$tx_hash"
    echo ""

    # ── Step 5: Wait for return relay ────────────────────
    print_info "Step 5: Waiting for Axelar relay (EVM → Stellar)..."

    local locked_before="$locked"
    attempt=0
    while [ $attempt -lt $max_attempts ]; do
        local locked_now
        locked_now=$(invoke "$STELLAR_BRIDGE" get_native_pt_locked --pt_address "$NATIVE_PT" 2>/dev/null | tr -d '"')

        if [ "$locked_now" != "$locked_before" ]; then
            print_success "Unlock detected! Locked: $locked_before → $locked_now"
            break
        fi

        local stellar_bal_now
        stellar_bal_now=$(invoke "$NATIVE_PT" balance --id "$stellar_address" 2>/dev/null | tr -d '"')

        if [ "$stellar_bal_now" != "$stellar_balance_start" ]; then
            print_success "Tokens returned! Balance: $stellar_bal_now"
            break
        fi

        print_info "  [$attempt/$max_attempts] Waiting... (locked=$locked_now)"
        attempt=$((attempt + 1))
        sleep 15
    done

    if [ $attempt -ge $max_attempts ]; then
        print_warning "Timeout waiting for EVM→Stellar relay."
    fi
    echo ""

    # ── Step 6: Final verification ───────────────────────
    print_info "Step 6: Final verification..."

    local final_stellar_balance
    final_stellar_balance=$(invoke "$NATIVE_PT" balance --id "$stellar_address" 2>/dev/null | tr -d '"')

    local final_locked
    final_locked=$(invoke "$STELLAR_BRIDGE" get_native_pt_locked --pt_address "$NATIVE_PT" 2>/dev/null | tr -d '"')

    local final_evm_balance
    final_evm_balance=$(cast call "$wrapped" "balanceOf(address)(uint256)" "$evm_sender" --rpc-url "$SEPOLIA_RPC_URL")

    echo ""
    print_info "========================================="
    print_info "  Native PT Round-Trip Results"
    print_info "========================================="
    print_info "Native PT:         $NATIVE_PT"
    print_info "Wrapped ERC20:     $wrapped"
    echo ""
    print_info "Stellar start:     $stellar_balance_start"
    print_info "Stellar final:     $final_stellar_balance"
    print_info "EVM wrapped bal:   $final_evm_balance"
    print_info "Stellar locked:    $final_locked"
    echo ""
    print_success "========================================="
    print_success "  Native PT E2E Test Complete!"
    print_success "========================================="
}

# ─── PARALLEL: ALL E2E TESTS ─────────────────────────────

cmd_parallel() {
    print_info "========================================="
    print_info "  Parallel E2E Tests"
    print_info "  Running EVM→Stellar and Stellar→EVM"
    print_info "  simultaneously"
    print_info "========================================="
    echo ""
    load_deployments
    require_var SEPOLIA_RPC_URL
    resolve_evm_wallet

    local evm_sender
    evm_sender=$(cast wallet address "${WALLET_ARGS[@]}")
    local stellar_address
    stellar_address=$(stellar keys address "$SOURCE")

    local NATIVE_PT="${NATIVE_PT:?NATIVE_PT env var required}"
    local NATIVE_PT_CONTRACT_ID="${NATIVE_PT_CONTRACT_ID:?NATIVE_PT_CONTRACT_ID env var required}"
    local PT_ADDRESS="${PT_ADDRESS:?PT_ADDRESS env var required (EVM mock PT)}"

    local recipient_hex="${evm_sender#0x}"

    BRIDGE_AMOUNT="${BRIDGE_AMOUNT:-100000000000000000}" # 0.1 EVM token
    local STELLAR_AMOUNT="${STELLAR_BRIDGE_AMOUNT:-1000000000}" # 100 Stellar tokens
    GAS_PAYMENT="${GAS_PAYMENT:-10000000000000000}" # 0.01 ETH

    # ── Launch EVM → Stellar ─────────────────────────────
    print_info "[1/2] Bridging EVM → Stellar..."
    cast send "$PT_ADDRESS" "approve(address,uint256)" "$EVM_BRIDGE" "$BRIDGE_AMOUNT" \
        --rpc-url "$SEPOLIA_RPC_URL" "${WALLET_ARGS[@]}" > /dev/null 2>&1

    local evm_result
    evm_result=$(cast send "$EVM_BRIDGE" "bridgeToStellar(address,uint256,string)" \
        "$PT_ADDRESS" "$BRIDGE_AMOUNT" "$stellar_address" \
        --value "$GAS_PAYMENT" \
        --rpc-url "$SEPOLIA_RPC_URL" "${WALLET_ARGS[@]}" --json 2>&1)

    local evm_tx
    evm_tx=$(echo "$evm_result" | python3 -c "import sys,json; print(json.load(sys.stdin)['transactionHash'])" 2>/dev/null)
    print_success "EVM→Stellar TX: $evm_tx"

    # ── Launch Stellar → EVM ─────────────────────────────
    print_info "[2/2] Bridging Stellar → EVM..."
    invoke "$STELLAR_BRIDGE" bridge_native_pt_to_evm \
        --sender "$stellar_address" \
        --pt_address "$NATIVE_PT" \
        --amount "$STELLAR_AMOUNT" \
        --target_chain_id 11155111 \
        --evm_recipient "$recipient_hex" \
        --gas_amount "${GAS_AMOUNT:-10000000000}" > /dev/null 2>&1
    print_success "Stellar→EVM bridge sent!"

    echo ""
    print_info "Both bridges launched! Now monitoring..."
    print_info "  EVM→Stellar: https://testnet.axelarscan.io/gmp/$evm_tx"
    print_info "  Stellar→EVM: Check Axelarscan for gateway contract_called events"
    echo ""

    # ── Monitor both ─────────────────────────────────────
    local evm_relay_done=false
    local stellar_relay_done=false
    local attempt=0
    local max_attempts=60

    local evm_locked_before
    evm_locked_before=$(cast call "$EVM_BRIDGE" "lockedBalance(address)(uint256)" "$PT_ADDRESS" --rpc-url "$SEPOLIA_RPC_URL")

    while [ $attempt -lt $max_attempts ]; do
        # Check EVM→Stellar relay
        if [ "$evm_relay_done" = false ]; then
            local status
            status=$(curl -s "https://testnet.api.axelarscan.io/gmp/searchGMP?txHash=$evm_tx" 2>/dev/null | \
                python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    if 'data' in d and len(d['data']) > 0:
        print(d['data'][0].get('status', 'unknown'))
    else:
        print('not_found')
except:
    print('error')
" 2>/dev/null || echo "error")

            if [ "$status" = "executed" ]; then
                print_success "[EVM→Stellar] Relay complete!"
                evm_relay_done=true
            fi
        fi

        # Check Stellar→EVM relay
        if [ "$stellar_relay_done" = false ]; then
            local wrapped
            wrapped=$(cast call "$EVM_BRIDGE" "wrappedStellarPts(string)(address)" "$NATIVE_PT" \
                --rpc-url "$SEPOLIA_RPC_URL" 2>/dev/null)
            if [ "$wrapped" != "0x0000000000000000000000000000000000000000" ] && [ -n "$wrapped" ]; then
                local evm_bal
                evm_bal=$(cast call "$wrapped" "balanceOf(address)(uint256)" "$evm_sender" --rpc-url "$SEPOLIA_RPC_URL" 2>/dev/null)
                if [ "$evm_bal" != "0" ]; then
                    print_success "[Stellar→EVM] Wrapped token minted! $wrapped (bal: $evm_bal)"
                    stellar_relay_done=true
                fi
            fi
        fi

        if [ "$evm_relay_done" = true ] && [ "$stellar_relay_done" = true ]; then
            echo ""
            print_success "Both relays complete!"
            break
        fi

        local pending=""
        [ "$evm_relay_done" = false ] && pending="EVM→Stellar"
        [ "$stellar_relay_done" = false ] && pending="$pending Stellar→EVM"
        print_info "[$attempt/$max_attempts] Waiting for: $pending (15s)"
        attempt=$((attempt + 1))
        sleep 15
    done

    if [ $attempt -ge $max_attempts ]; then
        print_warning "Timeout. Check Axelarscan manually."
    fi

    echo ""
    print_success "========================================="
    print_success "  Parallel E2E Test Complete!"
    print_success "========================================="
}

# ─── UPGRADE CONTRACTS ────────────────────────────────────

cmd_upgrade() {
    print_info "=== Upgrade Bridge Contracts ==="
    echo ""
    load_deployments

    local UPGRADE_STELLAR="${UPGRADE_STELLAR:-true}"
    local UPGRADE_EVM="${UPGRADE_EVM:-true}"

    # ── Stellar ──────────────────────────────────────────
    if [ "$UPGRADE_STELLAR" = "true" ]; then
        print_info "--- Upgrading Stellar Bridge ---"

        local bridge_wasm="$PROJECT_ROOT/contracts/stellar/target/wasm32v1-none/release/pt_bridge.wasm"
        if [ ! -f "$bridge_wasm" ]; then
            print_error "Bridge WASM not found. Build first: cd contracts/stellar && stellar contract build"
            exit 1
        fi

        print_info "Uploading bridge WASM..."
        local bridge_hash
        bridge_hash=$(stellar contract upload \
            --network "$NETWORK" \
            --source "$SOURCE" \
            --wasm "$bridge_wasm" 2>&1 | tail -1)
        print_info "WASM hash: $bridge_hash"

        print_info "Upgrading bridge contract..."
        invoke "$STELLAR_BRIDGE" upgrade --new_wasm_hash "$bridge_hash" > /dev/null 2>&1
        print_success "Stellar bridge upgraded"

        # Optionally upgrade messenger
        local messenger_wasm="$PROJECT_ROOT/contracts/stellar/target/wasm32v1-none/release/bridge_axelar.wasm"
        if [ -f "$messenger_wasm" ]; then
            print_info "Uploading messenger WASM..."
            local messenger_hash
            messenger_hash=$(stellar contract upload \
                --network "$NETWORK" \
                --source "$SOURCE" \
                --wasm "$messenger_wasm" 2>&1 | tail -1)
            print_info "Messenger WASM hash: $messenger_hash"
        fi
        echo ""
    fi

    # ── EVM ──────────────────────────────────────────────
    if [ "$UPGRADE_EVM" = "true" ]; then
        print_info "--- Upgrading EVM Contracts ---"
        require_var SEPOLIA_RPC_URL
        resolve_evm_wallet

        local pk
        pk=$(cast wallet decrypt-keystore "$EVM_KEYSTORE" --unsafe-password "${EVM_KEYSTORE_PASS:-}" 2>&1 | grep -oP '0x[a-fA-F0-9]+')
        if [ -z "$pk" ]; then
            print_error "Failed to decrypt keystore"
            exit 1
        fi

        local result
        result=$(cd "$PROJECT_ROOT/contracts/evm" && \
            PRIVATE_KEY="$pk" \
            BRIDGE_PROXY="$EVM_BRIDGE" \
            MESSENGER_PROXY="$EVM_MESSENGER" \
            forge script script/DeployProxy.s.sol:UpgradeScript \
                --rpc-url "$SEPOLIA_RPC_URL" \
                --broadcast 2>&1)

        if echo "$result" | grep -q "SUCCESSFUL"; then
            print_success "EVM contracts upgraded"
        else
            print_error "EVM upgrade failed:"
            echo "$result" | tail -10
            exit 1
        fi

        # Reconfigure (upgrade may clear storage for new string vars)
        # IMPORTANT: stellarBridgeAddress must be the MESSENGER, not the bridge.
        # Axelar gateway calls execute() on the destination, which is the messenger.
        print_info "Reconfiguring EVM bridge..."
        local stellar_messenger
        stellar_messenger=$(python3 -c "import json; print(json.load(open('$STELLAR_DEPLOY'))['contracts']['messenger_axelar'])")
        cast send "$EVM_BRIDGE" "setStellarChain(string)" "stellar-2026-q1-2" \
            --private-key "$pk" --rpc-url "$SEPOLIA_RPC_URL" > /dev/null 2>&1
        cast send "$EVM_BRIDGE" "setStellarBridge(string)" "$stellar_messenger" \
            --private-key "$pk" --rpc-url "$SEPOLIA_RPC_URL" > /dev/null 2>&1
        cast send "$EVM_BRIDGE" "setTrustedRemote(string,string)" "stellar-2026-q1-2" "$stellar_messenger" \
            --private-key "$pk" --rpc-url "$SEPOLIA_RPC_URL" > /dev/null 2>&1
        print_success "EVM bridge reconfigured"
    fi

    echo ""
    print_success "=== Upgrade Complete ==="
}

# ─── MAIN ─────────────────────────────────────────────────

COMMAND="${1:-status}"
shift 2>/dev/null || true

case "$COMMAND" in
    status)              cmd_status ;;
    bridge-evm)          cmd_bridge_evm ;;
    bridge-back)         cmd_bridge_back ;;
    monitor)             cmd_monitor "$@" ;;
    full)                cmd_full ;;
    round-trip)          cmd_round_trip ;;
    query-pt)            cmd_query_wrapped_pt ;;
    deploy-native-pt)    cmd_deploy_native_pt ;;
    bridge-native)       cmd_bridge_native_to_evm ;;
    monitor-wrapped)     cmd_monitor_evm_wrapped ;;
    bridge-native-back)  cmd_bridge_native_back ;;
    monitor-native-back) cmd_monitor_native_back ;;
    native-full)         cmd_native_full ;;
    parallel)            cmd_parallel ;;
    upgrade)             cmd_upgrade ;;
    *)
        print_error "Unknown command: $COMMAND"
        echo ""
        echo "EVM-origin PT commands:"
        echo "  status         Query both sides configuration"
        echo "  bridge-evm     Bridge EVM PT → Stellar"
        echo "  bridge-back    Bridge wrapped PT Stellar → EVM"
        echo "  full           Full EVM→Stellar E2E test"
        echo "  round-trip     Full EVM→Stellar→EVM round-trip"
        echo "  query-pt       Query wrapped PT on Stellar"
        echo ""
        echo "Stellar-native PT commands:"
        echo "  deploy-native-pt     Deploy & register a test native PT"
        echo "  bridge-native        Bridge native Stellar PT → EVM"
        echo "  monitor-wrapped      Monitor wrapped token on EVM"
        echo "  bridge-native-back   Bridge wrapped back to Stellar"
        echo "  monitor-native-back  Monitor native PT unlock on Stellar"
        echo "  native-full          Full Stellar→EVM→Stellar round-trip"
        echo ""
        echo "Multi-flow commands:"
        echo "  parallel       Run both directions in parallel"
        echo "  upgrade        Upgrade contracts on testnet"
        echo "  monitor <tx>   Monitor Axelar GMP transaction"
        exit 1
        ;;
esac
