// SPDX-License-Identifier: BUSL-1.1
#![no_std]

#[cfg(test)]
extern crate std;

mod fungible;
#[cfg(test)]
mod fuzz;

use fungible::Base;
use soroban_sdk::{
    contract, contractimpl, symbol_short, token, Address, BytesN,
    Env, MuxedAddress, String, Symbol,
};

// ── Instance storage keys (non-fungible, specific to WrappedPT) ──────
const ADMIN: Symbol = symbol_short!("ADMIN");
const BRIDGE: Symbol = symbol_short!("BRIDGE");
const ORIGIN_CHAIN: Symbol = symbol_short!("ORIGIN_CH");
const ORIGIN_ADDR: Symbol = symbol_short!("ORIGIN_AD");
const MATURITY: Symbol = symbol_short!("MATURITY");

#[contract]
pub struct WrappedPT;

#[contractimpl]
impl WrappedPT {
    /// Constructor — called automatically during deploy_v2
    pub fn __constructor(
        env: Env,
        admin: Address,
        bridge: Address,
        decimals: u32,
        name: String,
        symbol: String,
        origin_chain_id: u32,
        origin_address: BytesN<32>,
        maturity: u64,
    ) {
        env.storage().instance().set(&ADMIN, &admin);
        env.storage().instance().set(&BRIDGE, &bridge);
        env.storage()
            .instance()
            .set(&ORIGIN_CHAIN, &origin_chain_id);
        env.storage().instance().set(&ORIGIN_ADDR, &origin_address);
        env.storage().instance().set(&MATURITY, &maturity);

        Base::set_metadata(&env, decimals, name, symbol);
    }

    /// Mints tokens to an address (only callable by bridge)
    pub fn mint(env: Env, to: Address, amount: i128) {
        let bridge: Address = env.storage().instance().get(&BRIDGE).unwrap();
        bridge.require_auth();
        Base::mint(&env, &to, amount);
    }

    /// Burns tokens from an address (only callable by bridge)
    pub fn burn_by_bridge(env: Env, from: Address, amount: i128) {
        let bridge: Address = env.storage().instance().get(&BRIDGE).unwrap();
        bridge.require_auth();
        Base::update(&env, Some(&from), None, amount);
        fungible::emit_burn(&env, &from, amount);
    }

    /// Updates the bridge address (admin only)
    pub fn set_bridge(env: Env, new_bridge: Address) {
        let admin: Address = env.storage().instance().get(&ADMIN).unwrap();
        admin.require_auth();
        env.storage().instance().set(&BRIDGE, &new_bridge);
    }

    /// Updates the admin address (admin only)
    pub fn set_admin(env: Env, new_admin: Address) {
        let admin: Address = env.storage().instance().get(&ADMIN).unwrap();
        admin.require_auth();
        env.storage().instance().set(&ADMIN, &new_admin);
    }

    /// Upgrades the contract WASM (admin only)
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

    // ── Custom getters ─────────────────────────────────────────────────

    pub fn origin_chain_id(env: Env) -> u32 {
        env.storage().instance().get(&ORIGIN_CHAIN).unwrap()
    }

    pub fn origin_address(env: Env) -> BytesN<32> {
        env.storage().instance().get(&ORIGIN_ADDR).unwrap()
    }

    pub fn maturity(env: Env) -> u64 {
        env.storage().instance().get(&MATURITY).unwrap()
    }

    pub fn bridge(env: Env) -> Address {
        env.storage().instance().get(&BRIDGE).unwrap()
    }

    pub fn admin(env: Env) -> Address {
        env.storage().instance().get(&ADMIN).unwrap()
    }

    pub fn total_supply(env: Env) -> i128 {
        Base::total_supply(&env)
    }
}

/// SEP-41 Token Interface — delegates to OZ fungible::Base
#[contractimpl]
impl token::TokenInterface for WrappedPT {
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
    use soroban_sdk::testutils::{
        storage::Instance,
        Address as _, Ledger,
    };

    fn setup_token(env: &Env) -> (WrappedPTClient<'_>, Address, Address) {
        let admin = Address::generate(env);
        let bridge = Address::generate(env);
        let origin_address = BytesN::from_array(env, &[1u8; 32]);

        let contract_id = env.register(
            WrappedPT,
            (
                admin.clone(),
                bridge.clone(),
                18u32,
                String::from_str(env, "Wrapped PT-aUSDC"),
                String::from_str(env, "wPT-aUSDC"),
                1u32,
                origin_address,
                1700000000u64,
            ),
        );
        let client = WrappedPTClient::new(env, &contract_id);

        (client, admin, bridge)
    }

    #[test]
    fn test_initialize() {
        let env = Env::default();
        let (client, admin, _bridge) = setup_token(&env);

        assert_eq!(client.admin(), admin);
        assert_eq!(client.decimals(), 18);
        assert_eq!(client.origin_chain_id(), 1);
        assert_eq!(client.total_supply(), 0);
    }

    #[test]
    fn test_mint_and_transfer() {
        let env = Env::default();
        env.mock_all_auths();

        let (client, _admin, _bridge) = setup_token(&env);
        let user1 = Address::generate(&env);
        let user2 = Address::generate(&env);

        client.mint(&user1, &1000i128);
        assert_eq!(client.balance(&user1), 1000);
        assert_eq!(client.total_supply(), 1000);

        client.transfer(&user1, &user2, &300i128);
        assert_eq!(client.balance(&user1), 700);
        assert_eq!(client.balance(&user2), 300);
        assert_eq!(client.total_supply(), 1000);
    }

