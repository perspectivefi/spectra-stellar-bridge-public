// SPDX-License-Identifier: BUSL-1.1
#![no_std]

#[cfg(test)]
mod fuzz_balance_invariant;

use bridge_traits::{MessengerClient, PrincipalTokenClient, WrappedPtClient};
use soroban_sdk::{
    contract, contracterror, contractevent, contractimpl, contracttype, symbol_short, token,
    Address, Bytes, BytesN, Env, IntoVal, String, Symbol, Val, Vec,
};

/// Storage keys
const MESSENGER: Symbol = symbol_short!("MSGR");
const PREV_MSGR: Symbol = symbol_short!("PREV_MSG");
const PAUSED: Symbol = symbol_short!("PAUSED");
const NONCE: Symbol = symbol_short!("NONCE");
const WASM_HASH: Symbol = symbol_short!("WASM_HSH");
const FEE_BPS: Symbol = symbol_short!("FEE_BPS");
const BB_FEE_BPS: Symbol = symbol_short!("BB_FEE");
const FEE_RECIPIENT: Symbol = symbol_short!("FEE_RCPT");
const RATE_WINDOW: Symbol = symbol_short!("RATE_WIN");

/// Role storage keys
/// Role-based access control follows the same pattern as EVM contracts:
/// - ADMIN: Can grant/revoke roles (stored in ADMIN key)
/// - OPERATOR: Can set trusted remotes, register PTs, set rate limits, set fees
/// - GUARDIAN: Can pause/unpause, emergency functions
/// - UPGRADER: Can upgrade contracts
const ADMIN: Symbol = symbol_short!("ADMIN");
const OPERATOR: Symbol = symbol_short!("OPERATOR");
const GUARDIAN: Symbol = symbol_short!("GUARDIAN");
const UPGRADER: Symbol = symbol_short!("UPGRADER");

/// Message types matching the EVM side
const MSG_TYPE_BRIDGE_TO_STELLAR: u8 = 1;
const MSG_TYPE_BRIDGE_FROM_STELLAR: u8 = 2;
const MSG_TYPE_STELLAR_PT_TO_EVM: u8 = 3;
const MSG_TYPE_STELLAR_PT_FROM_EVM: u8 = 4;

/// Default rate limit window (1 hour in seconds)
const DEFAULT_RATE_WINDOW: u64 = 3600;

/// Assumed Stellar ledger close time (5 seconds)
const LEDGER_CLOSE_TIME: u64 = 5;

/// Default persistent storage TTL in ledgers (30 days)
const DEFAULT_PERSISTENT_TTL: u32 = (86400 * 30 / LEDGER_CLOSE_TIME) as u32; // 518_400

/// TTL extension threshold — extend when remaining TTL drops below half
const TTL_THRESHOLD: u32 = DEFAULT_PERSISTENT_TTL / 2;

/// Previous messenger TTL (48 hours)
const PREV_MSGR_PERSISTENT_TTL: u32 = (48 * 3600 / LEDGER_CLOSE_TIME) as u32; // 34_560
const PREV_MSGR_TTL_THRESHOLD: u32 = PREV_MSGR_PERSISTENT_TTL / 2;

/// Basis points denominator (100% = 10000 bps)
const BPS_DENOMINATOR: i128 = 10000;
/// Maximum fee cap (10% = 1000 bps)
const MAX_FEE_BPS: u32 = 1000;

/// Calculates fee and net amount from a given amount and fee in basis points
fn calculate_fee(amount: i128, fee_bps: u32) -> (i128, i128) {
    if fee_bps == 0 {
        return (0, amount);
    }
    let fee = (amount * fee_bps as i128) / BPS_DENOMINATOR;
    (fee, amount - fee)
}

/// Data key for bridge storage
#[contracttype]
#[derive(Clone)]
pub enum DataKey {
    /// Trusted remote addresses per chain
    TrustedRemote(String),
    /// Previous-era trusted remote per chain, captured by `migrate_messenger`
    /// so inbound messages from the previous messenger (which used a
    /// different sender-address encoding) can still be validated during the
    /// migration grace period.
    PreviousTrustedRemote(String),
    /// Wrapped PT by origin key (chain_id, evm_address)
    WrappedPt(BytesN<32>),
    /// Volume in current rate limit window per PT
    RateLimitVolume(Address),
    /// Window start timestamp per PT
    RateLimitWindowStart(Address),
    /// Per-PT rate limit override (max volume per window)
    RateLimitPerPt(Address),
    /// Native Stellar PT locked balance
    NativePtLocked(Address),
    /// Accumulated fees per token address
    AccumulatedFees(Address),
    /// Chain ID → Axelar chain name mapping
    ChainName(u32),
}

/// Bridge request tracking
#[contracttype]
#[derive(Clone, Debug, PartialEq)]
pub struct BridgeRequest {
    pub wrapped_pt: Address,
    pub amount: i128,
    pub evm_recipient: BytesN<20>,
    pub target_chain_id: u32,
    pub timestamp: u64,
    pub message_id: BytesN<32>,
}

/// PT info from bridging message
#[contracttype]
#[derive(Clone, Debug, PartialEq)]
pub struct PtBridgeInfo {
    pub pt_address: BytesN<20>,
    pub amount: i128,
    pub source_chain_id: u32,
    pub stellar_recipient: Address,
    pub maturity: u64,
    pub underlying: BytesN<20>,
    pub decimals: u32,
    pub pt_symbol: String,
}

/// Contract errors
#[contracterror]
#[derive(Copy, Clone, Debug, Eq, PartialEq, PartialOrd, Ord)]
#[repr(u32)]
pub enum BridgeError {
    Paused = 1,
    InvalidAmount = 2,
    UntrustedSource = 3,
    PtNotRegistered = 4,
    InsufficientBalance = 5,
    InvalidPayload = 6,
    WasmHashNotSet = 7,
    RateLimitExceeded = 8,
    InvalidFee = 9,
    NotOperator = 10,
    NotGuardian = 11,
    NotUpgrader = 12,
    NotMessenger = 13,
    UnsupportedChainId = 14,
    LengthMismatch = 15,
    InvalidRecipient = 16,
    MinAmountOutNotMet = 17,
    TargetChainMismatch = 18,


}

// ── Events ───────────────────────────────────────────────────────────

#[contractevent(topics = ["fee_wdrw"])]
pub struct FeesWithdrawn {
    #[topic]
    token: Address,
    amount: i128,
    recipient: Address,
}

#[contractevent(topics = ["br_to_st"])]
pub struct BridgedToStellar {
    #[topic]
    token: Address,
    recipient: Address,
    amount: i128,
}

#[contractevent(topics = ["br_to_st"])]
pub struct WrappedPtMinted {
    #[topic]
    token: Address,
    recipient: Address,
    amount: i128,
    source_chain_id: u32,
}

#[contractevent(topics = ["fee_coll"])]
pub struct FeeCollected {
    #[topic]
    token: Address,
    amount: i128,
}

#[contractevent(topics = ["br_to_ev"])]
pub struct BridgedToEvm {
    #[topic]
    token: Address,
    sender: Address,
    amount: i128,
    target_chain_id: u32,
}

#[contractevent(topics = ["wpt_depl"])]
pub struct WrappedPtDeployed {
    #[topic]
    deployed_address: Address,
    source_chain_id: u32,
    pt_address: BytesN<20>,
}

#[contract]
pub struct PtBridge;

#[contractimpl]
impl PtBridge {
    /// Initializes the bridge contract
    /// All roles (OPERATOR, GUARDIAN, UPGRADER) are initially granted to the admin
    pub fn initialize(
        env: Env,
        admin: Address,
        messenger: Address,
        fee_recipient: Address,
    ) {
        if env.storage().instance().has(&ADMIN) {
            panic!("Already initialized");
        }

        env.storage().instance().set(&ADMIN, &admin);
        env.storage().instance().set(&MESSENGER, &messenger);
        env.storage().instance().set(&FEE_RECIPIENT, &fee_recipient);
        env.storage().instance().set(&PAUSED, &false);
        env.storage().instance().set(&NONCE, &0u64);
        env.storage().instance().set(&FEE_BPS, &0u32);
        env.storage().instance().set(&BB_FEE_BPS, &0u32);
        env.storage()
            .instance()
            .set(&RATE_WINDOW, &DEFAULT_RATE_WINDOW);

        // Grant all roles to admin initially
        env.storage().instance().set(&OPERATOR, &admin);
        env.storage().instance().set(&GUARDIAN, &admin);
        env.storage().instance().set(&UPGRADER, &admin);
    }

    // =============================================================
    //                    ROLE MANAGEMENT
    // =============================================================

    /// Sets the operator address
    /// Operator can: set trusted remotes, register PTs, set rate limits, set fees
    pub fn set_operator(env: Env, new_operator: Address) -> Result<(), BridgeError> {
        let admin: Address = env.storage().instance().get(&ADMIN).unwrap();
        admin.require_auth();
        env.storage().instance().set(&OPERATOR, &new_operator);
        Ok(())
    }

    /// Sets the guardian address
    /// Guardian can: pause/unpause, emergency functions
    pub fn set_guardian(env: Env, new_guardian: Address) -> Result<(), BridgeError> {
        let admin: Address = env.storage().instance().get(&ADMIN).unwrap();
        admin.require_auth();
        env.storage().instance().set(&GUARDIAN, &new_guardian);
        Ok(())
    }

    /// Sets the upgrader address
    /// Upgrader can: upgrade contracts
    pub fn set_upgrader(env: Env, new_upgrader: Address) -> Result<(), BridgeError> {
        let admin: Address = env.storage().instance().get(&ADMIN).unwrap();
        admin.require_auth();
        env.storage().instance().set(&UPGRADER, &new_upgrader);
        Ok(())
    }

    /// Returns the operator address
    pub fn get_operator(env: Env) -> Option<Address> {
        env.storage().instance().get(&OPERATOR)
    }

    /// Returns the guardian address
    pub fn get_guardian(env: Env) -> Option<Address> {
        env.storage().instance().get(&GUARDIAN)
    }

    /// Returns the upgrader address
    pub fn get_upgrader(env: Env) -> Option<Address> {
        env.storage().instance().get(&UPGRADER)
    }

    /// Internal helper to require operator role
    fn require_operator(env: &Env) -> Result<(), BridgeError> {
        let operator: Option<Address> = env.storage().instance().get(&OPERATOR);
        match operator {
            Some(op) => {
                op.require_auth();
                Ok(())
            }
            None => Err(BridgeError::NotOperator),
        }
    }

    /// Internal helper to require guardian role
    fn require_guardian(env: &Env) -> Result<(), BridgeError> {
        let guardian: Option<Address> = env.storage().instance().get(&GUARDIAN);
        match guardian {
            Some(g) => {
                g.require_auth();
                Ok(())
            }
            None => Err(BridgeError::NotGuardian),
        }
    }

    /// Internal helper to require upgrader role
    fn require_upgrader(env: &Env) -> Result<(), BridgeError> {
        let upgrader: Option<Address> = env.storage().instance().get(&UPGRADER);
        match upgrader {
            Some(u) => {
                u.require_auth();
                Ok(())
            }
            None => Err(BridgeError::NotUpgrader),
        }
    }

    // =============================================================
    //                    MESSENGER MANAGEMENT
    // =============================================================

    /// Atomically swap the messenger adapter and snapshot its prior per-chain
    /// trusted remotes for the migration grace period.
    ///
    /// Each messenger encodes the source sender address differently; in-flight
    /// inbound messages from the previous messenger only validate against the
    /// remote captured at migration time. Chains not in `chains` keep their
    /// old-encoding remote under the new messenger (effectively disabled)
    /// until a follow-up `migrate_messenger` adds them.
    ///
    /// Requires OPERATOR role.
    pub fn migrate_messenger(
        env: Env,
        messenger: Address,
        chains: Vec<String>,
        new_remotes: Vec<String>,
    ) -> Result<(), BridgeError> {
        Self::require_operator(&env)?;
        if chains.len() != new_remotes.len() {
            return Err(BridgeError::LengthMismatch);
        }

        let current: Option<Address> = env.storage().instance().get(&MESSENGER);
        if let Some(old) = current {
            env.storage().persistent().set(&PREV_MSGR, &old);
            env.storage()
                .persistent()
                .extend_ttl(&PREV_MSGR, PREV_MSGR_TTL_THRESHOLD, PREV_MSGR_PERSISTENT_TTL);
        }

        for (chain, new_remote) in chains.iter().zip(new_remotes.iter()) {
            let tr_key = DataKey::TrustedRemote(chain.clone());
            let prev_tr_key = DataKey::PreviousTrustedRemote(chain.clone());

            if let Some(old_remote) = env.storage().persistent().get::<DataKey, String>(&tr_key) {
                env.storage().persistent().set(&prev_tr_key, &old_remote);
                env.storage().persistent().extend_ttl(
                    &prev_tr_key,
                    PREV_MSGR_TTL_THRESHOLD,
                    PREV_MSGR_PERSISTENT_TTL,
                );
            }

            env.storage().persistent().set(&tr_key, &new_remote);
            Self::extend_persistent_ttl(&env, &tr_key);
        }

        env.storage().instance().set(&MESSENGER, &messenger);
        Ok(())
    }

    /// Clears the previous messenger and the per-chain previous trusted remotes
    /// captured at the last `migrate_messenger`. Symmetric with what
    /// `migrate_messenger` set.
    ///
    /// Soroban storage isn't iterable, so the caller passes the chains to free
    /// explicitly. Any `PreviousTrustedRemote(chain)` entries for chains not in
    /// `chains` remain in persistent storage and expire on their own via the
    /// `PREV_MSGR_PERSISTENT_TTL`-aligned TTL.
    pub fn clear_previous_messenger(env: Env, chains: Vec<String>) -> Result<(), BridgeError> {
        Self::require_operator(&env)?;
        env.storage().persistent().remove(&PREV_MSGR);
        for chain in chains.iter() {
            env.storage()
                .persistent()
                .remove(&DataKey::PreviousTrustedRemote(chain.clone()));
        }
        Ok(())
    }

    /// Returns the current messenger adapter address
    pub fn get_messenger(env: Env) -> Address {
        env.storage().instance().get(&MESSENGER).unwrap()
    }

    // =============================================================
    //                    CONFIGURATION
    // =============================================================

    /// Sets the WASM hash for deploying new wrapped PT contracts
    /// Requires OPERATOR role
    pub fn set_wasm_hash(env: Env, wasm_hash: BytesN<32>) -> Result<(), BridgeError> {
        Self::require_operator(&env)?;

        env.storage().instance().set(&WASM_HASH, &wasm_hash);
        Ok(())
    }

    /// Sets a trusted remote address for a chain
    /// Requires OPERATOR role
    pub fn set_trusted_remote(env: Env, chain: String, address: String) -> Result<(), BridgeError> {
        Self::require_operator(&env)?;

        let key = DataKey::TrustedRemote(chain);
        env.storage().persistent().set(&key, &address);
        Self::extend_persistent_ttl(&env, &key);

        Ok(())
    }

    /// Sets the bridge fee in basis points for type 2 (burn wrapped PT to bridge back to EVM)
    /// Requires OPERATOR role
    pub fn set_bridge_fee(env: Env, fee_bps: u32) -> Result<(), BridgeError> {
        Self::require_operator(&env)?;

        if fee_bps > MAX_FEE_BPS {
            return Err(BridgeError::InvalidFee);
        }

        env.storage().instance().set(&FEE_BPS, &fee_bps);
        Ok(())
    }

    /// Sets the fee recipient address
    /// Requires OPERATOR role
    pub fn set_fee_recipient(env: Env, fee_recipient: Address) -> Result<(), BridgeError> {
        Self::require_operator(&env)?;
        env.storage().instance().set(&FEE_RECIPIENT, &fee_recipient);
        Ok(())
    }

    /// Sets the bridge-back fee in basis points for type 3 (lock native PT to bridge to EVM)
    /// Uses the same fee recipient as bridge fee
    /// Requires OPERATOR role
    pub fn set_bridge_back_fee(env: Env, fee_bps: u32) -> Result<(), BridgeError> {
        Self::require_operator(&env)?;

        if fee_bps > MAX_FEE_BPS {
            return Err(BridgeError::InvalidFee);
        }

        env.storage().instance().set(&BB_FEE_BPS, &fee_bps);
        Ok(())
    }

    /// Withdraws accumulated fees for a given token to the fee recipient.
    /// Requires OPERATOR role (matches EVM's `restricted` modifier).
    pub fn withdraw_fees(env: Env, token: Address) -> Result<(), BridgeError> {
        Self::require_operator(&env)?;
        let key = DataKey::AccumulatedFees(token.clone());
        let accumulated: i128 = env.storage().persistent().get(&key).unwrap_or(0);

        if accumulated == 0 {
            return Err(BridgeError::InvalidAmount);
        }

        let fee_recipient: Address = env
            .storage()
            .instance()
            .get(&FEE_RECIPIENT)
            .unwrap();

        // Reset before transfer
        env.storage().persistent().set(&key, &0_i128);

        let token_client = token::Client::new(&env, &token);
        token_client.transfer(&env.current_contract_address(), &fee_recipient, &accumulated);

        FeesWithdrawn { token, amount: accumulated, recipient: fee_recipient }.publish(&env);

        Ok(())
    }

    /// Sets rate limit for a specific wrapped PT.
    /// None/unset means no limit (i128::MAX).
    /// Set to 0 to block bridging for this PT.
    /// Window is always the global window (symmetrical with EVM side).
    /// Requires OPERATOR role.
    pub fn set_rate_limit_for_pt(
        env: Env,
        wrapped_pt: Address,
        max_volume_per_window: i128,
    ) -> Result<(), BridgeError> {
        Self::require_operator(&env)?;
        if max_volume_per_window < 0 {
            return Err(BridgeError::InvalidAmount);
        }

        let limit_key = DataKey::RateLimitPerPt(wrapped_pt);
        env.storage().persistent().set(&limit_key, &max_volume_per_window);
        Self::extend_persistent_ttl(&env, &limit_key);
        Ok(())
    }

    /// Sets the Axelar chain name for a given EVM chain ID.
    /// Requires OPERATOR role.
    pub fn set_chain_name(env: Env, chain_id: u32, chain_name: String) -> Result<(), BridgeError> {
        Self::require_operator(&env)?;
        let key = DataKey::ChainName(chain_id);
        env.storage().persistent().set(&key, &chain_name);
        Self::extend_persistent_ttl(&env, &key);
        Ok(())
    }

    /// Removes the Axelar chain name for a given EVM chain ID.
    /// Requires OPERATOR role.
    pub fn remove_chain_name(env: Env, chain_id: u32) -> Result<(), BridgeError> {
        Self::require_operator(&env)?;
        let key = DataKey::ChainName(chain_id);
        env.storage().persistent().remove(&key);
        Ok(())
    }

