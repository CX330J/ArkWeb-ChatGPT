'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const file = path.join(__dirname, '../entry/src/main/ets/proxy/core/BackgroundKeeper.ets');
const source = fs.readFileSync(file, 'utf8');
const stripped = source.replace(/^import .*;\r?\n/gm, '');
const compiled = ts.transpileModule(stripped, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 }
}).outputText;

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((r, j) => { resolve = r; reject = j; });
  return { promise, resolve, reject };
}

const timers = new Map();
let timerId = 1;
let cancelListener;
let taskLookup;
let renewal;
const backgroundTaskManager = {
  BackgroundMode: { DATA_TRANSFER: 1 },
  on(_name, callback) { cancelListener = callback; },
  startBackgroundRunning: async () => {},
  stopBackgroundRunning: async () => {},
  getAllContinuousTasks: () => taskLookup ? taskLookup.promise : Promise.resolve([]),
  updateBackgroundRunning: () => renewal.promise
};
const sandbox = {
  exports: {}, common: {}, wantAgent: {
    OperationType: { START_ABILITY: 1 }, WantAgentFlags: { UPDATE_PRESENT_FLAG: 1 },
    getWantAgent: async () => ({})
  }, backgroundTaskManager, appLogger: { info() {}, warn() {} },
  setInterval(callback) { const id = timerId++; timers.set(id, callback); return id; },
  clearInterval(id) { timers.delete(id); }, JSON, Promise, Error, Map
};
vm.runInNewContext(compiled, sandbox, { filename: 'BackgroundKeeper.js' });
const keeper = sandbox.exports.BackgroundKeeper;
const ctx = { abilityInfo: { name: 'EntryAbility', bundleName: 'test.bundle' } };

function reset() {
  keeper.active = false;
  keeper.cachedAgent = {};
  keeper.renewTimer = 0;
  keeper.continuousTaskId = 0;
  keeper.lifecycleEpoch = 0;
  keeper.cancelListenerBound = false;
  keeper.pending = Promise.resolve();
  timers.clear();
  taskLookup = undefined;
  renewal = deferred();
  cancelListener = undefined;
}

async function flush() {
  for (let i = 0; i < 8; i++) await Promise.resolve();
}

(async () => {
  reset();
  taskLookup = deferred();
  const acquiring = keeper.acquire(ctx);
  await flush();
  assert.equal(keeper.active, true, 'system start completes before task discovery');
  cancelListener({ id: 0, reason: 1 });
  taskLookup.resolve([{ abilityName: 'EntryAbility', bundleName: 'test.bundle',
    backgroundModes: ['dataTransfer'], continuousTaskId: 41 }]);
  const acquired = await acquiring;
  assert.equal(acquired.ok, false, 'canceled in-flight acquire reports failure');
  assert.equal(keeper.active, false, 'task discovery cannot revive a canceled acquire');
  assert.equal(timers.size, 0, 'canceled acquire does not arm renewal');

  reset();
  keeper.active = true;
  keeper.lifecycleEpoch = 9;
  keeper.continuousTaskId = 10;
  taskLookup = deferred();
  renewal = deferred();
  keeper.startRenew(ctx);
  const renewalTimer = keeper.renewTimer;
  timers.get(renewalTimer)();
  renewal.reject(new Error('delayed renewal failure'));
  await flush();
  keeper.lifecycleEpoch = 10;
  keeper.continuousTaskId = 11;
  taskLookup.resolve([]);
  await flush();
  assert.equal(keeper.active, true, 'stale renewal lookup cannot clear a newer active task');
  assert.equal(keeper.continuousTaskId, 11, 'stale lookup preserves the newer task id');
  assert.equal(keeper.renewTimer, renewalTimer, 'stale lookup leaves the newer renewal timer intact');

  console.log('Wave 8 BackgroundKeeper race regressions passed.');
})().catch(error => { console.error(error); process.exitCode = 1; });
