// SPDX-License-Identifier: BUSL-1.1
//! Fuzz tests for the per-user balance invariant:
//!
//!   For every address `u`, the user's wrapped-PT balance equals the running
//!   sum of all `Mint{to=u}`, `Transfer{to=u}` (+) and `Transfer{from=u}`,
//!   `Burn{from=u}` (-) events emitted by the wrapped-PT contract.
//!
//! The test plugs a mock `Messenger` into the `PtBridge`, drives random
//! operations against a real `WrappedPT` deployed by the bridge, decodes the
//! events emitted by every call, and re-derives each user's balance purely
//! from those events. It asserts the model matches `WrappedPT::balance` after
//! every step.

extern crate std;
use std::collections::BTreeMap;

use proptest::prelude::*;
use soroban_sdk::{
    contract, contractimpl,
    testutils::{Address as _, Events as _, Ledger},
    Address, Bytes, BytesN, Env, MuxedAddress, String, TryFromVal,
};
use soroban_sdk::xdr::{ContractEventBody, Int128Parts, ScAddress, ScMap, ScVal};

use crate::{PtBridge, PtBridgeClient, MSG_TYPE_BRIDGE_TO_STELLAR};

// ── Wrapped-PT WASM bundle (deployed by the bridge via deploy_v2) ─────────
mod wrapped_pt_wasm {
    soroban_sdk::contractimport!(
        file = "../../target/wasm32v1-none/release/wrapped_pt.wasm"
    );
}

// ── No-op Messenger that swallows outbound sends ──────────────────────────
#[contract]
pub struct MockMessenger;

#[contractimpl]
impl MockMessenger {
    pub fn send_message(
        _env: Env,
        _sender: Address,
        _destination_chain: String,
        _destination_address: String,
        _payload: Bytes,
        _gas_amount: i128,
        _refund_address: Address,
    ) -> Result<(), bridge_traits::MessengerError> {
        Ok(())
    }

    pub fn protocol_name(env: Env) -> String {
        String::from_str(&env, "mock")
    }
}

// ── Type-1 (BridgeToStellar) ABI payload builder ──────────────────────────
//
// Layout produced by EVM's `abi.encode(uint8 msgType, address ptAddress,
// uint256 amount, uint32 sourceChainId, string stellarRecipient,
// uint256 maturity, address underlying, uint8 decimals, string ptSymbol)`.
fn build_type1_payload(
    env: &Env,
    pt_address: &[u8; 20],
    amount: i128,
    source_chain_id: u32,
    stellar_recipient: &Address,
    maturity: u64,
    underlying: &[u8; 20],
    decimals: u8,
    pt_symbol: &str,
) -> Bytes {
    // Recipient strkey is exactly 56 chars (account or contract).
    let recipient_strkey = stellar_recipient.to_string();
    let mut recipient_buf = [0u8; 56];
    recipient_strkey.copy_into_slice(&mut recipient_buf);
    let recipient_len: u32 = 56;
    let recipient_padded_len: u32 = 64; // ceil(56 / 32) * 32

    let symbol_bytes = pt_symbol.as_bytes();
    let symbol_len = symbol_bytes.len() as u32;
    assert!(symbol_len <= 32, "symbol must fit one 32-byte slot");
    let symbol_padded_len: u32 = 32;

    // Fixed slots: 9 × 32 = 288 bytes. Then recipient (32 length + padded)
    // followed by symbol (32 length + padded).
    let recipient_offset: u32 = 288;
    let symbol_offset: u32 = recipient_offset + 32 + recipient_padded_len;
    let total_len: usize = (symbol_offset + 32 + symbol_padded_len) as usize;

    let mut data = [0u8; 512];
    assert!(total_len <= data.len(), "payload exceeds scratch buffer");

    // Slot 0: msgType
    data[31] = MSG_TYPE_BRIDGE_TO_STELLAR;
    // Slot 1: ptAddress (right-aligned 20 bytes at 44..64)
    data[44..64].copy_from_slice(pt_address);
    // Slot 2: amount (i128 big-endian in last 16 bytes of the slot)
    data[80..96].copy_from_slice(&amount.to_be_bytes());
    // Slot 3: sourceChainId (u32 big-endian in last 4 bytes)
    data[124..128].copy_from_slice(&source_chain_id.to_be_bytes());
    // Slot 4: offset to stellarRecipient string (uint256, last 4 bytes used)
    data[156..160].copy_from_slice(&recipient_offset.to_be_bytes());
    // Slot 5: maturity (u64 big-endian in last 8 bytes)
    data[184..192].copy_from_slice(&maturity.to_be_bytes());
    // Slot 6: underlying address (right-aligned 20 bytes at 204..224)
    data[204..224].copy_from_slice(underlying);
    // Slot 7: decimals (uint8 at byte 255)
    data[255] = decimals;
    // Slot 8: offset to ptSymbol string
    data[284..288].copy_from_slice(&symbol_offset.to_be_bytes());

    // Dynamic: stellarRecipient (length + content + zero padding)
    let r_off = recipient_offset as usize;
    data[(r_off + 28)..(r_off + 32)].copy_from_slice(&recipient_len.to_be_bytes());
    data[(r_off + 32)..(r_off + 32 + 56)].copy_from_slice(&recipient_buf);

    // Dynamic: ptSymbol (length + content + zero padding)
    let s_off = symbol_offset as usize;
    data[(s_off + 28)..(s_off + 32)].copy_from_slice(&symbol_len.to_be_bytes());
    data[(s_off + 32)..(s_off + 32 + symbol_bytes.len())].copy_from_slice(symbol_bytes);

    Bytes::from_slice(env, &data[..total_len])
}