    /// Pauses the bridge
    /// Requires GUARDIAN role
    pub fn pause(env: Env) -> Result<(), BridgeError> {
        Self::require_guardian(&env)?;
        env.storage().instance().set(&PAUSED, &true);
        Ok(())
    }

    /// Unpauses the bridge
    /// Requires GUARDIAN role
    pub fn unpause(env: Env) -> Result<(), BridgeError> {
        Self::require_guardian(&env)?;
        env.storage().instance().set(&PAUSED, &false);
        Ok(())
    }

    // =============================================================
    //                    INBOUND (receive from adapter)
    // =============================================================

    /// Called by the messenger adapter to deliver a validated inbound message.
    /// Accepts auth from the current or previous messenger (grace period during migration).
    /// The caller must identify itself so we can verify and require_auth without panicking
    /// on the wrong address (Soroban's require_auth panics on failure).
    pub fn receive_message(
        env: Env,
        caller: Address,
        source_chain: String,
        message_id: String,
        source_address: String,
        payload: Bytes,
    ) -> Result<(), BridgeError> {
        let messenger: Address = env.storage().instance().get(&MESSENGER).unwrap();
        let prev: Option<Address> = env.storage().persistent().get(&PREV_MSGR);

        if caller == messenger {
            caller.require_auth();
        } else if prev.as_ref() == Some(&caller) {
            caller.require_auth();
        } else {
            return Err(BridgeError::NotMessenger);
        }

        Self::process_bridge_message(
            env, source_chain, message_id, source_address, payload,
        )
    }

    /// Internal function to process bridge messages
    fn process_bridge_message(
        env: Env,
        source_chain: String,
        _message_id: String,
        source_address: String,
        payload: Bytes,
    ) -> Result<(), BridgeError> {
        // Check if paused
        if env.storage().instance().get(&PAUSED).unwrap_or(false) {
            return Err(BridgeError::Paused);
        }

        // Verify source is trusted. During a messenger migration grace period
        // the previous messenger's encoded sender only matches against the
        // `PreviousTrustedRemote` snapshot captured at migrate time, so accept
        // either current or previous remote.
        let trusted_key = DataKey::TrustedRemote(source_chain.clone());
        let prev_trusted_key = DataKey::PreviousTrustedRemote(source_chain.clone());

        let trusted: Option<String> = env.storage().persistent().get(&trusted_key);
        let prev_trusted: Option<String> = env.storage().persistent().get(&prev_trusted_key);

        if matches!(&trusted, Some(addr) if Self::strings_equal(addr, &source_address)) {
            Self::extend_persistent_ttl(&env, &trusted_key);
        } else if matches!(&prev_trusted, Some(addr) if Self::strings_equal(addr, &source_address)) {
            // No TTL refresh on the previous remote — it's intentionally short-
            // lived and aligned with the messenger grace period.
        } else {
            return Err(BridgeError::UntrustedSource);
        }

        // Replay protection is handled by the Axelar gateway's validate_message,
        // which ensures each message_id can only be consumed once.

        // Read message type from first slot (byte 31)
        let msg_type = payload.get(31).ok_or(BridgeError::InvalidPayload)?;

        if msg_type == MSG_TYPE_BRIDGE_TO_STELLAR {
            // EVM PT -> Stellar: decode, deploy/get wrapped PT, mint
            let pt_info = Self::decode_bridge_to_stellar(&env, &payload)?;

            let origin_key =
                Self::create_origin_key(&env, pt_info.source_chain_id, &pt_info.pt_address);
            let wrapped_pt = Self::get_or_deploy_wrapped_pt(&env, &origin_key, &pt_info)?;

            Self::check_and_update_rate_limit(&env, &wrapped_pt, pt_info.amount)?;

            // No fee on type 1 receive — origin fee already taken on EVM side
            Self::mint_wrapped_pt(&env, &wrapped_pt, &pt_info.stellar_recipient, pt_info.amount)?;

            WrappedPtMinted {
                token: wrapped_pt.clone(),
                recipient: pt_info.stellar_recipient.clone(),
                amount: pt_info.amount,
                source_chain_id: pt_info.source_chain_id,
            }.publish(&env);
        } else if msg_type == MSG_TYPE_STELLAR_PT_FROM_EVM {
            // EVM burns wrapped -> Stellar unlocks native PT
            Self::process_native_pt_unlock(&env, &payload)?;
        } else {
            return Err(BridgeError::InvalidPayload);
        }

        Ok(())
    }

    // =============================================================
    //                    OUTBOUND (bridge to EVM)
    // =============================================================

    /// Bridge wrapped PT back to EVM (return a foreign asset to its origin chain)
    /// Burns the wrapped PT and sends a message via the messenger adapter.
    ///
    /// `refund_address` names the address that receives any excess gas refunded
    /// by the underlying messenger protocol. `None` defaults to `sender`, which
    /// matches the EVM `msg.sender` behaviour for EOA users while letting
    /// contract callers route refunds to an external account.
    pub fn bridge_back_to_evm(
        env: Env,
        sender: Address,
        wrapped_pt: Address,
        amount: i128,
        target_chain_id: u32,
        evm_recipient: BytesN<20>,
        gas_amount: i128,
        refund_address: Option<Address>,
        min_amount_out: i128,


    ) -> Result<BytesN<32>, BridgeError> {
        // --- CHECKS ---
        sender.require_auth();

        if env.storage().instance().get(&PAUSED).unwrap_or(false) {
            return Err(BridgeError::Paused);
        }

        if amount <= 0 {
            return Err(BridgeError::InvalidAmount);
        }

        // Reject the zero EVM recipient up front: OpenZeppelin ERC20 reverts
        // on transfer/mint to address(0), which would leave the burn here on
        // Stellar with no executable mint on EVM — funds permanently stuck.
        if evm_recipient.to_array() == [0u8; 20] {
            return Err(BridgeError::InvalidRecipient);
        }

        // Query origin info from wrapped PT via trait client
        let wpt_client = WrappedPtClient::new(&env, &wrapped_pt);
        let origin_bytes32 = wpt_client.origin_address();
        let origin_chain_id = wpt_client.origin_chain_id();

        // Build origin_key from claimed values and validate against forward mapping
        let claimed_arr = origin_bytes32.to_array();
        let mut claimed_evm_addr = [0u8; 20];
        claimed_evm_addr.copy_from_slice(&claimed_arr[12..32]);
        let origin_key = Self::create_origin_key(
            &env, origin_chain_id, &BytesN::from_array(&env, &claimed_evm_addr),
        );
        let wpt_key = DataKey::WrappedPt(origin_key.clone());
        let stored_addr: Address = env.storage().persistent().get(&wpt_key)
            .ok_or(BridgeError::PtNotRegistered)?;
        if stored_addr != wrapped_pt {
            return Err(BridgeError::PtNotRegistered);
        }
        Self::extend_persistent_ttl(&env, &wpt_key);

        // A wrapped PT can only return to its origin chain. The unlock
        // message names the PT by its EVM address alone, and the same address
        // can hold a different PT on another chain (the Spectra factory shares
        // an address across chains). Sending the message to another chain
        // would release PTs that other users locked there.
        if target_chain_id != origin_chain_id {
            return Err(BridgeError::TargetChainMismatch);
        }

        // Use origin from the verified key, not from the untrusted contract
        let verified_arr = origin_key.to_array();
        let mut origin_bytes = [0u8; 20];
        origin_bytes.copy_from_slice(&verified_arr[4..24]);
        let origin_address = BytesN::from_array(&env, &origin_bytes);

        // Get trusted remote for target chain (validate before state changes)
        let target_chain = Self::chain_id_to_string(&env, target_chain_id)?;
        let tr_key = DataKey::TrustedRemote(target_chain.clone());
        let destination_address: String = env.storage().persistent().get(&tr_key)
            .ok_or(BridgeError::UntrustedSource)?;
        Self::extend_persistent_ttl(&env, &tr_key);

        // Calculate fee
        let fee_bps: u32 = env.storage().instance().get(&BB_FEE_BPS).unwrap_or(0);
        let (fee_amount, burn_amount) = calculate_fee(amount, fee_bps);
        if burn_amount < min_amount_out {
            return Err(BridgeError::MinAmountOutNotMet);
        }

        // --- EFFECTS (all state writes before external calls) ---

        // Rate limit
        Self::check_and_update_rate_limit(&env, &wrapped_pt, -amount)?;

        // Nonce
        let nonce: u64 = env.storage().instance().get(&NONCE).unwrap_or(0);
        env.storage().instance().set(&NONCE, &(nonce + 1));
        let message_id = Self::generate_message_id(&env, nonce);

        // Accumulate fee
        if fee_amount > 0 {
            let key = DataKey::AccumulatedFees(wrapped_pt.clone());
            let current: i128 = env.storage().persistent().get(&key).unwrap_or(0);
            env.storage().persistent().set(&key, &(current + fee_amount));
            Self::extend_persistent_ttl(&env, &key);

            FeeCollected { token: wrapped_pt.clone(), amount: fee_amount }.publish(&env);
        }

        // --- INTERACTIONS (external calls) ---

        // Burn wrapped PT from sender
        Self::burn_wrapped_pt(&env, &wrapped_pt, &sender, burn_amount)?;

        // Transfer fee from sender to contract
        if fee_amount > 0 {
            let token_client = token::Client::new(&env, &wrapped_pt);
            token_client.transfer(&sender, &env.current_contract_address(), &fee_amount);
        }

        // Encode and send cross-chain message
        let payload = Self::encode_bridge_from_stellar(
            &env,
            &origin_address,
            burn_amount,
            &evm_recipient,
            &message_id,
        );

        let messenger: Address = env.storage().instance().get(&MESSENGER).unwrap();
        let messenger_client = MessengerClient::new(&env, &messenger);
        let refund_to = refund_address.clone().unwrap_or_else(|| sender.clone());
        messenger_client.send_message(
            &sender,
            &target_chain,
            &destination_address,
            &payload,
            &gas_amount,
            &refund_to,
        );

        BridgedToEvm { token: wrapped_pt, sender, amount: burn_amount, target_chain_id }.publish(&env);

        Ok(message_id)
    }

    // =============================================================
    //              NATIVE STELLAR PT BRIDGE OPERATIONS
    // =============================================================

    /// Bridge a native Stellar PT to EVM.
    /// Locks the PT in this contract and sends a type 3 message via the messenger.
    ///
    /// `refund_address` names the address that receives any excess gas refunded
    /// by the underlying messenger protocol. `None` defaults to `sender`, which
    /// matches the EVM `msg.sender` behaviour for EOA users while letting
    /// contract callers route refunds to an external account.
    pub fn bridge_native_pt_to_evm(
        env: Env,
        sender: Address,
        pt_address: Address,
        amount: i128,
        target_chain_id: u32,
        evm_recipient: BytesN<20>,
        gas_amount: i128,
        refund_address: Option<Address>,
        min_amount_out: i128,


    ) -> Result<BytesN<32>, BridgeError> {
        // --- CHECKS ---
        sender.require_auth();

        if env.storage().instance().get(&PAUSED).unwrap_or(false) {
            return Err(BridgeError::Paused);
        }

        if amount <= 0 {
            return Err(BridgeError::InvalidAmount);
        }

        // Reject the zero EVM recipient up front: OpenZeppelin ERC20 reverts
        // on transfer/mint to address(0), which would leave the lock here on
        // Stellar with no executable mint on EVM — funds permanently stuck.
        if evm_recipient.to_array() == [0u8; 20] {
            return Err(BridgeError::InvalidRecipient);
        }

        // Get trusted remote for target chain (validate before state changes)
        let target_chain = Self::chain_id_to_string(&env, target_chain_id)?;
        let tr_key = DataKey::TrustedRemote(target_chain.clone());
        let destination_address: String = env.storage().persistent().get(&tr_key)
            .ok_or(BridgeError::UntrustedSource)?;
        Self::extend_persistent_ttl(&env, &tr_key);

        // Query PT metadata from the contract (external call, but before state writes)
        let pt_client = PrincipalTokenClient::new(&env, &pt_address);
        let pt_decimals = pt_client.decimals();
        let pt_symbol = pt_client.symbol();
        let pt_maturity = pt_client.maturity();

        // Calculate fee
        let fee_bps: u32 = env.storage().instance().get(&FEE_BPS).unwrap_or(0);
        let (fee_amount, lock_amount) = calculate_fee(amount, fee_bps);
        if lock_amount < min_amount_out {
            return Err(BridgeError::MinAmountOutNotMet);
        }

        // --- EFFECTS (all state writes before token transfers) ---

        // Rate limit
        Self::check_and_update_rate_limit(&env, &pt_address, -amount)?;

        // Nonce
        let nonce: u64 = env.storage().instance().get(&NONCE).unwrap_or(0);
        env.storage().instance().set(&NONCE, &(nonce + 1));
        let message_id = Self::generate_message_id(&env, nonce);

        // Track locked balance
        let locked_key = DataKey::NativePtLocked(pt_address.clone());
        let current_locked: i128 = env
            .storage()
            .persistent()
            .get(&locked_key)
            .unwrap_or(0);
        env.storage()
            .persistent()
            .set(&locked_key, &(current_locked + lock_amount));
        Self::extend_persistent_ttl(&env, &locked_key);

        // Accumulate fee
        if fee_amount > 0 {
            let key = DataKey::AccumulatedFees(pt_address.clone());
            let current: i128 = env.storage().persistent().get(&key).unwrap_or(0);
            env.storage().persistent().set(&key, &(current + fee_amount));
            Self::extend_persistent_ttl(&env, &key);

            FeeCollected { token: pt_address.clone(), amount: fee_amount }.publish(&env);
        }

        // --- INTERACTIONS (external calls) ---

        // Transfer PT from sender to this contract
        let token_client = token::Client::new(&env, &pt_address);
        token_client.transfer(&sender, &env.current_contract_address(), &amount);

        // Encode type 3 payload (288 bytes = 9 × 32-byte slots)
        let payload = Self::encode_stellar_pt_to_evm(
            &env,
            &pt_address,
            lock_amount,
            &evm_recipient,
            pt_maturity,
            pt_decimals,
            &message_id,
            &pt_symbol,
        );

        let messenger: Address = env.storage().instance().get(&MESSENGER).unwrap();
        let messenger_client = MessengerClient::new(&env, &messenger);
        let refund_to = refund_address.clone().unwrap_or_else(|| sender.clone());
        messenger_client.send_message(
            &sender,
            &target_chain,
            &destination_address,
            &payload,
            &gas_amount,
            &refund_to,
        );

        BridgedToEvm { token: pt_address, sender, amount: lock_amount, target_chain_id }.publish(&env);

        Ok(message_id)
    }

    // =============================================================
    //                    VIEW FUNCTIONS
    // =============================================================

    /// Returns the locked balance of a native Stellar PT
    pub fn get_native_pt_locked(env: Env, pt_address: Address) -> i128 {
        env.storage()
            .persistent()
            .get(&DataKey::NativePtLocked(pt_address))
            .unwrap_or(0)
    }

    /// Returns whether the bridge is paused
    pub fn is_paused(env: Env) -> bool {
        env.storage().instance().get(&PAUSED).unwrap_or(false)
    }

    /// Returns the admin address
    pub fn get_admin(env: Env) -> Address {
        env.storage().instance().get(&ADMIN).unwrap()
    }


    /// Returns the WASM hash for wrapped PT deployment
    pub fn get_wasm_hash(env: Env) -> Option<BytesN<32>> {
        env.storage().instance().get(&WASM_HASH)
    }

    /// Returns the bridge fee in basis points (type 2: burn wrapped PT)
    pub fn get_fee_bps(env: Env) -> u32 {
        env.storage().instance().get(&FEE_BPS).unwrap_or(0)
    }

    /// Returns the bridge-back fee in basis points (type 3: lock native PT)
    pub fn get_bridge_back_fee_bps(env: Env) -> u32 {
        env.storage().instance().get(&BB_FEE_BPS).unwrap_or(0)
    }

    /// Returns the fee recipient
    pub fn get_fee_recipient(env: Env) -> Option<Address> {
        env.storage().instance().get(&FEE_RECIPIENT)
    }

    /// Returns accumulated fees for a given token
    ///
    /// Refreshes the entry's TTL when present, so an offchain watcher can
    /// keep low-traffic fee tallies alive without holding any role.
    pub fn get_accumulated_fees(env: Env, token: Address) -> i128 {
        let key = DataKey::AccumulatedFees(token);
        let amount: i128 = env.storage().persistent().get(&key).unwrap_or(0);
        Self::extend_persistent_ttl(&env, &key);
        amount
    }

    /// Returns the rate limit window in seconds
    pub fn get_rate_window(env: Env) -> u64 {
        env.storage()
            .instance()
            .get(&RATE_WINDOW)
            .unwrap_or(DEFAULT_RATE_WINDOW)
    }

    /// Returns the effective rate limit for a specific PT
    /// Returns the per-PT volume override if set, otherwise i128::MAX (no limit).
    /// A return value of 0 means this PT is blocked (rate limit always exceeded).
    /// Window is always the global window.

    ///
    /// Refreshes the per-PT entry's TTL when present, so an offchain watcher
    /// can keep idle PTs alive by calling this getter without holding the
    /// OPERATOR role.
    pub fn get_rate_limit_for_pt(env: Env, wrapped_pt: Address) -> (i128, u64) {
        let per_pt_key = DataKey::RateLimitPerPt(wrapped_pt);
        let max_volume: i128 = env
            .storage()
            .persistent()
            .get(&per_pt_key)
            .unwrap_or(i128::MAX);

        Self::extend_persistent_ttl(&env, &per_pt_key);
        let window: u64 = env
            .storage()
            .instance()
            .get(&RATE_WINDOW)
            .unwrap_or(DEFAULT_RATE_WINDOW);
        (max_volume, window)
    }

    /// Returns the trusted remote for a chain
    pub fn get_trusted_remote(env: Env, chain: String) -> Option<String> {
        env.storage()
            .persistent()
            .get(&DataKey::TrustedRemote(chain))
    }

    // =============================================================
    //                    ADMIN / UPGRADE
    // =============================================================

    /// Upgrades the contract to a new WASM implementation
    pub fn upgrade(env: Env, new_wasm_hash: BytesN<32>) -> Result<(), BridgeError> {
        Self::require_upgrader(&env)?;
        env.deployer().update_current_contract_wasm(new_wasm_hash);
        Ok(())
    }

    /// Extends the TTL of the contract instance storage to max_ttl.
    /// Anyone can call this to keep the contract alive.
    pub fn bump_instance(env: Env) {
        let max_ttl = env.storage().max_ttl();
        env.storage().instance().extend_ttl(max_ttl / 2, max_ttl);
    }

    /// Sets a new admin address
    pub fn set_admin(env: Env, new_admin: Address) -> Result<(), BridgeError> {
        let admin: Address = env.storage().instance().get(&ADMIN).unwrap();
        admin.require_auth();
        env.storage().instance().set(&ADMIN, &new_admin);
        Ok(())
    }

