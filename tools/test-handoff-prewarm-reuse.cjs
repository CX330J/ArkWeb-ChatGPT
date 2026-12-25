'use strict';

// Exercise the production manager with the existing deterministic I/O harness.
// No device, subscription data or external network requests are used.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { ProxyManagerImpl, ProxyRuntimeState, ProxyMode, log, environment };', file);
const { ProxyManagerImpl, ProxyRuntimeState: State, ProxyMode: Mode, log, environment } = harness.exports;

async function poolHydration() {
  const m = new ProxyManagerImpl(log);
  let reads = 0;
  m.state = State.IDLE;
  m.busy = true; // Pool restoration is tested separately by the pool suites.
  m.settings = { loadAll: async () => ({ chainAdvanced: { enabled: true }, automation: {} }) };
  m.subs = { getEnabledPooledData: async () => { reads++; } };
  m.applyAutoScheduleValues = () => {};
  m.standbyProbeActive = true;
  m.standbyProbeStartPromise = null;
  await m.getAutomationConfig();
  assert.equal(reads, 0, 'active standby owns the loaded pool');
  m.standbyProbeActive = false;
  m.standbyProbeStartPromise = Promise.resolve();
  await m.getAutomationConfig();
  assert.equal(reads, 0, 'in-flight standby owns the hydration operation');
  m.standbyProbeStartPromise = null;
  await m.getAutomationConfig();
  assert.equal(reads, 1, 'failed or cancelled standby falls back to normal pool loading');
  m.state = State.RUNNING;
  await m.getAutomationConfig();
  assert.equal(reads, 1, 'running kernel keeps its normal pool');
}

async function directApproval() {
  Object.assign(environment, { netId: 10, ssid: 'current' });
  for (const pending of [false, true]) {
    for (const [state, mode, expected] of [
      [State.IDLE, Mode.CHAINED, ''],
      [State.RUNNING, Mode.DIRECT, ''],
      [State.RUNNING, Mode.CHAINED, 'cellular:prior']
    ]) {
      const m = new ProxyManagerImpl(log);
      m.state = state;
      m.mode = mode;
      m.networkObservationSettled = true;
      m.snapshot.networkTransitionPending = pending;
      m.snapshot.verifiedExitReady = true;
      m.verifiedNetworkEpoch = 7;
      m.lastVerifiedRememberedNetworkKey = 'cellular:prior';
      m.networkHandoffEpoch = 7;
      m.isKernelLifecycleBusy = () => false;
      m.evaluateAndApply = async () => ({ action: 'KEEP' });
      m.cancelNetworkRetry = m.publish = m.startStickyHeartbeat = () => {};
      await m.applyNetworkObservation({ online: true, networkKey: 'wifi:current', transport: 'wifi' }, 7, 10);
      assert.equal(m.lastVerifiedRememberedNetworkKey, expected,
        'only direct approval invalidates the prior proxy bearer; pending=' + pending);
      assert.equal(m.snapshot.approvedDirectNetworkId, 10);
      assert.equal(!!m.snapshot.directGrant, state === State.IDLE);
    }
  }
}

(async () => {
  await poolHydration();
  await directApproval();
  console.log('PASS standby hydration ownership, failure fallback and direct bearer invalidation');
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