// ── Event decoding helpers ────────────────────────────────────────────────
//
// `WrappedPT` uses soroban-sdk's default contractevent encoding:
//   topics = [Symbol(name), <#[topic] fields…>]
//   data   = Map<Symbol, Val> sorted by key (contains the non-topic fields)
//
// We only care about three of those events for the invariant:
//   * Mint     → topics: ["mint",     to];        data: { amount }
//   * Burn     → topics: ["burn",     from];      data: { amount }
//   * Transfer → topics: ["transfer", from, to];  data: { amount, to_muxed_id }

fn amount_from_data(data: &ScVal) -> Option<i128> {
    let map: &ScMap = match data {
        ScVal::Map(Some(m)) => m,
        _ => return None,
    };
    for entry in map.0.iter() {
        if let ScVal::Symbol(key) = &entry.key {
            if key.0.as_slice() == b"amount" {
                if let ScVal::I128(Int128Parts { hi, lo }) = entry.val {
                    return Some(((hi as i128) << 64) | (lo as i128));
                }
            }
        }
    }
    None
}

fn address_from_topic(val: &ScVal) -> Option<ScAddress> {
    match val {
        ScVal::Address(a) => Some(a.clone()),
        _ => None,
    }
}

/// Replays every wrapped-PT mint/transfer/burn event from the last contract
/// invocation into `model`, accumulating per-address balance deltas.
fn apply_events_to_model(
    env: &Env,
    wrapped_pt: &Address,
    model: &mut BTreeMap<ScAddress, i128>,
) {
    let events = env.events().all().filter_by_contract(wrapped_pt);
    for event in events.events() {
        let ContractEventBody::V0(body) = &event.body;
        let topics = body.topics.as_slice();
        if topics.is_empty() {
            continue;
        }
        let name = match &topics[0] {
            ScVal::Symbol(s) => s.0.as_slice(),
            _ => continue,
        };

        let amount = match amount_from_data(&body.data) {
            Some(a) => a,
            None => continue,
        };

        match name {
            b"transfer" if topics.len() >= 3 => {
                if let (Some(from), Some(to)) =
                    (address_from_topic(&topics[1]), address_from_topic(&topics[2]))
                {
                    *model.entry(from).or_insert(0) -= amount;
                    *model.entry(to).or_insert(0) += amount;
                }
            }
            b"mint" if topics.len() >= 2 => {
                if let Some(to) = address_from_topic(&topics[1]) {
                    *model.entry(to).or_insert(0) += amount;
                }
            }
            b"burn" if topics.len() >= 2 => {
                if let Some(from) = address_from_topic(&topics[1]) {
                    *model.entry(from).or_insert(0) -= amount;
                }
            }
            _ => {}
        }
    }
}

