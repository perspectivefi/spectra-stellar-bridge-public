#!/usr/bin/env node
// Reproduces the failed Axelar GMP `execute` call from
//   https://axelarscan.io/gmp/0xa1e2123a4c3ae115026b04b3c035721a932a6a3fc4c5f7e99af3a5dd74d35011-3
// against Stellar mainnet via Soroban RPC simulateTransaction.
//
// The script discovers the AxelarMessenger from the bridge on-chain (via
// `get_messenger()`), then simulates `execute(...)` on BOTH contracts to show
// the wiring bug: the relayer hit the bridge, which doesn't export `execute`,
// but the bridge itself points at a messenger that does.
//
// Setup:
//   mkdir -p /tmp/axelar-repro && cd /tmp/axelar-repro
//   npm init -y && npm i @stellar/stellar-sdk@13
//   node /workspace/spectra-bridge-stellar/reproduce-axelar-error.mjs
import * as StellarSdk from '@stellar/stellar-sdk';
const RPC_URL = process.env.STELLAR_RPC_URL || 'https://mainnet.sorobanrpc.com';
const NETWORK_PASSPHRASE = StellarSdk.Networks.PUBLIC;
// GMP destination as recorded by the Base gateway (what the relayer called).
const GMP_DESTINATION = 'CCAZXMMMJ4BLQAZ6KI3OL2DVPN637NY4Y2T4GSGIJAUBAL45LJZGJ3BN';
const SOURCE_CHAIN   = 'base';
const MESSAGE_ID     = '0xa1e2123a4c3ae115026b04b3c035721a932a6a3fc4c5f7e99af3a5dd74d35011-3';
const SOURCE_ADDRESS = '0x91FAEd2D670E99bAF077dC9E5fAB306B3AA7F093';
const PAYLOAD_HEX =
  '00000000000000000000000000000000000000000000000000000000000000010000000000000000000000000ff422ecd0cdbf75e277121207b0e96d326a88f8' +
  '0000000000000000000000000000000000000000000000000dbd2fc137a30000000000000000000000000000000000000000000000000000000000000000' +
  '21050000000000000000000000000000000000000000000000000000000000000120000000000000000000000000000000000000000000000000000000006beffcab' +
  '00000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000012' +
  '0000000000000000000000000000000000000000000000000000000000000180000000000000000000000000000000000000000000000000000000000000003847445341494b534f42494d4c57434f464143453553365142464f42425a4247354f5435375835364f4c524e4756574e454b58495557354f53' +
  '000000000000000000000000000000000000000000000000000000000000000000000000000000037450540000000000000000000000000000000000000000000000000000000000';
