# Spectra PT Bridge — Deployment Guide

Production deployment of the bridge across EVM chains and Stellar.

## Table of Contents

- [Prerequisites](#prerequisites)
- [Environment Setup](#environment-setup)
- [Deployment Order](#deployment-order)
- [Stellar Deployment](#stellar-deployment)
- [EVM Deployment](#evm-deployment)
- [Cross-Chain Wiring](#cross-chain-wiring)
- [Post-Deployment Configuration](#post-deployment-configuration)
- [Contract Verification](#contract-verification)
- [Upgrading](#upgrading)
- [Troubleshooting](#troubleshooting)

## Prerequisites

### EVM
- [Foundry](https://book.getfoundry.sh/getting-started/installation)
- A funded deployer wallet on each target chain
- RPC endpoints + Etherscan-family API keys for verification

### Stellar
- [Stellar CLI](https://developers.stellar.org/docs/tools/developer-tools/cli/install-cli) (sufficient version that supports `stellar contract upload` and `--send=no` on `contract invoke`)
- Rust with `wasm32v1-none` target (`rustup target add wasm32v1-none`)
- `jq` — used by the bridge dispatcher
- A funded Stellar account for the target network

## Environment Setup

A **single `.env` lives at the repository root** (`/.env`). It is git-ignored and is auto-loaded by:
- The Stellar dispatcher (`contracts/stellar/scripts/bridge`, invoked via the `contracts/stellar/Makefile`).
- The recommended EVM deploy command (you `source` it manually before `forge script`).

### `.env` contents

```bash
# --- EVM deployer ---
EVM_KEYSTORE=deployer                   # Foundry keystore alias (cast wallet import …)
# The deployer address is derived from the keystore alias at deploy time —
# no EVM_DEPLOYER_ADDRESS needed in env. (Legacy raw-key fallback only:
# EVM_DEPLOYER_PRIVATE_KEY=...)

# RPC URLs
ETHEREUM_RPC_URL=https://...            # mainnet
BASE_RPC_URL=https://mainnet.base.org
SEPOLIA_RPC_URL=https://...
BASE_SEPOLIA_RPC_URL=https://sepolia.base.org

# Block-explorer API keys
ETHERSCAN_API_KEY=...
BASESCAN_API_KEY=...

# Stellar peer addresses — copy from contracts/stellar/deployment-mainnet.json
# after running 'make deploy STELLAR_NETWORK=mainnet'. These are MANDATORY:
# the EVM deploy script validates the format (56-char C... strkey) and
# refuses to broadcast with a placeholder value.
STELLAR_MAINNET_MESSENGER=CCKTCZMLA2YQTJ7OU77BXHVJZTN7IQF4LARYFIDZTMAVBX6K5BMMJBEX
STELLAR_MAINNET_BRIDGE=CACMUSAUMYFVDLWMGDQE7C5M3L4DVZLXY3U3FSVW3KQ4N747RI6I67YW

# OPTIONAL — reuse an existing AccessManager on this chain.
# If unset, every 'forge script DeployEthereumScript' / 'DeployBaseScript'
# run deploys a FRESH AccessManager and wires the new contracts to it.
# Set this on any RE-RUN of the deploy so the new bridge + messenger reuse
# the AccessManager you already have role grants on. Without this, a
# partial-deploy retry or a "let me just try again" run silently produces
# a second, unconfigured AccessManager — and the new bridge/messenger
# point at it instead of the one you actually manage.
# EVM_ACCESS_MANAGER=0x...

# --- Stellar deployer (alias ONLY; no secret here) ---
STELLAR_ACCOUNT=deployer

# Pre-flight balance threshold for mainnet (XLM). Default 100. Set lower
# (e.g. 50) if the actual deploy + init steps are known to cost less.
# MIN_DEPLOYER_BALANCE_XLM=100
```

> **Stellar secret handling.** Stellar signing always goes through the CLI identity store at `~/.config/stellar/identity/<alias>.toml`. Do **not** put `STELLAR_SECRET` or `STELLAR_PUBLIC` in `.env` — the dispatcher will strip them from env on every run to keep them from leaking to subprocesses. Provision via `stellar keys generate --global <alias> --network <network>` or `stellar keys add <alias> --secret-key S…`.

### EVM signing — Foundry keystore (recommended)

The deploy scripts support two signing paths. Use the **Foundry keystore** for production — the key sits encrypted on disk at `~/.foundry/keystores/<alias>`, unlocked only with your password at deploy time, and never enters a process environment.

```bash
# One-time: import your existing private key into the keystore.
cast wallet import $EVM_KEYSTORE --interactive
# Paste the secret when prompted, set a strong password.
cast wallet address --account $EVM_KEYSTORE    # sanity-check the resulting 0x…

# Once imported, you can DELETE EVM_DEPLOYER_PRIVATE_KEY from .env.
# The deploy script reads the deployer address from tx.origin (set by
# Foundry from --account), so no EVM_DEPLOYER_ADDRESS env var is needed.
```

Every `forge script` invocation in this guide can then use `--account <alias>` instead of a raw key:

```bash
forge script script/DeployProxy.s.sol:DeployEthereumScript \
  --rpc-url $ETHEREUM_RPC_URL \
  --account $EVM_KEYSTORE \
  --broadcast --verify --slow
```

Foundry derives the sender from the keystore alias — no `--sender` flag needed.

#### Keystore password handling

Every `forge script` (and `cast send`) call with `--account` needs the keystore password. Pick the option that matches your environment:

| Context | Method | Notes |
|---|---|---|
| **Interactive (local)** | Default prompt | Foundry asks for the password each invocation. Fine for one-off ops; tedious when chaining several commands. |
| **Local session (multi-step deploy)** | `read -s` + env | Ask once, scope the env to your shell, unset at the end. |
| **CI / automated** | `--password-file <path>` | Mount the password as a file (e.g. via CI secret manager). |
| **CI / automated (alt)** | `FOUNDRY_KEYSTORE_PASSWORD` env | Convenient but leaves the secret in process env for the duration. |

**Local multi-step example** — type once, run all the deploy + wiring commands, clear at the end:

```bash
read -s -p "Keystore password: " FOUNDRY_KEYSTORE_PASSWORD
export FOUNDRY_KEYSTORE_PASSWORD
echo                                   # newline after silent prompt

# Now no password prompts in this shell (put RPC URL directly, not via $var):
forge script script/DeployProxy.s.sol:DeployEthereumScript \
  --rpc-url https://eth-mainnet.g.alchemy.com/v2/YOUR_KEY \
  --account $EVM_KEYSTORE --broadcast --verify ...
forge script script/DeployProxy.s.sol:DeployBaseScript \
  --rpc-url https://mainnet.base.org \
  --account $EVM_KEYSTORE --broadcast --verify ...
cast send $EVM_BRIDGE "setBridgeFee(uint256)" 50 --account $EVM_KEYSTORE --rpc-url https://mainnet.base.org

# Clear before the shell history / subprocesses outlive the deploy window:
unset FOUNDRY_KEYSTORE_PASSWORD
```

**CI example with `--password-file`:**

```bash
cd contracts/evm

# 1. Install Solidity dependencies (first time only, or after a clean clone).
forge soldeer install

# 2. Source .env so the shell has the current values — this MUST come before
#    any forge command. zsh does NOT expand $ETHEREUM_RPC_URL on the same
#    line as an inline env assignment (even with quotes).
set -a; source ../../.env; set +a

# 3. If you changed any .sol files, force a recompile to bust the build cache.
forge build --force

# 4. Simulation (no --broadcast) — verify before deploying.
forge script script/DeployProxy.s.sol:DeployEthereumScript \
  --rpc-url "$ETHEREUM_RPC_URL" --account "$EVM_KEYSTORE"

# 5. When ready: add --broadcast --verify --slow.
forge script script/DeployProxy.s.sol:DeployEthereumScript \
  --rpc-url "$ETHEREUM_RPC_URL" --account "$EVM_KEYSTORE" \
  --broadcast --verify --etherscan-api-key "$ETHERSCAN_API_KEY" --slow
```

> **Critical:** `source .env` MUST run before any forge command. zsh does
> NOT expand `$ETHEREUM_RPC_URL` on the same line as the inline env
> assignment — even with quotes. The shell hands an empty string to forge.
>
> **Keystore:** `--account $EVM_KEYSTORE` requires `EVM_KEYSTORE` in `.env`
> AND `cast wallet import $EVM_KEYSTORE --interactive` run once. For quick
> testing, skip the keystore and use `PRIVATE_KEY=0x...` inline — forge
> reads it from env automatically.

**Avoid** passing `--password <plaintext>` on the command line — it ends up in your shell history and is visible in `ps aux` while the process is running.

### EVM signing — raw `PRIVATE_KEY` (legacy)

The scripts still accept `PRIVATE_KEY` in env as a fallback. Use this only for throwaway test deploys; it leaves the secret in the shell environment of every subprocess.

```bash
cd contracts/evm
set -a; source ../../.env; set +a
export PRIVATE_KEY=$EVM_DEPLOYER_PRIVATE_KEY
# Then `forge script … --broadcast` (no --account / --sender needed).
```

The script chooses `PRIVATE_KEY` if set, otherwise falls back to the keystore path (reads the deployer address from `tx.origin`, which Foundry sets from `--account`).

## Deployment Order

For a fresh production deploy, the order is fixed:

1. **Stellar first** — produces the messenger + bridge strkeys that the EVM side wires in as `trustedRemote`.
2. **EVM second** — Ethereum then Base (order between EVM chains is interchangeable).
3. **Cross-chain wiring** — register each EVM bridge proxy as a trusted remote on the Stellar bridge.

The EVM bridges cannot be wired correctly until the Stellar messenger address is known, because `DeployEthereumScript` and `DeployBaseScript` read `STELLAR_MAINNET_MESSENGER` from `.env` and bake it into the bridge's `trustedRemote` mapping at deploy time.

## Stellar Deployment

All Stellar operations go through `contracts/stellar/Makefile`. The Makefile delegates to `scripts/bridge` (the unified dispatcher); you should not need to invoke that script directly.

### One-time CLI identity setup

```bash
stellar keys generate --global deployer --network mainnet     # or testnet
# Fund the resulting G... address on mainnet by any means
# (testnet: `stellar keys fund deployer --network testnet`)

# Confirm the alias is usable
stellar keys address deployer    # prints G...
```

### Deploy

```bash
cd contracts/stellar

# Dry-run first: interactive wizard prompts for all variables (network,
# account, optimized WASM, Axelar addresses, EVM_CHAINS, fee recipient).
# Defaults are pulled from env; press Enter to accept. No tx submitted.
# Prints all 9+ stellar CLI commands with your real parameters.
make dry-run STELLAR_NETWORK=mainnet

# Testnet (default; STELLAR_NETWORK=testnet implicit)
make deploy

# Mainnet — interactive: prompts for typed 'MAINNET' confirmation
make deploy STELLAR_NETWORK=mainnet

# Mainnet — CI / non-interactive
STELLAR_CONFIRM_MAINNET=I_UNDERSTAND \
  make deploy STELLAR_NETWORK=mainnet
```

`make deploy` performs, in order:
1. Build (`build --optimize` on mainnet; optimized WASM is mandatory).
2. Upload the wrapped-PT WASM and capture its hash.
3. Deploy the Axelar messenger and the PT bridge.
4. Initialize both contracts (admin, fee_recipient, axelar gateway/gas_service/gas_token).
5. Register the wrapped-PT WASM hash on the bridge.
6. Map each entry in `EVM_CHAINS` (`name:id,name:id`) to its Axelar chain identifier via `set_chain_name`. Default for mainnet is `ethereum:1,base:8453`.

Output is written to `contracts/stellar/deployment-<network>.json`. Prior records are backed up with a timestamped `.bak` suffix before overwrite.

### Mainnet guards (auto-enforced)

- Typed `MAINNET` confirmation OR `STELLAR_CONFIRM_MAINNET=I_UNDERSTAND` for CI.
- Git working tree must be clean (override with `STELLAR_ALLOW_DIRTY=1` for emergencies).
- Deployer XLM balance ≥ `MIN_DEPLOYER_BALANCE_XLM` (default `100`; override in `.env` or with the interactive prompt — type `CONTINUE` — or `STELLAR_BALANCE_OVERRIDE=I_UNDERSTAND` for CI).
- Optimized WASM is mandatory — no fallback to unoptimized.
- Re-deploys are blocked unless `FORCE=1` (with backup of the prior JSON).

Every tx-submitting Make target prints pre/post deployer balance and the XLM delta on completion.

### Axelar Stellar addresses (canonical)

Defined in `contracts/stellar/Makefile`. Do not edit elsewhere.

| | Mainnet | Testnet |
|---|---|---|
| Gateway | `CD6VSKXB4HY2DWU7EP2PUIYTBJBJ36LDJXEZN4NSXFYF5YP37DDFX6NF` | `CB2JYOOZPHO43R57TC5PXV22QICKIDC5NKRF62BZG2J6JYFUIQPIAYY3` |
| Gas Service | `CDZNIEA5FLJY2L4BWFW3P6WPFYWQNZTNP6ED2K5UHD5PNYTIMNFZDD3W` | `CCLZOCGHHC6F6JCZHEUP53LDQHRBPPCNRYXOVFZFS3O63OGRC47CKCGV` |
| Gas Token (XLM SAC) | `CAS3J7GYLGXMF6TDJBBYYSE3HQ6BBSMLNUQ34T6TZMYMW2EVH34XOWMA` | `CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC` |

## EVM Deployment

After the Stellar deploy completes, copy the printed `bridge` and `messenger_axelar` strkeys (or read them from `contracts/stellar/deployment-mainnet.json`) into your repo-root `.env` as `STELLAR_MAINNET_BRIDGE` and `STELLAR_MAINNET_MESSENGER`. Then:

```bash
cd contracts/evm
set -a; source ../../.env; set +a    # picks up RPC URLs and STELLAR_MAINNET_*

# Dry-run first (drop --broadcast)
forge script script/DeployProxy.s.sol:DeployEthereumScript \
  --rpc-url $ETHEREUM_RPC_URL --account $EVM_KEYSTORE

# Then for real
forge script script/DeployProxy.s.sol:DeployEthereumScript \
  --rpc-url $ETHEREUM_RPC_URL --account $EVM_KEYSTORE \
  --broadcast --verify \
  --etherscan-api-key $ETHERSCAN_API_KEY \
  --slow

# Base
forge script script/DeployProxy.s.sol:DeployBaseScript \
  --rpc-url $BASE_RPC_URL --account $EVM_KEYSTORE \
  --broadcast --verify \
  --etherscan-api-key $BASESCAN_API_KEY \
  --slow
```

> Legacy fallback: drop `--account $EVM_KEYSTORE` and add `export PRIVATE_KEY=$EVM_DEPLOYER_PRIVATE_KEY` instead, if you haven't migrated to the keystore yet.

`DeployEthereumScript` and `DeployBaseScript` each:
- Verify `block.chainid` matches the expected mainnet ID.
- Check Axelar Gateway / Gas Service have code at the canonical addresses.
- Deploy `AccessManager` (**or reuse if `EVM_ACCESS_MANAGER` is set in env**), `AxelarMessenger` (impl + Transparent proxy), `PTBridge` (impl + Transparent proxy), `WrappedStellarPT` (impl + Beacon).
- Initialize both proxies, register the Stellar chain identifier, and set `trustedRemote` to `STELLAR_MAINNET_MESSENGER`.
- Print a deployment summary + verification commands.

> **⚠ Re-runs**: If a deploy fails mid-flight, or you need to redeploy for any reason, **export `EVM_ACCESS_MANAGER=0x...`** with the address from the first deploy's summary. Without it, the script deploys a brand-new AccessManager and the new bridge/messenger are wired to it — leaving you with two disjoint sets of contracts on chain and the role grants on the *original* AccessManager pointing at nothing useful. If you've already hit this, see [Repair scripts](#repair-scripts) below.

**Save these addresses** from each chain's `=== Deployment Summary ===`:
- `AccessManager` (needed for any re-deploy on this chain — pass as `EVM_ACCESS_MANAGER`)
- `PTBridge Proxy` (needed for Stellar trusted-remote wiring)
- `AxelarMessenger Proxy`
- `WrappedStellarPT Beacon`

### Testnet equivalents

| Chain | Script | Chain ID |
|---|---|---|
| Sepolia | `DeploySepoliaScript` | 11155111 |
| Arbitrum Sepolia | `DeployArbitrumSepoliaScript` | 421614 |
| Base Sepolia | `DeployBaseSepoliaScript` | 84532 |

Testnet RPC URLs come from `.env` (`SEPOLIA_RPC_URL`, `BASE_SEPOLIA_RPC_URL`, etc.). The testnet Stellar messenger and chain identifier are hardcoded in `DeployProxyScript` as `STELLAR_MESSENGER_ADDRESS_TESTNET` and `STELLAR_CHAIN_TESTNET`.

### Axelar EVM addresses

Defined in `contracts/evm/script/DeployProxy.s.sol`. Verify against [Axelar's mainnet directory](https://docs.axelar.dev/resources/contract-addresses/mainnet/) before any mainnet broadcast — the script asserts `code.length > 0` at each address, so a wrong address fails before state is written.

### Two-phase deploy (deploy now, hand off later)

Use this when **you don't have role grants on the canonical Spectra AccessManager** for a chain (e.g. the AM exists but a different multisig is admin). Common case on Base: `spectra-contracts-configs/global/base.json` lists an `accessManager` you don't control. Reusing it via `EVM_ACCESS_MANAGER` would fail at the first `setBridge`/`migrateMessenger` call with `AccessManagedUnauthorized`.

**Phase 1 — deploy under your own AccessManager.** Don't set `EVM_ACCESS_MANAGER`. The script deploys a fresh AM with your deployer as admin, wires bridge + messenger to it, and you can immediately call fees / roles / pause without coordination.

```bash
cd contracts/evm
set -a; source ../../.env; set +a
unset EVM_ACCESS_MANAGER

forge script script/DeployProxy.s.sol:DeployBaseScript \
  --rpc-url "$BASE_RPC_URL" --account "$EVM_KEYSTORE" \
  --broadcast --verify --etherscan-api-key "$BASESCAN_API_KEY" --slow
```

The recap prints the new AM, bridge proxy, messenger proxy — record them.

**Phase 2 — migrate to the canonical AM** when you're ready to hand off (coordinated with whoever controls it). Run `ChangeAuthority.s.sol`:

```bash
export EVM_ACCESS_MANAGER=0x4973b53b300d64ab72147EFF8C9d962f6b1dA02e   # target = Spectra Base AM
export EVM_BRIDGE_ADDRESS=0x<phase1_bridge_proxy>
export EVM_MESSENGER_ADDRESS=0x<phase1_messenger_proxy>

forge script script/ChangeAuthority.s.sol:ChangeAuthorityScript \
  --rpc-url "$BASE_RPC_URL" --account "$EVM_KEYSTORE" \
  --broadcast --slow
```

**Rules between phases:**
- Your deployer must still be admin of the Phase 1 AM at the moment you run Phase 2 (the script needs to call `phase1AM.execute(...)`).
- After Phase 2, you lose admin control over those contracts — restricted functions become callable only by whoever the canonical AM authorizes.
- Use Phase 1 to do all the operational setup (fees, rate limits, pause role grants) BEFORE migrating.

### Repair scripts

For when a deploy already happened with bad inputs. Each is a single-tx forge script.

#### `FixTrustedRemote.s.sol`

Use when the bridge's `trustedRemote` was wired to a placeholder (e.g. `STELLAR_MAINNET_MESSENGER` was `"C..."` literally in `.env` during the deploy). Inbound messages from Stellar reject as `UntrustedSource` until this is corrected.

```bash
cd contracts/evm
# Make sure .env has the REAL Stellar messenger strkey now.
set -a; source ../../.env; set +a
export EVM_BRIDGE_ADDRESS=0x<bridge_proxy>
export EVM_MESSENGER_ADDRESS=0x<messenger_proxy>

forge script script/FixTrustedRemote.s.sol:FixTrustedRemoteScript \
  --rpc-url "$ETHEREUM_RPC_URL" --account "$EVM_KEYSTORE" \
  --broadcast --slow
```

Single tx; calls `bridge.migrateMessenger(messenger, STELLAR_MAINNET_MESSENGER)` which atomically updates both fields. The script validates the new strkey before broadcast.

#### `ChangeAuthority.s.sol`

Use when a redeploy created the bridge + messenger under a *new* `AccessManager` (because `EVM_ACCESS_MANAGER` wasn't set) and you want to repoint them at a different AccessManager — typically your *original* one that already has roles configured.

```bash
cd contracts/evm
set -a; source ../../.env; set +a
export EVM_ACCESS_MANAGER=0x<target_access_manager>    # the one with your role grants
export EVM_BRIDGE_ADDRESS=0x<new_bridge_proxy>
export EVM_MESSENGER_ADDRESS=0x<new_messenger_proxy>

forge script script/ChangeAuthority.s.sol:ChangeAuthorityScript \
  --rpc-url "$ETHEREUM_RPC_URL" --account "$EVM_KEYSTORE" \
  --broadcast --slow
```

Reads the current authority from each target via `authority()`, then calls `currentAM.execute(target, abi.encodeCall(setAuthority, targetAM))`. The deployer must be admin of the *current* AccessManager (true if you ran the latest deploy with your wallet). No-op if both contracts already point at the target.

#### Recommended sequence for a broken deploy

1. **Run `FixTrustedRemote`** first — quick, low-stakes, repairs the cross-chain wiring while you still have permissions on the existing AM.
2. **Run `ChangeAuthority`** only if you need to move to a different AM. Otherwise, just configure roles on the AccessManager that was created.
3. **Don't redeploy** unless `EVM_ACCESS_MANAGER` is set. A redeploy without it produces a third disjoint set of contracts.

## Cross-Chain Wiring

After both Stellar and the EVM chains are deployed, register each EVM bridge proxy as a trusted remote on the Stellar bridge:

```bash
cd contracts/stellar

# Ethereum
make set-trusted-remote STELLAR_NETWORK=mainnet \
  EVM_CHAIN=ethereum EVM_BRIDGE=0x<ethereum_bridge_proxy>

# Base
make set-trusted-remote STELLAR_NETWORK=mainnet \
  EVM_CHAIN=base EVM_BRIDGE=0x<base_bridge_proxy>
```

Each call requires the mainnet confirmation flow (typed `MAINNET` or `STELLAR_CONFIRM_MAINNET=I_UNDERSTAND`). `BRIDGE_ADDRESS` is auto-resolved from `deployment-mainnet.json`.

The EVM side already trusts the Stellar messenger at deploy time (via the `STELLAR_MAINNET_MESSENGER` env var the EVM scripts consume), so no symmetric step is needed there.

## Post-Deployment Configuration

All operations are exposed as `make` targets. Pass `STELLAR_NETWORK=mainnet` for mainnet (default is testnet).

### Fees

```bash
# 50 bps = 0.5%; optional BRIDGE_BACK_BPS for the reverse direction
make set-fee BPS=50 RECIPIENT=G... [BRIDGE_BACK_BPS=50]
```

Max BPS is `1000` (10%). The dispatcher rejects higher values.

### Rate limits (per-PT)

Rate limits are per-PT only (matches EVM semantics). Unset = unlimited; `MAX=0` blocks the PT entirely.

```bash
make set-rate-limit PT=C... MAX=1000000000 WINDOW=86400      # 1B units per day
```

### Roles

```bash
make set-roles ROLE=operator  NEW=G...
make set-roles ROLE=guardian  NEW=G...
make set-roles ROLE=upgrader  NEW=G...
make set-roles ROLE=admin     NEW=G...    # final: rotate admin to multisig
```

### Emergency

```bash
make pause       # / make unpause
```

### Slippage protection (caller-side)

Bridge entry points `bridge_native_pt_to_evm` and `bridge_back_to_evm` accept `--min_amount_out`. If the net amount after fees drops below this floor, the bridge reverts with `MinAmountOutNotMet`. Pass `0` for no minimum.

### EVM-side equivalents

The EVM bridge exposes the same configuration via `AccessManager`-gated functions. Typical sequence (use `cast` or a multisig UI):

```bash
# Set fees (BPS = bps) — cast prompts for keystore password once per call
cast send $EVM_BRIDGE "setBridgeFee(uint256)" 50 --account $EVM_KEYSTORE --rpc-url $RPC
cast send $EVM_BRIDGE "setFeeRecipient(address)" 0xFEE --account $EVM_KEYSTORE --rpc-url $RPC

# Set per-PT rate limit
cast send $EVM_BRIDGE "setRateLimitForPT(address,uint256,uint64)" \
  $PT 1000000000000000000000 86400 --account $EVM_KEYSTORE --rpc-url $RPC

# Transfer AccessManager admin to multisig (final step!)
cast send $ACCESS_MANAGER "grantRole(uint64,address,uint32)" 0 $MULTISIG 0 --account $EVM_KEYSTORE --rpc-url $RPC
```

## Contract Verification

A single `forge script` invocation can only target one verifier at a time. Run the deploy with one explorer's `--verify` flag, then run `forge verify-contract` as a follow-up for any additional explorers.

### Inline (during deploy)

#### Etherscan family (default)

```bash
forge script script/DeployProxy.s.sol:DeployEthereumScript \
  --rpc-url $ETHEREUM_RPC_URL --broadcast --slow \
  --verify --verifier etherscan --etherscan-api-key $ETHERSCAN_API_KEY
```

#### Blockscout

Blockscout doesn't require an API key. Pass the API endpoint via `--verifier-url`:

```bash
forge script script/DeployProxy.s.sol:DeployEthereumScript \
  --rpc-url $ETHEREUM_RPC_URL --broadcast --slow \
  --verify --verifier blockscout \
  --verifier-url https://eth.blockscout.com/api/
```

### Follow-up verification (any explorer, no redeploy)

After deployment, verify each implementation contract individually. Proxies need their constructor args supplied.

#### Etherscan

```bash
# Implementation
forge verify-contract \
  --chain-id 1 \
  --verifier etherscan --etherscan-api-key $ETHERSCAN_API_KEY \
  $IMPL_ADDRESS \
  src/PTBridge.sol:PTBridge

# Proxy
forge verify-contract \
  --chain-id 1 \
  --verifier etherscan --etherscan-api-key $ETHERSCAN_API_KEY \
  $PROXY_ADDRESS \
  @openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol:TransparentUpgradeableProxy \
  --constructor-args $(cast abi-encode "constructor(address,address,bytes)" $IMPL $ADMIN $INIT_DATA)
```

#### Blockscout

Same shape, swap the verifier flags. Use the chain's specific Blockscout instance:

```bash
forge verify-contract \
  --chain-id 1 \
  --verifier blockscout \
  --verifier-url https://eth.blockscout.com/api/ \
  $IMPL_ADDRESS \
  src/PTBridge.sol:PTBridge
```

### Blockscout API endpoints

| Chain | Verifier URL |
|---|---|
| Ethereum | `https://eth.blockscout.com/api/` |
| Base | `https://base.blockscout.com/api/` |
| Optimism | `https://optimism.blockscout.com/api/` |
| Arbitrum | `https://arbitrum.blockscout.com/api/` |
| Sepolia | `https://eth-sepolia.blockscout.com/api/` |
| Base Sepolia | `https://base-sepolia.blockscout.com/api/` |

> If you self-host Blockscout, point `--verifier-url` at your instance's `/api/` endpoint. The trailing slash matters for some Foundry versions.

### Verifying everything (typical mainnet flow)

```bash
# 1. Deploy with Etherscan verification inline.
forge script script/DeployProxy.s.sol:DeployEthereumScript \
  --rpc-url $ETHEREUM_RPC_URL --broadcast --slow \
  --verify --verifier etherscan --etherscan-api-key $ETHERSCAN_API_KEY

# 2. Re-verify the same implementations on Blockscout.
for c in \
  "$BRIDGE_IMPL src/PTBridge.sol:PTBridge" \
  "$MESSENGER_IMPL src/adapters/AxelarMessenger.sol:AxelarMessenger" \
  "$WRAPPED_IMPL src/WrappedStellarPT.sol:WrappedStellarPT"; do
  set -- $c
  forge verify-contract --chain-id 1 \
    --verifier blockscout \
    --verifier-url https://eth.blockscout.com/api/ \
    "$1" "$2"
done
```

## Upgrading

### EVM

Each TransparentUpgradeableProxy has its own `ProxyAdmin` (deployed implicitly by OZ). Use `ProxyAdmin.upgradeAndCall(proxy, newImpl, data)` via the admin role (held by the `AccessManager` after final rotation).

### Stellar

```bash
# Build + upload the new bridge WASM
make optimize STELLAR_NETWORK=mainnet
# (upload via the dispatcher's internal upload step or directly:)
stellar contract upload \
  --wasm target/wasm32v1-none/release/pt_bridge.optimized.wasm \
  --source deployer --network mainnet
# This prints the new WASM hash.

# Tell the bridge to swap implementation
stellar contract invoke \
  --network mainnet --source deployer --id <bridge> \
  -- upgrade --new_wasm_hash <new_hash>
```

To update the wrapped-PT template (so newly-deployed wrappers use the new impl):

```bash
stellar contract upload --wasm target/wasm32v1-none/release/wrapped_pt.optimized.wasm \
  --source deployer --network mainnet
make set-wasm-hash HASH=<new_hash> STELLAR_NETWORK=mainnet
```

Existing wrapped-PT instances are not re-pointed by `set_wasm_hash`; they continue running their original code unless individually migrated.

## Troubleshooting

### "Unsupported chain"
The chain ID isn't in `contracts/evm/script/DeployProxy.s.sol:setUp()`. Add an entry to `axelarAddresses[YOUR_CHAIN_ID]`.

### "Optimized WASM missing for mainnet"
The mainnet path requires `target/wasm32v1-none/release/<contract>.optimized.wasm`. Run `make optimize STELLAR_NETWORK=mainnet`.

### "MAINNET op requires interactive prompt or STELLAR_CONFIRM_MAINNET=I_UNDERSTAND"
You're invoking a mainnet target through a non-TTY (CI, pipe, screen). Set `STELLAR_CONFIRM_MAINNET=I_UNDERSTAND` explicitly.

### "Refusing to redeploy. Pass FORCE=1 to override."
`deployment-<network>.json` already has a populated `bridge` contract address. Re-running burns XLM and replaces the deployment record. `FORCE=1` will redeploy and back up the old JSON.

### "STELLAR_SECRET/STELLAR_PUBLIC found in env — unsetting"
You have one or both in `.env`. The dispatcher removes them from env so they don't reach subprocesses. Best fix: delete them from `.env` entirely; keep the key only in the stellar CLI identity file.

### EVM verification fails
- Wrong chain-id, wrong API key, or stale compiler. Check `foundry.toml` and the explorer's status.
- For proxies, you usually need to verify the implementation first, then the proxy with constructor args.

### Stellar deploy fails mid-flow
The cost-tracking trap prints how much XLM was spent before failure. The deployment record is only written at the end, so a partial deploy leaves the prior `deployment-<network>.json` intact. The orphaned on-chain contracts can be ignored or wired manually.

### Monitoring
- Axelar mainnet: https://axelarscan.io
- Axelar testnet: https://testnet.axelarscan.io
- Stellar Horizon (account history): `https://horizon.stellar.org/accounts/<G…>` (testnet: `horizon-testnet.stellar.org`)
