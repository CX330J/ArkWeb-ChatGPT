'use strict';

// Production watcher, rule engine and manager, with virtual time and a record
// of every native route request. No real devices, sockets or persistent data.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = module.paths;
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { root, log, native, NetworkWatcher, WebEgressGate, ProxyManagerImpl, environment, callbacks, timers };', file);
const { root, log, native, NetworkWatcher: watcher, WebEgressGate: gate, ProxyManagerImpl,
  environment: net, callbacks, timers } = harness.exports;
const load = name => require(path.join(root, name + '.ets'));
const { ProxyMode: Mode, ProxyRuntimeState: State } = load('contracts/ProxyContracts');
const { computeProxyGateView } = load('proxy/core/ProxyRecoveryPolicy');
const { createDefaultAutomationConfig } = load('proxy/core/NetworkAutoRuleEngine');
const { MihomoCore } = load('proxy/core/MihomoCore');
const home = { enabled: true, pattern: 'home', matchMode: 'exact', action: 'disable_proxy' };
const opened = [];
let now = 1000, serial = 0, enables = 0;
Date.now = () => now;
global.setTimeout = (callback, delay) => {
  timers.set(++serial, { at: now + delay, callback });
  return serial;
};
const route = native.webEgressRoute;
native.webEgressRoute = (port, id) => {
  opened.push([now, port, id]);
  return route(port, id);
};
const direct = () => opened.filter(row => row[1] === 0);
async function settle(m) {
  await m.networkEvaluationTail;
  await new Promise(resolve => setImmediate(resolve));
}
async function advance(m, ms) {
  const end = now + ms;
  for (let count = 0; ; count++) {
    assert.ok(count < 40, 'unbounded network retry');
    const job = [...timers].filter(([, t]) => t.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
    if (!job) break;
    timers.delete(job[0]);
    now = job[1].at;
    job[1].callback();
    await settle(m);
  }
  now = end;
  await settle(m);
}
async function start(ssid = 'home') {
  watcher.stop();
  timers.clear();
  gate.block();
  opened.length = 0;
  enables = 0;
  Object.assign(net, { netId: 1, bearer: 1, ssid });
  const config = { ...createDefaultAutomationConfig(), enabled: true,
    respectManualOverrideUntilNetworkChanges: true, ssidRules: [{ ...home }],
    cellularAction: 'enable_standard', defaultWifiAction: 'enable_standard' };
  const settings = { automation: config, chainAdvanced: { enabled: false } };
  const m = new ProxyManagerImpl(log);
  m.settings = { getCached: () => settings, loadAll: async () => settings,
    saveAutomation: async value => { settings.automation = value; }, saveEnabled: async () => {} };
  m.getAutomationConfig = async () => settings.automation;
  m.setModeInternal = async mode => { m.mode = m.snapshot.mode = mode; };
  m.enableInternal = async () => {
    enables++;
    m.snapshot.verifiedExitReady = true;
    m.verifiedNetworkEpoch = m.networkHandoffEpoch;
    m.publish(State.RUNNING);
    return true;
  };
  m.snapshot.mixedPort = 7891;
  m.subscribe(s => {
    const proxy = s.state === State.RUNNING;
    if (computeProxyGateView(true, proxy, s, m.mode, gate.currentDirectGrant()).ready) {
      gate.open(proxy, s.mixedPort, s.approvedDirectNetworkId ?? 0, 'fixture', undefined, s.directGrant);
    }
  });
  m.startNetworkWatcher();
  await settle(m);
  if (ssid) assert.equal(direct().at(-1)?.[2], 1);
  else assert.deepEqual(direct(), []);
  opened.length = 0;
  return m;
}
async function resume(m) {
  m.reconcileNetwork();
  await m.applyAutomationNow(false);
  await settle(m);
}
let finished = false;
process.on('beforeExit', () => {
  if (!finished && !process.exitCode) throw Error('unsettled foreground network fixture');
});
(async () => {
  await gate.initialize();
  {
    const m = await start();
    net.netId = 2;
    await resume(m);
    assert.equal(gate.isOpen(), false);
    assert.equal(m.snapshot.approvedDirectNetworkId ?? 0, 0);
    await advance(m, 300);
    net.ssid = '';
    await advance(m, 900);
    assert.deepEqual(direct(), [], 'foreground cannot grant the old SSID even transiently');
    assert.equal(m.snapshot.networkTransitionPending, false);
    net.ssid = 'home';
    callbacks.wifiConnectionChange(1);
    await advance(m, 1200);
    assert.deepEqual(direct().map(x => x[2]), [2]);
    console.log('PASS resume before raw callbacks holds stale metadata and recovers on a confirmed SSID');
  }
  {
    const m = await start();
    const at = now;
    net.netId = 2;
    await m.applyAutomationNow(false);
    for (let i = 0; i < 9; i++) {
      await advance(m, 50);
      await resume(m);
      watcher.refreshNow();
      callbacks.netCapabilitiesChange({ netHandle: { netId: 2 } });
    }
    assert.deepEqual(direct(), []);
    await advance(m, 51);
    assert.deepEqual(direct(), [], 'the prior handle SSID is held UNKNOWN after the bounded confirmation');
    await advance(m, 1200);
    console.log('PASS explicit policy, raw event and foreground share one bounded deadline');
    m.stopNetworkWatcher();
    assert.equal(timers.size, 0, 'stop clears any follow-up work after the bounded hold');
  }
  {
    const m = await start();
    net.netId = 2;
    net.ssid = '';
    callbacks.netAvailable({ netId: 2 });
    await advance(m, 65);
    net.ssid = 'home';
    await advance(m, 15);
    await resume(m);
    await advance(m, 375);
    assert.deepEqual(direct(), [], 'the old name first appeared after the raw callback');
    net.ssid = 'different';
    await advance(m, 800);
    assert.deepEqual(direct(), []);
    assert.equal(m.state, State.RUNNING);
    assert.equal(enables, 1);
    console.log('PASS initial empty SSID cannot smuggle a previous name through debounce');
  }
  {
    const m = await start();
    net.netId = 2;
    await resume(m);
    await advance(m, 425);
    net.netId = 3;
    const at = now;
    await resume(m);
    await advance(m, 499);
    assert.deepEqual(direct(), []);
    await advance(m, 1);
    assert.deepEqual(direct(), [], 'a replacement handle with the old SSID stays held without a fresh identity');
    console.log('PASS a second unseen network gets its own confirmation and discards the first timer');
  }
  for (const event of [false, true]) {
    const m = await start();
    net.netId = 2;
    await resume(m);
    await advance(m, 60);
    Object.assign(net, { netId: 3, bearer: 2, ssid: '' });
    const at = now;
    if (event) callbacks.netAvailable({ netId: 3 });
    else await resume(m);
    await advance(m, 500);
    assert.equal(enables, 1);
    assert.equal(m.state, State.RUNNING);
    assert.ok(opened.some(([t, port]) => t <= at + 500 && port === 7891));
    await advance(m, 1200);
    assert.deepEqual(direct(), []);
    assert.equal(m.snapshot.networkTransitionPending, false);
  }
  console.log('PASS cellular preempts confirmation with or without a new callback');
  {
    const m = await start();
    net.netId = 2;
    await resume(m);
    const next = { ...m.settings.getCached().automation, ssidRules: [] };
    await m.saveAutomationConfig(next);
    await m.applyAutomationNow(true);
    assert.deepEqual(direct(), []);
    await advance(m, 501);
    assert.notEqual(m.state, State.RUNNING, 'a deleted rule cannot be restored from a stale SSID');
    assert.equal(enables, 0, 'the removed SSID rule is never enabled from an unresolved network');
    assert.deepEqual(direct(), []);
    console.log('PASS deleting the rule during confirmation cannot revive the removed grant');
  }
  {
    const m = await start('');
    m.recordManualOverride();
    await m.applyAutomationNow(false);
    assert.equal(direct().at(-1)?.[2], 1);
    opened.length = 0;
    callbacks.netLost({ netId: 9 });
    callbacks.netCapabilitiesChange({ netHandle: { netId: 1 } });
    await advance(m, 1150);
    assert.ok(m.hasCurrentManualOverride(m.getCurrentNetwork().networkKey));
    assert.equal(gate.isOpen(), true, 'irrelevant metadata did not interrupt the override');
    opened.length = 0;
    net.netId = 2;
    callbacks.netAvailable({ netId: 2 });
    net.netId = 1;
    callbacks.netAvailable({ netId: 1 });
    await advance(m, 1250);
    assert.deepEqual(direct(), [], 'A-B-A cannot resurrect a manual exception');
    assert.equal(m.lastDecision.suppressedByManualOverride, false);
    assert.equal(gate.isOpen(), false);
    m.recordManualOverride();
    await m.applyAutomationNow(false);
    assert.equal(m.lastDecision.suppressedByManualOverride, true);
    assert.equal(direct().at(-1)?.[2], 1);
    console.log('PASS old manual exception expires on the raw change, new same-network intent still works');
  }
  {
    const m = await start();
    net.netId = 2;
    await resume(m);
    const stop = MihomoCore.stopAsync;
    MihomoCore.stopAsync = async () => ({ ok: true });
    try {
      await m.disable();
      assert.deepEqual(direct(), []);
      await advance(m, 250);
      net.ssid = '';
      await advance(m, 1200);
      assert.deepEqual(direct(), [], 'stopping while identity was unresolved cannot authorize a new unknown SSID');
      assert.equal(m.snapshot.approvedDirectNetworkId ?? 0, 0);
    } finally { MihomoCore.stopAsync = stop; }
    console.log('PASS manual stop cannot grant an unresolved replacement network');
  }
  {
    const m = await start();
    Object.assign(net, { netId: 2, ssid: '' });
    callbacks.netAvailable({ netId: 2 });
    const original = MihomoCore.stopAsync;
    MihomoCore.stopAsync = async () => ({ ok: true });
    try {
      await m.disable();
      await m.applyAutomationNow(false);
      await advance(m, 79);
      assert.deepEqual(direct(), [], 'an explicit stop cannot bypass an unfinished raw debounce');
      net.ssid = 'home';
      await advance(m, 1);
      assert.deepEqual(direct(), [], 'no grant when the old name appears at the 80 ms read');
      await advance(m, 499);
      assert.deepEqual(direct(), []);
      await advance(m, 1);
      assert.deepEqual(direct(), [], 'the prior SSID is not authorized on the replacement handle');
      await advance(m, 500);
      assert.equal(m.lastDecision.suppressedByManualOverride, false, 'initial anonymous intent expired');
      assert.equal(m.snapshot.approvedDirectNetworkId ?? 0, 0);
    } finally { MihomoCore.stopAsync = original; }
    console.log('PASS manual stop and explicit evaluation cannot shorten identity confirmation');
  }
  {
    const m = await start();
    m.settings.getCached().automation.ssidRules.push({ ...home, pattern: 'other' });
    Object.assign(net, { netId: 2, ssid: 'other' });
    callbacks.netAvailable({ netId: 2 });
    const stop = MihomoCore.stopAsync;
    MihomoCore.stopAsync = async () => ({ ok: true });
    try {
      await m.disable();
      assert.deepEqual(direct(), []);
      const queued = [...timers.values()].find(t => t.at === now + 80);
      assert.ok(queued);
      queued.callback();
      m.stopNetworkWatcher();
      await settle(m);
      assert.deepEqual(direct(), [], 'a callback already queued by a stopped watcher cannot reopen transport');
      assert.equal(gate.isOpen(), false);
      m.startNetworkWatcher();
      await settle(m);
      assert.deepEqual(direct().map(row => row[2]), [2], 'a new registration can authorize its own route');
      m.stopNetworkWatcher();
    } finally { MihomoCore.stopAsync = stop; }
    console.log('PASS a stopped watcher cannot resurrect a queued direct approval after manual teardown');
  }
  {
    const m = await start();
    const at = now;
    callbacks.wifiConnectionChange(1);
    assert.equal(gate.isOpen(), false);
    for (let i = 0; i < 11; i++) {
      await advance(m, 50);
      await resume(m);
      watcher.refreshNow();
      callbacks.netCapabilitiesChange({ netHandle: { netId: 1 } });
    }
    assert.ok(direct().length > 0, 'two matching reads confirm the same handle early');
    assert.ok(direct().every(row => row[2] === 1));
    assert.ok(direct()[0][0] <= at + 200);
    m.stopNetworkWatcher();
    assert.equal(timers.size, 0);
    console.log('PASS forced reads and callback storms preserve the one-shot same-handle Wi-Fi recheck');
  }
  {
    const m = await start();
    net.ssid = '';
    callbacks.netCapabilitiesChange({ netHandle: { netId: 1 } });
    await advance(m, 55);
    net.ssid = 'home';
    await advance(m, 25);
    await resume(m);
    assert.deepEqual(direct(), [], 'same-handle anonymous-to-old SSID must not grant at 80 ms');
    net.ssid = 'different';
    await advance(m, 300);
    await advance(m, 880);
    assert.deepEqual(direct(), []);
    assert.equal(m.state, State.RUNNING);
    m.stopNetworkWatcher();
    console.log('PASS an anonymous same-handle callback cannot restore a stale name at 80 ms');
  }
  {
    const m = await start();
    Object.assign(net, { netId: 2, ssid: 'new-wifi-identity' });
    const at = now;
    callbacks.netAvailable({ netId: 2 });
    assert.equal(gate.isOpen(), false, 'new Wi-Fi identity closes the old route synchronously');
    await advance(m, 79);
    assert.deepEqual(opened, [], 'new Wi-Fi identity still passes the 80 ms confirmation');
    await advance(m, 1);
    assert.ok(opened.some(([t, port]) => t === at + 80 && port === 7891),
      'confirmed new SSID starts the verified proxy route at the 80 ms debounce');
    m.stopNetworkWatcher();
    console.log('PASS confirmed new Wi-Fi identity uses the 80 ms online debounce');
  }
  watcher.stop();
  finished = true;
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
