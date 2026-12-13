// Real manager scheduling with synthetic results, isolated from device/network.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const text = fs.readFileSync(harnessFile, 'utf8');
const boundary = text.indexOf('(async () => {');
assert.ok(boundary > 0);
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(text.slice(0, boundary) +
  '\nmodule.exports = { ProxyManagerImpl, ProxyMode, ProxyRuntimeState, timers };', harnessFile);
const { ProxyManagerImpl, ProxyMode, ProxyRuntimeState, timers } = harness.exports;
const log = { info() {}, debug() {}, warn() {}, error() {} };
let passed = 0;
function fixture(initialAlive = 1) {
  timers.clear();
  const manager = new ProxyManagerImpl(log);
  manager.lifecycleGeneration = 9;
  manager.mode = ProxyMode.CHAINED;
  manager.state = ProxyRuntimeState.RUNNING;
  manager.autoSilentScreenEnabled = true;
  manager.autoSilentScreenMinAlive = 10;
  manager.appForeground = false;
  let alive = initialAlive, calls = 0;
  manager.getLiveAliveNodeCount = () => alive;
  manager.maybeRunSilentPoolScreen = async () => {
    calls++;
    alive++;
    return 1;
  };
  return { manager, alive: () => alive, calls: () => calls, add: () => { alive++; } };
}
async function drain() {
  let rounds = 0;
  while (timers.size) {
    assert.ok(rounds++ < 100, 'Warm-up must have a finite pass budget');
    const [id, timer] = timers.entries().next().value;
    timers.delete(id);
    timer.callback();
    for (let i = 0; i < 20; i++) await Promise.resolve();
  }
  return rounds;
}
async function test(name, body) {
  await body();
  passed++;
  console.log('PASS ' + name);
}
(async () => {
  await test('one successful background probe per pass can reach the default ten-node floor', async () => {
    const f = fixture();
    f.manager.schedulePostBootSilentWarmup(9);
    await drain();
    assert.equal(f.alive(), 10,
      'A fixed four-pass cap leaves a cold background pool permanently below its target');
    assert.equal(f.calls(), 9);
  });
  await test('matching full history schedules no new startup screening', () => {
    const f = fixture(10);
    f.manager.schedulePostBootSilentWarmup(9);
    assert.equal(timers.size, 0);
    assert.equal(f.calls(), 0);
  });
  await test('transient busy passes do not exhaust the pool before recovery', async () => {
    const f = fixture(6);
    let calls = 0;
    f.manager.maybeRunSilentPoolScreen = async () => {
      if (++calls <= 2) return 0;
      f.add();
      return 1;
    };
    f.manager.schedulePostBootSilentWarmup(9);
    await drain();
    assert.equal(f.alive(), 10);
    assert.equal(calls, 6);
  });
  await test('real probe failures retain bounded retry headroom', async () => {
    const f = fixture();
    let calls = 0;
    f.manager.maybeRunSilentPoolScreen = async () => {
      if (++calls % 2 === 0) f.add();
      return 1;
    };
    f.manager.schedulePostBootSilentWarmup(9);
    await drain();
    assert.equal(f.alive(), 10);
    assert.equal(calls, 18);
  });
  await test('exhausted candidates stop immediately rather than spinning timers', async () => {
    const f = fixture();
    let calls = 0;
    f.manager.maybeRunSilentPoolScreen = async () => {
      calls++;
      f.manager.silentScreenCycleDoneAt = Date.now();
      return 0;
    };
    f.manager.schedulePostBootSilentWarmup(9);
    await drain();
    assert.equal(calls, 1);
  });
  await test('an unhealthy unreachable target cannot run forever', async () => {
    const f = fixture();
    f.manager.autoSilentScreenMinAlive = 1000;
    f.manager.maybeRunSilentPoolScreen = async () => 0;
    f.manager.schedulePostBootSilentWarmup(9);
    const rounds = await drain();
    assert.ok(rounds > 0 && rounds <= 60);
    assert.equal(f.alive(), 1);
  });
  await test('disabling screening during a pass prevents rearming', async () => {
    const f = fixture();
    f.manager.maybeRunSilentPoolScreen = async () => {
      f.manager.setAutoSilentScreenEnabled(false);
      return 1;
    };
    f.manager.schedulePostBootSilentWarmup(9);
    assert.equal(await drain(), 1);
  });
  await test('a stale lifecycle never probes or reschedules', async () => {
    const f = fixture();
    f.manager.schedulePostBootSilentWarmup(9);
    f.manager.lifecycleGeneration++;
    await drain();
    assert.equal(f.calls(), 0);
  });
  console.log('RESULT passed=' + passed);
})().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
});
