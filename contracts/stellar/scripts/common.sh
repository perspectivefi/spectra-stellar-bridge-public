#!/bin/bash
#
# Common functions and configuration for Stellar bridge scripts
#

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# Auto-load .env from project root if it exists
COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$(cd "$COMMON_DIR/../../.." && pwd)/.env"
if [ -f "$ENV_FILE" ]; then
    set -a
    source "$ENV_FILE"
    set +a
fi

# Defaults
NETWORK="${STELLAR_NETWORK:-testnet}"
SOURCE="${STELLAR_ACCOUNT:?STELLAR_ACCOUNT env var is required}"

print_info() { echo -e "${BLUE}[INFO]${NC} $1"; }
print_success() { echo -e "${GREEN}[OK]${NC} $1"; }
print_warning() { echo -e "${YELLOW}[WARN]${NC} $1"; }
print_error() { echo -e "${RED}[ERROR]${NC} $1"; }

# Invoke a contract function
invoke() {
    local contract_id="$1"
    shift
    stellar contract invoke \
        --network "$NETWORK" \
        --source "$SOURCE" \
        --id "$contract_id" \
        -- "$@"
}

require_var() {
    local name="$1"
    local value="${!name}"
    if [ -z "$value" ]; then
        print_error "$name is required. Set it as an environment variable."
        exit 1
    fi
}
