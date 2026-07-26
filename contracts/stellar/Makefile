# Spectra PT Bridge — Stellar contracts Makefile
#
# This Makefile is the sole user-facing surface. All operations are
# implemented by scripts/bridge (the dispatcher); the Makefile exports
# the required env vars and delegates.
#
# Quick start:
#   make help

.PHONY: help build optimize test fmt fmt-check lint clean \
        deploy dry-run deploy-fake-pt \
        set-trusted-remote replay-stuck-tx set-fee set-rate-limit set-wasm-hash \
        set-roles set-messenger set-messenger-bridge \
        pause unpause status query

SHELL := /bin/bash

# =============================================================
#                       NETWORK CONFIG
# =============================================================

# testnet (default) | mainnet
STELLAR_NETWORK ?= testnet

# Stellar account alias (must exist in `stellar keys list`)
STELLAR_ACCOUNT ?=

# =============================================================
#                    AXELAR ADDRESSES (canonical)
# =============================================================

# Testnet (Soroban testnet)
AXELAR_GATEWAY_testnet     := CB2JYOOZPHO43R57TC5PXV22QICKIDC5NKRF62BZG2J6JYFUIQPIAYY3
AXELAR_GAS_SERVICE_testnet := CCLZOCGHHC6F6JCZHEUP53LDQHRBPPCNRYXOVFZFS3O63OGRC47CKCGV
AXELAR_GAS_TOKEN_testnet   := CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC

# Mainnet (Soroban mainnet) — from axelarnetwork/axelar-contract-deployments
AXELAR_GATEWAY_mainnet     := CD6VSKXB4HY2DWU7EP2PUIYTBJBJ36LDJXEZN4NSXFYF5YP37DDFX6NF
AXELAR_GAS_SERVICE_mainnet := CDZNIEA5FLJY2L4BWFW3P6WPFYWQNZTNP6ED2K5UHD5PNYTIMNFZDD3W
AXELAR_GAS_TOKEN_mainnet   := CAS3J7GYLGXMF6TDJBBYYSE3HQ6BBSMLNUQ34T6TZMYMW2EVH34XOWMA

AXELAR_GATEWAY     := $(AXELAR_GATEWAY_$(STELLAR_NETWORK))
AXELAR_GAS_SERVICE := $(AXELAR_GAS_SERVICE_$(STELLAR_NETWORK))
AXELAR_GAS_TOKEN   := $(AXELAR_GAS_TOKEN_$(STELLAR_NETWORK))

# =============================================================
#                    EVM CHAIN MAPPINGS
# =============================================================

# Format: name:chain_id,name:chain_id
# Used by `make deploy` to call set_chain_name(chain_id, name) for each.
# Default mainnet mapping (Ethereum + Base); override per invocation if needed.
EVM_CHAINS_testnet ?= ethereum-sepolia:11155111,base-sepolia:84532
EVM_CHAINS_mainnet ?= ethereum:1,base:8453
EVM_CHAINS         ?= $(EVM_CHAINS_$(STELLAR_NETWORK))

# =============================================================
#                       EXPORTS
# =============================================================
# Everything the dispatcher reads from env.
export STELLAR_NETWORK STELLAR_ACCOUNT
export AXELAR_GATEWAY AXELAR_GAS_SERVICE AXELAR_GAS_TOKEN
export EVM_CHAINS

BRIDGE := ./scripts/bridge

# =============================================================
#                          BUILD
# =============================================================

build:
	stellar contract build

# Mainnet deploys REQUIRE `make optimize` first; testnet may use whatever's built.
# Note: `stellar contract build --optimize` optimizes in-place — it does NOT
# create separate `.optimized.wasm` files. The dispatcher reads the plain
# `.wasm` artifact and trusts that the Makefile already enforced the optimize
# prerequisite when STELLAR_NETWORK=mainnet.
optimize:
	stellar contract build --optimize
	@echo "Optimized WASM in target/wasm32v1-none/release/*.wasm"

test:
	cargo test

fmt:
	cargo fmt

fmt-check:
	cargo fmt -- --check

lint:
	cargo clippy --all-targets --all-features -- -D warnings

clean:
	cargo clean

# =============================================================
#                         DEPLOY
# =============================================================

