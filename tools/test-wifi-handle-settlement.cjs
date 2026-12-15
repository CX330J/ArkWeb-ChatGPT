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
  '\nmodule.exports = { root, log, native, NetworkWatcher, WebEgressGate, ProxyManagerImpl, environment, callbacks, timers };', file);
const { root, log, native, NetworkWatcher, WebEgressGate, ProxyManagerImpl, environment, callbacks, timers } = fixture.exports;
const { createDefaultAutomationConfig } = require(path.join(root, 'proxy/core/NetworkAutoRuleEngine.ets'));
const { computeProxyGateView } = require(path.join(root, 'proxy/core/ProxyRecoveryPolicy.ets'));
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
    if (computeProxyGateView(true, false, snap, m.mode).ready) {
      WebEgressGate.open(false, 0, snap.approvedDirectNetworkId ?? 0);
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
    assert.deepEqual(opened.map(x => x[1]), [3]);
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
    assert.deepEqual(opened, [[at + 500, 8]], 'repeated callbacks must not starve a confirmed network');
    m.stopNetworkWatcher();
  }
  console.log('PASS stable same-name reconnect settles once at 500 ms under callback storm');
  {
    const m = await start();
    replaceHandle(9);
    await advance(m, 100);
    m.stopNetworkWatcher();
    await advance(m, 1400);
    assert.deepEqual(opened, [], 'disposed watcher cannot approve a later handle');
  }
  console.log('PASS stopping the watcher invalidates pending approvals');
  complete = true;
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
