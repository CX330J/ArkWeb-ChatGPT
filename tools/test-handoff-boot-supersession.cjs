'use strict';
// Run real startup and retry code with the local controller and transport mocked.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { root, ProxyManagerImpl, ProxyRuntimeState, ProxyMode, environment, log, timers };', file);
const { root, ProxyManagerImpl: Manager, ProxyRuntimeState: State, ProxyMode: Mode,
  environment: env, log, timers } = harness.exports;
const { MihomoCore } = require(path.join(root, 'proxy/core/MihomoCore.ets'));
MihomoCore.statusAsync = async () => ({ ok: true, running: 0 });
MihomoCore.stopAsync = async () => ({ ok: true });
Manager.startKernelBounded = async () => ({ ok: true });
const turn = () => new Promise(resolve => setImmediate(resolve));
function fixture() {
  timers.clear();
  Object.assign(env, { netId: 4, bearer: 2, ssid: '' });
  const m = new Manager(log);
  const calls = { fast: 0, fallback: 0, saves: [], consumed: 0, approved: 0, errors: 0 };
  const settings = { mode: Mode.STANDARD, chainAdvanced: { enabled: false } };
  Object.assign(m, { watcherStarted: true, poolTasksStopped: false, mode: Mode.STANDARD, appForeground: false,
    settings: { loadAll: async () => settings, getCached: () => settings,
      getPendingPreferredNodeSync: () => '', saveEnabled: async value => calls.saves.push(value) },
    subs: { getActiveLoadedNodes: () => [] }, poolViewMode: () => Mode.STANDARD, ensureCoreLoadedAsync: async () => ({ ok: true }),
    buildActiveConfig: async () => ({ ok: true, configPath: 'test', exitGroup: 'exit', mixedPort: 7890,
      controllerPort: 9090, preseededFallbackChains: [], timing: { inputsMs: 1, chainMs: 1, yamlMs: 1, writeMs: 1 } }),
    applyWebProxy: async () => {}, waitForControllerReady: async () => true,
    syncLiveActiveSelection: async () => ({ byGroup: new Map() }), prepareStickyRuntime: async () => {},
    schedulePostBootSilentWarmup() {}, schedulePostBootPoolReplenish() {},
    schedulePendingLifecycleDrain() {}, recordAppliedPool() {},
    consumePendingPreferredNode: async () => { calls.consumed++; },
    tryPipelinedRememberedBoot: async () => { calls.fast++; return false; },
    verifyAndSelectInitialExit: async () => { calls.fallback++; return true; } });
  m.subscribe(s => {
    if (s.verifiedExitReady) calls.approved++;
    if (s.state === State.ERROR) calls.errors++;
  });
  m.beginNetworkChange(true);
  return { m, calls };
}
function move(m, sameIdentity = false) {
  if (!sameIdentity) Object.assign(env, { netId: 8, bearer: 1, ssid: 'fixture-return' });
  m.beginNetworkChange(false);
}
let complete = false;
process.on('beforeExit', () => { if (!complete && !process.exitCode) throw Error('unsettled boot'); });
(async () => {
  for (const point of ['fast', 'preparation', 'normal', 'lateSuccess', 'sameIdentity']) {
    const { m, calls } = fixture();
    if (point === 'preparation') m.prepareStickyRuntime = async () => { move(m); };
    else if (point === 'normal') m.verifyAndSelectInitialExit = async () => { calls.fallback++; move(m); return false; };
    else m.tryPipelinedRememberedBoot = async () => {
      calls.fast++; move(m, point === 'sameIdentity'); return point === 'lateSuccess';
    };
    const ok = await m.enableInternal(false);
    assert.equal(calls.fallback, point === 'normal' ? 1 : 0, point + ': old startup launched a new race');
    assert.equal(calls.fast, point === 'preparation' ? 0 : 1);
    assert.equal(ok, false, 'superseded startup cannot report success');
    assert.equal(m.busy, false);
    assert.equal(m.state, State.RUNNING, 'ready kernel remains available to the new policy owner');
    assert.equal(m.snapshot.verifiedExitReady, false);
    assert.equal(m.snapshot.networkTransitionPending, true);
    assert.equal(m.pendingAutomationEval, true);
    assert.deepEqual(calls.saves, []);
    assert.equal(calls.consumed + calls.approved + calls.errors, 0);
    assert.equal(timers.size, 0);
  }
  console.log('PASS superseded startup yields without a second race, false error, preference loss or egress grant');
  {
    const { m, calls } = fixture();
    assert.equal(await m.enableInternal(false), true);
    assert.equal(calls.fallback, 1);
    assert.equal(calls.consumed, 1);
    assert.deepEqual(calls.saves, [true]);
    assert.equal(m.snapshot.verifiedExitReady, true);
    assert.equal(calls.errors, 0);
  }
  console.log('PASS same-network fallback retains normal verification and persistence');
  for (const stage of ['preparation', 'verification']) {
    const { m, calls } = fixture();
    const stop = async () => { m.stopNetworkWatcher(); return false; };
    if (stage === 'preparation') m.prepareStickyRuntime = stop;
    else m.tryPipelinedRememberedBoot = stop;
    assert.equal(await m.enableInternal(false), false);
    assert.equal(m.snapshot.verifiedExitReady, false);
    assert.equal(m.pendingAutomationEval, false);
    assert.equal(calls.fallback + calls.approved + calls.consumed, 0);
    assert.deepEqual(calls.saves, []);
    assert.equal(m.busy, false);
  }
  console.log('PASS watcher teardown during boot cannot authorize, retry or consume preferences');
  for (const when of ['during', 'backoff', 'handle']) {
    const { m } = fixture();
    m.state = m.snapshot.state = State.RUNNING;
    delete m.verifyAndSelectInitialExit;
    m.hasActiveExitCandidates = () => true;
    m.isNetworkOffline = () => false;
    let runs = 0;
    m.runAutoSelectInternal = async () => { runs++; if (when === 'during') move(m); return false; };
    const result = m.verifyAndSelectInitialExit(m.lifecycleGeneration);
    await turn();
    if (when !== 'during') {
      assert.equal(timers.size, 1, 'same network retains its bounded retry');
      if (when === 'handle') env.netId = 9;
      else move(m);
      const retry = [...timers.values()][0]; timers.clear(); retry.callback();
    }
    assert.equal(timers.size, 0);
    assert.equal(await result, false);
    assert.equal(runs, 1, 'a retry cannot move to the replacement network');
  }
  console.log('PASS network changes during selection and backoff cancel stale retries');
  complete = true;
})().catch(err => { console.error(err.stack); process.exitCode = 1; });
