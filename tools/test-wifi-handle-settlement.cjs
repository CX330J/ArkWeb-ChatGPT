'use strict';

// Exercise the production watcher with a virtual monotonic timeline.
// The platform can announce the new netId before it publishes the new SSID.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const fixture = new Module(file, module);
fixture.filename = file;
fixture.paths = module.paths;
fixture._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { root, log, kit, native, NetworkWatcher, WebEgressGate, ProxyManagerImpl, environment, callbacks, timers };', file);
const { root, log, native, NetworkWatcher, WebEgressGate, ProxyManagerImpl, environment, callbacks, timers } = fixture.exports;
const { createDefaultAutomationConfig } = require(path.join(root, 'proxy/core/NetworkAutoRuleEngine.ets'));
const { computeProxyGateView } = require(path.join(root, 'proxy/core/ProxyRecoveryPolicy.ets'));
const { ProxyRuntimeState, ProxyMode } = require(path.join(root, 'contracts/ProxyContracts.ets'));
const config = { ...createDefaultAutomationConfig(), enabled: true,
  ssidRules: [{ enabled: true, pattern: 'home', matchMode: 'exact', action: 'disable_proxy' }] };
let now = 1000, next = 0;
Date.now = () => now;
global.setTimeout = (callback, delay) => {
  timers.set(++next, { at: now + delay, callback, delay });
  return next;
};
const opened = [];
const route = native.webEgressRoute;
native.webEgressRoute = (port, id) => { if (port === 0) opened.push([now, id]); return route(port, id); };
async function settle(m) {
  await m.networkEvaluationTail;
  await new Promise(resolve => setImmediate(resolve));
}
async function advance(m, ms) {
  const end = now + ms;
  for (let count = 0; ; count++) {
    assert.ok(count < 40, 'unbounded watcher recheck');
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
async function start() {
  NetworkWatcher.stop();
  timers.clear();
  Object.assign(environment, { netId: 1, bearer: 1, ssid: 'home' });
  const m = new ProxyManagerImpl(log);
  m.getAutomationConfig = async () => config;
  m.subscribe(snap => {
    if (computeProxyGateView(true, false, snap, m.mode, WebEgressGate.currentDirectGrant()).ready) {
      WebEgressGate.open(false, 0, snap.approvedDirectNetworkId ?? 0, '', undefined, snap.directGrant);
    }
  });
  m.startNetworkWatcher();
  await settle(m);
  assert.equal(opened.at(-1)?.[1], 1);
  opened.length = 0;
  return m;
}
const replaceHandle = id => { environment.netId = id; callbacks.netAvailable({ netId: id }); };
let complete = false;
process.on('beforeExit', () => {
  if (!complete && !process.exitCode) throw Error('unsettled watcher verification');
});
(async () => {
  await WebEgressGate.initialize();
  for (const force of [false, true]) {
    const m = await start();
    replaceHandle(2);
    await advance(m, 90);
    if (force) NetworkWatcher.refreshNow();
    await advance(m, 210);
    assert.deepEqual(opened, [], 'old SSID granted DIRECT in the first 300ms');
    environment.ssid = '<unknown ssid>';
    await advance(m, 1050);
    assert.deepEqual(opened, [], 'unresolved network cannot inherit old DIRECT');
    assert.equal(m.snapshot.networkTransitionPending, false);
    environment.ssid = 'home';
    callbacks.wifiConnectionChange(1);
    await advance(m, 1250);
    assert.equal(opened.at(-1)?.[1], 2, 'valid SSID recovers');
    m.stopNetworkWatcher();
  }
  console.log('PASS 300 ms stale SSID, missing follow-up event and forced refresh never grant DIRECT');
  {
    const m = await start();
    replaceHandle(2);
    await advance(m, 280);
    replaceHandle(3);
    await advance(m, 260);
    assert.deepEqual(opened, [], 'a second handle cannot reuse the first confirmation deadline');
    await advance(m, 400);
    assert.deepEqual(opened, [], 'a replacement handle cannot inherit its previous SSID');
    m.stopNetworkWatcher();
  }
  console.log('PASS a replacement handle owns its own confirmation timer');
  {
    const m = await start();
    const at = now;
    replaceHandle(8);
    for (let i = 0; i < 20; i++) {
      await advance(m, 20);
      callbacks.netCapabilitiesChange({ netHandle: { netId: 8 } });
    }
    await advance(m, 200);
    assert.deepEqual(opened, [], 'callback storms cannot turn a replacement handle stale SSID into DIRECT');
    m.stopNetworkWatcher();
  }
  console.log('PASS stable same-name reconnect settles once at 500 ms under callback storm');
  {
    const m = await start();
    m.getAutomationConfig = async () => ({ ...config, cellularAction: 'enable_standard' });
    m.enableInternal = async () => {
      m.state = m.snapshot.state = ProxyRuntimeState.ERROR;
      return false;
    };
    m.disableInternal = async () => {
      m.state = m.snapshot.state = ProxyRuntimeState.IDLE;
      m.mode = m.snapshot.mode = ProxyMode.DIRECT;
    };
    Object.assign(environment, { netId: 2, bearer: 2, ssid: '' });
    callbacks.netAvailable({ netId: 2 });
    await advance(m, 500);
    assert.equal(m.state, ProxyRuntimeState.ERROR, 'validated cellular settles after the handoff window and leaves the gate blocked on failure');
    assert.deepEqual(opened, [], 'failed cellular handoff does not reopen DIRECT');
    Object.assign(environment, { netId: 3, bearer: 1, ssid: 'home' });
    callbacks.netAvailable({ netId: 3 });
    await advance(m, 160);
    assert.equal(m.state, ProxyRuntimeState.IDLE, 'known Wi-Fi disable policy recovers from ERROR');
    assert.deepEqual(opened.map(route => route[1]), [3],
      'same-SSID Wi-Fi on a new handle opens DIRECT after stable confirmation');
    m.stopNetworkWatcher();
  }
  console.log('PASS failed cellular handoff recovers on same-SSID Wi-Fi with a new handle');
  {
    const m = await start();
    replaceHandle(9);
    await advance(m, 100);
    m.stopNetworkWatcher();
    await advance(m, 1400);
    assert.deepEqual(opened, [], 'disposed watcher cannot approve a later handle');
  }
  console.log('PASS stopping the watcher invalidates pending approvals');
  const wifi = fixture.exports.kit['@kit.ConnectivityKit'].wifiManager;
  let active = false, linked = false;
  wifi.isWifiActive = () => active;
  wifi.isConnected = () => linked;
  {
    const m = await start();
    const before = now;
    // At DISABLING the OS can still report the previous default, name and link.
    active = linked = true;
    callbacks.wifiStateChange?.(3);
    assert.equal(WebEgressGate.isWaitingForRoute(), true, 'close synchronously on DISABLING');
    assert.equal(m.snapshot.networkTransitionPending, true);
    assert.equal(NetworkWatcher.queryCurrentEnvironment().online, false);
    const epoch = WebEgressGate.generation();
    callbacks.wifiStateChange(3);
    callbacks.wifiStateChange(0);
    callbacks.netCapabilitiesChange({ netHandle: { netId: 1 } });
    await advance(m, 430);
    NetworkWatcher.refreshNow();
    await advance(m, 200);
    assert.deepEqual(opened, [], 'same-handle Wi-Fi is not authoritative while its radio closes');
    assert.equal(WebEgressGate.generation(), epoch, 'duplicates must not cut transport twice');
    active = linked = false;
    Object.assign(environment, { netId: 2, bearer: 2, ssid: '' });
    callbacks.netAvailable({ netId: 2 });
    await advance(m, 500);
    assert.equal(m.networkObservationSettled, true, 'validated cellular settles after the handoff window, without Wi-Fi SSID confirmation');
    assert.equal(NetworkWatcher.queryCurrentEnvironment().online, true);
    assert.equal(now - before, 1130);
    assert.deepEqual(opened, []);
    m.stopNetworkWatcher();
  }
  console.log('PASS radio closing cuts before stale Wi-Fi metadata and cellular bypasses the radio guard');
  {
    const m = await start();
    active = linked = false;
    callbacks.wifiStateChange(0);
    await advance(m, 2500);
    assert.deepEqual(opened, [], 'disabled radio must reject the cached Wi-Fi name');
    assert.equal(NetworkWatcher.queryCurrentEnvironment().online, false);
    active = true;
    callbacks.wifiStateChange(2);
    callbacks.wifiStateChange(1);
    await advance(m, 900);
    assert.deepEqual(opened, [], 'radio enabled alone does not approve an unassociated link');
    linked = true;
    callbacks.wifiConnectionChange(1);
    await advance(m, 1300);
    assert.equal(opened.at(-1)?.[1], 1, 'the returning original handle confirms through matching reads');
    m.stopNetworkWatcher();
  }
  console.log('PASS a stale disabled handle and an enabled but disconnected radio cannot authorize direct');
  {
    const m = await start();
    const stale = callbacks.wifiStateChange;
    active = linked = true;
    callbacks.wifiStateChange(3);
    await advance(m, 1100);
    assert.deepEqual(opened, []);
    await advance(m, 1400);
    assert.equal(opened.at(-1)?.[1], 1, 'the original handle confirms its stable SSID after shutdown cancellation');
    m.stopNetworkWatcher();
    assert.equal(timers.size, 0, 'no radio watchdog left behind');
    const nextManager = await start();
    stale(3);
    assert.equal(WebEgressGate.isWaitingForRoute(), false, 'old registration ignored');
    callbacks.wifiStateChange(3);
    nextManager.stopNetworkWatcher();
    await advance(nextManager, 2000);
    assert.deepEqual(opened, []);
  }
  console.log('PASS canceled shutdown recovers, old registrations and disposed timers stay inert');
  {
    const on = wifi.on, off = wifi.off;
    const removed = [];
    wifi.on = (event, listener) => {
      if (event === 'wifiStateChange') throw Error('no radio channel');
      on(event, listener);
    };
    wifi.off = (event, listener) => removed.push([event, listener]);
    const m = await start();
    const ownLink = callbacks.wifiConnectionChange;
    ownLink(0);
    assert.equal(WebEgressGate.isWaitingForRoute(), true, 'link channel survives optional registration failure');
    m.stopNetworkWatcher();
    assert.deepEqual(removed, [['wifiConnectionChange', ownLink]], 'only the owner callback is removed');
    wifi.on = on;wifi.off = off;
  }
  console.log('PASS unavailable radio channel keeps the link and default-network callbacks intact');
  complete = true;
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
