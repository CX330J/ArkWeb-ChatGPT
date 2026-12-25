'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const log = { info() {}, debug() {}, warn() {}, error() {}, fatal() {} };
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return name === '@kit.PerformanceAnalysisKit' ? { hilog: log } : originalLoad.call(this, name, parent, main);
};
const root = path.resolve(__dirname, '../entry/src/main/ets');
const { ProxyProbeScheduler, ProbePriority } =
  require(path.join(root, 'proxy/core/ProxyProbeScheduler.ets'));
const {
  buildFastAutoSelectShortlist, confirmedAutoSelectUpgrade
} = require(path.join(root, 'proxy/core/FastAutoSelectPolicy.ets'));
const deferred = () => {
  let resolve;
  const promise = new Promise(yes => { resolve = yes; });
  return { promise, resolve };
};
const tick = () => new Promise(resolve => setImmediate(resolve));
let passed = 0;
async function check(name, body) {
  await body();
  passed++;
  console.log('PASS ' + name);
}

(async () => {
  await check('deduplicates node, URL and network epoch', async () => {
    const scheduler = new ProxyProbeScheduler();
    scheduler.configure(1, 7, false, true);
    let calls = 0;
    const gate = deferred();
    const execute = () => { calls++; return gate.promise; };
    const first = scheduler.probe('N1', 'https://probe.test', 7, 200, ProbePriority.ACTIVE,
      execute, () => true);
    const duplicate = scheduler.probe('N1', 'https://probe.test', 7, 200, ProbePriority.USER,
      execute, () => true);
    assert.equal(calls, 2);
    gate.resolve(31);
    assert.deepEqual(await Promise.all([first, duplicate]), [31, 31]);
  });

  await check('shared work checks each owner at dispatch and completion', async () => {
    for (const queued of [false, true]) {
      const scheduler = new ProxyProbeScheduler();
      scheduler.configure(1, 7, false, false);
      const release = deferred(), result = deferred();
      if (queued) {
        for (const name of ['A', 'B']) {
          scheduler.probe(name, 'u', 7, 1000, ProbePriority.ACTIVE, () => release.promise, () => true);
        }
      }
      const live = [true, true, true];
      let reads = 0;
      const probes = live.map((_, i) => scheduler.probe('shared', 'u', 7, 1000, ProbePriority.ACTIVE,
        () => { reads++; return result.promise; }, () => live[i]));
      live[0] = false;
      release.resolve(17);
      await tick();
      assert.equal(reads, 1);
      live[2] = false;
      result.resolve(29);
      assert.deepEqual(await Promise.all(probes), [-2, 29, -2]);
    }
  });

  await check('uses 8 one-hop, 4 two-hop and reduced background admission', async () => {
    const scheduler = new ProxyProbeScheduler();
    scheduler.configure(1, 1, false, true);
    assert.equal(scheduler.concurrency(), 8);
    scheduler.configure(1, 1, true, true);
    assert.equal(scheduler.concurrency(), 4);
    scheduler.configure(1, 1, false, false);
    assert.equal(scheduler.concurrency(), 2);
  });

  await check('user probes preempt queued reserves', async () => {
    const scheduler = new ProxyProbeScheduler();
    scheduler.configure(1, 1, false, true);
    const active = [];
    for (let i = 0; i < 8; i++) {
      const gate = deferred();
      active.push(gate);
      scheduler.probe('active-' + i, 'u', 1, 1000, ProbePriority.ACTIVE,
        () => gate.promise, () => true);
    }
    let reserveStarted = false;
    const reserve = scheduler.probe('reserve', 'u', 1, 1000, ProbePriority.RESERVE,
      async () => { reserveStarted = true; return 1; }, () => true);
    const userGate = deferred();
    const user = scheduler.probe('user', 'u', 1, 1000, ProbePriority.USER,
      () => userGate.promise, () => true);
    assert.equal(await reserve, -3);
    active[0].resolve(10);
    await tick();
    userGate.resolve(20);
    assert.equal(await user, 20);
    assert.equal(reserveStarted, false);
    for (let i = 1; i < active.length; i++) active[i].resolve(10);
  });

  await check('stale generation completion cannot remove a newer same-key flight', async () => {
    const scheduler = new ProxyProbeScheduler();
    scheduler.configure(1, 1, false, true);
    const oldGate = deferred();
    const old = scheduler.probe('same', 'u', 1, 1000, ProbePriority.NORMAL,
      () => oldGate.promise, () => true);
    scheduler.configure(2, 1, false, true);
    assert.equal(await old, -2, 'generation changes should promptly settle stale waiters');
    const newGate = deferred();
    let newStarted = false;
    const fresh = scheduler.probe('same', 'u', 1, 1000, ProbePriority.USER,
      () => { newStarted = true; return newGate.promise; }, () => true);
    oldGate.resolve(44);
    assert.equal(await old, -2);
    await tick();
    assert.equal(newStarted, true);
    newGate.resolve(33);
    assert.equal(await fresh, 33);
    oldGate.resolve(44);
    assert.equal(await old, -2);
  });

  await check('bounds backlog and rejects obsolete network epochs', async () => {
    const scheduler = new ProxyProbeScheduler();
    scheduler.configure(1, 2, false, true);
    assert.equal(await scheduler.probe('wrong-epoch', 'u', 1, 100,
      ProbePriority.ACTIVE, async () => 9, () => true), -2);
    const gates = [];
    for (let i = 0; i < 8; i++) {
      const gate = deferred();
      gates.push(gate);
      scheduler.probe('busy-' + i, 'u', 2, 1000, ProbePriority.ACTIVE,
        () => gate.promise, () => true);
    }
    const queued = [];
    for (let i = 0; i < 256; i++) {
      queued.push(scheduler.probe('queued-' + i, 'u', 2, 1000, ProbePriority.NORMAL,
        async () => 1, () => true));
    }
    assert.equal(await scheduler.probe('overflow', 'u', 2, 1000, ProbePriority.NORMAL,
      async () => 1, () => true), -3);
    scheduler.configure(2, 3, false, true);
    assert.ok((await Promise.all(queued)).every(value => value === -3));
    for (const gate of gates) gate.resolve(11);
  });

  await check('resolves a probe by its wall deadline even if its executor never settles', async () => {
    const scheduler = new ProxyProbeScheduler();
    scheduler.configure(1, 1, false, true);
    const started = Date.now();
    const result = await scheduler.probe('stalled', 'u', 1, 35, ProbePriority.ACTIVE,
      () => new Promise(() => {}), () => true);
    assert.equal(result, -2);
    assert.ok(Date.now() - started < 250, 'probe deadline must bound the waiter');
  });

  await check('expired hung executors release scheduler capacity for the next probe wave', async () => {
    const scheduler = new ProxyProbeScheduler();
    scheduler.configure(1, 1, false, true);
    for (let index = 0; index < 8; index++) {
      scheduler.probe('stalled-' + index, 'u', 1, 35, ProbePriority.ACTIVE,
        () => new Promise(() => {}), () => true);
    }
    let queuedStarted = false;
    const queued = scheduler.probe('after-stall', 'u', 1, 300, ProbePriority.ACTIVE,
      async () => { queuedStarted = true; return 21; }, () => true);
    assert.equal(await queued, 21);
    assert.equal(queuedStarted, true);
  });

  await check('hiding cancels active reserve waiters without canceling active-route work', async () => {
    const scheduler = new ProxyProbeScheduler();
    scheduler.configure(1, 1, false, true);
    const reserveGate = deferred();
    const reserve = scheduler.probe('reserve', 'u', 1, 500, ProbePriority.RESERVE,
      () => reserveGate.promise, () => true);
    const activeGate = deferred();
    const active = scheduler.probe('active', 'u', 1, 500, ProbePriority.ACTIVE,
      () => activeGate.promise, () => true);
    assert.equal(scheduler.cancelBackgroundReserves(), 1);
    assert.equal(await reserve, -3);
    activeGate.resolve(18);
    assert.equal(await active, 18);
    reserveGate.resolve(19);
  });

  await check('warm shortlist keeps incumbent plus eleven challengers; cold shortlist uses eight', () => {
    const names = Array.from({ length: 60 }, (_, index) => 'node-' + index);
    assert.deepEqual(buildFastAutoSelectShortlist(names, 'node-20'),
      ['node-20', ...names.filter(name => name !== 'node-20').slice(0, 11)]);
    assert.deepEqual(buildFastAutoSelectShortlist(names, ''),
      names.slice(0, 8));
    assert.equal(buildFastAutoSelectShortlist(['a', 'a', 'b'], 'a').length, 2);
  });

  await check('2-of-3 fresh same-window confirmation uses the exact configured gain', () => {
    const rounds = gain => [
      { activeMs: 200, candidateMs: 200 - gain },
      { activeMs: 200, candidateMs: 200 - gain },
      { activeMs: 200, candidateMs: 200 - gain }
    ];
    assert.equal(confirmedAutoSelectUpgrade(rounds(29), 30), false);
    assert.equal(confirmedAutoSelectUpgrade(rounds(30), 30), true);
    assert.equal(confirmedAutoSelectUpgrade(rounds(31), 30), true);
    assert.equal(confirmedAutoSelectUpgrade([
      { activeMs: 200, candidateMs: 160 },
      { activeMs: 200, candidateMs: -1 },
      { activeMs: 200, candidateMs: 170 }
    ], 30), true);
    assert.equal(confirmedAutoSelectUpgrade(rounds(31).slice(0, 2), 30), false);
  });

  console.log('RESULT passed=' + passed);
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
}).finally(() => {
  Module._load = originalLoad;
});
