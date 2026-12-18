// Verify deterministic caps and topology pruning for sticky proxy health state.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.PerformanceAnalysisKit') {
    return { hilog: { info() {}, debug() {}, warn() {}, error() {}, fatal() {} } };
  }
  return originalLoad.call(this, name, parent, main);
};
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const {
  StickyHealthController,
  PoolTier,
  STICKY_MAX_TRACKED_NODES,
  STICKY_MAX_TRACKED_HOSTS,
  STICKY_MAX_HISTORY_PER_NODE
} = require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
let now = 1000;
const controller = new StickyHealthController(() => now, {
  ...require(path.join(root, 'proxy/chain/StickyHealthController.ets')).DEFAULT_MOBILE_STICKY_POLICY,
  historyMax: 100000
});
const meta = (name, host) => ({
  name, frontName: name, frontHost: host, provider: 'provider', tier: PoolTier.NEAR
});

controller.setTopology([meta('live', 'live-host')], []);
for (let i = 0; i < STICKY_MAX_TRACKED_NODES + 40; i++) {
  controller.recordProbe('node-' + i, 100 + i);
}
assert.ok(controller.history.size <= STICKY_MAX_TRACKED_NODES);
assert.ok(controller.nodeState.size <= STICKY_MAX_TRACKED_NODES);
assert.ok(controller.hostState.size <= STICKY_MAX_TRACKED_HOSTS);
assert.equal(controller.history.has('node-0'), false, 'oldest transient history is evicted first');
assert.equal(controller.nodeState.has('node-0'), false, 'oldest transient reputation is evicted first');

for (let i = 0; i < STICKY_MAX_HISTORY_PER_NODE + 30; i++) {
  now++;
  controller.recordProbe('live', 100 + i);
}
assert.equal(controller.history.get('live').length, STICKY_MAX_HISTORY_PER_NODE);

controller.setTopology([meta('replacement', 'replacement-host')], []);
assert.equal(controller.history.has('live'), false);
assert.equal(controller.nodeState.has('live'), false);
assert.equal(controller.hostState.has('live-host'), false);
assert.equal(controller.abandoned.size, 0);

const entries = Array.from({ length: STICKY_MAX_TRACKED_NODES + 40 }, (_, i) => ({
  name: 'persisted-' + i, ewmaFail: 0.5, failStreak: 2, lastFailureAt: now
}));
const hosts = Array.from({ length: STICKY_MAX_TRACKED_HOSTS + 40 }, (_, i) => ({
  host: 'persisted-host-' + i, ewmaFail: 0.5, failStreak: 2,
  lastFailureAt: now, lastProbeAt: now, lastOkAt: now
}));
controller.importStateJson(JSON.stringify({ nodeState: entries, hostState: hosts }));
assert.equal(controller.nodeState.size, STICKY_MAX_TRACKED_NODES);
assert.equal(controller.hostState.size, STICKY_MAX_TRACKED_HOSTS);
assert.equal(controller.backoffUntil.size, 0, 'state restore clears derived runtime backoff');
Module._load = originalLoad;
console.log('PASS proxy-chain map/history bounds and deterministic pruning');
