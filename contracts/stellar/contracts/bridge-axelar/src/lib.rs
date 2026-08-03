// SPDX-License-Identifier: BUSL-1.1
#![no_std]

use bridge_traits::{BridgeReceiverClient, MessengerError};
use soroban_sdk::{
    auth::{ContractContext, InvokerContractAuthEntry, SubContractInvocation},
    contract, contractimpl, symbol_short, token, Address, Bytes, BytesN, Env, IntoVal, String,
    Symbol, Vec,
};
use stellar_axelar_gas_service::AxelarGasServiceClient;
use stellar_axelar_gateway::executable::{AxelarExecutableInterface, CustomAxelarExecutable};
use stellar_axelar_gateway::AxelarGatewayMessagingClient;
use stellar_axelar_std::types::Token;
use stellar_axelar_std::AxelarExecutable;

/// Storage keys
const GATEWAY: Symbol = symbol_short!("GATEWAY");
const GAS_SERVICE: Symbol = symbol_short!("GAS_SVC");
const GAS_TOKEN: Symbol = symbol_short!("GAS_TKN");
const BRIDGE: Symbol = symbol_short!("BRIDGE");
const ADMIN: Symbol = symbol_short!("ADMIN");

#[contract]
#[derive(AxelarExecutable)]
pub struct AxelarMessenger;

impl CustomAxelarExecutable for AxelarMessenger {
    type Error = MessengerError;

    fn __gateway(env: &Env) -> Address {
        env.storage().instance().get(&GATEWAY).unwrap()
    }

    fn __execute(
        env: &Env,
        source_chain: String,
        message_id: String,
        source_address: String,
        payload: Bytes,
    ) -> Result<(), Self::Error> {
        // Forward validated message to the core bridge, passing our address as caller
        // so the bridge can verify we are an authorized messenger
        let bridge: Address = env.storage().instance().get(&BRIDGE).unwrap();
        let self_addr = env.current_contract_address();
        BridgeReceiverClient::new(env, &bridge).receive_message(
            &self_addr,
            &source_chain,
            &message_id,
            &source_address,
            &payload,
        );
        Ok(())
    }
}

#[contractimpl]
impl AxelarMessenger {
    /// Initialize the Axelar messenger adapter
    pub fn initialize(
        env: Env,
        admin: Address,
        gateway: Address,
        gas_service: Address,
        gas_token: Address,
        bridge: Address,
    ) {
        if env.storage().instance().has(&ADMIN) {
            panic!("Already initialized");
        }

        env.storage().instance().set(&ADMIN, &admin);
        env.storage().instance().set(&GATEWAY, &gateway);
        env.storage().instance().set(&GAS_SERVICE, &gas_service);
        env.storage().instance().set(&GAS_TOKEN, &gas_token);
        env.storage().instance().set(&BRIDGE, &bridge);
    }

    /// Send a cross-chain message via the Axelar gateway
    pub fn send_message(
        env: Env,
        sender: Address,
        destination_chain: String,
        destination_address: String,
        payload: Bytes,
        gas_amount: i128,
        refund_address: Address,
    ) -> Result<(), MessengerError> {
        // Verify the caller is the registered bridge contract
        let bridge: Address = env.storage().instance().get(&BRIDGE).unwrap();
        bridge.require_auth();

        // Pay for gas if gas_amount > 0
        if gas_amount > 0 {
            let gas_token: Address = env.storage().instance().get(&GAS_TOKEN).unwrap();
            let gas_service_addr: Address = env.storage().instance().get(&GAS_SERVICE).unwrap();

            // Transfer gas tokens from sender to this contract
            let token_client = token::Client::new(&env, &gas_token);
            token_client.transfer(&sender, &env.current_contract_address(), &gas_amount);

            // Pre-authorize the sub-invocations that pay_gas will make:
            // pay_gas calls spender.require_auth() and token.transfer(spender, gas_service, amount)
            env.authorize_as_current_contract(Vec::from_array(
                &env,
                [InvokerContractAuthEntry::Contract(SubContractInvocation {
                    context: ContractContext {
                        contract: gas_token.clone(),
                        fn_name: Symbol::new(&env, "transfer"),
                        args: (
                            env.current_contract_address(),
                            gas_service_addr.clone(),
                            gas_amount,
                        )
                            .into_val(&env),
                    },
                    sub_invocations: Vec::new(&env),
                })],
            ));

            // Call gas service to pay for cross-chain gas
            let gas_service_client = AxelarGasServiceClient::new(&env, &gas_service_addr);
            gas_service_client.pay_gas(
                &env.current_contract_address(),   // sender (this contract sends the message)
                &destination_chain,
                &destination_address,
                &payload,
                &refund_address,                   // spender / refund recipient
                &Token { address: gas_token, amount: gas_amount },
                &Bytes::new(&env),                 // empty metadata
            );
        }

        // Call the Axelar gateway to send the message
        let gateway: Address = env.storage().instance().get(&GATEWAY).unwrap();
        let gateway_client = AxelarGatewayMessagingClient::new(&env, &gateway);
        gateway_client.call_contract(
            &env.current_contract_address(),
            &destination_chain,
            &destination_address,
            &payload,
        );

        Ok(())
    }

    /// Returns the protocol name
    pub fn protocol_name(env: Env) -> String {
        String::from_str(&env, "axelar")
    }

    /// Returns the bridge address
    pub fn get_bridge(env: Env) -> Address {
        env.storage().instance().get(&BRIDGE).unwrap()
    }

    /// Returns the gateway address
    pub fn get_gateway(env: Env) -> Address {
        env.storage().instance().get(&GATEWAY).unwrap()
    }

    /// Update the bridge address (admin only)
    pub fn set_bridge(env: Env, bridge: Address) {
        let admin: Address = env.storage().instance().get(&ADMIN).unwrap();
        admin.require_auth();
        env.storage().instance().set(&BRIDGE, &bridge);
    }

    /// Upgrade the contract (admin only)
    pub fn upgrade(env: Env, new_wasm_hash: BytesN<32>) {
        let admin: Address = env.storage().instance().get(&ADMIN).unwrap();
        admin.require_auth();
        env.deployer().update_current_contract_wasm(new_wasm_hash);
    }
}
