# Audits

## Certora — Spectra Bridge, May 2026

[`2026-05-Certora-Spectra-Bridge.pdf`](./2026-05-Certora-Spectra-Bridge.pdf)

Security assessment carried out by [Certora](https://www.certora.com/) between
**1 and 18 May 2026**. The Spectra Bridge was the primary subject of the review,
which also covered the Spectra Router, the Spectra DiamondRouter, and the
Stellar oracles.

Certora reported thirteen findings across the engagement: **no Critical and no
High severity issues**, four Medium, six Low, and three Informational.

### Findings affecting this repository

| ID | Title | Severity | Status |
|----|-------|----------|--------|
| M-01 | Stranded gas tokens inside the messenger | Medium | Fixed |
| M-02 | Messenger protocol changing can leave stranded inbound messages | Medium | Fixed |
| M-03 | Mutable bridge fees can cause users to pay higher fees than expected | Medium | Fixed |
| M-04 | Inconsistent rate limit handling between EVM and Soroban can permanently strand inbound Stellar messages | Medium | Fixed |
| L-01 | Rate-limit window gets reduced by the pre-fee gross amount of tokens | Low | Acknowledged |
| L-03 | Caller is always the refund receiver | Low | Fixed |
| L-05 | Missing TTL extension for persistent storage DataKey entries can lead to DoS | Low | Fixed |
| L-06 | Bridge messages with zero address recipient can cause permanent loss of funds | Low | Fixed |
| I-01 | Exposed asymmetric burn functionality | Informational | Acknowledged |
| I-03 | `allowInitializePath` does not validate remote sender | Informational | Fixed |

The three remaining findings — L-02, L-04 and I-02 — were raised against the
DiamondRouter and the Stellar oracles, which live in separate repositories.

**L-01** and **I-01** were accepted rather than fixed. L-01 notes that the
rate-limit window is consumed by the gross pre-fee amount, so each fee-paying
round trip permanently consumes budget even when the net flow is zero. I-01
notes that the Soroban `WrappedPT` exposes the standard SEP-41 `burn()` and
`burn_from()` paths, which the EVM side restricts to the bridge.

### Relationship between this code and the reviewed revision

Certora reviewed a monorepo snapshot that vendored this codebase, at revisions
`fed17f1` (initial) through `729e914` (final). **The code published here is not
byte-identical to the revision that was reviewed** — development continued after
the assessment concluded, and this repository was first published in July 2026.

Compared with the reviewed revision, the audited contracts differ as follows:

| File | Difference |
|---|---|
| `contracts/evm/src/adapters/AxelarMessenger.sol` | unchanged |
| `contracts/evm/src/adapters/LayerZeroMessenger.sol` | unchanged |
| `contracts/evm/src/WrappedStellarPT.sol` | unchanged |
| `contracts/stellar/contracts/bridge-axelar/src/lib.rs` | unchanged |
| `contracts/stellar/contracts/wrapped-pt/src/lib.rs` | ~5 lines changed |
| `contracts/stellar/contracts/bridge-traits/src/lib.rs` | ~41 lines changed |
| `contracts/evm/src/interfaces/IPTBridge.sol` | ~63 lines changed |
| `contracts/evm/src/PTBridge.sol` | ~101 lines changed |
| `contracts/stellar/contracts/bridge/src/lib.rs` | ~105 lines changed |

Fuzzing and invariant test suites, and the `fake-pt` test contract, were also
added after the review. Readers should treat the report as applying to the
revision it names, not to the current contents of this repository.
