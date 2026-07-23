//! SEP-41 Fungible Token implementation based on OpenZeppelin Stellar Contracts v0.6.0,
//! used under the MIT License (Copyright (c) OpenZeppelin). See
//! THIRD_PARTY_NOTICES.md for the full copyright and permission notice.
//!
//! Provides base storage, events, error types, and the `Base` helper for
//! balance/allowance/supply management. The `FungibleToken` trait is NOT used
//! directly — the contract implements `soroban_sdk::token::TokenInterface`
//! and delegates to `Base` methods.

mod storage;

use soroban_sdk::{contracterror, contractevent, Address, Env};

// Re-export Base for use by the contract
pub use storage::Base;

// ################## ERRORS ##################

#[contracterror]
#[derive(Copy, Clone, Debug, Eq, PartialEq, PartialOrd, Ord)]
#[repr(u32)]
pub enum FungibleTokenError {
    InsufficientBalance = 100,
    InsufficientAllowance = 101,
    InvalidLiveUntilLedger = 102,
    LessThanZero = 103,
    MathOverflow = 104,
    UnsetMetadata = 105,
}

// ################## CONSTANTS ##################

const DAY_IN_LEDGERS: u32 = 17280;
pub const BALANCE_EXTEND_AMOUNT: u32 = 30 * DAY_IN_LEDGERS;
pub const BALANCE_TTL_THRESHOLD: u32 = BALANCE_EXTEND_AMOUNT - DAY_IN_LEDGERS;

// ################## EVENTS ##################

#[contractevent]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Transfer {
    #[topic]
    pub from: Address,
    #[topic]
    pub to: Address,
    pub to_muxed_id: Option<u64>,
    pub amount: i128,
}

pub fn emit_transfer(
    e: &Env,
    from: &Address,
    to: &Address,
    to_muxed_id: Option<u64>,
    amount: i128,
) {
    Transfer { from: from.clone(), to: to.clone(), to_muxed_id, amount }.publish(e);
}

#[contractevent]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Approve {
    #[topic]
    pub owner: Address,
    #[topic]
    pub spender: Address,
    pub amount: i128,
    pub live_until_ledger: u32,
}

pub fn emit_approve(
    e: &Env,
    owner: &Address,
    spender: &Address,
    amount: i128,
    live_until_ledger: u32,
) {
    Approve { owner: owner.clone(), spender: spender.clone(), amount, live_until_ledger }
        .publish(e);
}

#[contractevent]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Mint {
    #[topic]
    pub to: Address,
    pub amount: i128,
}

pub fn emit_mint(e: &Env, to: &Address, amount: i128) {
    Mint { to: to.clone(), amount }.publish(e);
}

#[contractevent]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Burn {
    #[topic]
    pub from: Address,
    pub amount: i128,
}

pub fn emit_burn(e: &Env, from: &Address, amount: i128) {
    Burn { from: from.clone(), amount }.publish(e);
}
