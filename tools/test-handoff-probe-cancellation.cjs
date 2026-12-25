// The native request double deliberately does NOT settle on destroy. A stale
// Wi-Fi prewarm must never hold the kernel until its 5-10 second HTTP timeout.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { ProxyManagerImpl, ProxyRuntimeState, ProxyMode, environment, WebEgressGate, log };', file);
const { ProxyManagerImpl, ProxyRuntimeState: State, ProxyMode: Mode, environment, WebEgressGate: gate, log } = harness.exports;
const { http } = require('@kit.NetworkKit');
http.RequestMethod = { GET: 'GET', HEAD: 'HEAD', PUT: 'PUT' };
http.HttpDataType = { STRING: 0 };
const requests = [];
http.createHttp = () => {
  const rec = { destroys: 0 };
  return {
    request(url, options) {
      rec.options = options;
      rec.kind = options.method === 'HEAD' ? 'proof' : url.includes('/delay?') ? 'delay' : 'control';
      requests.push(rec);
      return new Promise((ok, fail) => { rec.ok = ok; rec.fail = fail; });
    },
    destroy() { rec.destroys++; }
  };
};
const flush = () => new Promise(resolve => setImmediate(resolve));
const response = { responseCode: 200, result: '{"delay":37}' };
function create() {
  requests.length = 0;
  Object.assign(environment, { netId: 1, bearer: 1, ssid: 'fixture' });
  const m = new ProxyManagerImpl(log);
  m.state = m.snapshot.state = State.IDLE;
  m.mode = m.standbyProbeMode = Mode.STANDARD;
  m.appForeground = m.autoSilentScreenEnabled = m.standbyProbeActive = true;
  m.autoSilentScreenMinAlive = 10;
  m.snapshot.mixedPort = 7891;
  m.snapshot.controllerPort = 9091;
  m.snapshot.networkTransitionPending = false;
  m.snapshot.approvedDirectNetworkId = 1;
  m.isNetworkOffline = () => false;
  m.getLiveAliveNodeCount = () => 0;
  m.publish = () => {};
  m.silentScreenStandardPass = (gen, target, owns) =>
    m.probeSilentCandidates(['JP1', 'JP2', 'JP3', 'JP4', 'JP5', 'JP6', 'JP7'], gen, false, owns);
  m.schedulePendingLifecycleDrain = () => { m.drained = !m.isKernelLifecycleBusy(); };
  return m;
}
let done = false;
process.on('beforeExit', () => { if (!done && !process.exitCode) throw Error('stuck probe'); });
(async () => {
  await gate.initialize();
  {
    const m = create(), samples = [];
    m.recordMeasuredDelay = (name, delay) => samples.push([name, delay]);
    const probes = [false, true, true].map(cache => m.probeDelay('shared', undefined, 2000, cache));
    assert.equal(requests.length, 1);
    requests[0].ok(response);
    assert.deepEqual(await Promise.all(probes), [37, 37, 37]);
    assert.deepEqual(samples, [['shared', 37]], 'live owners publish a single shared measurement');
  }
  for (const cancelled of [0, 1]) {
    const m = create();
    const owners = [new Set(), new Set()];
    const probes = owners.map(owner => m.probeDelay('shared', undefined, 2000, false, owner));
    assert.equal(requests.length, 1, 'same probe shares a single controller read');
    owners[cancelled].forEach(cancel => cancel());
    assert.equal(await probes[cancelled], -2);
    await flush();
    assert.equal(requests[0].destroys, 0, 'one owner cannot destroy another owner’s request');
    requests[0].ok(response);
    assert.equal(await probes[1 - cancelled], 37);
    assert.equal(requests[0].destroys, 1);
    assert.ok(owners.every(owner => owner.size === 0));
    assert.equal(m.pendingNetworkProbes.size, 0);
  }
  {
    const m = create(), owners = [new Set(), new Set()];
    const probes = owners.map(owner => m.probeDelay('shared', undefined, 2000, true, owner));
    owners.forEach(owner => owner.forEach(cancel => cancel()));
    const replacement = m.probeDelay('shared', undefined, 2000, false);
    assert.equal(requests.length, 2, 'the cancelled flight immediately releases its key');
    assert.deepEqual(await Promise.all(probes), [-2, -2]);
    await flush();
    assert.equal(requests[0].destroys, 1);
    requests[0].ok(response);
    requests[1].ok(response);
    assert.equal(await replacement, 37);
    assert.equal(m.measuredDelays.size, 0, 'late responses cannot populate the delay cache');
    assert.equal(m.pendingNetworkProbes.size, 0);
    console.log('PASS shared controller reads survive either owner leaving and abort on last cancellation');
  }
  {
    const m = create();
    let result;
    const batch = m.runDirectPrewarmBatch(10).then(n => { result = n; });
    await flush();
    assert.equal(m.silentScreenRunning, true);
    assert.equal(requests.length, 6);
    assert.ok(requests.every(r => r.kind === 'delay'));
    Object.assign(environment, { netId: 2, bearer: 2, ssid: '' });
    m.beginNetworkChange(false);
    await flush();
    assert.equal(m.silentScreenRunning, false, 'obsolete probes must not hold the lifecycle lock');
    assert.equal(m.drained, true);
    assert.equal(result, 0);
    assert.equal(m.snapshot.networkTransitionPending, true);
    assert.equal(m.snapshot.verifiedExitReady, false);
    assert.equal(gate.isOpen(), false);
    assert.equal(requests.length, 6, 'no new node after cancellation');
    assert.ok(requests.every(r => r.destroys === 1));
    requests.forEach((r, i) => i % 2 ? r.ok(response) : r.fail(Error('late callback')));
    await batch; await flush();
    assert.equal(m.measuredDelays.size, 0);
    assert.equal(m.silentScreenCycleProbed.size, 0);
    assert.equal(m.pendingNetworkProbes.size, 0);
    console.log('PASS six stalled prewarm requests release before any timer or HTTP completion');
  }
  {
    const m = create(); m.state = m.snapshot.state = State.RUNNING;
    const proof = m.probeWebRoute();
    const write = m.control('/proxies/group', http.RequestMethod.PUT, '{}');
    const read = m.control('/proxies/group');
    assert.equal(requests[0].options.usingProxy.host, '127.0.0.1');
    assert.equal(requests[0].options.usingProxy.port, 7891);
    m.beginNetworkChange(false);
    await flush();
    assert.equal(await proof, -1);
    assert.deepEqual(requests.map(r => r.destroys), [1, 0, 0]);
    requests.forEach(r => r.ok(response));
    assert.equal((await write).ok, true);
    assert.equal((await read).ok, true);
    assert.deepEqual(requests.map(r => r.destroys), [1, 1, 1]);
    assert.equal(m.pendingNetworkProbes.size, 0);
    console.log('PASS revoke web proof only, leave mutations and controller reads serialized');
  }
  {
    const m = create();
    const old = m.probeDelay('JP1');
    m.beginNetworkChange(false); await flush();
    assert.equal(await old, -2);
    const next = m.probeDelay('JP2');
    requests[0].fail(Error('late old abort')); requests[1].ok(response);
    assert.equal(await next, 37);
    assert.equal(m.pendingNetworkProbes.size, 0);
    assert.deepEqual(requests.map(r => r.destroys), [1, 1]);
    console.log('PASS old callbacks cannot cancel a new probe or penalize a healthy candidate');
  }
  {
    const m = create();
    m.watcherStarted = true;
    const outstanding = m.probeDelay('JP3');
    m.stopNetworkWatcher(); await flush();
    assert.equal(await outstanding, -2);
    assert.equal(m.pendingNetworkProbes.size, 0);
    assert.equal(requests[0].destroys, 1);
    console.log('PASS watcher teardown releases pending probes without fallback');
  }
  done = true;
})().catch(err => { console.error(err.stack); process.exitCode = 1; });
