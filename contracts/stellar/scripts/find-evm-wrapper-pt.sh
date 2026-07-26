#!/bin/bash
#
# Find the destination EVM token address for a given Stellar source tx hash.
#
# Two flows:
#   Type 2 (BRIDGE_FROM_STELLAR): Burns wrapped PT on Stellar → mints original EVM PT
#     1. Decode GMP payload to get the EVM origin address
#     2. That's the destination (the original EVM PT)
#
#   Type 3 (STELLAR_PT_TO_EVM): Locks native Stellar PT → wraps on EVM
#     1. Decode GMP payload to get the Stellar PT strkey
#     2. Query EVM bridge's wrappedStellarPts(string) for the wrapper
#
# Usage:
#   ./scripts/find-dest-evm-wrapper.sh <stellar_tx_hash>
#
# Environment:
#   STELLAR_NETWORK   Override network (default: from common.sh)
#   EVM_BRIDGE        Override EVM bridge address (auto-detected from deployments/*.json)
#   BASE_RPC_URL      Override EVM RPC URL
#
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/common.sh"

# ── Config ──────────────────────────────────────────────────
AXELAR_API_URL="${AXELAR_API_URL:-https://api.axelarscan.io}"
EVM_RPC="${BASE_RPC_URL:-https://mainnet.base.org}"

# Auto-detect EVM_BRIDGE if not set
if [ -z "$EVM_BRIDGE" ]; then
    EVM_BRIDGE="${EVM_BASE_BRIDGE:-${EVM_SEPOLIA_BRIDGE:-${EVM_BRIDGE_ADDR:-}}}"
fi
if [ -z "$EVM_BRIDGE" ]; then
    for DEPLOY_FILE in "$SCRIPT_DIR/../../../deployments/base.json" "$SCRIPT_DIR/../../../deployments/sepolia.json"; do
        if [ -f "$DEPLOY_FILE" ]; then
            EVM_BRIDGE=$(python3 -c "import json; print(json.load(open('$DEPLOY_FILE'))['contracts']['PTBridge']['proxy'])" 2>/dev/null || echo "")
            if [ -n "$EVM_BRIDGE" ] && [ "$EVM_BRIDGE" != "null" ]; then
                break
            fi
            EVM_BRIDGE=""
        fi
    done
fi
require_var EVM_BRIDGE "EVM_BRIDGE (set in env or deployments/*.json)"

# ── Args ────────────────────────────────────────────────────
TX_HASH="${1:?Usage: $0 <stellar_tx_hash>}"
TX_HASH=$(echo "$TX_HASH" | sed 's/-[0-9]*$//')

print_info "=== Find EVM Destination Token ==="
print_info "Source Stellar TX: $TX_HASH"
echo ""

# ── Step 1: Query Axelar GMP API ───────────────────────────
print_info "Step 1: Querying Axelar GMP API..."

GMP_RESPONSE=$(curl -s "${AXELAR_API_URL}/gmp/searchGMP?txHash=${TX_HASH}" 2>/dev/null)

