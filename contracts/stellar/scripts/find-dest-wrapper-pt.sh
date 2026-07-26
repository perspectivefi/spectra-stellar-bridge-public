#!/bin/bash
#
# Find the destination Wrapper PT address for a given EVM source tx hash.
#
# Flow:
#   1. Query Axelar GMP API to decode the source PT address and chain
#   2. Query the Stellar bridge contract's get_wrapped_pt to find the Wrapper PT
#   3. Verify by querying the Wrapper PT's metadata
#
# Usage:
#   ./scripts/find-dest-wrapper-pt.sh <evm_tx_hash>
#
# Examples:
#   ./scripts/find-dest-wrapper-pt.sh 0x7dc4d094c1a7ed98a551d646f65fbeda88c0e71466984c4aaceeabcdcb044a72
#
# Environment:
#   STELLAR_NETWORK   Override network (default: from common.sh)
#   AXELAR_API_URL    Override Axelar API base URL
#

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

# ── Config ──────────────────────────────────────────────────
AXELAR_API_URL="${AXELAR_API_URL:-https://api.axelarscan.io}"

# Auto-detect STELLAR_BRIDGE if not set
if [ -z "$STELLAR_BRIDGE" ]; then
    # Try common env var names
    STELLAR_BRIDGE="${STELLAR_MAINNET_BRIDGE:-${STELLAR_TESTNET_BRIDGE:-}}"
fi
if [ -z "$STELLAR_BRIDGE" ]; then
    # Load from deployment JSON based on network
    DEPLOY_FILE="$SCRIPT_DIR/../deployment-${NETWORK}.json"
    if [ -f "$DEPLOY_FILE" ]; then
        STELLAR_BRIDGE=$(python3 -c "import json; d=json.load(open('$DEPLOY_FILE')); c=d.get('stellar',d).get('contracts',{}); print(c['bridge'])" 2>/dev/null || echo "")
    fi
fi
require_var STELLAR_BRIDGE

# ── Args ────────────────────────────────────────────────────
TX_HASH="${1:?Usage: $0 <evm_tx_hash>}"
# Strip message index suffix (e.g. "-2") if present — API uses just the tx hash
TX_HASH=$(echo "$TX_HASH" | sed 's/-[0-9]*$//')

print_info "=== Find Destination Wrapper PT ==="
print_info "Source EVM TX: $TX_HASH"
echo ""

# ── Step 1: Query Axelar GMP API ───────────────────────────
print_info "Step 1: Querying Axelar GMP API..."

GMP_RESPONSE=$(curl -s "${AXELAR_API_URL}/gmp/searchGMP?txHash=${TX_HASH}" 2>/dev/null)