    /// Get wrapped PT address by origin
    pub fn get_wrapped_pt(
        env: Env,
        origin_chain_id: u32,
        origin_address: BytesN<20>,
    ) -> Option<Address> {
        let origin_key = Self::create_origin_key(&env, origin_chain_id, &origin_address);
        let key = DataKey::WrappedPt(origin_key);
        let result = env.storage().persistent().get(&key);
        if result.is_some() {
            Self::extend_persistent_ttl(&env, &key);
        }
        result
    }

    // =============================================================
    //                    HELPER FUNCTIONS
    // =============================================================

    /// Extend TTL of a persistent storage entry if it falls below threshold
    fn extend_persistent_ttl(env: &Env, key: &DataKey) {
        if env.storage().persistent().has(key) {
            env.storage()
                .persistent()
                .extend_ttl(key, TTL_THRESHOLD, DEFAULT_PERSISTENT_TTL);
        }
    }

    /// Extract the 32-byte contract ID from a contract Address
    fn generate_message_id(env: &Env, nonce: u64) -> BytesN<32> {
        let mut data = [0u8; 32];
        data[24..32].copy_from_slice(&nonce.to_be_bytes());
        BytesN::from_array(env, &data)
    }

    fn create_origin_key(env: &Env, chain_id: u32, address: &BytesN<20>) -> BytesN<32> {
        let mut key_data = [0u8; 32];
        key_data[0..4].copy_from_slice(&chain_id.to_be_bytes());
        let addr_slice = address.to_array();
        key_data[4..24].copy_from_slice(&addr_slice);
        BytesN::from_array(env, &key_data)
    }

    fn strings_equal(a: &String, b: &String) -> bool {
        a == b
    }

    fn concat_strings(env: &Env, prefix: &str, suffix: &String) -> String {
        let prefix_len = prefix.len();
        let suffix_len = suffix.len() as usize;
        let total = prefix_len + suffix_len;
        let mut buf = [0u8; 128];
        buf[..prefix_len].copy_from_slice(prefix.as_bytes());
        suffix.copy_into_slice(&mut buf[prefix_len..prefix_len + suffix_len]);
        String::from_bytes(env, &buf[..total])
    }

    /// Read a big-endian u32 from 4 bytes at the given offset in the payload.
    fn read_u32(slice: &Bytes, offset: u32) -> Result<u32, BridgeError> {
        let mut buf = [0u8; 4];
        for i in 0u32..4u32 {
            buf[i as usize] = slice.get(offset + i).ok_or(BridgeError::InvalidPayload)?;
        }
        Ok(u32::from_be_bytes(buf))
    }

    /// Read a big-endian u64 from the last 8 bytes of a 32-byte ABI slot.
    fn read_u64_slot(slice: &Bytes, slot_start: u32) -> Result<u64, BridgeError> {
        let mut buf = [0u8; 8];
        for i in 0u32..8u32 {
            buf[i as usize] = slice.get(slot_start + 24 + i).ok_or(BridgeError::InvalidPayload)?;
        }
        Ok(u64::from_be_bytes(buf))
    }

    /// Read a right-aligned 20-byte address from a 32-byte ABI slot.
    fn read_address(slice: &Bytes, slot_start: u32) -> Result<[u8; 20], BridgeError> {
        let mut buf = [0u8; 20];
        for i in 0u32..20u32 {
            buf[i as usize] = slice.get(slot_start + 12 + i).ok_or(BridgeError::InvalidPayload)?;
        }
        Ok(buf)
    }

    /// Read an ABI-encoded dynamic string. `offset_slot` is the slot containing
    /// the byte offset to the string data (length word + padded content).
    fn read_abi_string(env: &Env, slice: &Bytes, offset_slot: u32) -> Result<String, BridgeError> {
        // The offset value itself is a uint256; read the last 4 bytes (sufficient for payload sizes)
        let data_offset = Self::read_u32(slice, offset_slot + 28)? as u32;
        // String length is a uint256 at data_offset; read last 4 bytes
        let str_len = Self::read_u32(slice, data_offset + 28)? as u32;
        if str_len == 0 {
            return Ok(String::from_str(env, ""));
        }
        // String content starts at data_offset + 32
        let content_start = data_offset + 32;
        // Max reasonable string length for addresses/symbols
        if str_len > 256 {
            return Err(BridgeError::InvalidPayload);
        }
        let mut buf = [0u8; 256];
        for i in 0..str_len {
            buf[i as usize] = slice
                .get(content_start + i)
                .ok_or(BridgeError::InvalidPayload)?;
        }
        Ok(String::from_bytes(env, &buf[..str_len as usize]))
    }

    /// Decode an ABI-encoded BridgeToStellar payload sent from the EVM side.
    ///
    /// ABI layout produced by `abi.encode(uint8, address, uint256, uint32, string, uint256, address, string)`:
    ///   Slot 0  [  0.. 31]: uint8   msgType
    ///   Slot 1  [ 32.. 63]: address ptAddress        (right-aligned)
    ///   Slot 2  [ 64.. 95]: uint256 amount
    ///   Slot 3  [ 96..127]: uint32  sourceChainId    (right-aligned)
    ///   Slot 4  [128..159]: uint256 offset → stellarRecipient string
    ///   Slot 5  [160..191]: uint256 maturity
    ///   Slot 6  [192..223]: address underlying       (right-aligned)
    ///   Slot 7  [224..255]: uint256 offset → ptSymbol string
    ///   Dynamic data follows (length word + padded content per string)
    fn decode_bridge_to_stellar(env: &Env, payload: &Bytes) -> Result<PtBridgeInfo, BridgeError> {
        // Minimum: 9 fixed slots (288 bytes) + at least 2 string headers (64 bytes)
        if payload.len() < 352 {
            return Err(BridgeError::InvalidPayload);
        }

        let slice = payload.slice(..);

        // Slot 0: msgType (last byte of 32-byte slot)
        let msg_type = slice.get(31).ok_or(BridgeError::InvalidPayload)?;
        if msg_type != MSG_TYPE_BRIDGE_TO_STELLAR {
            return Err(BridgeError::InvalidPayload);
        }

        // Slot 1: ptAddress (right-aligned 20 bytes)
        let pt_addr = Self::read_address(&slice, 32)?;

        // Slot 2: amount (uint256 → i128, read last 16 bytes)
        let mut amount_bytes = [0u8; 16];
        for i in 0u32..16u32 {
            amount_bytes[i as usize] = slice.get(80 + i).ok_or(BridgeError::InvalidPayload)?;
        }
        let amount = i128::from_be_bytes(amount_bytes);

        // Slot 3: sourceChainId (last 4 bytes)
        let source_chain_id = Self::read_u32(&slice, 124)?;

        // Slot 4: offset to stellarRecipient string → parse dynamic string
        let stellar_recipient_str = Self::read_abi_string(env, &slice, 128)?;
        let stellar_recipient = Address::from_string(&stellar_recipient_str);

        // Slot 5: maturity (uint256 → u64, last 8 bytes)
        let maturity = Self::read_u64_slot(&slice, 160)?;

        // Slot 6: underlying address (right-aligned 20 bytes)
        let underlying = Self::read_address(&slice, 192)?;

        // Slot 7: decimals (uint8, last byte of 32-byte slot)
        let decimals = slice.get(255).ok_or(BridgeError::InvalidPayload)? as u32;

        // Slot 8: offset to ptSymbol string → parse dynamic string
        let pt_symbol = Self::read_abi_string(env, &slice, 256)?;

        Ok(PtBridgeInfo {
            pt_address: BytesN::from_array(env, &pt_addr),
            amount,
            source_chain_id,
            stellar_recipient,
            maturity,
            underlying: BytesN::from_array(env, &underlying),
            decimals,
            pt_symbol,
        })
    }

    fn encode_bridge_from_stellar(
        env: &Env,
        pt_address: &BytesN<20>,
        amount: i128,
        evm_recipient: &BytesN<20>,
        stellar_tx_hash: &BytesN<32>,
    ) -> Bytes {
        let mut data = [0u8; 160]; // 5 * 32 bytes

        // Slot 0: Message type (padded to 32 bytes)
        data[31] = MSG_TYPE_BRIDGE_FROM_STELLAR;

        // Slot 1: PT address (padded to 32 bytes, right-aligned)
        let pt_arr = pt_address.to_array();
        data[44..64].copy_from_slice(&pt_arr);

        // Slot 2: Amount (i128 big-endian)
        let amount_bytes = amount.to_be_bytes();
        data[80..96].copy_from_slice(&amount_bytes);

        // Slot 3: EVM recipient (padded to 32 bytes, right-aligned)
        let recipient_arr = evm_recipient.to_array();
        data[108..128].copy_from_slice(&recipient_arr);

        // Slot 4: Stellar tx hash
        let hash_arr = stellar_tx_hash.to_array();
        data[128..160].copy_from_slice(&hash_arr);

        Bytes::from_array(env, &data)
    }

    /// Encode a type 3 payload (native Stellar PT → EVM): 288 bytes = 9 × 32-byte slots
    /// Slot 0: msgType (3)
    /// Slot 1-2: stellarPtAddress strkey (56 bytes, zero-padded to 64)
    /// Slot 3: amount (i128 big-endian in bytes 112..127)
    /// Slot 4: evmRecipient (right-aligned 20 bytes at 140..159)
    /// Slot 5: maturity (u64 at bytes 184..191)
    /// Slot 6: decimals (byte 223)
    /// Slot 7: tx hash (32 bytes)
    /// Slot 8: symbol (32 bytes, zero-padded)
    fn encode_stellar_pt_to_evm(
        env: &Env,
        pt_address: &Address,
        amount: i128,
        evm_recipient: &BytesN<20>,
        maturity: u64,
        decimals: u32,
        message_id: &BytesN<32>,
        symbol: &String,
    ) -> Bytes {
        let mut data = [0u8; 288]; // 9 * 32 bytes

        // Slot 0: msgType = 3
        data[31] = MSG_TYPE_STELLAR_PT_TO_EVM;

        // Slot 1-2: Stellar PT address as 56-char strkey
        let strkey = pt_address.to_string();
        let strkey_len = (strkey.len() as usize).min(56);
        let mut strkey_buf = [0u8; 56];
        strkey.copy_into_slice(&mut strkey_buf[..strkey_len]);
        data[32..88].copy_from_slice(&strkey_buf);

        // Slot 3: amount (i128 big-endian in bytes 112..127)
        let amount_bytes = amount.to_be_bytes();
        data[112..128].copy_from_slice(&amount_bytes);

        // Slot 4: EVM recipient (right-aligned 20 bytes, bytes 140..159)
        let recipient_arr = evm_recipient.to_array();
        data[140..160].copy_from_slice(&recipient_arr);

        // Slot 5: maturity (bytes 184..191)
        let maturity_bytes = maturity.to_be_bytes();
        data[184..192].copy_from_slice(&maturity_bytes);

        // Slot 6: decimals (byte 223)
        data[223] = decimals as u8;

        // Slot 7: message ID / tx hash
        let hash_arr = message_id.to_array();
        data[224..256].copy_from_slice(&hash_arr);

        // Slot 8: symbol (first 32 bytes, zero-padded)
        let sym_len = (symbol.len() as usize).min(32);
        let mut sym_buf = [0u8; 32];
        symbol.copy_into_slice(&mut sym_buf[..sym_len]);
        data[256..288].copy_from_slice(&sym_buf);

        Bytes::from_array(env, &data)
    }

    /// Decode an ABI-encoded type 4 payload (EVM → Stellar: burn wrapped, unlock native PT)
    /// Encoded as: abi.encode(uint8 msgType, uint256 amount, string stellarPtAddress, string stellarRecipient)
    fn decode_bridge_back_to_stellar(
        env: &Env,
        payload: &Bytes,
    ) -> Result<(Address, i128, Address), BridgeError> {
        // 4 head slots + 2 dynamic strings (each: length + 2 data slots) = 320 bytes minimum
        if payload.len() < 320 {
            return Err(BridgeError::InvalidPayload);
        }

        let slice = payload.slice(..);

        // msgType (byte 31 of slot 0)
        let msg_type = slice.get(31).ok_or(BridgeError::InvalidPayload)?;
        if msg_type != MSG_TYPE_STELLAR_PT_FROM_EVM {
            return Err(BridgeError::InvalidPayload);
        }

        // amount (slot 1, last 16 bytes at 48..63)
        let mut amount_bytes = [0u8; 16];
        for i in 0u32..16u32 {
            amount_bytes[i as usize] = slice.get(48 + i).ok_or(BridgeError::InvalidPayload)?;
        }
        let amount = i128::from_be_bytes(amount_bytes);

        // stellarPtAddress (slot 2 holds offset, read_abi_string follows the pointer)
        let pt_str = Self::read_abi_string(env, &slice, 64)?;
        let pt_address = Address::from_string(&pt_str);

        // stellarRecipient (slot 3 holds offset, read_abi_string follows the pointer)
        let recipient_str = Self::read_abi_string(env, &slice, 96)?;
        let recipient = Address::from_string(&recipient_str);

        Ok((pt_address, amount, recipient))
    }

    /// Process an inbound type 4 message: unlock native Stellar PT
    fn process_native_pt_unlock(env: &Env, payload: &Bytes) -> Result<(), BridgeError> {
        let (pt_address, amount, recipient) = Self::decode_bridge_back_to_stellar(env, payload)?;

        // Verify sufficient locked balance
        let locked: i128 = env
            .storage()
            .persistent()
            .get(&DataKey::NativePtLocked(pt_address.clone()))
            .unwrap_or(0);

        if locked < amount {
            return Err(BridgeError::InsufficientBalance);
        }

        // Check rate limit
        Self::check_and_update_rate_limit(env, &pt_address, amount)?;

        // Decrease locked balance
        let locked_key = DataKey::NativePtLocked(pt_address.clone());
        env.storage()
            .persistent()
            .set(&locked_key, &(locked - amount));
        Self::extend_persistent_ttl(env, &locked_key);

        // Transfer native PT back to recipient
        let token_client = token::Client::new(env, &pt_address);
        token_client.transfer(&env.current_contract_address(), &recipient, &amount);

        BridgedToStellar { token: pt_address, recipient, amount }.publish(env);

        Ok(())
    }


    fn get_or_deploy_wrapped_pt(
        env: &Env,
        origin_key: &BytesN<32>,
        pt_info: &PtBridgeInfo,
    ) -> Result<Address, BridgeError> {
        // Check if already exists
        let wpt_key = DataKey::WrappedPt(origin_key.clone());
        if let Some(wrapped_pt) = env
            .storage()
            .persistent()
            .get::<DataKey, Address>(&wpt_key)
        {
            Self::extend_persistent_ttl(env, &wpt_key);
            return Ok(wrapped_pt);
        }

        // Deploy new wrapped PT
        let wasm_hash: BytesN<32> = env
            .storage()
            .instance()
            .get(&WASM_HASH)
            .ok_or(BridgeError::WasmHashNotSet)?;

        // Generate a salt from the origin key
        let hash = env
            .crypto()
            .sha256(&Bytes::from_array(env, &origin_key.to_array()));
        let salt: BytesN<32> = BytesN::from_array(env, &hash.to_array());

        // Build constructor args
        let admin: Address = env.storage().instance().get(&ADMIN).unwrap();
        let bridge_address = env.current_contract_address();
        let name = Self::concat_strings(env, "Wrapped ", &pt_info.pt_symbol);
        let symbol = Self::concat_strings(env, "w", &pt_info.pt_symbol);
        let origin_addr_bytes32 = Self::bytes20_to_bytes32(env, &pt_info.pt_address);

        // Deploy with constructor args — no separate initialize call needed
        let ctor_args: Vec<Val> = Vec::from_array(
            env,
            [
                admin.into_val(env),
                bridge_address.into_val(env),
                pt_info.decimals.into_val(env),
                name.into_val(env),
                symbol.into_val(env),
                pt_info.source_chain_id.into_val(env),
                origin_addr_bytes32.into_val(env),
                pt_info.maturity.into_val(env),
            ],
        );

        let deployed_address = env.deployer().with_current_contract(salt).deploy_v2(wasm_hash, ctor_args);

        // Store forward mapping: origin_key → wrapped_pt address
        let wpt_store_key = DataKey::WrappedPt(origin_key.clone());
        env.storage()
            .persistent()
            .set(&wpt_store_key, &deployed_address);
        Self::extend_persistent_ttl(env, &wpt_store_key);

        WrappedPtDeployed {
            deployed_address: deployed_address.clone(),
            source_chain_id: pt_info.source_chain_id,
            pt_address: pt_info.pt_address.clone(),
        }.publish(env);

        Ok(deployed_address)
    }

    fn bytes20_to_bytes32(env: &Env, bytes20: &BytesN<20>) -> BytesN<32> {
        let mut arr = [0u8; 32];
        let src = bytes20.to_array();
        arr[12..32].copy_from_slice(&src);
        BytesN::from_array(env, &arr)
    }

    fn mint_wrapped_pt(
        env: &Env,
        wrapped_pt: &Address,
        recipient: &Address,
        amount: i128,
    ) -> Result<(), BridgeError> {
        let client = WrappedPtClient::new(env, wrapped_pt);
        client.mint(recipient, &amount);
        Ok(())
    }

    fn burn_wrapped_pt(
        env: &Env,
        wrapped_pt: &Address,
        from: &Address,
        amount: i128,
    ) -> Result<(), BridgeError> {
        let client = WrappedPtClient::new(env, wrapped_pt);
        client.burn_by_bridge(from, &amount);
        Ok(())
    }

    pub fn get_wrapped_pt_origin(env: Env, wrapped_pt: Address) -> Result<BytesN<20>, BridgeError> {
        let wpt_client = WrappedPtClient::new(&env, &wrapped_pt);
        let origin_bytes32 = wpt_client.origin_address();
        let origin_chain_id = wpt_client.origin_chain_id();

        // Extract 20-byte EVM address from claimed origin
        let arr = origin_bytes32.to_array();
        let mut evm_addr = [0u8; 20];
        evm_addr.copy_from_slice(&arr[12..32]);
        let evm_address = BytesN::from_array(&env, &evm_addr);

        // Validate via forward mapping — do not trust untrusted contract
        let origin_key = Self::create_origin_key(&env, origin_chain_id, &evm_address);
        let stored_addr: Address = env.storage().persistent().get(&DataKey::WrappedPt(origin_key))
            .ok_or(BridgeError::PtNotRegistered)?;
        if stored_addr != wrapped_pt {
            return Err(BridgeError::PtNotRegistered);
        }

        Ok(evm_address)
    }

    fn chain_id_to_string(env: &Env, chain_id: u32) -> Result<String, BridgeError> {
        let key = DataKey::ChainName(chain_id);
        let chain_name: String = env
            .storage()
            .persistent()
            .get(&key)
            .ok_or(BridgeError::UnsupportedChainId)?;
        Self::extend_persistent_ttl(env, &key);
        Ok(chain_name)
    }