# Default to testnet (override with STELLAR_NETWORK=mainnet)
STELLAR_NETWORK ?= testnet
STELLAR_SOURCE_ACCOUNT := $(STELLAR_ACCOUNT)
SCRIPTS_DIR := $(dir $(abspath $(lastword $(MAKEFILE_LIST))))scripts
# Full bridge deploy + init + EVM chain wiring.
# Mainnet auto-runs `optimize` first; testnet uses whatever's built.
deploy: $(if $(filter mainnet,$(STELLAR_NETWORK)),optimize)
	@$(BRIDGE) deploy

# Dry-run: print every stellar CLI call that 'deploy' would make, without
# submitting any transactions. No XLM is spent. Use a testnet rehearsal
# for a true cost estimate (Soroban fees are deterministic per op).
dry-run:
	@DRY_RUN=1 $(BRIDGE) deploy

# Testnet-only: deploy fake-PT and mint to deployer.
# Requires MATURITY (no default — explicit on every invocation).
# The dispatcher rejects this on mainnet.
deploy-fake-pt:
	@FAKE_PT_MATURITY=$(MATURITY) $(BRIDGE) deploy-fake-pt

# =============================================================
#                    CONFIGURATION OPS
# =============================================================

# Set trusted remote for one EVM chain (run per chain after EVM deploy).
# EVM_MESSENGER is the EVM AxelarMessenger contract — NOT the bridge proxy.
# Axelar records `msg.sender` of gateway.callContract() as the source, which is
# the messenger, so that's what the Stellar bridge must trust.
#   make set-trusted-remote EVM_CHAIN=ethereum EVM_MESSENGER=0x...
set-trusted-remote:
	@EVM_CHAIN=$(EVM_CHAIN) EVM_MESSENGER=$(EVM_MESSENGER) STELLAR_INCLUSION_FEE=$(STELLAR_INCLUSION_FEE) $(BRIDGE) set-trusted-remote

# Re-execute a stuck Axelar GMP message on the Stellar destination.
# Reads sourceChain / sourceAddress / payload / messageId from the
# Axelarscan GMP API by EVM source tx hash, then calls execute() on the
# Stellar messenger. Useful after fixing the destination state (trusted
# remote, chain_name mapping, etc.) when Axelar's relayer doesn't auto-retry.
#   make replay-stuck-tx EVM_TX=0x...
replay-stuck-tx:
	@EVM_TX=$(EVM_TX) STELLAR_ACCOUNT=$(STELLAR_ACCOUNT) STELLAR_NETWORK=$(STELLAR_NETWORK) STELLAR_INCLUSION_FEE=$(STELLAR_INCLUSION_FEE) ./scripts/replay-stuck-tx

# make set-fee BPS=50 RECIPIENT=G... [BRIDGE_BACK_BPS=...]
set-fee:
	@BPS=$(BPS) RECIPIENT=$(RECIPIENT) BRIDGE_BACK_BPS=$(BRIDGE_BACK_BPS) $(BRIDGE) set-fee

# make set-rate-limit PT=C... MAX=<units> WINDOW=<seconds>
set-rate-limit:
	@PT=$(PT) MAX=$(MAX) WINDOW=$(WINDOW) $(BRIDGE) set-rate-limit

# make set-wasm-hash HASH=<64-hex>
set-wasm-hash:
	@HASH=$(HASH) $(BRIDGE) set-wasm-hash

# make set-roles ROLE=operator|guardian|upgrader|admin NEW=<addr>
set-roles:
	@ROLE=$(ROLE) NEW=$(NEW) $(BRIDGE) set-roles

# make set-messenger MESSENGER=C... (swap messenger adapter on bridge)
set-messenger:
	@MESSENGER=$(MESSENGER) $(BRIDGE) set-messenger

# make set-messenger-bridge BRIDGE=C... (update bridge address on messenger)
set-messenger-bridge:
	@BRIDGE=$(BRIDGE_ADDR) $(BRIDGE) set-messenger-bridge

pause:
	@$(BRIDGE) pause

unpause:
	@$(BRIDGE) unpause

# =============================================================
#                        READ-ONLY
# =============================================================

status:
	@$(BRIDGE) status

# Generic query: make query FN=get_admin
query:
	@FN=$(FN) $(BRIDGE) query