// Real Axelar relayer for this tx — guaranteed funded on mainnet.
const RELAYER = 'GDNB45FD23MUUSANSEALGHYOLUVHEQKFL3TMLPXVZDTQQMJRSCGTS5E4';
const server = new StellarSdk.rpc.Server(RPC_URL);
function executeCall(contractId) {
  const contract = new StellarSdk.Contract(contractId);
  return contract.call(
    'execute',
    StellarSdk.nativeToScVal(SOURCE_CHAIN,   { type: 'string' }),
    StellarSdk.nativeToScVal(MESSAGE_ID,     { type: 'string' }),
    StellarSdk.nativeToScVal(SOURCE_ADDRESS, { type: 'string' }),
    StellarSdk.xdr.ScVal.scvBytes(Buffer.from(PAYLOAD_HEX, 'hex')),
  );
}
function viewCall(contractId, fnName) {
  return new StellarSdk.Contract(contractId).call(fnName);
}
async function newTx(op) {
  const account = await server.getAccount(RELAYER);
  return new StellarSdk.TransactionBuilder(account, {
    fee: StellarSdk.BASE_FEE,
    networkPassphrase: NETWORK_PASSPHRASE,
  })
    .addOperation(op)
    .setTimeout(30)
    .build();
}
function printDiagnostics(sim) {
  if (StellarSdk.rpc.Api.isSimulationError(sim)) {
    console.log('  result: ERROR');
    console.log('  error:  ', sim.error);
  } else {
    console.log('  result: SUCCESS (simulation; no actual auth performed)');
    if (sim.result?.retval) {
      try {
        console.log('  retval: ', StellarSdk.scValToNative(sim.result.retval));
      } catch { /* ignore */ }
    }
  }
  if (sim.events?.length) {
    console.log('  diagnostic events:');
    for (const evXdr of sim.events) {
      try {
        const ev = StellarSdk.xdr.DiagnosticEvent.fromXDR(evXdr, 'base64');
        const inner = ev.event();
        const topics = inner.body().v0().topics().map(t =>
          StellarSdk.scValToNative(t),
        );
        const data = StellarSdk.scValToNative(inner.body().v0().data());
        console.log(`    topics=${JSON.stringify(topics)} data=${JSON.stringify(data)}`);
      } catch {
        console.log('    <raw event>', evXdr.slice(0, 80) + '…');
      }
    }
  }
}
async function callView(contractId, fnName) {
  const sim = await server.simulateTransaction(await newTx(viewCall(contractId, fnName)));
  if (StellarSdk.rpc.Api.isSimulationError(sim)) return { error: sim.error };
  try { return { value: StellarSdk.scValToNative(sim.result.retval) }; }
  catch { return { value: '<unreadable>' }; }
}
(async () => {
  console.log(`Stellar mainnet @ ${RPC_URL}`);
  console.log(`GMP message:    ${MESSAGE_ID}`);
  console.log(`GMP destination (per Base gateway): ${GMP_DESTINATION}\n`);
  // ── 1. Discover what the GMP destination actually IS on-chain ────────
  console.log('[1] Introspecting the GMP destination contract');
  const asBridge = {
    messenger: await callView(GMP_DESTINATION, 'get_messenger'),
    paused:    await callView(GMP_DESTINATION, 'is_paused'),
    admin:     await callView(GMP_DESTINATION, 'get_admin'),
  };
  const asMessenger = {
    protocol: await callView(GMP_DESTINATION, 'protocol_name'),
    bridge:   await callView(GMP_DESTINATION, 'get_bridge'),
    gateway:  await callView(GMP_DESTINATION, 'get_gateway'),
  };
  console.log('  Bridge-shape views:    ', JSON.stringify(asBridge, null, 2).replace(/\n/g, '\n    '));
  console.log('  Messenger-shape views: ', JSON.stringify(asMessenger, null, 2).replace(/\n/g, '\n    '));
  const looksLikeBridge    = !asBridge.messenger.error;
  const looksLikeMessenger = !asMessenger.protocol.error;
  console.log(`  → destination is bridge:    ${looksLikeBridge}`);
  console.log(`  → destination is messenger: ${looksLikeMessenger}`);
  let messengerAddr = null;
  if (looksLikeBridge && asBridge.messenger.value) {
    messengerAddr = asBridge.messenger.value;
    console.log(`  bridge.get_messenger() = ${messengerAddr}`);
  }
  // ── 2. Reproduce the failing relayer call (execute on the bridge) ────
  console.log(`\n[2] REPRODUCING: execute() on ${GMP_DESTINATION}`);
  printDiagnostics(await server.simulateTransaction(await newTx(executeCall(GMP_DESTINATION))));
  // ── 3. Same call against the messenger discovered from the bridge ────
  if (messengerAddr) {
    console.log(`\n[3] CONTRAST: execute() on the bridge's configured messenger ${messengerAddr}`);
    printDiagnostics(await server.simulateTransaction(await newTx(executeCall(messengerAddr))));
  } else {
    console.log('\n[3] Skipped — no messenger discoverable from the destination');
  }
  console.log('\n=== Diagnosis ===');
  console.log('If [2] errors with WasmVm/MissingValue on `execute`, the EVM-side');
  console.log('AxelarMessenger is wiring the GMP destination to the bridge instead');
  console.log('of the messenger. Fix on Base:');
  console.log('  PTBridge.setStellarAdapterBridge(<messenger strkey>)   // GMP destination');
  console.log('  PTBridge.setTrustedRemote("stellar", <messenger strkey>)  // inbound source');
  console.log('Stellar side already wires bridge.get_messenger() = messenger correctly.');
})().catch(e => {
  console.error('Script failed:', e);
  process.exit(1);
});