fn sc_to_address(env: &Env, sc: &ScAddress) -> Address {
    Address::try_from_val(env, &ScVal::Address(sc.clone()))
        .expect("ScAddress -> Address conversion")
}

// ── Test environment ──────────────────────────────────────────────────────
struct Fixture {
    env: Env,
    client: PtBridgeClient<'static>,
    wrapped_pt: Address,
    messenger: Address,
    chain: String,
    trusted_remote: String,
    chain_id: u32,
    pt_address: [u8; 20],
    underlying: [u8; 20],
    users: std::vec::Vec<Address>,
}

const PT_ADDRESS: [u8; 20] = [0x42u8; 20];
const UNDERLYING: [u8; 20] = [0x11u8; 20];
const CHAIN_ID: u32 = 1;

/// Setup returns the fixture and the initial model derived from the events
/// emitted by the very first inbound mint. The wrapped-PT address is taken
/// from the bridge's `WrappedPtDeployed` event so we avoid making any
/// read-only contract call between the deploy and the initial event scrape
/// (every contract call clears `env.events().all()`).
fn setup() -> (Fixture, BTreeMap<ScAddress, i128>) {
    let env = Env::default();
    env.mock_all_auths();
    env.ledger().with_mut(|li| {
        li.protocol_version = 25;
    });

    // Real wrapped-PT WASM (deployed by the bridge on the first mint).
    let wasm_hash = env.deployer().upload_contract_wasm(wrapped_pt_wasm::WASM);

    // No-op messenger.
    let messenger = env.register(MockMessenger, ());

    // Bridge.
    let bridge_id = env.register(PtBridge, ());
    let client = PtBridgeClient::new(&env, &bridge_id);
    let admin = Address::generate(&env);
    let fee_recipient = Address::generate(&env);
    client.initialize(&admin, &messenger, &fee_recipient);
    client.set_wasm_hash(&wasm_hash);

    // Chain wiring.
    let chain = String::from_str(&env, "ethereum");
    let trusted_remote =
        String::from_str(&env, "0xdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef");
    client.set_chain_name(&CHAIN_ID, &chain);
    client.set_trusted_remote(&chain, &trusted_remote);

    // Users.
    let mut users = std::vec::Vec::new();
    for _ in 0..5 {
        users.push(Address::generate(&env));
    }

    // Trigger the first inbound message so the bridge deploys the wrapped-PT.
    let payload = build_type1_payload(
        &env,
        &PT_ADDRESS,
        1, // tiny initial mint so the contract exists
        CHAIN_ID,
        &users[0],
        1_700_000_000u64,
        &UNDERLYING,
        18,
        "PT-FUZZ",
    );
    client.receive_message(
        &messenger,
        &chain,
        &String::from_str(&env, "msg-init"),
        &trusted_remote,
        &payload,
    );

    // Walk events from this single invocation: locate the wrapped-PT address
    // from the bridge's `WrappedPtDeployed` event, then replay its Mint event
    // into the initial model in the same pass.
    let (wrapped_pt, model) = {
        let mut wrapped_pt: Option<Address> = None;
        let mut events_for_replay: std::vec::Vec<(std::vec::Vec<ScVal>, ScVal)> =
            std::vec::Vec::new();

        for event in env.events().all().events() {
            let ContractEventBody::V0(body) = &event.body;
            let topics: std::vec::Vec<ScVal> = body.topics.as_slice().to_vec();
            if topics.is_empty() {
                continue;
            }
            if let ScVal::Symbol(s) = &topics[0] {
                if s.0.as_slice() == b"wpt_depl" && topics.len() >= 2 {
                    if let Some(sc_addr) = address_from_topic(&topics[1]) {
                        wrapped_pt = Some(sc_to_address(&env, &sc_addr));
                        continue;
                    }
                }
            }
            events_for_replay.push((topics, body.data.clone()));
        }
        let wrapped_pt = wrapped_pt.expect(
            "bridge must emit WrappedPtDeployed on the first inbound message",
        );

        // For the bootstrap pass we replay every captured event through the
        // same decoder; bridge-only event names (`br_to_st`, `fee_coll`, …)
        // don't match the `transfer`/`mint`/`burn` filter inside
        // `apply_one_event` so they are silently dropped. Subsequent
        // iterations narrow to the wrapped-PT contract via
        // `filter_by_contract` in `apply_events_to_model`.
        let mut model: BTreeMap<ScAddress, i128> = BTreeMap::new();
        for (topics, data) in events_for_replay {
            apply_one_event(&topics, &data, &mut model);
        }

        (wrapped_pt, model)
    };

    let fixture = Fixture {
        env,
        client,
        wrapped_pt,
        messenger,
        chain,
        trusted_remote,
        chain_id: CHAIN_ID,
        pt_address: PT_ADDRESS,
        underlying: UNDERLYING,
        users,
    };
    (fixture, model)
}

