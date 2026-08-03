// SPDX-License-Identifier: BUSL-1.1
//! Fuzz tests for the per-user balance invariant on `WrappedPT`:
//!
//!   For every address `u`, the user's balance equals the running sum of
//!   all `Mint{to=u}`, `Transfer{to=u}` (+) and `Transfer{from=u}`,
//!   `Burn{from=u}` (-) events emitted by the contract.
//!
//! `WrappedPT` has no clawback operation — every balance mutation goes
//! through `Base::update`, which is paired with exactly one Mint/Burn/
//! Transfer emission. The fuzzer drives every balance-mutating entry
//! point (mint, burn_by_bridge, burn, burn_from, transfer, transfer_from)
//! plus approve (no balance impact) via a proptest-generated sequence
//! and asserts the invariant after every call. Per `env.events().all()`
//! semantics on the test host, the snapshot contains only the events
//! from the most recent invocation, so the model accumulates each call's
//! deltas exactly once.

extern crate std;
use std::collections::BTreeMap;

use proptest::prelude::*;
use soroban_sdk::testutils::{Address as _, Events as _};
use soroban_sdk::xdr::{ContractEventBody, Int128Parts, ScAddress, ScMap, ScVal};
use soroban_sdk::{Address, BytesN, Env, MuxedAddress, String};

use crate::{WrappedPT, WrappedPTClient};

// ── Event decoding ──────────────────────────────────────────────────────
//
// `WrappedPT` events use soroban-sdk's default contractevent encoding:
//   topics = [Symbol(name), <#[topic] fields…>]
//   data   = Map<Symbol, Val> (sorted by key) of the non-topic fields.
//
// Relevant balance-affecting events:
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

/// Replays every WrappedPT mint/transfer/burn event emitted by the most
/// recent contract invocation into `model`, accumulating per-address
/// balance deltas.
fn apply_events_to_model(
    env: &Env,
    contract: &Address,
    model: &mut BTreeMap<ScAddress, i128>,
) {
    let events = env.events().all().filter_by_contract(contract);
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
            // Approve and any unknown event do not affect balance.
            _ => {}
        }
    }
}

fn check_invariant(
    client: &WrappedPTClient<'_>,
    users: &[Address],
    model: &BTreeMap<ScAddress, i128>,
) -> Result<(), std::string::String> {
    for u in users {
        let sc: ScAddress = u.into();
        let expected = model.get(&sc).copied().unwrap_or(0);
        let actual = client.balance(u);
        if actual != expected {
            return Err(std::format!(
                "balance({:?}) = {} but events imply {}",
                u, actual, expected,
            ));
        }
    }
    let modeled_total: i128 = model.values().sum();
    let supply = client.total_supply();
    if supply != modeled_total {
        return Err(std::format!(
            "total_supply ({}) != sum of event-derived balances ({})",
            supply, modeled_total,
        ));
    }
    Ok(())
}

// ── Proptest operation model ────────────────────────────────────────────
//
// `try_*` swallows contract panics (overflow, insufficient balance,
// insufficient allowance) so the fuzzer can keep going. Soroban rolls
// back state and events on failure, so a failed call neither mutates a
// balance nor leaks an event.

const NUM_USERS: u8 = 5;
const AMOUNT_MAX: u64 = 1_000_000_000;

#[derive(Clone, Debug)]
enum Op {
    Mint { to_idx: u8, amount: u64 },
    Burn { from_idx: u8, amount: u64 },
    BurnByBridge { from_idx: u8, amount: u64 },
    Transfer { from_idx: u8, to_idx: u8, amount: u64 },
    TransferFrom { spender_idx: u8, from_idx: u8, to_idx: u8, amount: u64 },
    BurnFrom { spender_idx: u8, from_idx: u8, amount: u64 },
    Approve { owner_idx: u8, spender_idx: u8, amount: u64 },
}

fn op_strategy() -> impl Strategy<Value = Op> {
    let user = 0u8..NUM_USERS;
    let amount = 0u64..AMOUNT_MAX;
    prop_oneof![
        // Mint-heavy so balances build up enough to exercise the consumer
        // ops below within the allotted op count.
        3 => (user.clone(), amount.clone())
            .prop_map(|(u, a)| Op::Mint { to_idx: u, amount: a }),
        1 => (user.clone(), amount.clone())
            .prop_map(|(u, a)| Op::Burn { from_idx: u, amount: a }),
        1 => (user.clone(), amount.clone())
            .prop_map(|(u, a)| Op::BurnByBridge { from_idx: u, amount: a }),
        1 => (user.clone(), user.clone(), amount.clone())
            .prop_map(|(f, t, a)| Op::Transfer { from_idx: f, to_idx: t, amount: a }),
        1 => (user.clone(), user.clone(), user.clone(), amount.clone())
            .prop_map(|(s, f, t, a)| Op::TransferFrom {
                spender_idx: s, from_idx: f, to_idx: t, amount: a,
            }),
        1 => (user.clone(), user.clone(), amount.clone())
            .prop_map(|(s, f, a)| Op::BurnFrom { spender_idx: s, from_idx: f, amount: a }),
        1 => (user.clone(), user.clone(), amount)
            .prop_map(|(o, s, a)| Op::Approve { owner_idx: o, spender_idx: s, amount: a }),
    ]
}

