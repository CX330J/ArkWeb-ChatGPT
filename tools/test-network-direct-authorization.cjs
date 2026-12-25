'use strict';

// Capture every request to the native route boundary, including transient
// grants before the first watcher pass and between asynchronous reads.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = module.paths;
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { root, ts, log, environment, native, connection, NetworkWatcher, WebEgressGate, ProxyManagerImpl, ticks };', file);
const { root, ts, log, environment, native, connection, NetworkWatcher, WebEgressGate, ProxyManagerImpl, ticks } = harness.exports;
const load = name => require(path.join(root, name + '.ets'));
const contracts = load('contracts/ProxyContracts');
const { ProxyMode: Mode, ProxyRuntimeState: State } = contracts;
const automation = load('contracts/NetworkAutomationContracts');
const engine = load('proxy/core/NetworkAutoRuleEngine');
const { MihomoCore } = load('proxy/core/MihomoCore');
const { computeProxyGateView } = load('proxy/core/ProxyRecoveryPolicy');
const lastExit = load('app/LastExitMemory');
const source = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8').replace(/\r/g, '');
const methods = ['evaluateProxyRequirement', 'applyLastExitMode'].map(name =>
  source.match(new RegExp('^  private ' + name + '\\([\\s\\S]*?^  }', 'm'))[0]);
