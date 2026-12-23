# Spectra PT Bridge - EVM to Stellar

Cross-chain bridge for Spectra Principal Tokens (PTs) between EVM chains and Stellar, powered by Axelar GMP (with LayerZero V2 adapter available).

## Overview

This bridge enables users to:
- **Bridge PTs from EVM → Stellar** (Type 1): Lock PTs on EVM, receive wrapped PTs on Stellar
- **Bridge PTs from Stellar → EVM** (Type 2): Burn wrapped PTs on Stellar, unlock original PTs on EVM
- **Bridge native Stellar PTs to EVM** (Type 3): Lock PTs on Stellar, receive wrapped ERC20s on EVM
- **Bridge native Stellar PTs back** (Type 4): Burn wrapped ERC20s on EVM, unlock PTs on Stellar

The architecture is modular — the `IBridgeMessenger` interface abstracts the messaging layer, allowing adapters for Axelar, LayerZero, or any future protocol.

## Project Structure

```
spectra_bridge_stellar/
├── contracts/
│   ├── evm/                          # Solidity contracts (Foundry + Soldeer)
│   │   ├── src/
│   │   │   ├── PTBridge.sol                # Main bridge contract
│   │   │   ├── WrappedStellarPT.sol        # ERC20 wrapper for Stellar PTs (Beacon proxy impl)
│   │   │   ├── adapters/
│   │   │   │   ├── AxelarMessenger.sol      # Axelar GMP adapter
│   │   │   │   └── LayerZeroMessenger.sol   # LayerZero V2 adapter
│   │   │   ├── interfaces/
│   │   │   │   ├── IBridgeMessenger.sol     # Messenger interface
│   │   │   │   └── IPTBridge.sol            # Bridge interface
│   │   │   └── libraries/
│   │   │       └── BridgeMessages.sol       # Message encoding/decoding
│   │   ├── test/                            # Foundry tests
│   │   └── script/                          # Deployment scripts
│   │
│   └── stellar/                      # Soroban contracts (Rust)
│       ├── contracts/
│       │   ├── bridge/               # Stellar bridge contract
│       │   ├── bridge-axelar/        # Axelar messenger for Stellar
│       │   ├── bridge-traits/        # Shared traits (Messenger, PrincipalToken, WrappedPt)
│       │   └── wrapped-pt/           # Wrapped PT token (OZ fungible)
│       ├── Makefile                 # User-facing UI for deploy + ops
│       └── scripts/
│           ├── bridge                # Unified dispatcher (invoked by Makefile)
│           └── e2e-bridge-test.sh    # E2E test fixture
│
├── deployments/                      # Deployment artifacts
│   └── sepolia.json
│
└── docs/
    ├── ARCHITECTURE.md
    ├── E2E-BRIDGE-GUIDE.md
    └── ...
```

## Prerequisites

