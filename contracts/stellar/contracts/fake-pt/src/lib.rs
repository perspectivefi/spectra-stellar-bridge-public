// SPDX-License-Identifier: BUSL-1.1
#![no_std]
//! FakePT — minimal SEP-41 token for bridge mainnet integration tests.
//!
//! Independent native token (not a bridge wrapper). The admin can mint
//! freely; everything else follows standard SEP-41 semantics so the bridge
//! contracts can treat it like any other PT.

mod fungible;

use fungible::Base;
use soroban_sdk::{
    contract, contractimpl, symbol_short, token, Address, BytesN, Env, MuxedAddress, String, Symbol,
};

const ADMIN: Symbol = symbol_short!("ADMIN");
const MATURITY: Symbol = symbol_short!("MATURITY");

#[contract]
pub struct FakePT;

#[contractimpl]
impl FakePT {
    /// Constructor — called automatically during `deploy_v2`.
    pub fn __constructor(
        env: Env,
        admin: Address,
        decimals: u32,
        name: String,
        symbol: String,
        maturity: u64,
    ) {
        env.storage().instance().set(&ADMIN, &admin);
        env.storage().instance().set(&MATURITY, &maturity);
        Base::set_metadata(&env, decimals, name, symbol);
    }

    /// Returns the PT maturity timestamp (seconds since epoch). Required by
    /// `bridge-traits::PrincipalToken` so the bridge can pass the value to
    /// the EVM-side wrapped PT factory during a native-PT bridge.
    pub fn maturity(env: Env) -> u64 {
        env.storage().instance().get(&MATURITY).unwrap()
    }

    /// Mints tokens to an address (admin-gated).
    pub fn mint(env: Env, to: Address, amount: i128) {
        let admin: Address = env.storage().instance().get(&ADMIN).unwrap();
        admin.require_auth();
        Base::mint(&env, &to, amount);
    }

    /// Updates the admin address.
    pub fn set_admin(env: Env, new_admin: Address) {
        let admin: Address = env.storage().instance().get(&ADMIN).unwrap();
        admin.require_auth();
        env.storage().instance().set(&ADMIN, &new_admin);
    }

    /// Upgrades the contract WASM (admin only).
    pub fn upgrade(env: Env, new_wasm_hash: BytesN<32>) {
        let admin: Address = env.storage().instance().get(&ADMIN).unwrap();
        admin.require_auth();
        env.deployer().update_current_contract_wasm(new_wasm_hash);
    }

    /// Extends the TTL of the contract instance storage.
    pub fn bump_instance(env: Env) {
        let max_ttl = env.storage().max_ttl();
        env.storage().instance().extend_ttl(max_ttl / 2, max_ttl);
    }

    pub fn admin(env: Env) -> Address {
        env.storage().instance().get(&ADMIN).unwrap()
    }

    pub fn total_supply(env: Env) -> i128 {
        Base::total_supply(&env)
    }
}

#[contractimpl]
impl token::TokenInterface for FakePT {
    fn allowance(env: Env, from: Address, spender: Address) -> i128 {
        Base::allowance(&env, &from, &spender)
    }

    fn approve(env: Env, from: Address, spender: Address, amount: i128, expiration_ledger: u32) {
        Base::approve(&env, &from, &spender, amount, expiration_ledger);
    }

    fn balance(env: Env, id: Address) -> i128 {
        Base::balance(&env, &id)
    }

    fn transfer(env: Env, from: Address, to: MuxedAddress, amount: i128) {
        Base::transfer(&env, &from, &to, amount);
    }

    fn transfer_from(env: Env, spender: Address, from: Address, to: Address, amount: i128) {
        Base::transfer_from(&env, &spender, &from, &to, amount);
    }

    fn burn(env: Env, from: Address, amount: i128) {
        Base::burn(&env, &from, amount);
    }

    fn burn_from(env: Env, spender: Address, from: Address, amount: i128) {
        Base::burn_from(&env, &spender, &from, amount);
    }

    fn decimals(env: Env) -> u32 {
        Base::decimals(&env)
    }

    fn name(env: Env) -> String {
        Base::name(&env)
    }

    fn symbol(env: Env) -> String {
        Base::symbol(&env)
    }
}

#[cfg(test)]
mod test {
    use super::*;
    use soroban_sdk::testutils::Address as _;

    const TEST_MATURITY: u64 = 1_800_000_000;

    fn setup_token(env: &Env) -> (FakePTClient<'_>, Address) {
        let admin = Address::generate(env);
        let contract_id = env.register(
            FakePT,
            (
                admin.clone(),
                18u32,
                String::from_str(env, "Test Principal Token"),
                String::from_str(env, "tPT"),
                TEST_MATURITY,
            ),
        );
        let client = FakePTClient::new(env, &contract_id);
        (client, admin)
    }

    #[test]
    fn test_initialize() {
        let env = Env::default();
        let (client, admin) = setup_token(&env);
        assert_eq!(client.admin(), admin);
        assert_eq!(client.decimals(), 18);
        assert_eq!(client.total_supply(), 0);
        assert_eq!(client.maturity(), TEST_MATURITY);
    }

    #[test]
    fn test_mint_and_transfer() {
        let env = Env::default();
        env.mock_all_auths();
        let (client, _admin) = setup_token(&env);
        let user1 = Address::generate(&env);
        let user2 = Address::generate(&env);

        client.mint(&user1, &10_000i128);
        assert_eq!(client.balance(&user1), 10_000);

        client.transfer(&user1, &user2, &3_000i128);
        assert_eq!(client.balance(&user1), 7_000);
        assert_eq!(client.balance(&user2), 3_000);
    }
}