const js = ts.transpileModule('class Coordinator {\n' + methods.join('\n') + '\n}',
  { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText;
const bindings = { ...contracts, ...automation, ...engine, ...lastExit, ...load('app/CoordinatorHelpers') };
const Coordinator = new Function(...Object.keys(bindings), js + '\nreturn Coordinator;')(...Object.values(bindings));
const openings = [];
const applyRoute = native.webEgressRoute;
native.webEgressRoute = (port, id) => { openings.push([port, id]); return applyRoute(port, id); };
const config = { ...engine.createDefaultAutomationConfig(), enabled: true,
  ssidRules: [{ enabled: true, pattern: 'home', matchMode: 'exact', action: 'disable_proxy' }] };
function project(m, c) {
  c.networkEnv = m.getCurrentNetwork();
  c.proxySnapshot = m.snapshot;
  c.evaluateProxyRequirement({ enabled: false, mode: Mode.DIRECT, chainAdvanced: { enabled: false } }, c.networkEnv);
  const view = computeProxyGateView(true, c.proxyRequired, m.snapshot, c.targetMode, WebEgressGate.currentDirectGrant());
  if (view.ready) WebEgressGate.open(c.proxyRequired, m.snapshot.mixedPort, m.snapshot.approvedDirectNetworkId ?? 0,
    m.protectedRouteKey(), undefined, m.snapshot.directGrant);
}
let complete = false;
process.on('beforeExit', () => {
  if (!complete && !process.exitCode) throw Error('network authorization fixture did not settle');
});
(async () => {
  Object.assign(environment, { netId: 1, bearer: 1, ssid: '' });
  const m = new ProxyManagerImpl(log);
  await m.init({}, '/fixture', '/fixture');
  const c = Object.assign(new Coordinator(), {
    proxyManager: m, automationConfig: config, manualDirectIntent: false, manualDirectNetworkKey: '',
    lastExitMode: lastExit.parseLastProxyMode(lastExit.serializeLastProxyMode(Mode.DIRECT)),
    lastExitNetworkKey: 'wifi:<unknown>', targetMode: Mode.DIRECT, proxyRequired: false
  });
  m.getAutomationConfig = async () => config;
  m.subscribe(() => project(m, c));
  project(m, c);
  assert.deepEqual(openings, [], 'cold launch must not grant DIRECT before the first policy resolution');
  assert.equal(c.manualDirectIntent, false, 'persisted DIRECT is not a new manual action');
  await m.applyAutomationNow(false);
  assert.equal(m.lastDecision.ruleLabel, engine.UNKNOWN_WIFI_HOLD_LABEL);
  assert.deepEqual(openings, []);
  console.log('PASS no transient direct authorization on cold start with unknown SSID');
  m.recordManualOverride();
  c.manualDirectIntent = true;
  c.manualDirectNetworkKey = m.getCurrentNetwork().networkKey;
  assert.equal((await m.applyAutomationNow(false)).suppressedByManualOverride, true);
  assert.deepEqual(openings.at(-1), [0, 1], 'a deliberate override remains usable on its original network');
  openings.length = 0;
  environment.netId = 3;
  await m.applyAutomationNow(false);
  await ticks();
  assert.equal(c.manualDirectIntent, false);
  assert.equal(m.lastDecision.suppressedByManualOverride, false);
  assert.deepEqual(openings, [], 'a shared placeholder cannot move an exception to another network');
  console.log('PASS distinct Wi-Fi handles cannot share manual DIRECT');
  const capabilities = connection.getNetCapabilitiesSync;
  connection.getNetCapabilitiesSync = () => ({ bearerTypes: [] });
  environment.netId = 4;
  await m.applyAutomationNow(false);
  await ticks();
  assert.deepEqual(openings, [], 'missing bearer capabilities cannot approve DIRECT');
  assert.equal(m.lastDecision.holdDirect, true);
  connection.getNetCapabilitiesSync = capabilities;
  environment.ssid = 'home';
  await m.applyAutomationNow(false);
  await ticks();
  assert.deepEqual(openings.at(-1), [0, 4], 'a matching SSID must recover without restarting the app');
  console.log('PASS missing bearer remains closed and resolved Wi-Fi recovers');
  openings.length = 0;
  environment.netId = 5;
  environment.ssid = '';
  config.ssidRules = [];
  await m.applyAutomationNow(false);
  await ticks();
  assert.deepEqual(openings.at(-1), [0, 5], 'no SSID rules preserves explicit normal DIRECT behavior');
  config.ssidRules = [{ enabled: true, pattern: 'home', matchMode: 'exact', action: 'disable_proxy' }];
  environment.netId = 6;
  environment.ssid = 'home';
  m.state = m.snapshot.state = State.RUNNING;
  m.mode = m.snapshot.mode = Mode.STANDARD;
  m.snapshot.verifiedExitReady = true;
  m.snapshot.networkTransitionPending = true;
  m.networkObservationSettled = true;
  m.networkHandoffEpoch++;
  const stopKernel = MihomoCore.stop;
  MihomoCore.stop = () => ({ ok: true });
  try {
    await m.applyAutomationNow(false);
  } finally {
    MihomoCore.stop = stopKernel;
  }
  await ticks();
  assert.equal(m.snapshot.state, State.IDLE, m.snapshot.lastError);
  assert.equal(m.snapshot.networkTransitionPending, false);
  assert.equal(m.snapshot.approvedDirectNetworkId, 6,
    'automation-approved DIRECT must carry the current validated network identity');
  assert.deepEqual(openings.at(-1), [0, 6],
    'foreground handoff to a matching direct rule must resume without a tap');
  console.log('PASS foreground auto-disable approves DIRECT only on the validated current network');
  for (const state of [State.RUNNING, State.STARTING, State.STOPPING, State.ERROR]) {
    const snap = { ...m.snapshot, state, approvedDirectNetworkId: 5, verifiedExitReady: true };
    assert.equal(computeProxyGateView(true, false, snap, Mode.DIRECT, m.snapshot.directGrant).ready, false, state);
  }
  for (const id of [undefined, 0, -1, 0.5, NaN]) {
    const snap = { ...m.snapshot, state: State.IDLE, approvedDirectNetworkId: id };
    assert.equal(computeProxyGateView(true, false, snap, Mode.DIRECT, m.snapshot.directGrant).ready, false);
  }
  for (const change of [undefined, { validated: false }, { networkId: 7 }, { networkKey: '' },
    { observation: 0 }, { observation: NaN }, { handoffEpoch: -1 }, { handoffEpoch: 1.5 }]) {
    const directGrant = change && { ...m.snapshot.directGrant, ...change };
    assert.equal(computeProxyGateView(true, false, { ...m.snapshot, directGrant }, Mode.DIRECT, directGrant).ready, false);
    assert.equal(WebEgressGate.open(false, 0, 6, '', undefined, directGrant), false);
  }
  console.log('PASS only a settled IDLE route with a matching validated grant can request DIRECT');
  complete = true;
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