fn apply_op(client: &WrappedPTClient<'_>, users: &[Address], op: &Op) {
    match *op {
        Op::Mint { to_idx, amount } => {
            let _ = client.try_mint(&users[to_idx as usize], &(amount as i128));
        }
        Op::Burn { from_idx, amount } => {
            let _ = client.try_burn(&users[from_idx as usize], &(amount as i128));
        }
        Op::BurnByBridge { from_idx, amount } => {
            let _ = client.try_burn_by_bridge(
                &users[from_idx as usize],
                &(amount as i128),
            );
        }
        Op::Transfer { from_idx, to_idx, amount } => {
            let to: MuxedAddress = users[to_idx as usize].clone().into();
            let _ = client.try_transfer(
                &users[from_idx as usize],
                &to,
                &(amount as i128),
            );
        }
        Op::TransferFrom { spender_idx, from_idx, to_idx, amount } => {
            let _ = client.try_transfer_from(
                &users[spender_idx as usize],
                &users[from_idx as usize],
                &users[to_idx as usize],
                &(amount as i128),
            );
        }
        Op::BurnFrom { spender_idx, from_idx, amount } => {
            let _ = client.try_burn_from(
                &users[spender_idx as usize],
                &users[from_idx as usize],
                &(amount as i128),
            );
        }
        Op::Approve { owner_idx, spender_idx, amount } => {
            // Far enough out to never trip the LiveUntilLedger guard at default seq=0.
            let _ = client.try_approve(
                &users[owner_idx as usize],
                &users[spender_idx as usize],
                &(amount as i128),
                &1_000_000u32,
            );
        }
    }
}

// ── Test fixture ─────────────────────────────────────────────────────────

struct Fixture {
    env: Env,
    client: WrappedPTClient<'static>,
    contract_id: Address,
    users: std::vec::Vec<Address>,
}

fn setup() -> Fixture {
    let env = Env::default();
    env.mock_all_auths();

    let admin = Address::generate(&env);
    let bridge = Address::generate(&env);
    let contract_id = env.register(
        WrappedPT,
        (
            admin,
            bridge,
            18u32,
            String::from_str(&env, "Wrapped PT-aUSDC"),
            String::from_str(&env, "wPT-aUSDC"),
            1u32,
            BytesN::from_array(&env, &[1u8; 32]),
            1_700_000_000u64,
        ),
    );
    let client = WrappedPTClient::new(&env, &contract_id);

    let users: std::vec::Vec<Address> =
        (0..NUM_USERS).map(|_| Address::generate(&env)).collect();

    Fixture { env, client, contract_id, users }
}

proptest! {
    // Soroban test envs are expensive to spin up; keep the case count modest
    // and sequences short enough that the suite finishes in a few seconds.
    #![proptest_config(ProptestConfig {
        cases: 32,
        max_shrink_iters: 256,
        .. ProptestConfig::default()
    })]

    /// For every address `u`, `balance(u)` must equal the running sum of
    /// every `Mint{to=u}` and `Transfer{to=u}` (+) minus every
    /// `Transfer{from=u}` and `Burn{from=u}` event ever emitted by
    /// `WrappedPT`. `total_supply` must equal the algebraic sum of those
    /// events across all addresses.
    #[test]
    fn balance_equals_event_sum(
        ops in proptest::collection::vec(op_strategy(), 1..100),
    ) {
        let f = setup();
        let mut model: BTreeMap<ScAddress, i128> = BTreeMap::new();
        // Empty state must satisfy the invariant.
        prop_assert!(check_invariant(&f.client, &f.users, &model).is_ok());

        for (i, op) in ops.iter().enumerate() {
            apply_op(&f.client, &f.users, op);
            apply_events_to_model(&f.env, &f.contract_id, &mut model);
            if let Err(msg) = check_invariant(&f.client, &f.users, &model) {
                prop_assert!(false, "after op #{} {:?}: {}", i, op, msg);
            }
        }
    }
}