# Parse the GMP response: extract source PT address, chain ID, and status
GMP_DATA=$(echo "$GMP_RESPONSE" | python3 -c "
import sys, json

try:
    d = json.load(sys.stdin)
    if 'data' not in d or len(d['data']) == 0:
        print(json.dumps({'error': 'No GMP messages found for this tx hash'}))
        sys.exit(0)

    msg = d['data'][0]
    status = msg.get('status', 'unknown')
    call = msg.get('call', {})
    rv = call.get('returnValues', {})

    # Source chain
    source_chain = call.get('chain', 'unknown')

    # Chain ID mapping for common chains
    chain_ids = {
        'ethereum': 1,
        'ethereum-sepolia': 11155111,
        'base': 8453,
        'base-sepolia': 84532,
        'polygon': 137,
        'avalanche': 43114,
        'arbitrum': 42161,
        'optimism': 10,
        'bsc': 56,
    }
    source_chain_id = chain_ids.get(source_chain, 0)

    # Decode the payload to extract the source PT address
    payload_hex = rv.get('payload', '0x')
    if payload_hex.startswith('0x'):
        payload_hex = payload_hex[2:]

    if len(payload_hex) < 128:
        print(json.dumps({'error': 'Payload too short to contain PT address'}))
        sys.exit(0)

    # Payload layout (ABI-encoded):
    # [0]  version (uint32)
    # [1]  ptAddress (address, right-aligned in 32 bytes)
    # [2]  amount (uint256)
    # [3]  chain_id (uint32) or maturity
    # ...
    words = [payload_hex[i:i+64] for i in range(0, len(payload_hex), 64)]

    # Extract PT address from word 1 (right-aligned)
    pt_address_raw = words[1] if len(words) > 1 else ''
    if pt_address_raw:
        # Right-aligned: last 40 hex chars = 20 bytes
        pt_address = '0x' + pt_address_raw[-40:]
    else:
        pt_address = ''

    # Extract chain ID from word 3
    chain_id_from_payload = int(words[3], 16) if len(words) > 3 else 0

    # The chain_id in the payload is the source chain ID
    if chain_id_from_payload > 0:
        source_chain_id = chain_id_from_payload

    result = {
        'status': status,
        'source_chain': source_chain,
        'source_chain_id': source_chain_id,
        'pt_address': pt_address,
        'destination_chain': rv.get('destinationChain', 'unknown'),
        'sender': rv.get('sender', ''),
        'amount': int(words[2], 16) if len(words) > 2 else 0,
    }
    print(json.dumps(result))
except Exception as e:
    print(json.dumps({'error': str(e)}))
" 2>/dev/null || echo '{"error": "Failed to parse GMP response"}')

if echo "$GMP_DATA" | python3 -c "import sys,json; d=json.load(sys.stdin); exit(0 if 'error' not in d else 1)" 2>/dev/null; then
    GMP_STATUS=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin)['status'])")
    SOURCE_CHAIN=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin)['source_chain'])")
    CHAIN_ID=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin)['source_chain_id'])")
    PT_ADDR=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin)['pt_address'])")
    SENDER=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin)['sender'])")
    AMOUNT=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin)['amount'])")

    print_info "  Status:         $GMP_STATUS"
    print_info "  Source Chain:   $SOURCE_CHAIN (ID: $CHAIN_ID)"
    print_info "  Source PT:      $PT_ADDR"
    print_info "  Sender:         $SENDER"
    print_info "  Amount:         $AMOUNT"
else
    ERR=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin).get('error','unknown'))")
    print_error "Axelar query failed: $ERR"
    print_info "  Manual lookup: https://axelarscan.io/gmp/$TX_HASH"
    exit 1
fi

if [ "$GMP_STATUS" != "executed" ]; then
    print_warning "GMP message status is '$GMP_STATUS' (not 'executed'). Wrapper PT may not exist yet."
    print_info "  Monitor: https://axelarscan.io/gmp/$TX_HASH"
fi
echo ""

# ── Step 2: Query the bridge contract ──────────────────────
print_info "Step 2: Querying Stellar bridge for Wrapped PT..."

