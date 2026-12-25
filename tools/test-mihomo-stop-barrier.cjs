'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const source = fs.readFileSync(path.join(root, 'proxy/core/MihomoCore.ets'), 'utf8');
const compiled = ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS }
}).outputText;

const deferred = () => {
  let resolve;
  const promise = new Promise((ok) => { resolve = ok; });
  return { promise, resolve };
};

const timers = new Map();
let nextTimer = 1;
let now = 0;
const realSetTimeout = global.setTimeout;
const realClearTimeout = global.clearTimeout;
const realDateNow = Date.now;
Date.now = () => now;
global.setTimeout = (callback, delay) => {
  const id = nextTimer++;
  timers.set(id, { callback, due: now + Math.max(0, delay) });
  return id;
};
global.clearTimeout = (id) => { timers.delete(id); };

const flush = async () => { for (let i = 0; i < 30; i++) await Promise.resolve(); };
const advance = async (milliseconds) => {
  now += milliseconds;
  let ran = true;
  while (ran) {
    ran = false;
    for (const [id, timer] of [...timers]) {
      if (timer.due <= now) {
        timers.delete(id);
        timer.callback();
        ran = true;
      }
    }
    await flush();
  }
};

const stopped = deferred();
let starts = 0;
const native = {
  coreStart: async () => { starts++; return { ok: true }; },
  coreStop: () => ({ ok: true }),
  coreStopAsync: () => stopped.promise
};
const testModule = { exports: {} };
vm.runInThisContext('(function(require, exports, module) {' + compiled + '\n})',
  { filename: 'proxy/core/MihomoCore.ets' })(
    (id) => {
      if (id === 'libmihomo.so') return { default: native };
      if (id === './ProxyRecoveryPolicy') {
        return { KERNEL_START_RETRY_DELAY_MS: 0, KERNEL_START_STOP_WAIT_MS: 10000,
          KERNEL_STOP_START_GRACE_MS: 0, shouldRetryKernelStart: () => false };
      }
      throw new Error('unexpected dependency ' + id);
    }, testModule.exports, testModule);

(async () => {
  try {
    const { MihomoCore } = testModule.exports;
    const stopTask = MihomoCore.stopAsync();
    let stopSettled = false;
    stopTask.then(() => { stopSettled = true; });
    await flush();
    const firstStart = MihomoCore.start('first.yaml');
    await flush();
    await advance(3999);
    assert.equal(starts, 0, 'replacement start must not overlap a pending native stop');
    await advance(1);
    assert.equal((await firstStart).ok, false, 'wedged stop fails the replacement start closed');
    assert.equal(starts, 0);
    await advance(5998);
    assert.equal(stopSettled, false,
      'stopAsync retains its full 10 s deadline');
    await advance(2);
    assert.equal((await stopTask).ok, false, 'stopAsync reports its own timeout');
    stopped.resolve({ ok: true });
    await flush();
    assert.equal((await MihomoCore.start('recovered.yaml')).ok, true,
      'a later start recovers once the native stop settles');
    assert.equal(starts, 1);
    console.log('Mihomo stop barrier: 5 assertions passed.');
  } finally {
    Date.now = realDateNow;
    global.setTimeout = realSetTimeout;
    global.clearTimeout = realClearTimeout;
  }
})().catch((error) => { console.error(error); process.exitCode = 1; });