# Parse the GMP response: detect payload type and decode accordingly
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
    source_chain = call.get('chain', 'unknown')

    payload_hex = rv.get('payload', '0x')
    if payload_hex.startswith('0x'):
        payload_hex = payload_hex[2:]

    words = [payload_hex[i:i+64] for i in range(0, len(payload_hex), 64)]

    if len(words) < 1:
        print(json.dumps({'error': 'Empty payload'}))
        sys.exit(0)

    msg_type = int(words[0], 16)

    result = {
        'status': status,
        'source_chain': source_chain,
        'msg_type': msg_type,
        'destination_chain': rv.get('destinationChain', 'unknown'),
    }

    if msg_type == 2:
        # BRIDGE_FROM_STELLAR: wrapped PT → original EVM PT
        # Slot 1: EVM origin address (right-aligned 20 bytes at bytes 44..63)
        evm_addr_raw = words[1] if len(words) > 1 else ''
        evm_addr = '0x' + evm_addr_raw[-40:] if evm_addr_raw else ''
        amount = int(words[2], 16) if len(words) > 2 else 0

        # EVM recipient at slot 3
        recipient_raw = words[3] if len(words) > 3 else ''
        evm_recipient = '0x' + recipient_raw[-40:] if recipient_raw else ''

        result['evm_origin'] = evm_addr
        result['amount'] = amount
        result['evm_recipient'] = evm_recipient
        result['flow'] = 'wrapped_pt_to_evm'

    elif msg_type == 3:
        # STELLAR_PT_TO_EVM: native Stellar PT → EVM wrapper
        # Slots 1-2: Stellar PT strkey (56 bytes, zero-padded)
        ascii_hex = words[1] + words[2] if len(words) > 2 else ''
        try:
            pt_bytes = bytes.fromhex(ascii_hex)
            pt_strkey = pt_bytes.decode('ascii', errors='replace')[:56]
        except Exception:
            pt_strkey = ''

        amount = int(words[3], 16) if len(words) > 3 else 0
        recipient_raw = words[4] if len(words) > 4 else ''
        evm_recipient = '0x' + recipient_raw[-40:] if recipient_raw else ''

        symbol_hex = words[8] if len(words) > 8 else ''
        try:
            symbol_bytes = bytes.fromhex(symbol_hex)
            symbol = symbol_bytes.decode('ascii', errors='replace').rstrip('\x00')
        except Exception:
            symbol = ''

        result['stellar_pt'] = pt_strkey
        result['amount'] = amount
        result['evm_recipient'] = evm_recipient
        result['symbol'] = symbol
        result['flow'] = 'native_pt_to_evm'

    else:
        result['error'] = f'Unknown message type: {msg_type}'
        result['flow'] = 'unknown'

    print(json.dumps(result))
except Exception as e:
    print(json.dumps({'error': str(e)}))
" 2>/dev/null || echo '{"error": "Failed to parse GMP response"}')

if echo "$GMP_DATA" | python3 -c "import sys,json; d=json.load(sys.stdin); exit(0 if 'error' not in d else 1)" 2>/dev/null; then
    GMP_STATUS=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin)['status'])")
    SOURCE_CHAIN=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin)['source_chain'])")
    MSG_TYPE=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin)['msg_type'])")
    FLOW=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin)['flow'])")

    print_info "  Status:         $GMP_STATUS"
    print_info "  Source Chain:   $SOURCE_CHAIN"
    print_info "  Msg Type:       $MSG_TYPE ($FLOW)"

    if [ "$FLOW" = "wrapped_pt_to_evm" ]; then
        EVM_ORIGIN=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin).get('evm_origin',''))")
        AMOUNT=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin).get('amount',0))")
        EVM_RECIPIENT=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin).get('evm_recipient',''))")
        print_info "  EVM Origin:     $EVM_ORIGIN"
        print_info "  Amount:         $AMOUNT"
        print_info "  EVM Recipient:  $EVM_RECIPIENT"
    elif [ "$FLOW" = "native_pt_to_evm" ]; then
        STELLAR_PT=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin).get('stellar_pt',''))")
        AMOUNT=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin).get('amount',0))")
        SYMBOL=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin).get('symbol',''))")
        print_info "  Stellar PT:     $STELLAR_PT"
        print_info "  Amount:         $AMOUNT"
        print_info "  Symbol:         $SYMBOL"
    fi
else
    ERR=$(echo "$GMP_DATA" | python3 -c "import sys,json; print(json.load(sys.stdin).get('error','unknown'))")
    print_error "Axelar query failed: $ERR"
    print_info "  Manual lookup: https://axelarscan.io/gmp/$TX_HASH"
    exit 1
fi

if [ "$GMP_STATUS" != "executed" ]; then
    print_warning "GMP message status is '$GMP_STATUS' (not 'executed'). Token may not exist yet."
    print_info "  Monitor: https://axelarscan.io/gmp/$TX_HASH"
fi
echo ""

