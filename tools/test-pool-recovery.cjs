// Offline regression against this app’s real ArkTS manager and filter.
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const root = path.resolve(__dirname, '..');
// Load only the existing harness setup. Its asynchronous test body is excluded.
const harnessFile = path.join(root, 'tools/test-network-handoff.cjs');
const harnessText = fs.readFileSync(harnessFile, 'utf8');
const boundary = harnessText.indexOf('(async () => {');
assert.ok(boundary >= 0, 'Offline harness setup boundary is missing');
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = Module._nodeModulePaths(path.dirname(harnessFile));
const savedArgv = process.argv;
const compilerFile = process.env.POOL_TYPESCRIPT_JS ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js';
try {
  // The existing harness consumes argv[2] as the compiler filename.
  process.argv = [savedArgv[0], harnessFile, compilerFile];
  harness._compile(harnessText.slice(0, boundary) +
    '\nmodule.exports = { ProxyMode, ProxyRuntimeState, timers };', harnessFile);
} finally {
  process.argv = savedArgv;
}
const { ProxyMode, ProxyRuntimeState, timers } = harness.exports;
const silentLogger = { info() {}, debug() {}, warn() {}, error() {} };
const originalNow = Date.now;
let now = 1000000;
let passed = 0;
let failed = 0;

function syntheticNode(name, index = 0) {
  return {
    name,
    type: 'ss',
    server: 'shared.reserved.test',
    port: 443,
    airport: 'fixture',
    lines: [
      '- name: ' + name,
      '  type: ss',
      '  password: synthetic-fixture-' + index
    ],
    delayMs: -1,
    alive: false
  };
}

function managerFixture(Manager, mode, nodes) {
  const manager = new Manager(silentLogger);
  manager.mode = mode;
  manager.state = ProxyRuntimeState.RUNNING;
  manager.getLoadedNodes = () => nodes;
  manager.getCurrentNetwork = () => ({ networkKey: 'wifi:fixture' });
  manager.isNetworkOffline = () => false;
  manager.publish = () => {};
  manager.scheduleValidatedPoolSave = () => {};
  manager.schedulePendingLifecycleDrain = () => {};
  return manager;
}

async function exhaustedCycleFixture(Manager) {
  const manager = managerFixture(Manager, ProxyMode.STANDARD,
    [syntheticNode('A', 0), syntheticNode('B', 1)]);
  let healthy = false;
  let issued = 0;
  manager.probeDelay = async () => {
    issued++;
    return healthy ? 90 : -1;
  };
  assert.equal(await manager.maybeRunSilentPoolScreen('fixture'), 2,
    'Initial failed cycle should measure both nodes');
  now += 2000;
  assert.equal(await manager.maybeRunSilentPoolScreen('fixture'), 0,
    'Next batch should mark the cycle exhausted');
  assert.equal(issued, 2);
  return {
    manager,
    recover() { healthy = true; },
    issued() { return issued; }
  };
}

async function test(repository, name, body) {
  now += 1000000;
  Date.now = () => now;
  timers.clear();
  try {
    await body();
    passed++;
    console.log('PASS ' + repository + ' ' + name);
  } catch (error) {
    failed++;
    console.error('FAIL ' + repository + ' ' + name);
    console.error(error.message);
  } finally {
    Date.now = originalNow;
    timers.clear();
  }
}

