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
const backgroundTaskManager = {
  BackgroundMode: { DATA_TRANSFER: 1 },
  on(_name, callback) { cancelListener = callback; },
  startBackgroundRunning: async () => {},
  stopBackgroundRunning: async () => {},
  getAllContinuousTasks: () => taskLookup ? taskLookup.promise : Promise.resolve([])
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
  keeper.starting = false;
  keeper.continuousTaskId = 0;
  keeper.lifecycleEpoch = 0;
  keeper.cancelListenerBound = false;
  keeper.pending = Promise.resolve();
  timers.clear();
  taskLookup = undefined;
  cancelListener = undefined;
}

async function flush() {
  for (let i = 0; i < 8; i++) await Promise.resolve();
}

(async () => {
  reset();
  taskLookup = deferred();
  const acquiring = keeper.acquire(ctx, true, true);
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
  // A release queued during task discovery must win and remove the system task.
  taskLookup = deferred();
  const starting = keeper.acquire(ctx, true, true);
  await flush();
  const stopping = keeper.release(ctx);
  taskLookup.resolve([{ abilityName: 'EntryAbility', bundleName: 'test.bundle',
    backgroundModes: ['dataTransfer'], continuousTaskId: 10 }]);
  await starting; await stopping;
  assert.equal(keeper.active, false);
  assert.equal(keeper.continuousTaskId, 0);
  assert.equal(timers.size, 0, 'no synthetic progress or renewal timer');

  console.log('Wave 8 BackgroundKeeper race regressions passed.');
})().catch(error => { console.error(error); process.exitCode = 1; });