/// Mirrors `apply_events_to_model` for a single decoded (topics, data) pair.
fn apply_one_event(
    topics: &[ScVal],
    data: &ScVal,
    model: &mut BTreeMap<ScAddress, i128>,
) {
    if topics.is_empty() {
        return;
    }
    let name = match &topics[0] {
        ScVal::Symbol(s) => s.0.as_slice(),
        _ => return,
    };
    let amount = match amount_from_data(data) {
        Some(a) => a,
        None => return,
    };
    match name {
        b"transfer" if topics.len() >= 3 => {
            if let (Some(from), Some(to)) =
                (address_from_topic(&topics[1]), address_from_topic(&topics[2]))
            {
                *model.entry(from).or_insert(0) -= amount;
                *model.entry(to).or_insert(0) += amount;
            }
        }
        b"mint" if topics.len() >= 2 => {
            if let Some(to) = address_from_topic(&topics[1]) {
                *model.entry(to).or_insert(0) += amount;
            }
        }
        b"burn" if topics.len() >= 2 => {
            if let Some(from) = address_from_topic(&topics[1]) {
                *model.entry(from).or_insert(0) -= amount;
            }
        }
        _ => {}
    }
}

// ── Proptest operation model ──────────────────────────────────────────────

const NUM_USERS: u8 = 5;

#[derive(Clone, Debug)]
enum Op {
    /// Inbound bridge message that mints `amount` to `users[user_idx]`.
    Mint { user_idx: u8, amount: u32 },
    /// Direct token transfer between two users (amount is capped to balance
    /// at apply-time; ops with insufficient balance are skipped).
    Transfer { from_idx: u8, to_idx: u8, amount: u32 },
    /// Direct user-initiated burn (amount capped at apply-time).
    Burn { user_idx: u8, amount: u32 },
    /// Outbound bridge-back through `bridge_back_to_evm` (amount capped).
    BridgeBack { user_idx: u8, amount: u32 },
}

fn op_strategy() -> impl Strategy<Value = Op> {
    use proptest::prelude::*;
    prop_oneof![
        // Mints are weighted higher so balances reliably build up enough to
        // exercise the consumer ops below.
        3 => (0u8..NUM_USERS, 1u32..1_000)
            .prop_map(|(u, a)| Op::Mint { user_idx: u, amount: a }),
        1 => (0u8..NUM_USERS, 0u8..NUM_USERS, 1u32..2_000)
            .prop_map(|(f, t, a)| Op::Transfer { from_idx: f, to_idx: t, amount: a }),
        1 => (0u8..NUM_USERS, 1u32..2_000)
            .prop_map(|(u, a)| Op::Burn { user_idx: u, amount: a }),
        1 => (0u8..NUM_USERS, 1u32..2_000)
            .prop_map(|(u, a)| Op::BridgeBack { user_idx: u, amount: a }),
    ]
}

