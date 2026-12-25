// Focused NetworkWatcher regression coverage for the asymmetric online bearer
// swap. The fixture uses synchronous Kit boundaries and virtual timers only.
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

const callbacks = {};
const timers = new Map();
let timerId = 0;
let environment = { netId: 1, bearer: 1, ssid: 'fixture-wifi' };

global.setTimeout = (callback, delay) => {
  const id = ++timerId;
  timers.set(id, { callback, delay });
  return id;
};
global.clearTimeout = id => timers.delete(id);

const log = { info() {}, debug() {}, warn() {}, error() {}, fatal() {} };
const connection = {
  NetBearType: { BEARER_WIFI: 1, BEARER_CELLULAR: 2, BEARER_ETHERNET: 3 },
  NetCap: { NET_CAPABILITY_VALIDATED: 1 },
  getDefaultNetSync: () => ({ netId: environment.netId }),
  getNetCapabilitiesSync: () => ({ bearerTypes: environment.bearer === null ? [] : [environment.bearer],
    networkCap: environment.validated === false ? [] : [connection.NetCap.NET_CAPABILITY_VALIDATED] }),
  createNetConnection: () => ({
    on(name, callback) { callbacks[name] = callback; },
    register(callback) { callback(null); },
    unregister(callback) { callback(null); }
  })
};
const kit = {
  '@kit.NetworkKit': { connection },
  '@kit.ConnectivityKit': { wifiManager: {
    getLinkedInfoSync: () => ({ ssid: environment.ssid }),
    isWifiActive: () => true,
    isConnected: () => true,
    on(name, callback) { callbacks[name] = callback; },
    off() {}
  } },
  '@kit.PerformanceAnalysisKit': { hilog: log }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.hasOwn(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const { NetworkWatcher } = require(path.join(root, 'proxy/core/NetworkWatcher.ets'));
const originalDateNow = Date.now;

function resetEnvironment(next) {
  NetworkWatcher.stop();
  timers.clear();
  environment = next;
}

function start(events) {
  NetworkWatcher.start(() => events.push('published'), () => events.push('blocked'));
}

function onlyTimer() {
  assert.equal(timers.size, 1, 'expected exactly one pending watcher timer');
  return [...timers.values()][0];
}

function flushOne() {
  const pending = [...timers.values()];
  timers.clear();
  for (const timer of pending) timer.callback();
}

function test(name, body) {
  try {
    body();
    console.log('PASS ' + name);
  } catch (error) {
    console.error('FAIL ' + name);
    throw error;
  }
}

try {
  test('duplicate validation events cannot postpone the same cellular handoff', () => {
    const events = [];
    let now = 1000;
    Date.now = () => now;
    resetEnvironment({ netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    start(events);
    environment = { netId: 2, bearer: 2, validated: true };
    callbacks.netAvailable({ netId: 2 });
    const deadline = now + onlyTimer().delay;
    for (let i = 0; i < 7; i++) {
      now += 10;
      callbacks.netCapabilitiesChange({ netHandle: { netId: 2 } });
      assert.equal(now + onlyTimer().delay, deadline, 'duplicate callback moved the deadline');
    }
    assert.equal(deadline - 1000, 80);
    assert.deepEqual(events, ['blocked']);
    now = deadline;
    flushOne();
    assert.deepEqual(events, ['blocked', 'published']);
    Date.now = originalDateNow;
  });

  test('a changed handle or lost validation invalidates the previous confirmation', () => {
    const events = [];
    let now = 2000;
    Date.now = () => now;
    resetEnvironment({ netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    start(events);
    environment = { netId: 2, bearer: 2, validated: true };
    callbacks.netAvailable({ netId: 2 });
    now += 65;
    environment.netId = 3;
    callbacks.netAvailable({ netId: 3 });
    assert.equal(onlyTimer().delay, 80);
    now += 80;
    environment.validated = false;
    flushOne();
    assert.deepEqual(events, ['blocked']);
    assert.equal(onlyTimer().delay, 500, 'unvalidated networks keep the slow poll');
    now += 10;
    environment.validated = true;
    callbacks.netCapabilitiesChange({ netHandle: { netId: 3 } });
    assert.equal(onlyTimer().delay, 80);
    now += 80;
    flushOne();
    assert.deepEqual(events, ['blocked', 'published']);
    Date.now = originalDateNow;
  });

  test('cross-bearer online preempts offline grace after the synchronous barrier', () => {
    const events = [];
    resetEnvironment({ netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    start(events);
    environment = { netId: 0, bearer: 1, ssid: '' };
    callbacks.netLost({ netId: 1 });
    assert.deepEqual(events, ['blocked']);
    assert.equal(onlyTimer().delay, 1200);

    environment = { netId: 2, bearer: 2, ssid: '' };
    callbacks.netAvailable({ netId: 2 });
    assert.deepEqual(events, ['blocked'], 'the barrier must remain first');
    assert.equal(onlyTimer().delay, 80, 'validated cellular must pass a second observation before release');
    flushOne();
    assert.deepEqual(events, ['blocked', 'published']);
    assert.equal(timers.size, 0, 'offline grace timer must be canceled immediately');
  });

  test('true offline retains the 1200 ms grace timer', () => {
    const events = [];
    resetEnvironment({ netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    start(events);
    environment = { netId: 0, bearer: 1, ssid: '' };
    callbacks.netLost({ netId: 1 });
    assert.deepEqual(events, ['blocked']);
    assert.equal(onlyTimer().delay, 1200);
    flushOne();
    assert.deepEqual(events, ['blocked', 'published']);
  });

  test('same-bearer capability noise keeps the 80 ms debounce', () => {
    const events = [];
    resetEnvironment({ netId: 1, bearer: 1, ssid: 'fixture-wifi' });
    start(events);
    callbacks.netCapabilitiesChange({});
    assert.equal(onlyTimer().delay, 80);
    assert.deepEqual(events, []);
    flushOne();
    assert.deepEqual(events, []);
  });

  test('unsettled Wi-Fi identity stays blocked until stepped SSID confirmation', () => {
    const events = [];
    resetEnvironment({ netId: 1, bearer: 2, ssid: '' });
    start(events);
    environment = { netId: 0, bearer: 2, ssid: '' };
    callbacks.netLost({ netId: 1 });
    environment = { netId: 2, bearer: 1, ssid: '' };
    callbacks.netAvailable({ netId: 2 });
    assert.deepEqual(events, ['blocked']);
    assert.equal(onlyTimer().delay, 80);
    flushOne();
    assert.deepEqual(events, ['blocked']);
    assert.equal(onlyTimer().delay, 80);
    environment.ssid = 'fixture-new-wifi';
    flushOne();
    assert.deepEqual(events, ['blocked']);
    assert.equal(onlyTimer().delay, 120);
    flushOne();
    assert.deepEqual(events, ['blocked', 'published']);
  });

  test('resolved online Wi-Fi uses the 80 ms debounce', () => {
    const events = [];
    resetEnvironment({ netId: 1, bearer: 2, ssid: '' });
    start(events);
    environment = { netId: 2, bearer: 1, ssid: 'fixture-new-wifi' };
    callbacks.netAvailable({ netId: 2 });
    assert.deepEqual(events, ['blocked']);
    assert.equal(onlyTimer().delay, 80);
    flushOne();
    assert.deepEqual(events, ['blocked', 'published']);
  });

  test('late VALIDATED on the same default netId bypasses publication deduplication', () => {
    const events = [];
    resetEnvironment({ netId: 7, bearer: 1, ssid: 'fixture-wifi', validated: false });
    start(events);
    environment.validated = true;
    callbacks.netCapabilitiesChange({});
    assert.equal(onlyTimer().delay, 80);
    flushOne();
    assert.deepEqual(events, ['published'], 'validation recovery must notify without a netId change');
  });

  test('Wi-Fi ENABLING does not cut or publish a bearer change', () => {
    const events = [];
    resetEnvironment({ netId: 8, bearer: 2, ssid: '' });
    start(events);
    callbacks.wifiStateChange(1);
    assert.deepEqual(events, []);
    assert.equal(timers.size, 0);
  });

  console.log('ChatGPT fast bearer swap: 9 focused tests passed.');
} finally {
  NetworkWatcher.stop();
  Date.now = originalDateNow;
  Module._load = originalLoad;
}