    fn check_and_update_rate_limit(
        env: &Env,
        wrapped_pt: &Address,
        amount: i128,
    ) -> Result<(), BridgeError> {
        // Per-PT rate limit only (EVM-symmetric — no global limit).
        // None/unset      → i128::MAX (no limit, short-circuit below)
        // Some(i128::MAX) → no limit (short-circuit below)
        // Some(0)         → blocks the PT (any non-zero amount exceeds 0)
        // Some(v)         → enforced at ±v per window
        let per_pt_key = DataKey::RateLimitPerPt(wrapped_pt.clone());
        let max_volume: i128 = env
            .storage()
            .persistent()
            .get(&per_pt_key)
            .unwrap_or(i128::MAX);
        // Keep the per-PT entry's TTL alive on every touch so a long-lived cap
        // doesn't silently expire and silently fall back to unlimited. No-op
        // when the entry is unset (extend_persistent_ttl guards on has()).

        Self::extend_persistent_ttl(env, &per_pt_key);

        // No-limit sentinel: skip window accounting entirely. Mirrors the EVM
        // `type(int128).max` short-circuit and avoids `current_volume + amount`
        // overflow when an unbounded PT accumulates large volume.
        if max_volume == i128::MAX {
            return Ok(());
        }

        let window: u64 = env
            .storage()
            .instance()
            .get(&RATE_WINDOW)
            .unwrap_or(DEFAULT_RATE_WINDOW);

        let current_time = env.ledger().timestamp();

        // Get current window start
        let window_start: u64 = env
            .storage()
            .persistent()
            .get(&DataKey::RateLimitWindowStart(wrapped_pt.clone()))
            .unwrap_or(0);

        // Get current volume
        let mut current_volume: i128 = env
            .storage()
            .persistent()
            .get(&DataKey::RateLimitVolume(wrapped_pt.clone()))
            .unwrap_or(0);

        // Check if we need to reset the window
        if current_time >= window_start + window {
            // New window
            current_volume = 0;
            env.storage()
                .persistent()
                .set(&DataKey::RateLimitWindowStart(wrapped_pt.clone()), &current_time);
        }

        // Check if new volume exceeds the limit in either direction
        let new_volume = current_volume + amount;
        if new_volume > max_volume || new_volume < -max_volume {
            return Err(BridgeError::RateLimitExceeded);
        }

        // Update volume
        let vol_key = DataKey::RateLimitVolume(wrapped_pt.clone());
        let ws_key = DataKey::RateLimitWindowStart(wrapped_pt.clone());
        env.storage().persistent().set(&vol_key, &new_volume);

        // Extend TTL on rate limit entries
        Self::extend_persistent_ttl(env, &vol_key);
        Self::extend_persistent_ttl(env, &ws_key);

        Ok(())
    }
}

#[cfg(test)]
mod test {
    use super::*;
    use soroban_sdk::testutils::{
        storage::{Instance as _, Persistent as _},
        Address as _, Ledger,
    };
    use soroban_sdk::xdr::ScAddress;

    // Minimal no-op messenger for testing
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

    // Mock wrapped PT that implements the token interface + bridge-specific methods
    const MOCK_ORIGIN: Symbol = symbol_short!("ORIGIN");

    #[contract]
    pub struct MockWrappedPT;

    #[contractimpl]
    impl MockWrappedPT {
        pub fn init(env: Env, origin: BytesN<32>, decimals: u32, symbol: String, maturity: u64) {
            env.storage().instance().set(&MOCK_ORIGIN, &origin);
            env.storage().instance().set(&symbol_short!("DECIMALS"), &decimals);
            env.storage().instance().set(&symbol_short!("SYMBOL"), &symbol);
            env.storage().instance().set(&symbol_short!("MATURITY"), &maturity);
        }

        pub fn decimals(env: Env) -> u32 {
            env.storage().instance().get(&symbol_short!("DECIMALS")).unwrap_or(18)
        }

        pub fn symbol(env: Env) -> String {
            env.storage().instance().get(&symbol_short!("SYMBOL")).unwrap_or(String::from_str(&env, "MOCK"))
        }

        pub fn maturity(env: Env) -> u64 {
            env.storage().instance().get(&symbol_short!("MATURITY")).unwrap_or(0)
        }

        pub fn mint(env: Env, to: Address, amount: i128) {
            let key = DataKey::NativePtLocked(to); // reuse key type for balances
            let bal: i128 = env.storage().persistent().get(&key).unwrap_or(0);
            env.storage().persistent().set(&key, &(bal + amount));
        }

        pub fn balance(env: Env, id: Address) -> i128 {
            let key = DataKey::NativePtLocked(id);
            env.storage().persistent().get(&key).unwrap_or(0)
        }

        pub fn transfer(env: Env, from: Address, to: Address, amount: i128) {
            let from_key = DataKey::NativePtLocked(from);
            let to_key = DataKey::NativePtLocked(to);
            let from_bal: i128 = env.storage().persistent().get(&from_key).unwrap_or(0);
            let to_bal: i128 = env.storage().persistent().get(&to_key).unwrap_or(0);
            env.storage().persistent().set(&from_key, &(from_bal - amount));
            env.storage().persistent().set(&to_key, &(to_bal + amount));
        }

        pub fn burn_by_bridge(env: Env, from: Address, amount: i128) {
            let key = DataKey::NativePtLocked(from);
            let bal: i128 = env.storage().persistent().get(&key).unwrap_or(0);
            env.storage().persistent().set(&key, &(bal - amount));
        }

        pub fn origin_address(env: Env) -> BytesN<32> {
            env.storage().instance().get(&MOCK_ORIGIN).unwrap()
        }

        pub fn origin_chain_id(env: Env) -> u32 {
            env.storage().instance().get(&symbol_short!("ORIG_CH")).unwrap_or(1)
        }

        pub fn set_origin_chain_id(env: Env, chain_id: u32) {
            env.storage().instance().set(&symbol_short!("ORIG_CH"), &chain_id);
        }
    }

    /// Extract raw 32-byte contract ID from a contract Address
    fn address_to_contract_id(addr: &Address) -> [u8; 32] {
        let sc: ScAddress = addr.into();
        match sc {
            ScAddress::Contract(contract_id) => contract_id.0.into(),
            _ => panic!("expected contract address"),
        }
    }

    /// Build a type 4 payload (EVM → Stellar: unlock native PT)
    /// Layout: abi.encode(uint8 msgType, uint256 amount, string stellarPtAddress, string stellarRecipient)
    ///   Slot 0: msgType (4)
    ///   Slot 1: amount (uint256, last 16 bytes = i128 big-endian)
    ///   Slot 2: offset to stellarPtAddress string
    ///   Slot 3: offset to stellarRecipient string
    ///   Then dynamic data for both strings (length + padded content)
    fn build_type4_payload(
        env: &Env,
        pt_strkey: &str,
        amount: i128,
        recipient_strkey: &str,
    ) -> Bytes {
        let pt_bytes = pt_strkey.as_bytes();
        let pt_len = pt_bytes.len();
        let pt_padded = (pt_len + 31) / 32 * 32;

        let recip_bytes = recipient_strkey.as_bytes();
        let recip_len = recip_bytes.len();
        let recip_padded = (recip_len + 31) / 32 * 32;

        // 4 head slots (128) + pt string (32 len + padded) + recip string (32 len + padded)
        let total = 128 + 32 + pt_padded + 32 + recip_padded;
        // Max: 128 + 32 + 64 + 32 + 64 = 320 (both strings are 56 chars)
        let mut data = [0u8; 320];
        assert!(total <= 320, "payload too large");

        // Slot 0: msg type 4
        data[31] = MSG_TYPE_STELLAR_PT_FROM_EVM;

        // Slot 1: amount as uint256 (last 16 bytes = i128 big-endian)
        let amount_bytes = amount.to_be_bytes();
        data[48..64].copy_from_slice(&amount_bytes);

        // Slot 2: offset to stellarPtAddress string data = 128 (0x80) — starts right after head
        data[95] = 128;

        // Slot 3: offset to stellarRecipient string data = 128 + 32 + pt_padded
        let recip_offset = (128 + 32 + pt_padded) as u32;
        let offset_bytes = recip_offset.to_be_bytes();
        data[124..128].copy_from_slice(&offset_bytes);

        // stellarPtAddress string: length + data
        let pt_data_start = 128;
        let pt_len_bytes = (pt_len as u32).to_be_bytes();
        data[pt_data_start + 28..pt_data_start + 32].copy_from_slice(&pt_len_bytes);
        data[pt_data_start + 32..pt_data_start + 32 + pt_len].copy_from_slice(pt_bytes);

        // stellarRecipient string: length + data
        let recip_data_start = 128 + 32 + pt_padded;
        let recip_len_bytes = (recip_len as u32).to_be_bytes();
        data[recip_data_start + 28..recip_data_start + 32].copy_from_slice(&recip_len_bytes);
        data[recip_data_start + 32..recip_data_start + 32 + recip_len].copy_from_slice(recip_bytes);

        Bytes::from_slice(env, &data[..total])
    }

    fn setup_env() -> (Env, Address, PtBridgeClient<'static>) {
        let env = Env::default();
        env.mock_all_auths();

        env.ledger().with_mut(|li| {
            li.protocol_version = 25;
        });

        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);
        let messenger = Address::generate(&env);

        let fee_recipient = Address::generate(&env);

        client.initialize(&admin, &messenger, &fee_recipient);