# =============================================================
#                           HELP
# =============================================================

help:
	@echo "Spectra PT Bridge - Stellar Contracts"
	@echo ""
	@echo "Build targets:"
	@echo "  build          - Build contracts in debug mode"
	@echo "  build-release  - Build contracts in release mode"
	@echo "  optimize       - Optimize contracts for deployment"
	@echo "  test           - Run all tests"
	@echo "  clean          - Clean build artifacts"
	@echo ""
	@echo "Testnet deployment targets:"
	@echo "  deploy-testnet    - Show testnet deployment guide"
	@echo "  deploy-messenger  - Deploy Axelar messenger adapter (testnet)"
	@echo "  deploy-bridge     - Deploy bridge contract (testnet)"
	@echo "  deploy-wrapped-pt - Deploy wrapped PT token (testnet)"
	@echo ""
	@echo "Mainnet deployment targets:"
	@echo "  deploy-mainnet            - Show mainnet deployment guide"
	@echo "  deploy-messenger-mainnet  - Deploy Axelar messenger (mainnet)"
	@echo "  deploy-bridge-mainnet     - Deploy bridge contract (mainnet)"
	@echo "  check-mainnet-config      - Verify mainnet configuration"
	@echo ""
	@echo "Configuration targets:"
	@echo "  set-trusted-remote         - Configure trusted EVM bridge (testnet)"
	@echo "  set-trusted-remote-mainnet - Configure trusted EVM bridge (mainnet)"
	@echo ""
	@echo "Configure:"
	@echo "  set-trusted-remote     EVM_CHAIN=<name> EVM_MESSENGER=0x... (the EVM AxelarMessenger, NOT the bridge proxy)"
	@echo "  replay-stuck-tx        EVM_TX=0x...   Re-execute a stuck Axelar GMP message on Stellar (uses Axelarscan API)"
	@echo "  set-fee                BPS=<bps> RECIPIENT=<addr> [BRIDGE_BACK_BPS=<bps>]"
	@echo "  set-rate-limit         PT=C... MAX=<units> WINDOW=<seconds>"
	@echo "  set-wasm-hash          HASH=<64-hex>"
	@echo "  set-roles              ROLE=operator|guardian|upgrader|admin NEW=<addr>"
	@echo "  set-messenger          MESSENGER=C..."
	@echo "  set-messenger-bridge   BRIDGE_ADDR=C..."
	@echo "  pause / unpause"
	@echo ""
	@echo "Required environment variables:"
	@echo "  STELLAR_ACCOUNT    - Your Stellar account name"
	@echo "  BRIDGE_ADDRESS     - Deployed bridge address"
	@echo "  EVM_CHAIN          - EVM chain identifier (e.g., ethereum-sepolia, base)"
	@echo "  EVM_BRIDGE_ADDRESS - EVM bridge contract address"
	@echo ""
	@echo "Mainnet-specific variables (required for mainnet deployment):"
	@echo "  AXELAR_GATEWAY_MAINNET     - Axelar Gateway on Stellar mainnet"
	@echo "  AXELAR_GAS_SERVICE_MAINNET - Axelar Gas Service on Stellar mainnet"
	@echo "  AXELAR_GAS_TOKEN_MAINNET   - Axelar Gas Token on Stellar mainnet"
	@echo ""
	@echo "Wrapper PT lookup:"
	@echo "  find-wrapper-pt            - Find Stellar wrapper PT from EVM tx hash"
	@echo "  find-evm-wrapper-pt        - Find EVM wrapper PT from Stellar tx hash"

# =============================================================
#                    WRAPPER PT LOOKUP
# =============================================================

# Find Stellar Wrapped PT address given an EVM source tx hash
find-wrapper-pt:
	@echo "Enter the EVM source transaction hash:"
	@read -r TX_HASH; \
	NETWORK=$(STELLAR_NETWORK) $(SCRIPTS_DIR)/find-dest-wrapper-pt.sh "$$TX_HASH"

# Find EVM Wrapped Stellar PT address given a Stellar source tx hash
find-evm-wrapper-pt:
	@echo "Enter the Stellar source transaction hash:"
	@read -r TX_HASH; \
	$(SCRIPTS_DIR)/find-evm-wrapper-pt.sh "$$TX_HASH"