# Strip 0x prefix — the CLI expects raw hex for BytesN<20>
PT_ADDR_HEX=$(echo "$PT_ADDR" | python3 -c "
import sys
addr = sys.stdin.read().strip()
if addr.startswith('0x'):
    addr = addr[2:]
# BytesN<20> = 40 hex chars
print(addr.lower())
")

print_info "  Origin Chain ID: $CHAIN_ID"
print_info "  Origin Address:  $PT_ADDR_HEX"

WRAPPED_PT=$(invoke "$STELLAR_BRIDGE" get_wrapped_pt \
    --origin_chain_id "$CHAIN_ID" \
    --origin_address "$PT_ADDR_HEX" 2>&1) || true

# Clean the result — strip quotes, whitespace, and stellar CLI info messages
WRAPPED_PT=$(echo "$WRAPPED_PT" | tr -d '"' | tr -d ' ' | grep -oP '^C[A-Z0-9]{55}$' || true)

if [ -z "$WRAPPED_PT" ] || echo "$WRAPPED_PT" | grep -qi "error\|none\|null\|panic\|^$"; then
    print_error "No Wrapped PT found on bridge."
    print_info "  The GMP message may not have been relayed yet."
    print_info "  Monitor: https://axelarscan.io/gmp/$TX_HASH"
    echo ""

    # Fallback: try to find from the Stellar execution tx operations
    print_info "Attempting fallback: scanning Stellar execution tx..."

    # Fetch the execute tx hash from GMP response
    EXEC_TX=$(echo "$GMP_RESPONSE" | python3 -c "
import sys, json
try:
    gmp = json.load(sys.stdin)
    data = gmp.get('data', [{}])
    if data:
        executed = data[0].get('executed', {})
        print(executed.get('transactionHash', ''))
except:
    print('')
" 2>/dev/null || echo "")

    if [ -n "$EXEC_TX" ]; then
        print_info "  Stellar exec tx: $EXEC_TX"

        # Query Horizon for operations in this tx
        OPS=$(curl -s "${HORIZON_URL:-https://horizon.stellar.org}/transactions/${EXEC_TX}/operations?limit=200" 2>/dev/null)

        # Look for create_contract operations
        CREATION=$(echo "$OPS" | python3 -c "
import sys, json

try:
    d = json.load(sys.stdin)
    records = d.get('_embedded', {}).get('records', [])
    for op in records:
        func = op.get('function', '')
        if 'CreateContract' in func:
            # The contract address from create_contract op
            # In Horizon, the new contract address is derived from tx hash + salt
            print(json.dumps({
                'tx_hash': op.get('transaction_hash', ''),
                'function': func,
                'op_id': op.get('id', ''),
            }))
            sys.exit(0)
    print('{}')
except:
    print('{}')
" 2>/dev/null || echo "{}")

        if [ "$CREATION" != "{}" ]; then
            print_success "  Found create_contract operation!"
            # Note: Horizon doesn't directly expose the new contract address
            # for sub-invocations. The user should check the tx trace on StellarExpert.
            print_info "  Check the tx trace on StellarExpert to see the new contract address:"
            print_info "  https://stellar.expert/explorer/public/tx/$EXEC_TX"
        fi
    fi

    exit 1
fi

# ── Step 3: Verify the Wrapper PT ──────────────────────────
print_success "Found Wrapper PT: $WRAPPED_PT"
echo ""

print_info "Step 3: Querying Wrapper PT metadata..."

# Helper to clean stellar CLI output (strip info messages, quotes, whitespace)
clean_output() {
    echo "$1" | tr -d '"' | tr -d ' ' | grep -v '^ℹ' | head -1
}

NAME=$(clean_output "$(invoke "$WRAPPED_PT" name 2>/dev/null)" || echo "N/A")
SYMBOL=$(clean_output "$(invoke "$WRAPPED_PT" symbol 2>/dev/null)" || echo "N/A")
DECIMALS=$(clean_output "$(invoke "$WRAPPED_PT" decimals 2>/dev/null)" || echo "N/A")
ORIGIN_CHAIN=$(clean_output "$(invoke "$WRAPPED_PT" origin_chain_id 2>/dev/null)" || echo "N/A")
ORIGIN_ADDR=$(clean_output "$(invoke "$WRAPPED_PT" origin_address 2>/dev/null)" || echo "N/A")
TOTAL_SUPPLY=$(clean_output "$(invoke "$WRAPPED_PT" total_supply 2>/dev/null)" || echo "N/A")

print_info "  Name:           $NAME"
print_info "  Symbol:         $SYMBOL"
print_info "  Decimals:       $DECIMALS"
print_info "  Origin Chain:   $ORIGIN_CHAIN"
print_info "  Origin Address: $ORIGIN_ADDR"
print_info "  Total Supply:   $TOTAL_SUPPLY"
echo ""

# ── Step 4: Check user's balance ───────────────────────────
if [ -n "$CHECK_BALANCE_FOR" ]; then
    print_info "Step 4: Checking balance for $CHECK_BALANCE_FOR..."
    BALANCE=$(clean_output "$(invoke "$WRAPPED_PT" balance --id "$CHECK_BALANCE_FOR" 2>/dev/null)" || echo "N/A")
    print_info "  Balance: $BALANCE"
    echo ""
fi

print_success "========================================"
print_success "  Wrapper PT: $WRAPPED_PT"
print_success "========================================"
echo ""
print_info "Export for use in other scripts:"
print_info "  export WRAPPED_PT=$WRAPPED_PT"