    #[test]
    fn test_burn() {
        let env = Env::default();
        env.mock_all_auths();

        let (client, _admin, _bridge) = setup_token(&env);
        let user = Address::generate(&env);

        client.mint(&user, &1000i128);
        client.burn(&user, &400i128);
        assert_eq!(client.balance(&user), 600);
        assert_eq!(client.total_supply(), 600);
    }

    #[test]
    fn test_burn_by_bridge() {
        let env = Env::default();
        env.mock_all_auths();

        let (client, _admin, _bridge) = setup_token(&env);
        let user = Address::generate(&env);

        client.mint(&user, &1000i128);
        client.burn_by_bridge(&user, &400i128);
        assert_eq!(client.balance(&user), 600);
        assert_eq!(client.total_supply(), 600);
    }

    #[test]
    fn test_set_admin() {
        let env = Env::default();
        env.mock_all_auths();

        let (client, _admin, _bridge) = setup_token(&env);
        let new_admin = Address::generate(&env);

        client.set_admin(&new_admin);
        assert_eq!(client.admin(), new_admin);
    }

    #[test]
    fn test_approve_and_transfer_from() {
        let env = Env::default();
        env.mock_all_auths();

        let (client, _admin, _bridge) = setup_token(&env);
        let owner = Address::generate(&env);
        let spender = Address::generate(&env);
        let recipient = Address::generate(&env);

        client.mint(&owner, &1000i128);
        client.approve(&owner, &spender, &500i128, &1000u32);
        assert_eq!(client.allowance(&owner, &spender), 500);

        client.transfer_from(&spender, &owner, &recipient, &200i128);
        assert_eq!(client.balance(&owner), 800);
        assert_eq!(client.balance(&recipient), 200);
        assert_eq!(client.allowance(&owner, &spender), 300);
    }

    #[test]
    fn test_allowance_expires() {
        let env = Env::default();
        env.mock_all_auths();

        env.ledger().with_mut(|li| {
            li.sequence_number = 100;
        });

        let (client, _admin, _bridge) = setup_token(&env);
        let owner = Address::generate(&env);
        let spender = Address::generate(&env);

        client.approve(&owner, &spender, &500i128, &200u32);
        assert_eq!(client.allowance(&owner, &spender), 500);

        env.ledger().with_mut(|li| {
            li.sequence_number = 201;
        });
        assert_eq!(client.allowance(&owner, &spender), 0);
    }

    #[test]
    fn test_burn_from() {
        let env = Env::default();
        env.mock_all_auths();

        let (client, _admin, _bridge) = setup_token(&env);
        let owner = Address::generate(&env);
        let spender = Address::generate(&env);

        client.mint(&owner, &1000i128);
        client.approve(&owner, &spender, &500i128, &1000u32);
        client.burn_from(&spender, &owner, &200i128);

        assert_eq!(client.balance(&owner), 800);
        assert_eq!(client.total_supply(), 800);
        assert_eq!(client.allowance(&owner, &spender), 300);
    }

    #[test]
    fn test_metadata() {
        let env = Env::default();
        let (client, _admin, _bridge) = setup_token(&env);

        assert_eq!(client.name(), String::from_str(&env, "Wrapped PT-aUSDC"));
        assert_eq!(client.symbol(), String::from_str(&env, "wPT-aUSDC"));
        assert_eq!(client.decimals(), 18);
    }

    #[test]
    #[should_panic(expected = "Error(Contract, #100)")]
    fn test_transfer_insufficient_balance() {
        let env = Env::default();
        env.mock_all_auths();

        let (client, _admin, _bridge) = setup_token(&env);
        let user1 = Address::generate(&env);
        let user2 = Address::generate(&env);

        client.mint(&user1, &100i128);
        client.transfer(&user1, &user2, &200i128);
    }

    #[test]
    #[should_panic(expected = "Error(Contract, #101)")]
    fn test_transfer_from_insufficient_allowance() {
        let env = Env::default();
        env.mock_all_auths();

        let (client, _admin, _bridge) = setup_token(&env);
        let owner = Address::generate(&env);
        let spender = Address::generate(&env);
        let recipient = Address::generate(&env);

        client.mint(&owner, &1000i128);
        client.approve(&owner, &spender, &100i128, &1000u32);
        client.transfer_from(&spender, &owner, &recipient, &200i128);
    }

    #[test]
    fn test_mint_total_supply_overflow() {
        let env = Env::default();
        env.mock_all_auths();

        let (client, _admin, _bridge) = setup_token(&env);
        let user1 = Address::generate(&env);
        let user2 = Address::generate(&env);

        client.mint(&user1, &i128::MAX);
        let result = client.try_mint(&user2, &1i128);
        assert!(result.is_err(), "should fail on total_supply overflow");
    }

    #[test]
    fn test_bump_instance() {
        let env = Env::default();
        env.mock_all_auths();

        env.ledger().with_mut(|li| {
            li.sequence_number = 100_000;
            li.min_persistent_entry_ttl = 1_000;
            li.max_entry_ttl = 3_000_000;
        });

        let (client, _admin, _bridge) = setup_token(&env);
        let max_ttl = env.storage().max_ttl();

        client.bump_instance();

        env.as_contract(&client.address, || {
            let ttl = env.storage().instance().get_ttl();
            assert_eq!(ttl, max_ttl);
        });
    }

    mod wasm {
        soroban_sdk::contractimport!(
            file = "../../target/wasm32v1-none/release/wrapped_pt.wasm"
        );
    }

    #[test]
    fn test_upgrade_requires_admin() {
        let env = Env::default();
        env.mock_all_auths();

        let (client, admin, _bridge) = setup_token(&env);
        let wasm_hash = env.deployer().upload_contract_wasm(wasm::WASM);
        client.upgrade(&wasm_hash);

        let auths = env.auths();
        assert_eq!(auths.len(), 1);
        assert_eq!(auths[0].0, admin);
    }
}