fn apply_op(f: &Fixture, op: &Op, msg_nonce: u64) {
    match *op {
        Op::Mint { user_idx, amount } => {
            let recipient = &f.users[user_idx as usize];
            let payload = build_type1_payload(
                &f.env,
                &f.pt_address,
                amount as i128,
                f.chain_id,
                recipient,
                1_700_000_000u64,
                &f.underlying,
                18,
                "PT-FUZZ",
            );
            let msg_id = String::from_str(&f.env, msg_id_str(msg_nonce));
            f.client.receive_message(
                &f.messenger,
                &f.chain,
                &msg_id,
                &f.trusted_remote,
                &payload,
            );
        }
        Op::Transfer { from_idx, to_idx, amount } => {
            if from_idx == to_idx {
                return;
            }
            let from = &f.users[from_idx as usize];
            let to = &f.users[to_idx as usize];
            let token = wrapped_pt_wasm::Client::new(&f.env, &f.wrapped_pt);
            let bal = token.balance(from);
            if bal <= 0 {
                return;
            }
            let amt = (amount as i128).min(bal);
            let to_muxed: MuxedAddress = to.clone().into();
            token.transfer(from, &to_muxed, &amt);
        }
        Op::Burn { user_idx, amount } => {
            let from = &f.users[user_idx as usize];
            let token = wrapped_pt_wasm::Client::new(&f.env, &f.wrapped_pt);
            let bal = token.balance(from);
            if bal <= 0 {
                return;
            }
            let amt = (amount as i128).min(bal);
            token.burn(from, &amt);
        }
        Op::BridgeBack { user_idx, amount } => {
            let sender = &f.users[user_idx as usize];
            let token = wrapped_pt_wasm::Client::new(&f.env, &f.wrapped_pt);
            let bal = token.balance(sender);
            if bal <= 0 {
                return;
            }
            let amt = (amount as i128).min(bal);
            let evm_recipient = BytesN::from_array(&f.env, &[0xABu8; 20]);
            f.client.bridge_back_to_evm(
                sender,
                &f.wrapped_pt,
                &amt,
                &f.chain_id,
                &evm_recipient,
                &0i128,
                &None,
                &0i128,
            );
        }
    }
}

fn msg_id_str(nonce: u64) -> &'static str {
    // Message id is informational here — replay protection lives in the
    // gateway, not the bridge. Cycle through a small fixed pool so the
    // strings live for the duration of the test.
    static IDS: [&str; 16] = [
        "m00", "m01", "m02", "m03", "m04", "m05", "m06", "m07",
        "m08", "m09", "m10", "m11", "m12", "m13", "m14", "m15",
    ];
    IDS[(nonce as usize) % IDS.len()]
}

fn check_invariant(
    f: &Fixture,
    model: &BTreeMap<ScAddress, i128>,
) -> Result<(), std::string::String> {
    let token = wrapped_pt_wasm::Client::new(&f.env, &f.wrapped_pt);
    for (sc_addr, modeled) in model.iter() {
        let addr = sc_to_address(&f.env, sc_addr);
        let actual = token.balance(&addr);
        if actual != *modeled {
            return Err(std::format!(
                "balance for {:?} diverged: actual={} modeled={}",
                sc_addr, actual, *modeled,
            ));
        }
    }
    Ok(())
}

proptest! {
    // Soroban test envs are expensive to spin up; keep the case count modest
    // and short sequences so the suite still finishes in a few seconds.
    #![proptest_config(ProptestConfig {
        cases: 32,
        max_shrink_iters: 256,
        .. ProptestConfig::default()
    })]

    /// For every address `u`, `balance(u)` must equal the running sum of
    /// every `Mint{to=u}` and `Transfer{to=u}` (+) minus every
    /// `Transfer{from=u}` and `Burn{from=u}` event ever emitted by the
    /// wrapped-PT contract.
    #[test]
    fn balance_equals_event_sum(
        ops in proptest::collection::vec(op_strategy(), 1..40),
    ) {
        let (f, mut model) = setup();
        prop_assert!(check_invariant(&f, &model).is_ok());

        for (i, op) in ops.iter().enumerate() {
            apply_op(&f, op, i as u64);
            apply_events_to_model(&f.env, &f.wrapped_pt, &mut model);
            if let Err(msg) = check_invariant(&f, &model) {
                prop_assert!(false, "after op #{} {:?}: {}", i, op, msg);
            }
        }

        // The algebraic sum of mints minus burns must equal `total_supply`.
        // Transfers contribute 0 (they cancel out), so summing every tracked
        // address's modeled balance reproduces the supply.
        let token = wrapped_pt_wasm::Client::new(&f.env, &f.wrapped_pt);
        let modeled_total: i128 = model.values().sum();
        prop_assert_eq!(token.total_supply(), modeled_total);
    }
}