(async () => {
  {
    const repository = path.basename(root);
    const sourceRoot = path.join(root, 'entry/src/main/ets');
    const { ProxyManagerImpl: Manager, SILENT_SCREEN_CYCLE_RESTART_MS } =
      require(path.join(sourceRoot, 'proxy/core/ProxyManager.ets'));
    const { defaultFilterConfig, applyStaticFilters, applyStaticFiltersNeverEmpty } =
      require(path.join(sourceRoot, 'proxy/filter/FilterEngine.ets'));

    await test(repository, 'exhausted cycle retries after cooldown and manual recovery', async () => {
      const automatic = await exhaustedCycleFixture(Manager);
      automatic.recover();
      now += SILENT_SCREEN_CYCLE_RESTART_MS - 1;
      const duringCooldown = await automatic.manager.maybeRunSilentPoolScreen('fixture');
      now += 2;
      const automaticRecovery = await automatic.manager.maybeRunSilentPoolScreen('fixture');

      // Manual recovery must work even before the automatic cooldown expires.
      const manual = await exhaustedCycleFixture(Manager);
      manual.recover();
      const manualRecovery = await manual.manager.triggerSilentPoolScreenNow();

      assert.deepEqual({
        duringCooldown,
        automaticRecovery,
        automaticIssued: automatic.issued(),
        automaticAlive: automatic.manager.getLiveAliveNodeCount(),
        manualRecovery,
        manualIssued: manual.issued(),
        manualAlive: manual.manager.getLiveAliveNodeCount()
      }, {
        duringCooldown: 0,
        automaticRecovery: 2,
        automaticIssued: 4,
        automaticAlive: 2,
        manualRecovery: 2,
        manualIssued: 4,
        manualAlive: 2
      });
    });

    await test(repository, 'name dedupe preserves distinct shared-endpoint configurations', () => {
      const nodes = Array.from({ length: 20 },
        (_, index) => syntheticNode('JP fixture ' + index, index));
      const config = defaultFilterConfig();
      config.dedupeMode = 'name';
      const ordinary = applyStaticFilters(nodes, config);
      const neverEmpty = applyStaticFiltersNeverEmpty(nodes, config);
      assert.deepEqual({
        ordinary: ordinary.kept.length,
        neverEmpty: neverEmpty.kept.length,
        rejected: ordinary.rejected.length
      }, { ordinary: 20, neverEmpty: 20, rejected: 0 });

      // Existing explicit endpoint-dedupe behavior remains intentional here.
      const endpointConfig = defaultFilterConfig();
      endpointConfig.dedupeMode = 'server_port';
      assert.equal(applyStaticFilters(nodes, endpointConfig).kept.length, 1);
      const duplicateName = { ...nodes[1], name: nodes[0].name, server: 'other.reserved.test' };
      assert.equal(applyStaticFilters([nodes[0], duplicateName], config).kept.length, 1);
    });

    await test(repository, 'idle startup restores the matching network before any kernel starts', async () => {
      const node = syntheticNode('original');
      const manager = managerFixture(Manager, ProxyMode.DIRECT, [node]);
      manager.state = ProxyRuntimeState.IDLE;
      const snap = { chainAdvanced: { enabled: true }, automation: {}, autoProbeIntervalSec: 300,
        autoSwitchCooldownSec: 300, autoSwitchEnabled: true };
      manager.settings = { loadAll: async () => snap, getCached: () => snap };
      manager.validatedPool.record(node, '落地出口 | fixture | original', 82, 'wifi:fixture',
        'chained', manager.poolTopologyFingerprint(), now);
      await manager.getAutomationConfig();
      assert.equal(manager.getMeasuredDelays().get('original'), 82);
      assert.equal(manager.getLiveAliveNodeCount(), 1);
      assert.equal(manager.mode, ProxyMode.DIRECT);
      assert.notEqual(manager.snapshot.verifiedExitReady, true);
      manager.getCurrentNetwork = () => ({ networkKey: 'cellular' });
      await manager.getAutomationConfig();
      assert.equal(manager.getMeasuredDelays().has('original'), false);
    });

    await test(repository, 'fresh chain failure replaces restored plain-row mirror', () => {
      const node = syntheticNode('original');
      const chainName = '落地出口 | fixture | original';
      const manager = managerFixture(Manager, ProxyMode.CHAINED, [node]);
      manager.poolTopologyFingerprint = () => 'fixture-topology';
      manager.validatedPool.record(node, chainName, 100, 'wifi:fixture',
        'chained', 'fixture-topology', now);
      manager.restoreValidatedPool([node]);
      manager.liveChainMembers = [chainName];
      assert.equal(manager.getMeasuredDelays().get('original'), 100,
        'Fixture must begin with the restored historical mirror');

      manager.recordMeasuredDelay(chainName, -1);
      const delays = manager.getMeasuredDelays();
      assert.deepEqual({
        chain: delays.get(chainName),
        plainRow: delays.get('original'),
        liveAlive: manager.getLiveAliveNodeCount(),
        persistedSamples: JSON.parse(manager.validatedPool.exportJson()).samples.length
      }, {
        chain: 0,
        plainRow: 0,
        liveAlive: 0,
        persistedSamples: 0
      });

      // A fresh successful measurement must restore both views consistently.
      manager.recordMeasuredDelay(chainName, 75);
      const recovered = manager.getMeasuredDelays();
      assert.equal(recovered.get(chainName), 75);
      assert.equal(recovered.get('original'), 75);
    });
  }
  console.log('RESULT passed=' + passed + ' failed=' + failed);
  process.exitCode = failed > 0 ? 1 : 0;
})().catch(error => {
  Date.now = originalNow;
  console.error(error.stack);
  process.exitCode = 1;
});