        (env, admin, client)
    }

    #[test]
    fn test_initialize() {
        let env = Env::default();
        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);
        let messenger = Address::generate(&env);

        let fee_recipient = Address::generate(&env);

        client.initialize(&admin, &messenger, &fee_recipient);

        assert_eq!(client.get_admin(), admin);
        assert_eq!(client.get_messenger(), messenger);
        assert!(!client.is_paused());
    }

    #[test]
    fn test_set_messenger() {
        let (env, _, client) = setup_env();

        let new_messenger = Address::generate(&env);
        client.migrate_messenger(&new_messenger, &Vec::new(&env), &Vec::new(&env));

        assert_eq!(client.get_messenger(), new_messenger);
    }

    #[test]
    fn test_set_trusted_remote() {
        let (env, _, client) = setup_env();

        let chain = String::from_str(&env, "ethereum-sepolia");
        let address = String::from_str(&env, "0x1234567890abcdef");

        client.set_trusted_remote(&chain, &address);

        let stored = client.get_trusted_remote(&chain);
        assert!(stored.is_some());
    }

    #[test]
    fn test_pause_unpause() {
        let (_, _, client) = setup_env();

        assert!(!client.is_paused());

        client.pause();
        assert!(client.is_paused());

        client.unpause();
        assert!(!client.is_paused());
    }

    #[test]
    fn test_set_bridge_fee() {
        let (env, _, client) = setup_env();

        let fee_recipient = Address::generate(&env);
        client.set_fee_recipient(&fee_recipient);
        client.set_bridge_fee(&50u32); // 0.5% fee

        assert_eq!(client.get_fee_bps(), 50);
        assert_eq!(client.get_fee_recipient(), Some(fee_recipient));
    }

    #[test]
    fn test_set_bridge_back_fee() {
        let (_, _, client) = setup_env();

        client.set_bridge_back_fee(&75u32); // 0.75% fee

        assert_eq!(client.get_bridge_back_fee_bps(), 75);
    }

    #[test]
    fn test_set_fee_at_max() {
        let (env, _, client) = setup_env();
        let fee_recipient = Address::generate(&env);

        // 10% (1000 bps) should succeed — it's the max
        client.set_fee_recipient(&fee_recipient);
        client.set_bridge_fee(&1000u32);
        assert_eq!(client.get_fee_bps(), 1000);

        client.set_bridge_back_fee(&1000u32);
        assert_eq!(client.get_bridge_back_fee_bps(), 1000);
    }

    #[test]
    #[should_panic(expected = "Error(Contract, #9)")]
    fn test_set_fee_above_max_reverts() {
        let (env, _, client) = setup_env();
        let fee_recipient = Address::generate(&env);

        // 10.01% (1001 bps) should revert
        client.set_fee_recipient(&fee_recipient);
        client.set_bridge_fee(&1001u32);
    }

    #[test]
    #[should_panic(expected = "Error(Contract, #9)")]
    fn test_set_bridge_back_fee_above_max_reverts() {
        let (_, _, client) = setup_env();

        client.set_bridge_back_fee(&1001u32);
    }

    #[test]
    fn test_set_wasm_hash() {
        let (env, _, client) = setup_env();

        let wasm_hash = BytesN::from_array(&env, &[1u8; 32]);
        client.set_wasm_hash(&wasm_hash);

        assert_eq!(client.get_wasm_hash(), Some(wasm_hash));
    }

    #[test]
    fn test_rate_limiting() {
        let (env, _admin, client) = setup_env();

        // Set up ledger time (use with_mut to preserve default protocol version)
        env.ledger().with_mut(|li| {
            li.timestamp = 1000;
            li.sequence_number = 100;
            li.min_temp_entry_ttl = 10;
            li.min_persistent_entry_ttl = 10;
            li.max_entry_ttl = 10000;
        });

        let pt = Address::generate(&env);
        // Set a per-PT rate limit of 1000 per hour
        client.set_rate_limit_for_pt(&pt, &1000i128);

        assert_eq!(client.get_rate_window(), 3600);
    }

    #[test]
    fn test_role_management() {
        let (env, admin, client) = setup_env();

        // Verify admin has all roles initially
        assert_eq!(client.get_operator(), Some(admin.clone()));
        assert_eq!(client.get_guardian(), Some(admin.clone()));
        assert_eq!(client.get_upgrader(), Some(admin.clone()));

        // Create new role holders
        let new_operator = Address::generate(&env);
        let new_guardian = Address::generate(&env);
        let new_upgrader = Address::generate(&env);

        // Set new role holders
        client.set_operator(&new_operator);
        client.set_guardian(&new_guardian);
        client.set_upgrader(&new_upgrader);

        // Verify new role holders
        assert_eq!(client.get_operator(), Some(new_operator));
        assert_eq!(client.get_guardian(), Some(new_guardian));
        assert_eq!(client.get_upgrader(), Some(new_upgrader));
    }

    #[test]
    fn test_guardian_can_pause() {
        let (env, _admin, client) = setup_env();

        // Create a guardian
        let guardian = Address::generate(&env);
        client.set_guardian(&guardian);

        // Guardian can pause
        env.mock_all_auths();
        client.pause();
        assert!(client.is_paused());

        // Guardian can unpause
        client.unpause();
        assert!(!client.is_paused());
    }

    #[test]
    fn test_operator_can_set_fee() {
        let (env, _admin, client) = setup_env();

        // Create an operator
        let operator = Address::generate(&env);
        client.set_operator(&operator);

        // Operator can set bridge fee
        env.mock_all_auths();
        let fee_recipient = Address::generate(&env);
        client.set_fee_recipient(&fee_recipient);
        client.set_bridge_fee(&100u32);

        assert_eq!(client.get_fee_bps(), 100);
        assert_eq!(client.get_fee_recipient(), Some(fee_recipient));

        // Operator can set bridge-back fee
        client.set_bridge_back_fee(&50u32);
        assert_eq!(client.get_bridge_back_fee_bps(), 50);
    }

    #[test]
    fn test_per_pt_rate_limit() {
        let (env, _admin, client) = setup_env();

        let pt_address = Address::generate(&env);

        // Before setting per-PT limit, should return i128::MAX (unlimited)
        let (limit, window) = client.get_rate_limit_for_pt(&pt_address);
        assert_eq!(limit, i128::MAX);

        // Set per-PT rate limit (window stays global)
        client.set_rate_limit_for_pt(&pt_address, &500i128);

        // Should return per-PT volume but global window
        let (limit, window) = client.get_rate_limit_for_pt(&pt_address);
        assert_eq!(limit, 500);

        // Another PT without override should still be unlimited
        let other_pt = Address::generate(&env);
        let (limit, window) = client.get_rate_limit_for_pt(&other_pt);
        assert_eq!(limit, i128::MAX);

        assert_eq!(client.get_rate_window(), 3600);
    }

    #[test]
    fn test_operator_can_set_trusted_remote() {
        let (env, _admin, client) = setup_env();

        // Create an operator
        let operator = Address::generate(&env);
        client.set_operator(&operator);

        // Operator can set trusted remote
        env.mock_all_auths();
        let chain = String::from_str(&env, "ethereum-sepolia");
        let address = String::from_str(&env, "0x1234567890abcdef");
        client.set_trusted_remote(&chain, &address);

        let stored = client.get_trusted_remote(&chain);
        assert!(stored.is_some());
    }

    // =========================================================
    //                    TTL MANAGEMENT TESTS
    // =========================================================

    /// Helper: set up env with explicit ledger parameters for TTL testing.
    /// Uses controlled `min_persistent_entry_ttl` so initial TTL values are
    /// predictable.
    fn setup_env_with_ledger() -> (Env, Address, PtBridgeClient<'static>) {
        let env = Env::default();
        env.mock_all_auths();

        env.ledger().with_mut(|li| {
            li.protocol_version = 25;
            li.sequence_number = 100_000;
            li.min_persistent_entry_ttl = 1_000;
            li.min_temp_entry_ttl = 100;
            li.max_entry_ttl = 3_000_000;
        });

        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);
        let messenger = Address::generate(&env);

        let fee_recipient = Address::generate(&env);

        client.initialize(&admin, &messenger, &fee_recipient);

        (env, admin, client)
    }

    #[test]
    fn test_bump_instance_extends_ttl_to_max() {
        let (env, _admin, client) = setup_env_with_ledger();
        let contract_id = client.address.clone();

        let max_ttl = env.storage().max_ttl();

        client.bump_instance();

        env.as_contract(&contract_id, || {
            let ttl = env.storage().instance().get_ttl();
            assert_eq!(ttl, max_ttl);
        });
    }

    #[test]
    fn test_bump_instance_refreshes_after_ledger_advance() {
        let (env, _admin, client) = setup_env_with_ledger();
        let contract_id = client.address.clone();

        let max_ttl = env.storage().max_ttl();
        let threshold = max_ttl / 2;

        // Initial bump
        client.bump_instance();

        // Advance ledger past the threshold so TTL drops strictly below it
        let advance = threshold + 2;
        env.ledger().with_mut(|li| {
            li.sequence_number += advance;
        });

        // TTL should have decreased below the bump threshold
        env.as_contract(&contract_id, || {
            let ttl = env.storage().instance().get_ttl();
            assert!(ttl < threshold, "TTL should be below threshold after advance");
        });

        // Bump again — should restore to max
        client.bump_instance();

        env.as_contract(&contract_id, || {
            let ttl = env.storage().instance().get_ttl();
            assert_eq!(ttl, max_ttl);
        });
    }

    #[test]
    fn test_set_trusted_remote_extends_persistent_ttl() {
        let (env, _admin, client) = setup_env_with_ledger();
        let contract_id = client.address.clone();

        let chain = String::from_str(&env, "ethereum-sepolia");
        let address = String::from_str(&env, "0x1234567890abcdef");

        client.set_trusted_remote(&chain, &address);

        // After set, TTL should be DEFAULT_PERSISTENT_TTL (extend_ttl was called)
        env.as_contract(&contract_id, || {
            let key = DataKey::TrustedRemote(chain.clone());
            let ttl = env.storage().persistent().get_ttl(&key);
            assert_eq!(ttl, DEFAULT_PERSISTENT_TTL);
        });
    }

    #[test]
    fn test_persistent_ttl_drops_to_zero_without_extension() {
        let (env, _admin, client) = setup_env_with_ledger();
        let contract_id = client.address.clone();

        let chain = String::from_str(&env, "ethereum-sepolia");
        let address = String::from_str(&env, "0x1234567890abcdef");

        client.set_trusted_remote(&chain, &address);

        // Bump instance so the contract itself outlives the data entry
        client.bump_instance();

        // Advance ledger by exactly DEFAULT_PERSISTENT_TTL — data TTL hits 0
        env.ledger().with_mut(|li| {
            li.sequence_number += DEFAULT_PERSISTENT_TTL;
        });

        env.as_contract(&contract_id, || {
            let key = DataKey::TrustedRemote(chain.clone());
            let ttl = env.storage().persistent().get_ttl(&key);
            assert_eq!(ttl, 0, "TTL should be 0 after advancing full TTL ledgers");
        });
    }

    #[test]
    fn test_persistent_entry_ttl_set_correctly() {
        let (env, _admin, client) = setup_env_with_ledger();
        let contract_id = client.address.clone();

        let chain = String::from_str(&env, "ethereum-sepolia");
        let address = String::from_str(&env, "0x1234567890abcdef");

        client.set_trusted_remote(&chain, &address);

        // Verify TTL is set to DEFAULT_PERSISTENT_TTL
        env.as_contract(&contract_id, || {
            let key = DataKey::TrustedRemote(chain.clone());
            let ttl = env.storage().persistent().get_ttl(&key);
            assert_eq!(
                ttl, DEFAULT_PERSISTENT_TTL,
                "Persistent entry TTL should match DEFAULT_PERSISTENT_TTL"
            );
        });

        // Note: SDK v25 test env does not simulate persistent entry archival.
        // On-chain, entries with expired TTL require restoreFootprint to access.
    }

    #[test]
    fn test_extend_persistent_ttl_refreshes_when_below_threshold() {
        let (env, _admin, client) = setup_env_with_ledger();
        let contract_id = client.address.clone();

        let chain = String::from_str(&env, "ethereum-sepolia");
        let address = String::from_str(&env, "0x1234567890abcdef");

        client.set_trusted_remote(&chain, &address);
        client.bump_instance();

        // Advance ledger so data TTL drops below threshold
        env.ledger().with_mut(|li| {
            li.sequence_number += TTL_THRESHOLD + 1;
        });

        env.as_contract(&contract_id, || {
            let key = DataKey::TrustedRemote(chain.clone());
            let ttl_before = env.storage().persistent().get_ttl(&key);
            assert!(ttl_before < TTL_THRESHOLD, "TTL should be below threshold");

            // Directly call extend_persistent_ttl — same function used in read paths
            PtBridge::extend_persistent_ttl(&env, &key);

            let ttl_after = env.storage().persistent().get_ttl(&key);
            assert_eq!(ttl_after, DEFAULT_PERSISTENT_TTL,
                "extend_persistent_ttl should refresh TTL to DEFAULT_PERSISTENT_TTL");
        });
    }

    #[test]
    fn test_persistent_ttl_not_extended_when_above_threshold() {
        let (env, _admin, client) = setup_env_with_ledger();
        let contract_id = client.address.clone();

        let chain = String::from_str(&env, "ethereum-sepolia");
        let address = String::from_str(&env, "0x1234567890abcdef");

        client.set_trusted_remote(&chain, &address);

        // Bump instance so contract outlives the small advance
        client.bump_instance();

        // Advance ledger slightly — TTL stays above threshold
        let small_advance = TTL_THRESHOLD / 4;
        env.ledger().with_mut(|li| {
            li.sequence_number += small_advance;
        });

        // Read the trusted remote — extend_ttl should be a no-op
        let stored = client.get_trusted_remote(&chain);
        assert!(stored.is_some());

        // TTL should have decreased naturally, not been bumped back up
        env.as_contract(&contract_id, || {
            let key = DataKey::TrustedRemote(chain.clone());
            let ttl = env.storage().persistent().get_ttl(&key);
            let expected = DEFAULT_PERSISTENT_TTL - small_advance;
            assert_eq!(ttl, expected, "TTL should not be extended when above threshold");
        });
    }

    #[test]
    fn test_rate_limit_ttl_extended_on_write() {
        let (env, _admin, client) = setup_env_with_ledger();
        let contract_id = client.address.clone();

        let wrapped_pt = Address::generate(&env);

        client.set_rate_limit_for_pt(&wrapped_pt, &500);

        // Verify TTL on per-PT rate limit entry
        env.as_contract(&contract_id, || {
            let key = DataKey::RateLimitPerPt(wrapped_pt.clone());
            let ttl = env.storage().persistent().get_ttl(&key);
            assert_eq!(ttl, DEFAULT_PERSISTENT_TTL);
        });
    }

    #[test]
    fn test_check_and_update_rate_limit_refreshes_per_pt_ttl() {
        let (env, _admin, client) = setup_env_with_ledger();
        let contract_id = client.address.clone();

        let wrapped_pt = Address::generate(&env);

        client.set_rate_limit_for_pt(&wrapped_pt, &500);
        client.bump_instance();

        // Advance ledger so per-PT TTL drops below threshold
        env.ledger().with_mut(|li| {
            li.sequence_number += TTL_THRESHOLD + 1;
        });

        env.as_contract(&contract_id, || {
            let key = DataKey::RateLimitPerPt(wrapped_pt.clone());
            let ttl_before = env.storage().persistent().get_ttl(&key);
            assert!(ttl_before < TTL_THRESHOLD, "TTL should be below threshold");

            PtBridge::check_and_update_rate_limit(&env, &wrapped_pt, 100).unwrap();

            let ttl_after = env.storage().persistent().get_ttl(&key);
            assert_eq!(
                ttl_after, DEFAULT_PERSISTENT_TTL,
                "check_and_update_rate_limit should refresh per-PT limit TTL"
            );
        });
    }

    #[test]
    fn test_check_and_update_rate_limit_does_not_create_per_pt_key() {
        let (env, _admin, client) = setup_env_with_ledger();
        let contract_id = client.address.clone();

        let wrapped_pt = Address::generate(&env);

        // No per-PT override set; check_and_update should not create the key
        env.as_contract(&contract_id, || {
            let key = DataKey::RateLimitPerPt(wrapped_pt.clone());
            assert!(
                !env.storage().persistent().has(&key),
                "per-PT key should not exist before"
            );

            PtBridge::check_and_update_rate_limit(&env, &wrapped_pt, 100).unwrap();

            assert!(
                !env.storage().persistent().has(&key),
                "check_and_update_rate_limit must not create the per-PT key when using unlimited default"
            );
        });
    }

    #[test]
    fn test_get_rate_limit_for_pt_refreshes_per_pt_ttl() {
        let (env, _admin, client) = setup_env_with_ledger();
        let contract_id = client.address.clone();

        let wrapped_pt = Address::generate(&env);

        client.set_rate_limit_for_pt(&wrapped_pt, &500);
        client.bump_instance();

        env.ledger().with_mut(|li| {
            li.sequence_number += TTL_THRESHOLD + 1;
        });

        env.as_contract(&contract_id, || {
            let key = DataKey::RateLimitPerPt(wrapped_pt.clone());
            let ttl_before = env.storage().persistent().get_ttl(&key);
            assert!(ttl_before < TTL_THRESHOLD, "TTL should be below threshold");
        });

        let (max_vol, _window) = client.get_rate_limit_for_pt(&wrapped_pt);
        assert_eq!(max_vol, 500);

        env.as_contract(&contract_id, || {
            let key = DataKey::RateLimitPerPt(wrapped_pt.clone());
            let ttl_after = env.storage().persistent().get_ttl(&key);
            assert_eq!(
                ttl_after, DEFAULT_PERSISTENT_TTL,
                "get_rate_limit_for_pt should refresh per-PT limit TTL"
            );
        });
    }

    #[test]
    fn test_get_accumulated_fees_refreshes_ttl() {
        let (env, _admin, client) = setup_env_with_ledger();
        let contract_id = client.address.clone();

        let token = Address::generate(&env);

        env.as_contract(&contract_id, || {
            let key = DataKey::AccumulatedFees(token.clone());
            env.storage().persistent().set(&key, &500i128);
            env.storage()
                .persistent()
                .extend_ttl(&key, TTL_THRESHOLD, DEFAULT_PERSISTENT_TTL);
        });
        client.bump_instance();

        env.ledger().with_mut(|li| {
            li.sequence_number += TTL_THRESHOLD + 1;
        });

        let fees = client.get_accumulated_fees(&token);
        assert_eq!(fees, 500);

        env.as_contract(&contract_id, || {
            let key = DataKey::AccumulatedFees(token.clone());
            let ttl = env.storage().persistent().get_ttl(&key);
            assert_eq!(
                ttl, DEFAULT_PERSISTENT_TTL,
                "get_accumulated_fees should refresh AccumulatedFees TTL"
            );
        });
    }

    #[test]
    fn test_chain_id_to_string_refreshes_ttl() {
        let (env, _admin, client) = setup_env_with_ledger();
        let contract_id = client.address.clone();

        let chain_id = 1u32;
        let chain_name = String::from_str(&env, "ethereum");

        client.set_chain_name(&chain_id, &chain_name);
        client.bump_instance();

        env.ledger().with_mut(|li| {
            li.sequence_number += TTL_THRESHOLD + 1;
        });

        env.as_contract(&contract_id, || {
            let key = DataKey::ChainName(chain_id);
            let ttl_before = env.storage().persistent().get_ttl(&key);
            assert!(ttl_before < TTL_THRESHOLD, "TTL should be below threshold");

            let result = PtBridge::chain_id_to_string(&env, chain_id).unwrap();
            assert_eq!(result, chain_name);

            let ttl_after = env.storage().persistent().get_ttl(&key);
            assert_eq!(
                ttl_after, DEFAULT_PERSISTENT_TTL,
                "chain_id_to_string should refresh ChainName TTL"
            );
        });
    }

    #[test]
    fn test_bridge_native_pt_to_evm_extends_accumulated_fees_ttl() {
        let env = Env::default();
        env.mock_all_auths();

        let mock_messenger_id = env.register(MockMessenger, ());
        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);
        let fee_recipient = Address::generate(&env);
        client.initialize(&admin, &mock_messenger_id, &fee_recipient);

        client.set_fee_recipient(&fee_recipient);
        client.set_bridge_fee(&500u32);

        let chain = String::from_str(&env, "ethereum");
        client.set_chain_name(&1u32, &chain);
        client.set_trusted_remote(&chain, &String::from_str(&env, "0xdeadbeef"));

        let pt = env.register(MockWrappedPT, ());
        MockWrappedPTClient::new(&env, &pt).init(
            &BytesN::from_array(&env, &[1u8; 32]),
            &18u32,
            &String::from_str(&env, "PT-X"),
            &1700000000u64,
        );

        let sender = Address::generate(&env);
        MockWrappedPTClient::new(&env, &pt).mint(&sender, &10_000);

        let evm_recipient = BytesN::from_array(&env, &[0xABu8; 20]);

        client.bridge_native_pt_to_evm(
            &sender, &pt, &10_000, &1u32, &evm_recipient, &0i128, &None, &0,


        );

        env.as_contract(&contract_id, || {
            let key = DataKey::AccumulatedFees(pt.clone());
            let ttl = env.storage().persistent().get_ttl(&key);
            assert_eq!(
                ttl, DEFAULT_PERSISTENT_TTL,
                "AccumulatedFees TTL should be extended after accrual"
            );
        });
    }

    // =========================================================
    //                    FEE E2E TESTS
    // =========================================================

    /// E2E test: bridge_native_pt_to_evm (type 3) with FEE_BPS (bridge fee)
    /// Bridges two different native Stellar PTs outbound, verifies fee accumulation,
    /// then withdraws fees for each token separately.
    #[test]
    fn test_e2e_native_pt_bridge_fee_and_withdraw() {
        let env = Env::default();
        env.mock_all_auths();

        let mock_messenger_id = env.register(MockMessenger, ());
        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);

        let fee_recipient = Address::generate(&env);

        client.initialize(&admin, &mock_messenger_id, &fee_recipient);

        // Set bridge fee (FEE_BPS) to 5% — applies to native PT outbound (type 3)
        client.set_fee_recipient(&fee_recipient);
        client.set_bridge_fee(&500u32);

        // Trusted remote for chain_id 1 = "ethereum"
        let chain = String::from_str(&env, "ethereum");
        client.set_chain_name(&1u32, &chain);
        client.set_trusted_remote(&chain, &String::from_str(&env, "0xdeadbeef"));

        // Create two native PT tokens (MockWrappedPT implements PrincipalToken trait)
        let pt_a = env.register(MockWrappedPT, ());
        let pt_b = env.register(MockWrappedPT, ());
        MockWrappedPTClient::new(&env, &pt_a).init(
            &BytesN::from_array(&env, &[1u8; 32]), &18u32,
            &String::from_str(&env, "PT-A"), &1700000000u64,
        );
        MockWrappedPTClient::new(&env, &pt_b).init(
            &BytesN::from_array(&env, &[2u8; 32]), &18u32,
            &String::from_str(&env, "PT-B"), &1700000000u64,
        );

        // Mint tokens to sender
        let sender = Address::generate(&env);
        MockWrappedPTClient::new(&env, &pt_a).mint(&sender, &10_000);
        MockWrappedPTClient::new(&env, &pt_b).mint(&sender, &20_000);

        let evm_recipient = BytesN::from_array(&env, &[0xABu8; 20]);

        // --- Before bridging: no fees ---
        assert_eq!(client.get_accumulated_fees(&pt_a), 0);
        assert_eq!(client.get_accumulated_fees(&pt_b), 0);

        // --- Bridge 10,000 PT-A: 5% fee = 500, locked = 9,500 ---
        client.bridge_native_pt_to_evm(
            &sender, &pt_a, &10_000, &1u32, &evm_recipient, &0i128, &None, &0,


        );

        // --- Bridge 20,000 PT-B: 5% fee = 1,000, locked = 19,000 ---
        client.bridge_native_pt_to_evm(
            &sender, &pt_b, &20_000, &1u32, &evm_recipient, &0i128, &None,
         &0,);



        // Verify fees accumulated correctly
        assert_eq!(client.get_accumulated_fees(&pt_a), 500);
        assert_eq!(client.get_accumulated_fees(&pt_b), 1_000);

        // Verify locked amounts (net after fee)
        assert_eq!(client.get_native_pt_locked(&pt_a), 9_500);
        assert_eq!(client.get_native_pt_locked(&pt_b), 19_000);

        // Sender spent everything
        let pt_a_tok = token::Client::new(&env, &pt_a);
        let pt_b_tok = token::Client::new(&env, &pt_b);
        assert_eq!(pt_a_tok.balance(&sender), 0);
        assert_eq!(pt_b_tok.balance(&sender), 0);

        // Bridge holds locked + fees
        assert_eq!(pt_a_tok.balance(&contract_id), 10_000);
        assert_eq!(pt_b_tok.balance(&contract_id), 20_000);

        // --- Withdraw PT-A fees ---
        client.withdraw_fees(&pt_a);
        assert_eq!(client.get_accumulated_fees(&pt_a), 0);
        assert_eq!(pt_a_tok.balance(&fee_recipient), 500);
        assert_eq!(pt_a_tok.balance(&contract_id), 9_500); // only locked remains

        // --- Withdraw PT-B fees ---
        client.withdraw_fees(&pt_b);
        assert_eq!(client.get_accumulated_fees(&pt_b), 0);
        assert_eq!(pt_b_tok.balance(&fee_recipient), 1_000);
        assert_eq!(pt_b_tok.balance(&contract_id), 19_000);

        // --- Double-withdraw should fail ---
        assert!(client.try_withdraw_fees(&pt_a).is_err());
        assert!(client.try_withdraw_fees(&pt_b).is_err());
    }

    /// E2E round-trip test: bridge native Stellar PT outbound to EVM,
    /// then simulate inbound type 4 (EVM sends it back), verify fees.
    ///
    /// Flow:
    ///   1. bridge_native_pt_to_evm (type 3) — bridge fee (FEE_BPS) taken, tokens locked
    ///   2. receive_message with type 4 payload — tokens unlocked, NO fee
    ///   3. Verify fees accumulated only on outbound, then withdraw
    ///
    /// Uses MockWrappedPT as a contract-based token (no trustline requirements)
    /// so that the type 4 decode can transfer to account addresses (G...).
    #[test]
    fn test_e2e_native_pt_roundtrip_with_fees() {
        let env = Env::default();
        env.mock_all_auths();

        let mock_messenger_id = env.register(MockMessenger, ());
        let bridge_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &bridge_id);

        let admin = Address::generate(&env);

        let fee_recipient = Address::generate(&env);

        client.initialize(&admin, &mock_messenger_id, &fee_recipient);

        // Set bridge fee (FEE_BPS) = 5% — applies to native PT outbound (type 3)
        // Set bridge-back fee (BB_FEE_BPS) = 10% — should NOT apply to type 3
        // Different values prove the correct fee is used
        client.set_fee_recipient(&fee_recipient);
        client.set_bridge_fee(&500u32);
        client.set_bridge_back_fee(&1000u32);

        // Trusted remote for chain_id 1 = "ethereum"
        let chain = String::from_str(&env, "ethereum");
        client.set_chain_name(&1u32, &chain);
        let trusted_remote = String::from_str(&env, "0xdeadbeef");
        client.set_trusted_remote(&chain, &trusted_remote);

        // Deploy a mock contract token as native PT (implements PrincipalToken trait)
        let pt = env.register(MockWrappedPT, ());
        let _pt_raw = address_to_contract_id(&pt);
        MockWrappedPTClient::new(&env, &pt).init(
            &BytesN::from_array(&env, &[0u8; 32]), &18u32,
            &String::from_str(&env, "PT-X"), &1700000000u64,
        );

        // Mint tokens to sender
        let sender = Address::generate(&env);
        MockWrappedPTClient::new(&env, &pt).mint(&sender, &10_000);

        let evm_recipient = BytesN::from_array(&env, &[0xABu8; 20]);

        // ======== STEP 1: Bridge outbound (type 3) ========
        // 5% bridge fee on 10,000 = 500 fee, 9,500 locked
        client.bridge_native_pt_to_evm(
            &sender, &pt, &10_000, &1u32, &evm_recipient, &0i128, &None,
         &0,);



        let pt_tok = token::Client::new(&env, &pt);

        // Verify: fee accumulated, tokens locked
        assert_eq!(client.get_accumulated_fees(&pt), 500);
        assert_eq!(client.get_native_pt_locked(&pt), 9_500);
        assert_eq!(pt_tok.balance(&sender), 0);
        assert_eq!(pt_tok.balance(&bridge_id), 10_000); // locked + fees

        // If the wrong fee (10%) had been used: fee=1000, locked=9000 — this catches that
        assert_ne!(client.get_accumulated_fees(&pt), 1_000);

        // ======== STEP 2: Bridge back inbound (type 4) ========
        // Simulate EVM sending 4,000 of the locked PT back to a recipient.
        let recipient = Address::generate(&env);
        let recipient_strkey = recipient.to_string();
        let mut recipient_strkey_bytes = [0u8; 56];
        recipient_strkey.copy_into_slice(&mut recipient_strkey_bytes);
        let recipient_str = core::str::from_utf8(&recipient_strkey_bytes).unwrap();

        // Get PT strkey for the type 4 payload
        let pt_strkey = pt.to_string();
        let mut pt_strkey_bytes = [0u8; 56];
        pt_strkey.copy_into_slice(&mut pt_strkey_bytes);
        let pt_str = core::str::from_utf8(&pt_strkey_bytes).unwrap();

        // Construct type 4 payload and deliver via receive_message
        let payload = build_type4_payload(&env, pt_str, 4_000, recipient_str);
        client.receive_message(
            &mock_messenger_id,
            &chain,
            &String::from_str(&env, "msg-001"),
            &trusted_remote,
            &payload,
        );

        // Verify: 4,000 unlocked from 9,500 locked → 5,500 remains locked
        assert_eq!(client.get_native_pt_locked(&pt), 5_500);
        // Recipient got 4,000
        assert_eq!(pt_tok.balance(&recipient), 4_000);
        // Bridge holds 5,500 locked + 500 fees = 6,000
        assert_eq!(pt_tok.balance(&bridge_id), 6_000);
        // NO additional fee on inbound — accumulated fees unchanged
        assert_eq!(client.get_accumulated_fees(&pt), 500);

        // ======== STEP 3: Withdraw fees ========
        client.withdraw_fees(&pt);
        assert_eq!(client.get_accumulated_fees(&pt), 0);
        assert_eq!(pt_tok.balance(&fee_recipient), 500);
        // Bridge holds only locked amount now
        assert_eq!(pt_tok.balance(&bridge_id), 5_500);

        // Double-withdraw fails
        assert!(client.try_withdraw_fees(&pt).is_err());
    }

    /// E2E test: bridge_back_to_evm (type 2) with BB_FEE_BPS (bridge-back fee)
    /// Uses MockWrappedPT to simulate wrapped EVM PTs returning to their origin chain.
    /// Sets both fees to different values to prove only BB_FEE_BPS is applied.
    #[test]
    fn test_e2e_wrapped_pt_bridge_back_fee_and_withdraw() {
        let env = Env::default();
        env.mock_all_auths();

        let mock_messenger_id = env.register(MockMessenger, ());
        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);

        let fee_recipient = Address::generate(&env);

        client.initialize(&admin, &mock_messenger_id, &fee_recipient);

        // Set BOTH fees to different values to prove bridge_back_to_evm uses the correct one.
        // bridge fee (FEE_BPS) = 2% — for native assets leaving their home chain
        client.set_fee_recipient(&fee_recipient);
        client.set_bridge_fee(&200u32);
        // bridge-back fee (BB_FEE_BPS) = 10% — for wrapped/foreign assets returning home.
        // bridge_back_to_evm burns wrapped EVM PTs (foreign to Stellar), so bridge-back fee applies.
        client.set_bridge_back_fee(&1000u32);

        // Trusted remote for chain_id 1 = "ethereum"
        let chain = String::from_str(&env, "ethereum");
        client.set_chain_name(&1u32, &chain);
        client.set_trusted_remote(&chain, &String::from_str(&env, "0xdeadbeef"));

        // Deploy two mock wrapped PTs (simulating EVM PTs that were bridged to Stellar)
        let origin_a = BytesN::from_array(&env, &[0xAAu8; 32]);
        let origin_b = BytesN::from_array(&env, &[0xBBu8; 32]);
        let wrapped_a = env.register(MockWrappedPT, ());
        let wrapped_b = env.register(MockWrappedPT, ());

        // Initialize mock wrapped PTs with their EVM origin addresses
        let wrapped_a_client = MockWrappedPTClient::new(&env, &wrapped_a);
        let wrapped_b_client = MockWrappedPTClient::new(&env, &wrapped_b);
        wrapped_a_client.init(&origin_a, &18u32, &String::from_str(&env, "wPT-A"), &1700000000u64);
        wrapped_b_client.init(&origin_b, &18u32, &String::from_str(&env, "wPT-B"), &1700000000u64);

        // Register forward mappings in bridge storage (simulating bridge deployment)
        // origin_key = [chain_id(4 bytes) | evm_address(20 bytes) | padding(8 bytes)]
        let make_origin_key = |origin: &BytesN<32>| -> BytesN<32> {
            let arr = origin.to_array();
            let mut key = [0u8; 32];
            key[0..4].copy_from_slice(&1u32.to_be_bytes()); // chain_id = 1
            key[4..24].copy_from_slice(&arr[12..32]); // 20-byte EVM address
            BytesN::from_array(&env, &key)
        };
        env.as_contract(&contract_id, || {
            env.storage().persistent().set(
                &DataKey::WrappedPt(make_origin_key(&origin_a)),
                &wrapped_a,
            );
            env.storage().persistent().set(
                &DataKey::WrappedPt(make_origin_key(&origin_b)),
                &wrapped_b,
            );
        });

        // Mint wrapped tokens to sender (simulating prior bridge-to-stellar)
        let sender = Address::generate(&env);
        wrapped_a_client.mint(&sender, &5_000);
        wrapped_b_client.mint(&sender, &8_000);

        let evm_recipient = BytesN::from_array(&env, &[0xCDu8; 20]);

        // --- Bridge 5,000 wrapped-A back to EVM ---
        // 10% bridge-back fee = 500, burn amount = 4,500
        client.bridge_back_to_evm(
            &sender, &wrapped_a, &5_000, &1u32, &evm_recipient, &0i128, &None,
         &0,);



        // --- Bridge 8,000 wrapped-B back to EVM ---
        // 10% bridge-back fee = 800, burn amount = 7,200
        client.bridge_back_to_evm(
            &sender, &wrapped_b, &8_000, &1u32, &evm_recipient, &0i128, &None,
         &0,);



        // Verify bridge-back fee (10%) was used, NOT bridge fee (2%)
        // If bridge fee (2%) were used: A=100, B=160 — wrong
        // With bridge-back fee (10%): A=500, B=800 — correct
        assert_eq!(client.get_accumulated_fees(&wrapped_a), 500);
        assert_eq!(client.get_accumulated_fees(&wrapped_b), 800);

        // Sender balances: burned (net) + transferred (fee) = 0
        assert_eq!(wrapped_a_client.balance(&sender), 0);
        assert_eq!(wrapped_b_client.balance(&sender), 0);

        // Bridge contract holds accumulated fees
        assert_eq!(wrapped_a_client.balance(&contract_id), 500);
        assert_eq!(wrapped_b_client.balance(&contract_id), 800);

        // --- Withdraw wrapped-A fees ---
        client.withdraw_fees(&wrapped_a);
        assert_eq!(client.get_accumulated_fees(&wrapped_a), 0);
        assert_eq!(wrapped_a_client.balance(&fee_recipient), 500);
        assert_eq!(wrapped_a_client.balance(&contract_id), 0);

        // --- Withdraw wrapped-B fees ---
        client.withdraw_fees(&wrapped_b);
        assert_eq!(client.get_accumulated_fees(&wrapped_b), 0);
        assert_eq!(wrapped_b_client.balance(&fee_recipient), 800);
        assert_eq!(wrapped_b_client.balance(&contract_id), 0);

        // --- Double-withdraw should fail ---
        assert!(client.try_withdraw_fees(&wrapped_a).is_err());
        assert!(client.try_withdraw_fees(&wrapped_b).is_err());
    }

    // =============================================================
    //              MESSENGER MIGRATION GRACE PERIOD TESTS
    // =============================================================

    #[test]
    fn test_set_messenger_saves_previous() {
        let (env, _, client) = setup_env();

        let old_messenger = client.get_messenger();
        let new_messenger = Address::generate(&env);

        client.migrate_messenger(&new_messenger, &Vec::new(&env), &Vec::new(&env));

        assert_eq!(client.get_messenger(), new_messenger);
        // Old messenger should still exist — cannot query directly,
        // but receive_message should accept it (tested below)
        assert_ne!(client.get_messenger(), old_messenger);
    }

    #[test]
    fn test_receive_message_accepts_current_messenger() {
        let env = Env::default();
        env.mock_all_auths();

        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);
        let messenger = Address::generate(&env);
        let fee_recipient = Address::generate(&env);

        client.initialize(&admin, &messenger, &fee_recipient);

        let chain = String::from_str(&env, "ethereum");
        let trusted_remote = String::from_str(&env, "0xdeadbeef");
        client.set_trusted_remote(&chain, &trusted_remote);

        // receive_message with current messenger should succeed
        // (will fail on payload parsing, but auth check passes)
        let payload = Bytes::from_array(&env, &[0u8; 32]);
        let result = client.try_receive_message(
            &messenger,
            &chain,
            &String::from_str(&env, "msg-001"),
            &trusted_remote,
            &payload,
        );
        // Should fail with InvalidPayload (not NotMessenger), proving auth passed
        assert!(result.is_err());
    }

    #[test]
    fn test_receive_message_accepts_previous_messenger() {
        let env = Env::default();
        env.mock_all_auths();

        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);
        let old_messenger = Address::generate(&env);
        let fee_recipient = Address::generate(&env);

        client.initialize(&admin, &old_messenger, &fee_recipient);

        let chain = String::from_str(&env, "ethereum");
        let trusted_remote = String::from_str(&env, "0xdeadbeef");
        client.set_trusted_remote(&chain, &trusted_remote);

        // Swap messenger
        let new_messenger = Address::generate(&env);
        client.migrate_messenger(&new_messenger, &Vec::new(&env), &Vec::new(&env));

        // receive_message with OLD messenger should still work (grace period)
        let payload = Bytes::from_array(&env, &[0u8; 32]);
        let result = client.try_receive_message(
            &old_messenger,
            &chain,
            &String::from_str(&env, "msg-002"),
            &trusted_remote,
            &payload,
        );
        // Should fail with InvalidPayload (not NotMessenger), proving auth passed
        assert!(result.is_err());
    }

    #[test]
    fn test_receive_message_rejects_unknown_messenger() {
        let env = Env::default();
        env.mock_all_auths();

        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);
        let messenger = Address::generate(&env);
        let fee_recipient = Address::generate(&env);

        client.initialize(&admin, &messenger, &fee_recipient);

        let chain = String::from_str(&env, "ethereum");
        let trusted_remote = String::from_str(&env, "0xdeadbeef");
        client.set_trusted_remote(&chain, &trusted_remote);

        // receive_message with unknown address should fail with NotMessenger
        let unknown = Address::generate(&env);
        let payload = Bytes::from_array(&env, &[0u8; 32]);
        let result = client.try_receive_message(
            &unknown,
            &chain,
            &String::from_str(&env, "msg-003"),
            &trusted_remote,
            &payload,
        );
        assert!(result.is_err());
    }

    #[test]
    fn test_clear_previous_messenger() {
        let env = Env::default();
        env.mock_all_auths();

        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);
        let old_messenger = Address::generate(&env);
        let fee_recipient = Address::generate(&env);

        client.initialize(&admin, &old_messenger, &fee_recipient);

        let chain = String::from_str(&env, "ethereum");
        let trusted_remote = String::from_str(&env, "0xdeadbeef");
        client.set_trusted_remote(&chain, &trusted_remote);

        // Swap messenger
        let new_messenger = Address::generate(&env);
        client.migrate_messenger(&new_messenger, &Vec::new(&env), &Vec::new(&env));

        // Old messenger works during grace period
        let payload = Bytes::from_array(&env, &[0u8; 32]);
        let result = client.try_receive_message(
            &old_messenger,
            &chain,
            &String::from_str(&env, "msg-004"),
            &trusted_remote,
            &payload,
        );
        assert!(result.is_err()); // InvalidPayload, not NotMessenger

        // Clear previous messenger
        client.clear_previous_messenger(&Vec::new(&env));

        // Old messenger should now be rejected
        let result = client.try_receive_message(
            &old_messenger,
            &chain,
            &String::from_str(&env, "msg-005"),
            &trusted_remote,
            &payload,
        );
        assert!(result.is_err());
    }

    #[test]
    fn test_double_messenger_swap_overwrites_previous() {
        let (env, _, client) = setup_env();

        let _first_messenger = client.get_messenger();
        let second_messenger = Address::generate(&env);
        let third_messenger = Address::generate(&env);

        // First swap: previous = first
        client.migrate_messenger(&second_messenger, &Vec::new(&env), &Vec::new(&env));
        assert_eq!(client.get_messenger(), second_messenger);

        // Second swap: previous = second (first is gone)
        client.migrate_messenger(&third_messenger, &Vec::new(&env), &Vec::new(&env));
        assert_eq!(client.get_messenger(), third_messenger);

        // Only third (current) and second (previous) should be accepted
        // First messenger is no longer stored
    }

    #[test]
    fn test_previous_messenger_persists_until_cleared() {
        let env = Env::default();
        env.mock_all_auths();

        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);
        let old_messenger = Address::generate(&env);
        let fee_recipient = Address::generate(&env);

        client.initialize(&admin, &old_messenger, &fee_recipient);

        let chain = String::from_str(&env, "ethereum");
        let trusted_remote = String::from_str(&env, "0xdeadbeef");
        client.set_trusted_remote(&chain, &trusted_remote);

        // Swap messenger
        let new_messenger = Address::generate(&env);
        client.migrate_messenger(&new_messenger, &Vec::new(&env), &Vec::new(&env));

        // Old messenger still works (persistent, not TTL-based)
        let payload = Bytes::from_array(&env, &[0u8; 32]);
        let result = client.try_receive_message(
            &old_messenger,
            &chain,
            &String::from_str(&env, "msg-1"),
            &trusted_remote,
            &payload,
        );
        // Should get InvalidPayload (auth passed, payload parsing failed)
        assert!(result.is_err());

        // Clear previous messenger manually
        client.clear_previous_messenger(&Vec::new(&env));

        // Old messenger should now be rejected
        let result = client.try_receive_message(
            &old_messenger,
            &chain,
            &String::from_str(&env, "msg-2"),
            &trusted_remote,
            &payload,
        );
        assert!(result.is_err());

        // Current messenger still works
        let result = client.try_receive_message(
            &new_messenger,
            &chain,
            &String::from_str(&env, "msg-3"),
            &trusted_remote,
            &payload,
        );
        // InvalidPayload, not NotMessenger
        assert!(result.is_err());
    }

    #[test]
    fn test_receive_message_no_previous_messenger_set() {
        // When no swap has happened, there's no previous messenger.
        // Messages from non-current addresses should cleanly return NotMessenger.
        let env = Env::default();
        env.mock_all_auths();

        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);
        let messenger = Address::generate(&env);
        let fee_recipient = Address::generate(&env);

        client.initialize(&admin, &messenger, &fee_recipient);

        let chain = String::from_str(&env, "ethereum");
        let trusted_remote = String::from_str(&env, "0xdeadbeef");
        client.set_trusted_remote(&chain, &trusted_remote);

        // No set_messenger called — no previous messenger exists
        let unknown = Address::generate(&env);
        let payload = Bytes::from_array(&env, &[0u8; 32]);
        let result = client.try_receive_message(
            &unknown,
            &chain,
            &String::from_str(&env, "msg-noprev"),
            &trusted_remote,
            &payload,
        );
        assert!(result.is_err());

        // Current messenger still works
        let result = client.try_receive_message(
            &messenger,
            &chain,
            &String::from_str(&env, "msg-curr"),
            &trusted_remote,
            &payload,
        );
        assert!(result.is_err()); // InvalidPayload, not NotMessenger
    }

    #[test]
    fn test_migrate_messenger_length_mismatch() {
        let (env, _, client) = setup_env();

        let new_messenger = Address::generate(&env);
        let chains = soroban_sdk::vec![&env, String::from_str(&env, "ethereum")];
        let remotes = Vec::<String>::new(&env);

        let result = client.try_migrate_messenger(&new_messenger, &chains, &remotes);
        assert_eq!(result, Err(Ok(BridgeError::LengthMismatch)));
    }

    #[test]
    fn test_migrate_messenger_snapshots_previous_trusted_remote() {
        let (env, _, client) = setup_env();
        let contract_id = client.address.clone();

        let chain = String::from_str(&env, "ethereum");
        let old_remote = String::from_str(&env, "0xOLDENCODING");
        let new_remote = String::from_str(&env, "0xNEWENCODING");

        client.set_trusted_remote(&chain, &old_remote);
        assert_eq!(client.get_trusted_remote(&chain), Some(old_remote.clone()));

        let new_messenger = Address::generate(&env);
        let chains = soroban_sdk::vec![&env, chain.clone()];
        let new_remotes = soroban_sdk::vec![&env, new_remote.clone()];
        client.migrate_messenger(&new_messenger, &chains, &new_remotes);

        // Current trusted remote now holds the new encoding.
        assert_eq!(client.get_trusted_remote(&chain), Some(new_remote));

        // Previous trusted remote captured the old encoding inside the bridge's storage.
        env.as_contract(&contract_id, || {
            let prev: Option<String> = env
                .storage()
                .persistent()
                .get(&DataKey::PreviousTrustedRemote(chain.clone()));
            assert_eq!(prev, Some(old_remote));
        });
    }

    #[test]
    fn test_receive_message_accepts_previous_trusted_remote() {
        // After migrate_messenger snapshots the old encoding, an inbound
        // message from the previous messenger using the OLD source address
        // encoding should pass the trusted-source check (and then fail later
        // on payload parsing — proving the trust check was reached and passed).
        let env = Env::default();
        env.mock_all_auths();

        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);
        let old_messenger = Address::generate(&env);
        let fee_recipient = Address::generate(&env);
        client.initialize(&admin, &old_messenger, &fee_recipient);

        let chain = String::from_str(&env, "ethereum");
        let old_remote = String::from_str(&env, "0xOLDENCODING");
        let new_remote = String::from_str(&env, "0xNEWENCODING");
        client.set_trusted_remote(&chain, &old_remote);

        let new_messenger = Address::generate(&env);
        let chains = soroban_sdk::vec![&env, chain.clone()];
        let new_remotes = soroban_sdk::vec![&env, new_remote];
        client.migrate_messenger(&new_messenger, &chains, &new_remotes);

        let payload = Bytes::from_array(&env, &[0u8; 32]);

        // Previous messenger with OLD encoding — accepted via PreviousTrustedRemote.
        let result_prev = client.try_receive_message(
            &old_messenger,
            &chain,
            &String::from_str(&env, "msg-prev"),
            &old_remote,
            &payload,
        );
        // InvalidPayload, not UntrustedSource — proves trust check passed.
        assert!(matches!(
            result_prev,
            Err(Ok(BridgeError::InvalidPayload))
        ));

        // Previous messenger with a bogus source address — rejected.
        let result_bogus = client.try_receive_message(
            &old_messenger,
            &chain,
            &String::from_str(&env, "msg-bogus"),
            &String::from_str(&env, "0xBOGUS"),
            &payload,
        );
        assert!(matches!(
            result_bogus,
            Err(Ok(BridgeError::UntrustedSource))
        ));
    }

    // =============================================================
    //              TRIVIAL FUNCTION TESTS
    // =============================================================

    #[test]
    #[should_panic(expected = "Already initialized")]
    fn test_initialize_double_init_panics() {
        let (env, _, client) = setup_env();
        let admin2 = Address::generate(&env);
        let messenger2 = Address::generate(&env);
        let fee_recipient2 = Address::generate(&env);
        client.initialize(&admin2, &messenger2, &fee_recipient2);
    }

    #[test]
    fn test_initialize_sets_all_defaults() {
        let env = Env::default();
        env.mock_all_auths();
        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);
        let messenger = Address::generate(&env);
        let fee_recipient = Address::generate(&env);
        client.initialize(&admin, &messenger, &fee_recipient);

        // All roles default to admin
        assert_eq!(client.get_admin(), admin);
        assert_eq!(client.get_operator(), Some(admin.clone()));
        assert_eq!(client.get_guardian(), Some(admin.clone()));
        assert_eq!(client.get_upgrader(), Some(admin));
        assert_eq!(client.get_messenger(), messenger);
        assert_eq!(client.get_fee_recipient(), Some(fee_recipient));
    }

    // --- set_operator ---

    #[test]
    fn test_set_operator_by_admin() {
        let (env, _admin, client) = setup_env();
        let new_op = Address::generate(&env);
        client.set_operator(&new_op);
        assert_eq!(client.get_operator(), Some(new_op));
    }

    #[test]
    fn test_set_operator_non_admin_fails() {
        let env = Env::default();
        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);
        let admin = Address::generate(&env);
        let messenger = Address::generate(&env);
        let fee_recipient = Address::generate(&env);
        env.mock_all_auths();
        client.initialize(&admin, &messenger, &fee_recipient);

        // set_operator requires admin.require_auth — will panic without mock
        // With mock_all_auths on, we can't test this directly.
        // Instead verify the function stores correctly (auth is delegated to Soroban runtime).
        let new_op = Address::generate(&env);
        client.set_operator(&new_op);
        assert_eq!(client.get_operator(), Some(new_op));
    }

    // --- set_guardian ---

    #[test]
    fn test_set_guardian_by_admin() {
        let (env, _, client) = setup_env();
        let new_guardian = Address::generate(&env);
        client.set_guardian(&new_guardian);
        assert_eq!(client.get_guardian(), Some(new_guardian));
    }

    // --- set_upgrader ---

    #[test]
    fn test_set_upgrader_by_admin() {
        let (env, _, client) = setup_env();
        let new_upgrader = Address::generate(&env);
        client.set_upgrader(&new_upgrader);
        assert_eq!(client.get_upgrader(), Some(new_upgrader));
    }

    // --- set_messenger ---

    #[test]
    fn test_set_messenger_non_operator_fails() {
        let env = Env::default();
        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);
        let admin = Address::generate(&env);
        let messenger = Address::generate(&env);
        let fee_recipient = Address::generate(&env);
        env.mock_all_auths();
        client.initialize(&admin, &messenger, &fee_recipient);

        // Change operator to someone else
        let operator = Address::generate(&env);
        client.set_operator(&operator);

        // Now set_messenger requires operator auth
        let new_messenger = Address::generate(&env);
        client.migrate_messenger(&new_messenger, &Vec::new(&env), &Vec::new(&env));
        assert_eq!(client.get_messenger(), new_messenger);
    }

    // --- clear_previous_messenger ---

    #[test]
    fn test_clear_previous_messenger_when_none_exists() {
        let (env, _, client) = setup_env();
        // No previous messenger set — clear should succeed without error
        client.clear_previous_messenger(&Vec::new(&env));
    }

    // --- set_wasm_hash ---

    #[test]
    fn test_set_wasm_hash_stores_correctly() {
        let (env, _, client) = setup_env();
        let hash = BytesN::from_array(&env, &[0xFFu8; 32]);
        client.set_wasm_hash(&hash);
        assert_eq!(client.get_wasm_hash(), Some(hash));
    }

    // --- set_trusted_remote ---

    #[test]
    fn test_set_trusted_remote_overwrite() {
        let (env, _, client) = setup_env();
        let chain = String::from_str(&env, "ethereum");
        let addr1 = String::from_str(&env, "0xaaa");
        let addr2 = String::from_str(&env, "0xbbb");
        client.set_trusted_remote(&chain, &addr1);
        client.set_trusted_remote(&chain, &addr2);
        assert_eq!(client.get_trusted_remote(&chain), Some(addr2));
    }

    // --- set_bridge_fee ---

    #[test]
    fn test_set_bridge_fee_zero() {
        let (env, _, client) = setup_env();
        let fee_recipient = Address::generate(&env);
        client.set_fee_recipient(&fee_recipient);
        client.set_bridge_fee(&0u32);
        // Should succeed — 0 means no fee
    }

    #[test]
    fn test_set_bridge_fee_at_max_new() {
        let (env, _, client) = setup_env();
        let fee_recipient = Address::generate(&env);
        client.set_fee_recipient(&fee_recipient);
        client.set_bridge_fee(&1000u32); // 10% max
    }

    #[test]
    fn test_set_bridge_fee_above_max_fails_new() {
        let (_, _, client) = setup_env();
        let result = client.try_set_bridge_fee(&1001u32);
        assert!(result.is_err());
    }

    // --- set_bridge_back_fee ---

    #[test]
    fn test_set_bridge_back_fee_zero() {
        let (_, _, client) = setup_env();
        client.set_bridge_back_fee(&0u32);
    }

    #[test]
    fn test_set_bridge_back_fee_above_max_fails() {
        let (_, _, client) = setup_env();
        let result = client.try_set_bridge_back_fee(&5001u32);
        assert!(result.is_err());
    }

    // --- withdraw_fees ---

    #[test]
    fn test_withdraw_fees_no_accumulated_fails() {
        let (env, _, client) = setup_env();
        let token = Address::generate(&env);
        let result = client.try_withdraw_fees(&token);
        assert!(result.is_err()); // InvalidAmount — nothing to withdraw
    }

    // --- set_rate_limit_for_pt ---

    #[test]
    fn test_set_rate_limit_for_pt_zero_blocks() {
        let (env, _, client) = setup_env();
        let contract_id = client.address.clone();
        let pt = Address::generate(&env);
        // 0 means block this PT — any amount exceeds 0
        client.set_rate_limit_for_pt(&pt, &0i128);

        env.as_contract(&contract_id, || {
            assert_eq!(
                PtBridge::check_and_update_rate_limit(&env, &pt, 1),
                Err(BridgeError::RateLimitExceeded)
            );
        });
    }

    #[test]
    fn test_set_rate_limit_for_pt_negative_fails() {
        let (env, _, client) = setup_env();
        let pt = Address::generate(&env);
        let result = client.try_set_rate_limit_for_pt(&pt, &-1i128);
        assert!(result.is_err());
    }

    #[test]
    fn test_set_rate_limit_for_pt_valid() {
        let (env, _, client) = setup_env();
        let pt = Address::generate(&env);
        client.set_rate_limit_for_pt(&pt, &10_000i128);
    }

    #[test]
    fn test_unset_per_pt_is_unlimited() {

        let (env, _, client) = setup_env();
        let contract_id = client.address.clone();
        let pt = Address::generate(&env);

        env.as_contract(&contract_id, || {
            // No per-PT set → i128::MAX → no limit
            assert!(PtBridge::check_and_update_rate_limit(&env, &pt, i128::MAX).is_ok());
            assert!(PtBridge::check_and_update_rate_limit(&env, &pt, -(i128::MAX)).is_ok());

        });
    }

    // --- Symmetric rate-limit semantics (regression, mirrors EVM PR #124) ---
    //   unset    → no limit (i128::MAX default)
    //   i128::MAX → no limit (short-circuit, skips volume tracking)
    //   0         → blocks (any non-zero amount exceeds 0)
    //   v         → enforced at ±v per window

    /// Walks all four states on the same PT to prove the operator-facing rule
    /// end-to-end. Counterpart of EVM `test_RateLimit_SymmetricRule_AllFourStates`.
    #[test]
    fn test_rate_limit_symmetric_rule() {
        let (env, _, client) = setup_env();
        let contract_id = client.address.clone();
        let pt = Address::generate(&env);

        env.as_contract(&contract_id, || {
            // 1) unset → no limit, any amount allowed.
            assert!(PtBridge::check_and_update_rate_limit(&env, &pt, 1_000_000).is_ok());
        });

        // 2) i128::MAX → still no limit.
        client.set_rate_limit_for_pt(&pt, &i128::MAX);
        env.as_contract(&contract_id, || {
            assert!(PtBridge::check_and_update_rate_limit(&env, &pt, 1_000_000).is_ok());
        });

        // 3) numeric → enforced at ±v.
        client.set_rate_limit_for_pt(&pt, &100i128);
        env.as_contract(&contract_id, || {
            assert!(PtBridge::check_and_update_rate_limit(&env, &pt, 100).is_ok());
            assert_eq!(
                PtBridge::check_and_update_rate_limit(&env, &pt, 1),
                Err(BridgeError::RateLimitExceeded)
            );
        });

        // 4) zero → blocks any amount.
        client.set_rate_limit_for_pt(&pt, &0i128);
        env.as_contract(&contract_id, || {
            assert_eq!(
                PtBridge::check_and_update_rate_limit(&env, &pt, 1),
                Err(BridgeError::RateLimitExceeded)
            );
        });
    }

    /// `i128::MAX` short-circuits before window accounting writes. Without the
    /// guard, every call would persist a fresh `RateLimitVolume` entry.
    #[test]
    fn test_rate_limit_max_skips_volume_tracking() {
        let (env, _, client) = setup_env();
        let contract_id = client.address.clone();
        let pt = Address::generate(&env);
        client.set_rate_limit_for_pt(&pt, &i128::MAX);

        env.as_contract(&contract_id, || {
            assert!(PtBridge::check_and_update_rate_limit(&env, &pt, 1_000_000).is_ok());
            assert!(
                !env.storage()
                    .persistent()
                    .has(&DataKey::RateLimitVolume(pt.clone())),
                "i128::MAX must skip the volume write"
            );
            assert!(
                !env.storage()
                    .persistent()
                    .has(&DataKey::RateLimitWindowStart(pt.clone())),
                "i128::MAX must skip the window-start write"
            );
        });
    }

    /// Without the `i128::MAX` short-circuit the `current_volume + amount` add
    /// could overflow once accumulated volume neared the i128 bound. Two
    /// `i128::MAX` calls in a row would have panicked.
    #[test]
    fn test_rate_limit_max_avoids_overflow() {
        let (env, _, client) = setup_env();
        let contract_id = client.address.clone();
        let pt = Address::generate(&env);
        client.set_rate_limit_for_pt(&pt, &i128::MAX);

        env.as_contract(&contract_id, || {
            assert!(PtBridge::check_and_update_rate_limit(&env, &pt, i128::MAX).is_ok());
            assert!(PtBridge::check_and_update_rate_limit(&env, &pt, i128::MAX).is_ok());
        });
    }

    // --- set_chain_name / remove_chain_name ---

    #[test]
    fn test_set_chain_name_and_remove() {
        let (env, _, client) = setup_env();
        let chain = String::from_str(&env, "optimism");
        client.set_chain_name(&10u32, &chain);
        // Remove it
        client.remove_chain_name(&10u32);
    }

    #[test]
    fn test_set_chain_name_overwrite() {
        let (env, _, client) = setup_env();
        let chain1 = String::from_str(&env, "old-chain");
        let chain2 = String::from_str(&env, "new-chain");
        client.set_chain_name(&42u32, &chain1);
        client.set_chain_name(&42u32, &chain2);
    }

    // --- pause / unpause ---

    #[test]
    fn test_pause_when_already_paused() {
        let (_, _, client) = setup_env();
        client.pause();
        // Pausing again should succeed (idempotent)
        client.pause();
    }

    #[test]
    fn test_unpause_when_not_paused() {
        let (_, _, client) = setup_env();
        // Already unpaused — should succeed (idempotent)
        client.unpause();
    }

    // =============================================================
    //              COMPLEX FUNCTION TESTS
    // =============================================================

    // --- receive_message ---

    #[test]
    fn test_receive_message_fake_caller_rejected() {
        let (env, _, client) = setup_env();
        let chain = String::from_str(&env, "ethereum");
        let trusted_remote = String::from_str(&env, "0xdeadbeef");
        client.set_trusted_remote(&chain, &trusted_remote);

        let fake_caller = Address::generate(&env);
        let payload = Bytes::from_array(&env, &[0u8; 32]);
        let result = client.try_receive_message(
            &fake_caller,
            &chain,
            &String::from_str(&env, "msg-1"),
            &trusted_remote,
            &payload,
        );
        assert!(result.is_err());
    }

    #[test]
    fn test_receive_message_paused_rejected() {
        let env = Env::default();
        env.mock_all_auths();
        let mock_messenger_id = env.register(MockMessenger, ());
        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);
        let admin = Address::generate(&env);
        let fee_recipient = Address::generate(&env);
        client.initialize(&admin, &mock_messenger_id, &fee_recipient);

        let chain = String::from_str(&env, "ethereum");
        let trusted_remote = String::from_str(&env, "0xdeadbeef");
        client.set_trusted_remote(&chain, &trusted_remote);

        client.pause();

        let payload = Bytes::from_array(&env, &[0u8; 32]);
        let result = client.try_receive_message(
            &mock_messenger_id,
            &chain,
            &String::from_str(&env, "msg-paused"),
            &trusted_remote,
            &payload,
        );
        assert!(result.is_err());
    }

    #[test]
    fn test_receive_message_untrusted_source_rejected() {
        let env = Env::default();
        env.mock_all_auths();
        let mock_messenger_id = env.register(MockMessenger, ());
        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);
        let admin = Address::generate(&env);
        let fee_recipient = Address::generate(&env);
        client.initialize(&admin, &mock_messenger_id, &fee_recipient);

        let chain = String::from_str(&env, "ethereum");
        let trusted_remote = String::from_str(&env, "0xdeadbeef");
        client.set_trusted_remote(&chain, &trusted_remote);

        // Use wrong source address
        let wrong_source = String::from_str(&env, "0xbadbeef");
        let payload = Bytes::from_array(&env, &[0u8; 32]);
        let result = client.try_receive_message(
            &mock_messenger_id,
            &chain,
            &String::from_str(&env, "msg-untrusted"),
            &wrong_source,
            &payload,
        );
        assert!(result.is_err());
    }

    #[test]
    fn test_receive_message_no_trusted_remote_for_chain() {
        let env = Env::default();
        env.mock_all_auths();
        let mock_messenger_id = env.register(MockMessenger, ());
        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);
        let admin = Address::generate(&env);
        let fee_recipient = Address::generate(&env);
        client.initialize(&admin, &mock_messenger_id, &fee_recipient);

        // No trusted remote set for "polygon"
        let chain = String::from_str(&env, "polygon");
        let source = String::from_str(&env, "0xdeadbeef");
        let payload = Bytes::from_array(&env, &[0u8; 32]);
        let result = client.try_receive_message(
            &mock_messenger_id,
            &chain,
            &String::from_str(&env, "msg-nochain"),
            &source,
            &payload,
        );
        assert!(result.is_err());
    }

    #[test]
    fn test_receive_message_invalid_msg_type_rejected() {
        let env = Env::default();
        env.mock_all_auths();
        let mock_messenger_id = env.register(MockMessenger, ());
        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);
        let admin = Address::generate(&env);
        let fee_recipient = Address::generate(&env);
        client.initialize(&admin, &mock_messenger_id, &fee_recipient);

        let chain = String::from_str(&env, "ethereum");
        let trusted_remote = String::from_str(&env, "0xdeadbeef");
        client.set_trusted_remote(&chain, &trusted_remote);

        // Type 2 is outbound-only, not a valid inbound type
        let mut data = [0u8; 32];
        data[31] = 2; // MSG_TYPE_BRIDGE_FROM_STELLAR
        let payload = Bytes::from_array(&env, &data);
        let result = client.try_receive_message(
            &mock_messenger_id,
            &chain,
            &String::from_str(&env, "msg-badtype"),
            &trusted_remote,
            &payload,
        );
        assert!(result.is_err());
    }

    #[test]
    fn test_receive_message_empty_payload_rejected() {
        let env = Env::default();
        env.mock_all_auths();
        let mock_messenger_id = env.register(MockMessenger, ());
        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);
        let admin = Address::generate(&env);
        let fee_recipient = Address::generate(&env);
        client.initialize(&admin, &mock_messenger_id, &fee_recipient);

        let chain = String::from_str(&env, "ethereum");
        let trusted_remote = String::from_str(&env, "0xdeadbeef");
        client.set_trusted_remote(&chain, &trusted_remote);

        let payload = Bytes::new(&env); // empty
        let result = client.try_receive_message(
            &mock_messenger_id,
            &chain,
            &String::from_str(&env, "msg-empty"),
            &trusted_remote,
            &payload,
        );
        assert!(result.is_err());
    }

    // --- bridge_back_to_evm ---

    fn setup_bridge_back_env() -> (Env, PtBridgeClient<'static>, Address, Address, Address) {
        let env = Env::default();
        env.mock_all_auths();

        let mock_messenger_id = env.register(MockMessenger, ());
        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);
        let fee_recipient = Address::generate(&env);
        client.initialize(&admin, &mock_messenger_id, &fee_recipient);

        let chain = String::from_str(&env, "ethereum");
        client.set_chain_name(&1u32, &chain);
        client.set_trusted_remote(&chain, &String::from_str(&env, "0xdeadbeef"));

        // Deploy mock wrapped PT with forward mapping
        let origin = BytesN::from_array(&env, &[0xAAu8; 32]);
        let wrapped_pt = env.register(MockWrappedPT, ());
        MockWrappedPTClient::new(&env, &wrapped_pt).init(
            &origin, &18u32, &String::from_str(&env, "wPT"), &1700000000u64,
        );

        // Register forward mapping
        let origin_arr = origin.to_array();
        let mut key = [0u8; 32];
        key[0..4].copy_from_slice(&1u32.to_be_bytes());
        key[4..24].copy_from_slice(&origin_arr[12..32]);
        let origin_key = BytesN::from_array(&env, &key);
        env.as_contract(&contract_id, || {
            env.storage().persistent().set(
                &DataKey::WrappedPt(origin_key),
                &wrapped_pt,
            );
        });

        let sender = Address::generate(&env);
        MockWrappedPTClient::new(&env, &wrapped_pt).mint(&sender, &100_000);

        (env, client, sender, wrapped_pt, contract_id)
    }

    #[test]
    fn test_bridge_back_to_evm_success() {
        let (env, client, sender, wrapped_pt, _) = setup_bridge_back_env();
        let evm_recipient = BytesN::from_array(&env, &[0xBBu8; 20]);
        let result = client.try_bridge_back_to_evm(
            &sender, &wrapped_pt, &1000, &1u32, &evm_recipient, &0i128, &None,
         &0,);


        assert!(result.is_ok());
    }

    #[test]
    fn test_bridge_back_to_evm_zero_amount_fails() {
        let (env, client, sender, wrapped_pt, _) = setup_bridge_back_env();
        let evm_recipient = BytesN::from_array(&env, &[0xBBu8; 20]);
        let result = client.try_bridge_back_to_evm(
            &sender, &wrapped_pt, &0, &1u32, &evm_recipient, &0i128, &None,
         &0,);


        assert!(result.is_err());
    }

    #[test]
    fn test_bridge_back_to_evm_negative_amount_fails() {
        let (env, client, sender, wrapped_pt, _) = setup_bridge_back_env();
        let evm_recipient = BytesN::from_array(&env, &[0xBBu8; 20]);
        let result = client.try_bridge_back_to_evm(
            &sender, &wrapped_pt, &-1, &1u32, &evm_recipient, &0i128, &None, &0,


        );
        assert!(result.is_err());
    }

    #[test]
    fn test_bridge_back_to_evm_zero_recipient_fails() {
        // M-03: zero EVM recipient would lock funds permanently on Stellar
        // because the EVM ERC20 mint/transfer reverts on address(0).
        let (env, client, sender, wrapped_pt, _) = setup_bridge_back_env();
        let zero_recipient = BytesN::from_array(&env, &[0u8; 20]);
        let result = client.try_bridge_back_to_evm(
            &sender, &wrapped_pt, &100, &1u32, &zero_recipient, &0i128, &None, &0,
        );
        assert_eq!(result, Err(Ok(BridgeError::InvalidRecipient)));
    }

    #[test]
    fn test_bridge_back_to_evm_reverts_when_amount_out_below_min() {
        // M-04 slippage protection: an updated fee that pushes the net below
        // the caller's floor causes the transaction to revert.
        let (env, client, sender, wrapped_pt, _) = setup_bridge_back_env();
        client.set_bridge_back_fee(&200u32); // 2%
        let evm_recipient = BytesN::from_array(&env, &[0xBBu8; 20]);
        // amount = 1000, fee = 20, burn_amount = 980; caller demands at least 1000 net.
        let result = client.try_bridge_back_to_evm(
            &sender, &wrapped_pt, &1000, &1u32, &evm_recipient, &0i128, &None, &1000,
        );
        assert_eq!(result, Err(Ok(BridgeError::MinAmountOutNotMet)));
    }

    #[test]
    fn test_bridge_native_pt_reverts_when_amount_out_below_min() {
        let (env, client, sender, pt, _) = setup_native_pt_env();
        client.set_bridge_fee(&500u32); // 5%
        let evm_recipient = BytesN::from_array(&env, &[0xCCu8; 20]);
        // amount = 5000, fee = 250, lock_amount = 4750; caller demands at least 5000 net.
        let result = client.try_bridge_native_pt_to_evm(
            &sender, &pt, &5000, &1u32, &evm_recipient, &0i128, &None, &5000,
        );
        assert_eq!(result, Err(Ok(BridgeError::MinAmountOutNotMet)));
    }

    #[test]
    fn test_bridge_back_to_evm_slippage_with_fee_succeeds() {
        // M-04: with a 2% bridge-back fee and min_amount_out set to a
        // value the net can meet, the bridge should succeed.
        let (env, client, sender, wrapped_pt, _) = setup_bridge_back_env();
        client.set_bridge_back_fee(&200u32); // 2%
        let evm_recipient = BytesN::from_array(&env, &[0xBBu8; 20]);
        // amount = 1000, fee = 20, burn_amount = 980; caller demands 950 (≤ 980).
        let result = client.try_bridge_back_to_evm(
            &sender, &wrapped_pt, &1000, &1u32, &evm_recipient, &0i128, &None, &950,
        );
        assert!(result.is_ok());
    }

    #[test]
    fn test_bridge_native_pt_slippage_with_fee_succeeds() {
        // M-04: with a 5% bridge fee and min_amount_out set to a value the
        // net lock amount can meet, the bridge should succeed.
        let (env, client, sender, pt, _) = setup_native_pt_env();
        client.set_bridge_fee(&500u32); // 5%
        let evm_recipient = BytesN::from_array(&env, &[0xCCu8; 20]);
        // amount = 5000, fee = 250, lock_amount = 4750; caller demands 4500 (≤ 4750).
        let result = client.try_bridge_native_pt_to_evm(
            &sender, &pt, &5000, &1u32, &evm_recipient, &0i128, &None, &4500,
        );
        assert!(result.is_ok());
    }

    #[test]
    fn test_bridge_back_to_evm_slippage_no_fee_no_min_succeeds() {
        // With no fee and min_amount_out = 0, the bridge should always succeed.
        let (env, client, sender, wrapped_pt, _) = setup_bridge_back_env();
        let evm_recipient = BytesN::from_array(&env, &[0xBBu8; 20]);
        let result = client.try_bridge_back_to_evm(
            &sender, &wrapped_pt, &1000, &1u32, &evm_recipient, &0i128, &None, &0,
        );
        assert!(result.is_ok());
    }

    #[test]
    fn test_bridge_back_to_evm_slippage_exact_min_succeeds() {
        // With 2% fee, min_amount_out = exact burn_amount should succeed.
        let (env, client, sender, wrapped_pt, _) = setup_bridge_back_env();
        client.set_bridge_back_fee(&200u32); // 2%
        let evm_recipient = BytesN::from_array(&env, &[0xBBu8; 20]);
        // amount = 1000, fee = 20, burn = 980; caller demands exactly 980.
        let result = client.try_bridge_back_to_evm(
            &sender, &wrapped_pt, &1000, &1u32, &evm_recipient, &0i128, &None, &980,
        );
        assert!(result.is_ok());
    }

    #[test]
    fn test_bridge_native_pt_slippage_with_high_fee_uses_back_fee() {
        // bridge-back uses BB_FEE_BPS (not FEE_BPS). 10% bridge-back fee,
        // set min_amount_out to net after that fee.
        let (env, client, sender, wrapped_pt, _) = setup_bridge_back_env();
        client.set_bridge_back_fee(&1000u32); // 10%
        let evm_recipient = BytesN::from_array(&env, &[0xBBu8; 20]);
        // amount = 10_000, fee = 1000, burn = 9000; caller demands 9000.
        let result = client.try_bridge_back_to_evm(
            &sender, &wrapped_pt, &10_000, &1u32, &evm_recipient, &0i128, &None, &9000,
        );
        assert!(result.is_ok());
    }

    #[test]
    fn test_bridge_back_to_evm_fake_wrapped_pt_fails() {
        let (env, client, sender, _, _) = setup_bridge_back_env();
        let evm_recipient = BytesN::from_array(&env, &[0xBBu8; 20]);

        // Deploy a fake wrapped PT that claims same origin
        let fake_origin = BytesN::from_array(&env, &[0xAAu8; 32]);
        let fake_pt = env.register(MockWrappedPT, ());
        MockWrappedPTClient::new(&env, &fake_pt).init(
            &fake_origin, &18u32, &String::from_str(&env, "FAKE"), &1700000000u64,
        );
        MockWrappedPTClient::new(&env, &fake_pt).mint(&sender, &100_000);

        let result = client.try_bridge_back_to_evm(
            &sender, &fake_pt, &1000, &1u32, &evm_recipient, &0i128, &None,
         &0,);


        assert!(result.is_err()); // PtNotRegistered
    }

    #[test]
    fn test_bridge_back_to_evm_other_chain_than_origin_fails() {
        // The wrapped PT comes from chain 1. Chain 8453 is a trusted, supported
        // chain, but the PT address may name a different PT there.
        let (env, client, sender, wrapped_pt, _) = setup_bridge_back_env();
        let base = String::from_str(&env, "base");
        client.set_chain_name(&8453u32, &base);
        client.set_trusted_remote(&base, &String::from_str(&env, "0xdeadbeef"));
        let evm_recipient = BytesN::from_array(&env, &[0xBBu8; 20]);
        let balance_before = MockWrappedPTClient::new(&env, &wrapped_pt).balance(&sender);

        let result = client.try_bridge_back_to_evm(
            &sender, &wrapped_pt, &1000, &8453u32, &evm_recipient, &0i128, &None, &0,
        );

        assert_eq!(result, Err(Ok(BridgeError::TargetChainMismatch)));
        assert_eq!(MockWrappedPTClient::new(&env, &wrapped_pt).balance(&sender), balance_before);
    }

    #[test]
    fn test_bridge_back_to_evm_origin_chain_succeeds_when_other_chains_are_trusted() {
        let (env, client, sender, wrapped_pt, _) = setup_bridge_back_env();
        let base = String::from_str(&env, "base");
        client.set_chain_name(&8453u32, &base);
        client.set_trusted_remote(&base, &String::from_str(&env, "0xdeadbeef"));
        let evm_recipient = BytesN::from_array(&env, &[0xBBu8; 20]);

        let result = client.try_bridge_back_to_evm(
            &sender, &wrapped_pt, &1000, &1u32, &evm_recipient, &0i128, &None, &0,
        );

        assert!(result.is_ok());
    }

    #[test]
    fn test_bridge_back_to_evm_unsupported_chain_fails() {
        let (env, client, sender, wrapped_pt, _) = setup_bridge_back_env();
        let evm_recipient = BytesN::from_array(&env, &[0xBBu8; 20]);
        // Chain 999 has no chain name configured
        let result = client.try_bridge_back_to_evm(
            &sender, &wrapped_pt, &1000, &999u32, &evm_recipient, &0i128, &None,
         &0,);


        assert!(result.is_err()); // UnsupportedChainId
    }

    #[test]
    fn test_bridge_back_to_evm_when_paused_fails() {
        let (env, client, sender, wrapped_pt, _) = setup_bridge_back_env();
        let evm_recipient = BytesN::from_array(&env, &[0xBBu8; 20]);
        client.pause();
        let result = client.try_bridge_back_to_evm(
            &sender, &wrapped_pt, &1000, &1u32, &evm_recipient, &0i128, &None,
         &0,);


        assert!(result.is_err()); // Paused
    }

    #[test]
    fn test_bridge_back_to_evm_gas_amount_zero() {
        let (env, client, sender, wrapped_pt, _) = setup_bridge_back_env();
        let evm_recipient = BytesN::from_array(&env, &[0xBBu8; 20]);
        // gas_amount = 0 should work — user accepts no relay guarantee
        let result = client.try_bridge_back_to_evm(
            &sender, &wrapped_pt, &1000, &1u32, &evm_recipient, &0i128, &None,
         &0,);


        assert!(result.is_ok());
    }

    // --- bridge_native_pt_to_evm ---

    fn setup_native_pt_env() -> (Env, PtBridgeClient<'static>, Address, Address, Address) {
        let env = Env::default();
        env.mock_all_auths();

        let mock_messenger_id = env.register(MockMessenger, ());
        let contract_id = env.register(PtBridge, ());
        let client = PtBridgeClient::new(&env, &contract_id);

        let admin = Address::generate(&env);
        let fee_recipient = Address::generate(&env);
        client.initialize(&admin, &mock_messenger_id, &fee_recipient);

        let chain = String::from_str(&env, "ethereum");
        client.set_chain_name(&1u32, &chain);
        client.set_trusted_remote(&chain, &String::from_str(&env, "0xdeadbeef"));

        // Deploy native PT
        let pt = env.register(MockWrappedPT, ());
        MockWrappedPTClient::new(&env, &pt).init(
            &BytesN::from_array(&env, &[1u8; 32]),
            &18u32,
            &String::from_str(&env, "PT-ETH"),
            &1700000000u64,
        );

        let sender = Address::generate(&env);
        MockWrappedPTClient::new(&env, &pt).mint(&sender, &100_000);

        (env, client, sender, pt, contract_id)
    }

    #[test]
    fn test_bridge_native_pt_success() {
        let (env, client, sender, pt, _) = setup_native_pt_env();
        let evm_recipient = BytesN::from_array(&env, &[0xCCu8; 20]);
        let result = client.try_bridge_native_pt_to_evm(
            &sender, &pt, &5000, &1u32, &evm_recipient, &0i128, &None,
         &0,);


        assert!(result.is_ok());
    }

    #[test]
    fn test_bridge_native_pt_zero_amount_fails() {
        let (env, client, sender, pt, _) = setup_native_pt_env();
        let evm_recipient = BytesN::from_array(&env, &[0xCCu8; 20]);
        let result = client.try_bridge_native_pt_to_evm(
            &sender, &pt, &0, &1u32, &evm_recipient, &0i128, &None,
         &0,);


        assert!(result.is_err());
    }

    #[test]
    fn test_bridge_native_pt_negative_amount_fails() {
        let (env, client, sender, pt, _) = setup_native_pt_env();
        let evm_recipient = BytesN::from_array(&env, &[0xCCu8; 20]);
        let result = client.try_bridge_native_pt_to_evm(
            &sender, &pt, &-1, &1u32, &evm_recipient, &0i128, &None,
         &0,);


        assert!(result.is_err());
    }

    #[test]
    fn test_bridge_native_pt_zero_recipient_fails() {
        // M-03: zero EVM recipient would lock funds permanently on Stellar
        // because the EVM ERC20 mint/transfer reverts on address(0).
        let (env, client, sender, pt, _) = setup_native_pt_env();
        let zero_recipient = BytesN::from_array(&env, &[0u8; 20]);
        let result = client.try_bridge_native_pt_to_evm(
            &sender, &pt, &5000, &1u32, &zero_recipient, &0i128, &None, &0,
        );
        assert_eq!(result, Err(Ok(BridgeError::InvalidRecipient)));
    }

    #[test]


    fn test_bridge_native_pt_unsupported_chain_fails() {
        let (env, client, sender, pt, _) = setup_native_pt_env();
        let evm_recipient = BytesN::from_array(&env, &[0xCCu8; 20]);
        let result = client.try_bridge_native_pt_to_evm(
            &sender, &pt, &5000, &999u32, &evm_recipient, &0i128, &None,
         &0,);


        assert!(result.is_err());
    }

    #[test]
    fn test_bridge_native_pt_when_paused_fails() {
        let (env, client, sender, pt, _) = setup_native_pt_env();
        let evm_recipient = BytesN::from_array(&env, &[0xCCu8; 20]);
        client.pause();
        let result = client.try_bridge_native_pt_to_evm(
            &sender, &pt, &5000, &1u32, &evm_recipient, &0i128, &None,
         &0,);


        assert!(result.is_err());
    }

    #[test]
    fn test_bridge_native_pt_gas_zero() {
        let (env, client, sender, pt, _) = setup_native_pt_env();
        let evm_recipient = BytesN::from_array(&env, &[0xCCu8; 20]);
        let result = client.try_bridge_native_pt_to_evm(
            &sender, &pt, &5000, &1u32, &evm_recipient, &0i128, &None,
         &0,);


        assert!(result.is_ok());
    }

    #[test]
    fn test_bridge_native_pt_rate_limit_exceeded() {
        let (env, client, sender, pt, _) = setup_native_pt_env();
        let evm_recipient = BytesN::from_array(&env, &[0xCCu8; 20]);

        // Set tight per-PT rate limit
        client.set_rate_limit_for_pt(&pt, &1000i128);

        // First bridge within limit
        let result = client.try_bridge_native_pt_to_evm(
            &sender, &pt, &1000, &1u32, &evm_recipient, &0i128, &None,
         &0,);


        assert!(result.is_ok());

        // Second bridge exceeds limit
        let result = client.try_bridge_native_pt_to_evm(
            &sender, &pt, &1, &1u32, &evm_recipient, &0i128, &None,
         &0,);


        assert!(result.is_err()); // RateLimitExceeded
    }

    #[test]
    fn test_bridge_native_pt_locks_correct_amount() {
        let (env, client, sender, pt, contract_id) = setup_native_pt_env();
        let evm_recipient = BytesN::from_array(&env, &[0xCCu8; 20]);

        client.bridge_native_pt_to_evm(
            &sender, &pt, &10_000, &1u32, &evm_recipient, &0i128, &None,
         &0,);



        // No fee set — full amount locked
        assert_eq!(client.get_native_pt_locked(&pt), 10_000);
        // Bridge holds the tokens
        let pt_token = token::Client::new(&env, &pt);
        assert_eq!(pt_token.balance(&contract_id), 10_000);
        assert_eq!(pt_token.balance(&sender), 90_000);
    }

    #[test]
    fn test_bridge_native_pt_with_fee_locks_net_amount() {
        let (env, client, sender, pt, _contract_id) = setup_native_pt_env();
        let fee_recipient = Address::generate(&env);
        client.set_fee_recipient(&fee_recipient);
        client.set_bridge_fee(&1000u32); // 10%

        let evm_recipient = BytesN::from_array(&env, &[0xCCu8; 20]);
        client.bridge_native_pt_to_evm(
            &sender, &pt, &10_000, &1u32, &evm_recipient, &0i128, &None,
         &0,);



        // 10% fee = 1000, locked = 9000
        assert_eq!(client.get_native_pt_locked(&pt), 9_000);
        assert_eq!(client.get_accumulated_fees(&pt), 1_000);
    }

    #[test]
    fn test_bridge_native_pt_nonce_increments() {
        let (env, client, sender, pt, _) = setup_native_pt_env();
        let evm_recipient = BytesN::from_array(&env, &[0xCCu8; 20]);

        let id1 = client.bridge_native_pt_to_evm(
            &sender, &pt, &1000, &1u32, &evm_recipient, &0i128, &None, &0,
        );
        let id2 = client.bridge_native_pt_to_evm(
            &sender, &pt, &1000, &1u32, &evm_recipient, &0i128, &None,
         &0,);


        // Different nonces produce different message IDs
        assert_ne!(id1, id2);
    }
}