### EVM Development
- [Foundry](https://book.getfoundry.sh/getting-started/installation)

### Stellar Development
- [Rust](https://www.rust-lang.org/tools/install)
- [Stellar CLI](https://developers.stellar.org/docs/tools/developer-tools/cli/install-cli)
- wasm32 target: `rustup target add wasm32-unknown-unknown`
- `jq` (used by the deploy/ops dispatcher)

## Quick Start

### EVM Contracts

```bash
cd contracts/evm

# Install dependencies (Soldeer)
forge soldeer install

# Build
forge build

# Run tests
forge test

# Run tests with verbosity
forge test -vvv
```

### Stellar Contracts

```bash
cd contracts/stellar

# Build
make build

# Run tests
make test

# Build optimized for deployment
make optimize
```

## Deployment

### EVM Deployment

All EVM contracts use TransparentUpgradeableProxy + AccessManager pattern. WrappedStellarPT instances use UpgradeableBeacon + BeaconProxy.

**Run order:** deploy Stellar first (so the messenger strkey is known), then EVM. The EVM scripts bake `STELLAR_MAINNET_MESSENGER` from the repo-root `.env` into the bridge's trusted-remote mapping at deploy time.

1. Import your deployer key into the Foundry keystore (one-time):
```bash
cast wallet import $EVM_KEYSTORE --interactive    # paste private key, set a password
```

2. Load RPC URLs / address-only env vars from the repo-root `.env`:
```bash
cd contracts/evm
set -a; source ../../.env; set +a
```

3. Deploy each chain with its specialized script (keystore prompts for password):
```bash
# Mainnet
forge script script/DeployProxy.s.sol:DeployEthereumScript \
  --rpc-url $ETHEREUM_RPC_URL --account $EVM_KEYSTORE \
  --broadcast --verify --etherscan-api-key $ETHERSCAN_API_KEY --slow

forge script script/DeployProxy.s.sol:DeployBaseScript \
  --rpc-url $BASE_RPC_URL --account $EVM_KEYSTORE \
  --broadcast --verify --etherscan-api-key $BASESCAN_API_KEY --slow

# Testnets (same pattern; just add --account $EVM_KEYSTORE)
forge script script/DeployProxy.s.sol:DeploySepoliaScript --rpc-url $SEPOLIA_RPC_URL --account $EVM_KEYSTORE --broadcast --verify
```

> **⚠ Re-deploying on a chain that already has an AccessManager?** Set `EVM_ACCESS_MANAGER=0x...` in `.env` (or `export` it) before running the script. Without it the script deploys a *new* AccessManager and the fresh contracts are wired to it — disjoint from your original one. The first deploy's summary prints the AccessManager address you'll want here.
>
> **Don't have role grants on the canonical AM?** Drop `EVM_ACCESS_MANAGER`, deploy under your own AM, configure everything, then migrate later via `ChangeAuthority.s.sol`. See [docs/DEPLOYMENT.md#two-phase-deploy-deploy-now-hand-off-later](docs/DEPLOYMENT.md#two-phase-deploy-deploy-now-hand-off-later).
>
> Already got bitten by an accidental fresh-AM? See [docs/DEPLOYMENT.md#repair-scripts](docs/DEPLOYMENT.md#repair-scripts).

3. After both EVM deploys, register each EVM **AxelarMessenger** as a trusted remote on the Stellar side. Note: Axelar's canonical chain names are **case-sensitive per chain** (Ethereum is capitalized, base is lowercase — see [docs/AXELAR_GMP.md](docs/AXELAR_GMP.md#canonical-chain-names)), and the messenger address must be **EIP-55 checksum case** (byte-exact match required):
```bash
cd ../stellar
make set-trusted-remote STELLAR_NETWORK=mainnet EVM_CHAIN=Ethereum EVM_MESSENGER=0x442D81FBAa5dD71aDF3CDa4b8Ea945C25A63F36a
make set-trusted-remote STELLAR_NETWORK=mainnet EVM_CHAIN=base     EVM_MESSENGER=0x442D81FBAa5dD71aDF3CDa4b8Ea945C25A63F36a
```
The trusted remote is the **EVM AxelarMessenger proxy**, NOT the EVM bridge proxy — Axelar's gateway records the contract that called `callContract()` as the source, which is the messenger.

See [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md) for the full production flow, including mainnet guards, verification, and upgrades.

### Stellar Deployment

All Stellar operations go through the `Makefile` in `contracts/stellar`. The Makefile delegates to `scripts/bridge` — you should never need to invoke that script directly.

#### One-time setup

```bash
# Generates a new keypair AND stores the secret in the stellar CLI's
# identity file (~/.config/stellar/identity/deployer.toml).
stellar keys generate --global deployer --network testnet
stellar keys fund deployer --network testnet      # testnet only

# In the repo-root .env, only set the alias — never the secret.
#
```

> Stellar signing always goes through the CLI's identity store. The dispatcher auto-strips `STELLAR_SECRET` / `STELLAR_PUBLIC` from env if it finds them, so they can't leak to subprocesses. If you already provisioned a key on another machine, transfer it with `stellar keys add deployer --secret-key S…`.

#### Deploy

```bash
cd contracts/stellar

# Testnet (default network)
make deploy

# Mainnet — interactive: prompts for typed "MAINNET" confirmation
make deploy STELLAR_NETWORK=mainnet

# Mainnet — CI / non-interactive
STELLAR_CONFIRM_MAINNET=I_UNDERSTAND \
  make deploy STELLAR_NETWORK=mainnet
```

`make deploy` performs: build (optimized on mainnet) → install wrapped-PT WASM → deploy messenger + bridge → initialize both → register the wrapped-PT WASM hash → wire EVM chain-name mappings from `EVM_CHAINS`. Results are written to `deployment-<network>.json`.

**Mainnet guards** (auto-enforced):
- typed `MAINNET` confirmation (or `STELLAR_CONFIRM_MAINNET=I_UNDERSTAND`)
- git working tree must be clean (override with `STELLAR_ALLOW_DIRTY=1`)
- deployer XLM balance ≥ `MIN_DEPLOYER_BALANCE_XLM` (default 100; lower in `.env`, accept interactively by typing `CONTINUE`, or bypass via `STELLAR_BALANCE_OVERRIDE=I_UNDERSTAND` for CI)
- optimized WASM is **required** (no silent fallback to unoptimized)
- re-deploys blocked unless `FORCE=1` (with backup of the prior JSON)

Every tx-submitting target prints pre/post deployer balance and the XLM delta on completion, so you always see what an operation cost.

#### Configure (after EVM bridges are deployed)

```bash
# Trusted remotes — one call per EVM chain.
# EVM_CHAIN must be Axelar's canonical chain_name (case-sensitive: "Ethereum" capitalized, "base" lowercase).
# EVM_MESSENGER is the AxelarMessenger proxy in EIP-55 checksum casing (NOT the bridge proxy).
make set-trusted-remote EVM_CHAIN=Ethereum EVM_MESSENGER=0xABC...
make set-trusted-remote EVM_CHAIN=base     EVM_MESSENGER=0xDEF...

# Fees, rate limits, roles
make set-fee BPS=50 RECIPIENT=G...
make set-rate-limit PT=C... MAX=1000000000 WINDOW=86400
make set-roles ROLE=operator NEW=G...

# Emergency
make pause       # / make unpause
```

`BRIDGE_ADDRESS` is auto-resolved from `deployment-<network>.json`; override with `BRIDGE_ADDRESS=C...` if needed. Run `make help` for the full target surface.

#### Optional: fake-PT for end-to-end testing (testnet only)

```bash
# MATURITY required (unix ts) — no default for safety
make deploy-fake-pt MATURITY=$(( $(date +%s) + 365*24*3600 ))
```

The dispatcher rejects `deploy-fake-pt` on mainnet — real PTs come from Spectra in production.

## Testnet Deployments

### Ethereum Sepolia

| Contract | Address |
|----------|---------|
| AccessManager | `0x0ab650B308a3c5AaCafb8cB22D8e3ECDFD864211` |
| PTBridge (Proxy) | `0xe396411F8c4A61Cf93a750fAF2b7c0a0Ad12Eec3` |
| PTBridge (Implementation) | `0x53E56b0Db52f542871D8Dc9C490753A83c7fD19B` |
| AxelarMessenger (Proxy) | `0xa0FCa744165403F9E6F2611d721D38962a55Aa0B` |
| AxelarMessenger (Implementation) | `0x058d9C933b0afa592e3805d48d20fB00E0aafE9F` |
| WrappedStellarPT (Beacon) | `0x3C290e077935E583b36E14BA1afCd5e5b422204e` |
| WrappedStellarPT (Implementation) | `0xfd677fEe7D18A9BCD207CE7b24Fd2E3343F852A4` |

### Stellar Testnet

| Contract | Address |
|----------|---------|
| PT Bridge | `CCCR5ASTQ6UD5754HTYATKWRAREBJRVAYHD3GWCIMDHSRWDETGSWWTPC` |
| Axelar Messenger | `CCFYIX4QBD4GGXHQ6UGU7HD3LJLGLSFT2QHU7L5AEX5XKAJWSDOXE4B3` |

### Cross-Chain Configuration

- Stellar chain identifier (as Axelar source_chain): `stellar` (lowercase per `chain_name` in Axelar's mainnet config; testnet uses its own identifier — verify against `api.axelarscan.io/api/getChains`)
- EVM → Stellar trusted remote: the **Stellar AxelarMessenger** (`CCFYIX4QBD4GGXHQ6UGU7HD3LJLGLSFT2QHU7L5AEX5XKAJWSDOXE4B3` on testnet), not the bridge
- Stellar → EVM trusted remote: the **EVM AxelarMessenger** (`0xa0FCa744165403F9E6F2611d721D38962a55Aa0B` on testnet) stored in EIP-55 checksum case, not the bridge

> **Note**: Full deployment details are stored in `deployments/sepolia.json` and `contracts/stellar/deployment-testnet.json`.

## Usage

### Bridge PT from EVM to Stellar (Type 1)

```solidity
// 1. Approve the bridge
pt.approve(bridgeAddress, amount);

// 2. Bridge to Stellar (include gas payment)
bridge.bridgeToStellar{value: gasCost}(
    ptAddress,
    amount,
    "STELLAR_RECIPIENT_ADDRESS"
);
```

### Bridge native Stellar PT to EVM (Type 3)

```bash
stellar contract invoke \
    --network testnet \
    --id $BRIDGE_ADDRESS \
    --source-account my-account \
    -- \
    bridge_native_pt_to_evm \
    --sender my-account \
    --pt_address $NATIVE_PT_ADDRESS \
    --amount 1000000000 \
    --target_chain_id 11155111 \
    --evm_recipient '0x...' \
    --gas_amount 0 \
    --refund_address "$REFUND_ADDRESS" \
    --min_amount_out 0
```

### E2E Testing

A comprehensive E2E test script covers all 4 message types:
```bash
cd contracts/stellar
./scripts/e2e-bridge-test.sh full
```

See [docs/E2E-BRIDGE-GUIDE.md](docs/E2E-BRIDGE-GUIDE.md) for detailed instructions.

## Testing

### Unit Tests

```bash
# EVM (100 tests)
cd contracts/evm && forge test

# Stellar (98 tests)
cd contracts/stellar && cargo test
```

## Security

- Trusted remote validation for cross-chain messages
- Replay protection handled by underlying protocols (Axelar `validateContractCall`, LayerZero endpoint nonce tracking)
- Pausable contracts for emergency response
- Per-PT rate limiting (no global limit, symmetric with EVM). Unset = `i128::MAX` (unlimited), `0` = block the PT, `v > 0` = enforce at `v`
- Wrapped PT validation via forward mapping on both EVM (`_isWrappedStellarPt`) and Stellar (`DataKey::WrappedPt`)
- Origin data derived from verified storage, not from untrusted contract responses
- Wrapped PTs return only to their origin chain: `bridge_back_to_evm` reverts with `TargetChainMismatch` otherwise, because the same PT address can name a different PT on another EVM chain
- Configurable chain ID → Axelar name mapping (operator-managed, no hardcoded chains)
- Role-based access control: admin, operator, guardian, upgrader (EVM: AccessManaged, Stellar: instance storage)
- Fee collection with configurable BPS (max 10% / 1000 bps), separate bridge and bridge-back fees
- Fee-on-transfer tokens are not supported (documented, not guarded)
- Native Stellar PTs are permissionless — any contract implementing the `PrincipalToken` trait can be bridged
- Slippage protection: callers set `min_amount_out` on bridge entry points to guard against fee changes between submission and execution; reverts with `MinAmountOutNotMet` if net falls below the floor

## Messaging Adapters

The `IBridgeMessenger` interface abstracts cross-chain messaging. Two adapters are implemented:

| Adapter | Status | Notes |
|---------|--------|-------|
| `AxelarMessenger` | Active (testnet) | Uses Axelar GMP gateway |
| `LayerZeroMessenger` | Implemented | Uses LZ V2 endpoint |

Switching adapters is handled through a **grace period migration** to prevent stranding in-flight cross-chain messages.

### Messenger Migration Flow

Each messenger encodes the source sender address differently when it
hands the inbound message off to the bridge:

- **Axelar** forwards the `sourceAddress` string from the source-chain
  gateway event unchanged.
- **LayerZero V2** receives a `bytes32` `Origin.sender` peer and the
  messenger converts it via `_bytes32ToHexString` to a 0x-prefixed
  lowercase hex string.

For the same logical bridge contract on the other chain, those two
representations are different strings. Since `trustedRemotes[chain]`
holds a single string per chain, swapping the messenger and overwriting
that slot with the new encoding must happen **atomically** — otherwise
the previous messenger (still authorised during the grace period) tries
to deliver in-flight inbound messages whose source-address string no
longer matches the rewritten `trustedRemotes` slot, and they fail the
trusted-source check.

1. **Atomic swap** — Call `migrateMessenger(newAddress, chains, newRemotes)` (EVM) or `migrate_messenger(new_address, chains, new_remotes)` (Stellar). One transaction:
   - saves the current messenger as `previousMessenger` / `PREV_MSGR`
   - per chain, snapshots the prior trusted remote into `previousTrustedRemotes[chain]` / `DataKey::PreviousTrustedRemote(chain)`
   - sets the new trusted remote in the new messenger's encoding
   - installs the new messenger

   Chains not listed in `chains[]` keep their old-encoding trusted remote and become effectively disabled under the new messenger until a follow-up `migrateMessenger` adds them.

2. **Grace period** — `receiveMessage` / `receive_message` accept inbound messages whose source address matches **either** the current `trustedRemotes[chain]` or the captured `previousTrustedRemotes[chain]`, regardless of which messenger delivered them. This lets in-flight messages from the previous messenger drain normally during the migration window. On Stellar, `PREV_MSGR` and `PreviousTrustedRemote(chain)` are stored in persistent storage with a **48-hour TTL** (34,560 ledgers).

3. **Clear previous (optional)** — Call `clearPreviousMessenger(chains)` (EVM, restricted) or `clear_previous_messenger(chains)` (Stellar, operator-only). Both zero the previous messenger AND delete the per-chain previous trusted remotes for the chains passed in (symmetric with what `migrateMessenger` set). Mappings aren't iterable on EVM and Soroban persistent storage isn't either, so the operator names the chains to free explicitly — typically the same ones they passed to `migrateMessenger`. Stale entries for chains not passed remain in storage but are inaccessible once the previous messenger is zero (the `onlyMessenger` guard rejects any caller before the trusted-remote check is reached); on Stellar they additionally expire on their own at the `PREV_MSGR`-aligned 48h TTL.

> **Note:** Only one previous era is stored at a time. A second `migrateMessenger` call before clearing/expiry overwrites the previous messenger and any snapshotted previous trusted remotes — both originals are permanently revoked. Plan migrations sequentially.

> **Note:** On Stellar, `receive_message` takes an explicit `caller` parameter because Soroban's `require_auth()` panics on failure with no try/catch. The caller identifies itself, the bridge verifies it matches either the current or previous messenger, then calls `require_auth` on the matched address.

## License

[BUSL-1.1](LICENSE)

## Resources

- [Axelar Documentation](https://docs.axelar.dev)
- [LayerZero V2 Documentation](https://docs.layerzero.network)
- [Stellar Soroban Documentation](https://developers.stellar.org/docs)
- [Spectra Finance](https://spectra.finance)