# ── Step 2: Find the EVM destination token ──────────────────
if [ "$FLOW" = "wrapped_pt_to_evm" ]; then
    # Type 2: The destination is the original EVM PT
    DEST_TOKEN="$EVM_ORIGIN"
    print_info "Step 2: Destination is the original EVM PT..."
    print_info "  EVM PT: $DEST_TOKEN"

    # Verify it exists
    TOKEN_NAME=$(cast call --rpc-url "$EVM_RPC" "$DEST_TOKEN" "name()(string)" 2>/dev/null || echo "")
    if [ -z "$TOKEN_NAME" ]; then
        print_warning "Could not query token at $DEST_TOKEN — may not be a contract"
    else
        TOKEN_SYMBOL=$(cast call --rpc-url "$EVM_RPC" "$DEST_TOKEN" "symbol()(string)" 2>/dev/null || echo "N/A")
        TOKEN_DECIMALS=$(cast call --rpc-url "$EVM_RPC" "$DEST_TOKEN" "decimals()(uint8)" 2>/dev/null || echo "N/A")
        TOKEN_SUPPLY=$(cast call --rpc-url "$EVM_RPC" "$DEST_TOKEN" "totalSupply()(uint256)" 2>/dev/null || echo "N/A")
        print_info "  Name:           $TOKEN_NAME"
        print_info "  Symbol:         $TOKEN_SYMBOL"
        print_info "  Decimals:       $TOKEN_DECIMALS"
        print_info "  Total Supply:   $TOKEN_SUPPLY"
    fi

elif [ "$FLOW" = "native_pt_to_evm" ]; then
    # Type 3: Query EVM bridge's wrappedStellarPts mapping
    print_info "Step 2: Querying EVM bridge for Wrapped Stellar PT..."

    print_info "  EVM Bridge:     $EVM_BRIDGE"
    print_info "  Stellar PT:     $STELLAR_PT"

    DEST_TOKEN=$(cast call --rpc-url "$EVM_RPC" "$EVM_BRIDGE" \
        "wrappedStellarPts(string)(address)" "$STELLAR_PT" 2>/dev/null || echo "")
    DEST_TOKEN=$(echo "$DEST_TOKEN" | tr -d '"' | tr -d ' ' || echo "")

    if [ -z "$DEST_TOKEN" ] || [ "$DEST_TOKEN" = "0x0000000000000000000000000000000000000000" ]; then
        print_error "No Wrapped Stellar PT found on EVM bridge."
        print_info "  The GMP message may not have been relayed yet."
        print_info "  Monitor: https://axelarscan.io/gmp/$TX_HASH"
        exit 1
    fi

    # Verify wrapper metadata
    print_success "Found Wrapped Stellar PT: $DEST_TOKEN"
    print_info "Step 3: Querying wrapper token metadata..."
    WRAPPER_NAME=$(cast call --rpc-url "$EVM_RPC" "$DEST_TOKEN" "name()(string)" 2>/dev/null || echo "N/A")
    WRAPPER_SYMBOL=$(cast call --rpc-url "$EVM_RPC" "$DEST_TOKEN" "symbol()(string)" 2>/dev/null || echo "N/A")
    WRAPPER_DECIMALS=$(cast call --rpc-url "$EVM_RPC" "$DEST_TOKEN" "decimals()(uint8)" 2>/dev/null || echo "N/A")
    WRAPPER_SUPPLY=$(cast call --rpc-url "$EVM_RPC" "$DEST_TOKEN" "totalSupply()(uint256)" 2>/dev/null || echo "N/A")
    print_info "  Name:           $WRAPPER_NAME"
    print_info "  Symbol:         $WRAPPER_SYMBOL"
    print_info "  Decimals:       $WRAPPER_DECIMALS"
    print_info "  Total Supply:   $WRAPPER_SUPPLY"
else
    print_error "Unknown flow: $FLOW"
    exit 1
fi

echo ""
print_success "========================================"
print_success "  EVM Destination Token: $DEST_TOKEN"
print_success "========================================"
echo ""
print_info "Export for use in other scripts:"
print_info "  export EVM_DEST_TOKEN=$DEST_TOKEN"
