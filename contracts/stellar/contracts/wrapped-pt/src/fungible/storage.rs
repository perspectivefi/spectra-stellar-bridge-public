// SPDX-License-Identifier: MIT
//! Storage implementation for the SEP-41 fungible token.
//! Based on OpenZeppelin Stellar Contracts v0.6.0.

use soroban_sdk::{contracttype, panic_with_error, Address, Env, MuxedAddress, String};

use crate::fungible::{
    emit_approve, emit_burn, emit_mint, emit_transfer, FungibleTokenError, BALANCE_EXTEND_AMOUNT,
    BALANCE_TTL_THRESHOLD,
};

// ################## STORAGE TYPES ##################

#[contracttype]
pub struct AllowanceKey {
    pub owner: Address,
    pub spender: Address,
}

#[contracttype]
pub struct AllowanceData {
    pub amount: i128,
    pub live_until_ledger: u32,
}

#[contracttype]
pub struct Metadata {
    pub decimals: u32,
    pub name: String,
    pub symbol: String,
}

#[contracttype]
pub enum FungibleStorageKey {
    Meta,
    TotalSupply,
    Balance(Address),
    Allowance(AllowanceKey),
}

// ################## BASE IMPLEMENTATION ##################

pub struct Base;

impl Base {
    // ---- Query State ----

    pub fn total_supply(e: &Env) -> i128 {
        e.storage().instance().get(&FungibleStorageKey::TotalSupply).unwrap_or(0)
    }

    pub fn balance(e: &Env, account: &Address) -> i128 {
        let key = FungibleStorageKey::Balance(account.clone());
        if let Some(balance) = e.storage().persistent().get::<_, i128>(&key) {
            e.storage().persistent().extend_ttl(&key, BALANCE_TTL_THRESHOLD, BALANCE_EXTEND_AMOUNT);
            balance
        } else {
            0
        }
    }

    pub fn allowance_data(e: &Env, owner: &Address, spender: &Address) -> AllowanceData {
        let key = FungibleStorageKey::Allowance(AllowanceKey {
            owner: owner.clone(),
            spender: spender.clone(),
        });
        let data = e
            .storage()
            .temporary()
            .get(&key)
            .unwrap_or(AllowanceData { amount: 0, live_until_ledger: 0 });

        if data.live_until_ledger < e.ledger().sequence() {
            AllowanceData { amount: 0, live_until_ledger: 0 }
        } else {
            data
        }
    }

    pub fn allowance(e: &Env, owner: &Address, spender: &Address) -> i128 {
        Base::allowance_data(e, owner, spender).amount
    }

    pub fn get_metadata(e: &Env) -> Metadata {
        e.storage()
            .instance()
            .get(&FungibleStorageKey::Meta)
            .unwrap_or_else(|| panic_with_error!(e, FungibleTokenError::UnsetMetadata))
    }

    pub fn decimals(e: &Env) -> u32 {
        Base::get_metadata(e).decimals
    }

    pub fn name(e: &Env) -> String {
        Base::get_metadata(e).name
    }

    pub fn symbol(e: &Env) -> String {
        Base::get_metadata(e).symbol
    }

    // ---- Change State ----

    pub fn approve(
        e: &Env,
        owner: &Address,
        spender: &Address,
        amount: i128,
        live_until_ledger: u32,
    ) {
        owner.require_auth();
        Base::set_allowance(e, owner, spender, amount, live_until_ledger);
        emit_approve(e, owner, spender, amount, live_until_ledger);
    }

    pub fn set_allowance(
        e: &Env,
        owner: &Address,
        spender: &Address,
        amount: i128,
        live_until_ledger: u32,
    ) {
        if amount < 0 {
            panic_with_error!(e, FungibleTokenError::LessThanZero);
        }

        let current_ledger = e.ledger().sequence();

        if live_until_ledger > e.ledger().max_live_until_ledger()
            || (amount > 0 && live_until_ledger < current_ledger)
        {
            panic_with_error!(e, FungibleTokenError::InvalidLiveUntilLedger);
        }

        let key = FungibleStorageKey::Allowance(AllowanceKey {
            owner: owner.clone(),
            spender: spender.clone(),
        });
        let allowance = AllowanceData { amount, live_until_ledger };

        e.storage().temporary().set(&key, &allowance);

        if amount > 0 {
            let live_for = live_until_ledger - current_ledger;
            e.storage().temporary().extend_ttl(&key, live_for, live_for);
        }
    }

    pub fn spend_allowance(e: &Env, owner: &Address, spender: &Address, amount: i128) {
        if amount < 0 {
            panic_with_error!(e, FungibleTokenError::LessThanZero)
        }

        let allowance = Base::allowance_data(e, owner, spender);

        if allowance.amount < amount {
            panic_with_error!(e, FungibleTokenError::InsufficientAllowance);
        }

        if amount > 0 {
            Base::set_allowance(
                e,
                owner,
                spender,
                allowance.amount - amount,
                allowance.live_until_ledger,
            );
        }
    }

    pub fn transfer(e: &Env, from: &Address, to: &MuxedAddress, amount: i128) {
        from.require_auth();
        Base::update(e, Some(from), Some(&to.address()), amount);
        emit_transfer(e, from, &to.address(), to.id(), amount);
    }

    pub fn transfer_from(e: &Env, spender: &Address, from: &Address, to: &Address, amount: i128) {
        spender.require_auth();
        Base::spend_allowance(e, from, spender, amount);
        Base::update(e, Some(from), Some(to), amount);
        emit_transfer(e, from, to, None, amount);
    }

    pub fn update(e: &Env, from: Option<&Address>, to: Option<&Address>, amount: i128) {
        if amount < 0 {
            panic_with_error!(e, FungibleTokenError::LessThanZero);
        }
        if let Some(account) = from {
            let mut from_balance = Base::balance(e, account);
            if from_balance < amount {
                panic_with_error!(e, FungibleTokenError::InsufficientBalance);
            }
            from_balance -= amount;
            e.storage()
                .persistent()
                .set(&FungibleStorageKey::Balance(account.clone()), &from_balance);
        } else {
            let total_supply = Base::total_supply(e);
            let Some(new_total_supply) = total_supply.checked_add(amount) else {
                panic_with_error!(e, FungibleTokenError::MathOverflow);
            };
            e.storage().instance().set(&FungibleStorageKey::TotalSupply, &new_total_supply);
        }

        if let Some(account) = to {
            let to_balance = Base::balance(e, account) + amount;
            e.storage()
                .persistent()
                .set(&FungibleStorageKey::Balance(account.clone()), &to_balance);
        } else {
            let total_supply = Base::total_supply(e) - amount;
            e.storage().instance().set(&FungibleStorageKey::TotalSupply, &total_supply);
        }
    }

    pub fn mint(e: &Env, to: &Address, amount: i128) {
        Base::update(e, None, Some(to), amount);
        emit_mint(e, to, amount);
    }

    pub fn burn(e: &Env, from: &Address, amount: i128) {
        from.require_auth();
        Base::update(e, Some(from), None, amount);
        emit_burn(e, from, amount);
    }

    pub fn burn_from(e: &Env, spender: &Address, from: &Address, amount: i128) {
        spender.require_auth();
        Base::spend_allowance(e, from, spender, amount);
        Base::update(e, Some(from), None, amount);
        emit_burn(e, from, amount);
    }

    pub fn set_metadata(e: &Env, decimals: u32, name: String, symbol: String) {
        let metadata = Metadata { decimals, name, symbol };
        e.storage().instance().set(&FungibleStorageKey::Meta, &metadata);
    }
}
