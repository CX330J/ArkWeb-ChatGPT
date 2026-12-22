'use strict';

// Run the production ArkTS queue, lifecycle and loader against controlled NAPI
// promises. The clock advances only when the test fires a particular timer.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const timers = require('node:timers');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const napiSource = fs.readFileSync(path.resolve(__dirname, '../entry/src/main/cpp/napi_init.cpp'), 'utf8');
assert.match(napiSource, /MAX_NAPI_STRING_BYTES\s*=\s*32\s*\*\s*1024\s*\*\s*1024/);
assert.match(napiSource, /embedded NUL bytes/);
assert.match(napiSource, /33554432 UTF-8 bytes/);
assert.match(napiSource, /class ScopedCoreEnvironment[\s\S]*?bool Restore\(\)[\s\S]*?RestoreValue\("SAFE_PATHS"[\s\S]*?RestoreValue\("HOME"/);
function bodyOf(source, signature) {
  const start = source.indexOf(signature);
  assert.ok(start >= 0, `missing source signature: ${signature}`);
  const opening = source.indexOf('{', start);
  let depth = 0;
  for (let index = opening; index < source.length; index++) {
    if (source[index] === '{') depth++;
    if (source[index] === '}' && --depth === 0) return source.slice(opening, index + 1);
  }
  assert.fail(`unterminated source body: ${signature}`);
}
assert.doesNotMatch(napiSource, /StopAction::Immediate/);
assert.doesNotMatch(bodyOf(napiSource, 'napi_value StopOrCancel('), /PerformStop\s*\(/,
  'sync stop bindings must not call Go fnStop on the JS thread');
assert.match(napiSource, /void ReadStatus\(StatusWork &status\)[\s\S]*?g_kernelBusy \|\| g_startPending \|\| g_stopRequested/,
  'status keeps an explicit lifecycle busy result');
assert.match(napiSource, /struct StopCompletion[\s\S]*?g_stopCompletion[\s\S]*?g_stopping/);
assert.match(napiSource, /stop\.completion->finished \|\| \(!g_kernelBusy && !g_statusReaders\)/,
  'async stop joins an in-flight stop worker');
assert.match(napiSource, /STOP_OPERATION_WAIT_TIMEOUT_MS\s*=\s*10000/,
  'stop joins have a bounded ten-second worker wait');
const stopBody = bodyOf(napiSource, 'int PerformStop(');
assert.match(stopBody, /g_kernelIdle\.wait_for\(lock, std::chrono::milliseconds\(STOP_OPERATION_WAIT_TIMEOUT_MS\)/);
assert.match(stopBody, /stop\.timedOut = true/);
assert.match(napiSource, /kernel teardown join timed out/,
  'a timed-out stop join reports failure without claiming teardown completed');
const log = { info() {}, debug() {}, warn() {}, error() {}, fatal() {} };
const bridge = { default: {} };
let providerBody = 'provider-body';
const http = {
  RequestMethod: { GET: 'GET' }, HttpDataType: { STRING: 'string' },
  createHttp: () => ({
    request: async () => ({ responseCode: 200, header: {}, result: providerBody }),
    destroy() {}
  })
};
const mocks = {
  'libmihomo.so': bridge,
  '@kit.ArkWeb': { webview: {} },
  '@kit.NetworkKit': { http, connection: {} },
  '@kit.ConnectivityKit': { wifiManager: {} },
  '@kit.BasicServicesKit': { systemDateTime: { TimeType: { STARTUP: 0 }, getUptime: () => Date.now() } },
  '@kit.PerformanceAnalysisKit': { hilog: log },
  '@kit.CoreFileKit': { fileIo: { OpenMode: {} } },
  '@kit.ArkTS': { util: { generateRandomUUID: () => 'fixture', TextEncoder, TextDecoder } }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.hasOwn(mocks, name) ? mocks[name] : originalLoad.call(this, name, parent, main);
};
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
const { MihomoCore: core } = require(path.join(root, 'proxy/core/MihomoCore.ets'));
const { ProxyManagerImpl: Manager } = require(path.join(root, 'proxy/core/ProxyManager.ets'));
const { ProxyRuntimeState: state, ProxyMode } = require(path.join(root, 'contracts/ProxyContracts.ets'));
const { SubscriptionLoader: loader } = require(path.join(root, 'proxy/subscription/SubscriptionLoader.ets'));
// Preload the explicitly opt-in direct HTTP fixture while platform mocks are installed.
require(path.join(root, 'proxy/subscription/SubscriptionHttpEgress.ets'));
Module._load = originalLoad;

const pending = new Map();
let nextTimer = 0;
let now = Date.now();
const realNow = Date.now;
Date.now = () => now;
global.setTimeout = (callback, delay) => {
  pending.set(++nextTimer, { callback, delay });
  return nextTimer;
};
global.clearTimeout = id => pending.delete(id);
const flush = () => new Promise(resolve => setImmediate(resolve));
async function fire(delay) {
  await flush();
  const matches = [...pending].filter(([, timer]) => timer.delay === delay);
  assert.equal(matches.length, 1, `expected one ${delay}ms timer`);
  const [id, timer] = matches[0];
  pending.delete(id);
  now += delay;
  timer.callback();
  await flush();
}
function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}
function manager() {
  const page = new Manager(log);
  page.poolTasksStopped = false;
  page.appForeground = true;
  const settings = { mode: ProxyMode.STANDARD, chainAdvanced: { enabled: false } };
  page.settings = {
    loadAll: async () => settings,
    getCached: () => settings,
    saveEnabled: async () => {}
  };
  page.subs = {};
  page.poolViewMode = () => ProxyMode.STANDARD;
  page.ensureCoreLoadedAsync = async () => ({ ok: true });
  page.buildActiveConfig = async () => ({
    ok: true, configPath: 'old', exitGroup: 'exit', mixedPort: 7890, controllerPort: 9090
  });
  page.applyWebProxy = async () => {};
  return page;
}
const ok = { ok: true };
const canceled = { ok: false, error: 'start canceled by stop' };
async function test(name, body) {
  now += 1000;
  const native = { webEgressBlock() {}, coreStop: () => ok };
  bridge.default = native;
  let watchdog;
  try {
    await Promise.race([body(native), new Promise((_, reject) => {
      watchdog = timers.setTimeout(() => reject(Error(`unsettled promise in ${name}`)), 5000);
    })]);
    assert.equal(pending.size, 0, 'no outstanding timers');
    console.log('PASS ' + name);
  } finally {
    timers.clearTimeout(watchdog);
  }
}

(async () => {
  await test('20s timeout releases busy and startTail even with a stuck native stop', async native => {
    const old = deferred(), stopping = deferred(), events = [];
    native.coreStatusAsync = async () => ({ ok: true, running: 0 });
    native.coreStart = config => {
      events.push(config);
      return config === 'old' ? old.promise : Promise.resolve(ok);
    };
    native.coreCancelStart = () => { events.push('cancel'); return ok; };
    native.coreStop = () => { events.push('sync stop'); return ok; };
    native.coreStopAsync = () => { events.push('stop'); return stopping.promise; };
    const page = manager();
    const enabling = page.enableInternal(false);
    await flush();
    assert.deepEqual(events, ['old']);
    const queued = core.start('obsolete');
    await fire(20000);
    assert.equal(await enabling, false);
    assert.match(page.lastError, /kernel start timed out after 20000ms/);
    assert.equal(page.busy, false);
    assert.equal(page.state, state.ERROR);
    assert.equal(page.snapshot.verifiedExitReady, false);
    assert.deepEqual(await queued, canceled);
    await core.startTail;
    const replacement = Manager.startKernelBounded('new');
    await flush();
    assert.deepEqual(events, ['old', 'cancel', 'stop']);
    await fire(120);
    assert.deepEqual(await replacement, ok);
    old.resolve(ok);
    stopping.resolve(ok);
    await flush();
    assert.deepEqual(events, ['old', 'cancel', 'stop', 'new']);
    assert.equal(page.state, state.ERROR);
  });

  for (const operation of ['cancelStart', 'stop', 'stopAsync']) {
    await test(`${operation} cancels a hung start before native completion`, async native => {
      const old = deferred(), stop = deferred();
      native.coreStart = () => old.promise;
      native.coreCancelStart = () => { throw Error('native cancellation failed'); };
      native.coreStopAsync = () => stop.promise;
      const start = core.start('hung');
      await flush();
      const result = core[operation]();
      assert.deepEqual(await start, canceled);
      await core.startTail;
      stop.resolve(ok);
      assert.equal((await result).ok, operation !== 'cancelStart');
      old.reject(Error('late bind: address already in use'));
      await flush();
    });
  }

  await test('legacy JSVM with no module still releases the gate', async () => {
    bridge.default = undefined;
    core.testHooks = { start: () => deferred().promise, stop() {} };
    try {
      const start = core.start('stub');
      await flush();
      assert.equal(core.cancelStart().ok, true);
      assert.deepEqual(await start, canceled);
    } finally {
      core.testHooks = null;
    }
  });

  await test('port retry keeps the next start serialized and in the same epoch', async native => {
    const calls = [];
    native.coreStart = async name => {
      calls.push(name);
      return calls.length === 1 ? { ok: false, lastError: 'EADDRINUSE' } : ok;
    };
    native.coreStopAsync = async () => { calls.push('cleanup'); return ok; };
    const first = core.start('first'), next = core.start('next');
    await fire(250);
    assert.deepEqual(await Promise.all([first, next]), [ok, ok]);
    assert.deepEqual(calls, ['first', 'cleanup', 'first', 'next']);
  });

  await test('cancel during retry cleanup suppresses the abandoned retry', async native => {
    const cleanup = deferred();
    native.coreStart = async () => ({ ok: false, error: 'port in use' });
    native.coreStopAsync = () => cleanup.promise;
    const start = core.start('retry');
    await flush();
    core.stop();
    assert.deepEqual(await start, canceled);
    cleanup.resolve(ok);
    await flush();
  });

  await test('async stop/status take precedence, map failures and support sync-only bridges', async native => {
    const sync = { ok: true, running: 0 }, asyncStatus = { ok: true, running: 1 };
    native.coreStatus = () => sync;
    native.coreStop = () => ({ ok: true, ret: 1 });
    assert.deepEqual(await core.statusAsync(), sync);
    assert.equal((await core.stopAsync()).ret, 1);
    native.coreStatusAsync = async () => asyncStatus;
    native.coreStopAsync = async () => ({ ok: true, ret: 0 });
    assert.deepEqual(await core.statusAsync(), asyncStatus);
    assert.equal((await core.stopAsync()).ret, 0);
    native.coreStatusAsync = async () => { throw Error('status failure'); };
    native.coreStopAsync = async () => { throw Error('stop failure'); };
    assert.match((await core.statusAsync()).error, /status failure/);
    assert.match((await core.stopAsync()).error, /stop failure/);
  });

  await test('shutdown while status is pending cannot stop or launch a replacement', async native => {
    const status = deferred(), events = [];
    native.coreStatusAsync = () => { events.push('status'); return status.promise; };
    native.coreStopAsync = async () => { events.push('stop'); return ok; };
    native.coreStart = async () => { events.push('start'); return ok; };
    const page = manager();
    const enabling = page.enableInternal(false);
    await flush();
    page.shutdown();
    status.resolve({ ok: true, running: 1 });
    assert.equal(await enabling, false);
    assert.deepEqual(events, ['status']);
    assert.equal(page.state, state.IDLE);
  });

  await test('failed stale-kernel stop prevents reuse of old config on real and standby boots', async native => {
    const events = [];
    native.coreStatusAsync = async () => ({ ok: true, running: 1 });
    native.coreStopAsync = async () => { events.push('stop'); return { ok: false }; };
    native.coreStart = async () => { events.push('start'); return { ok: false }; };
    const live = manager();
    assert.equal(await live.enableInternal(false), false);
    assert.equal(live.state, state.ERROR);
    assert.equal(live.snapshot.verifiedExitReady, false);
    const standby = manager();
    standby.snapshot.mixedPort = 8123;
    assert.equal(await standby.ensureStandbyProbeKernelReady(), false);
    assert.equal(standby.snapshot.mixedPort, 8123);
    assert.equal(standby.standbyProbeActive, false);
    assert.deepEqual(events, ['stop', 'stop']);
  });

  await test('failed async disable keeps egress closed until and after settlement', async native => {
    const stop = deferred();
    native.coreStopAsync = () => stop.promise;
    const page = manager();
    page.state = state.RUNNING;
    page.snapshot.verifiedExitReady = true;
    let removed = false;
    page.removeWebProxy = async () => { removed = true; };
    const disabling = page.disableInternal(false);
    await flush();
    assert.equal(page.state, state.STOPPING);
    assert.equal(page.snapshot.verifiedExitReady, false);
    assert.equal(removed, false);
    stop.resolve({ ok: false });
    await disabling;
    assert.equal(page.state, state.ERROR);
    assert.equal(removed, false);
  });

  await test('both provider passes await async normalization and keep sync fallback', async native => {
    const yaml = 'proxies:\n  - {name: A, type: ss, server: node.example.com, port: 443}\n';
    const final = JSON.stringify({ ok: true, yaml, providers: [] });
    const inputs = [];
    let syncCalls = 0;
    native.normalizeSubscription = () => { syncCalls++; return final; };
    native.normalizeSubscriptionAsync = async input => {
      inputs.push(JSON.parse(input));
      return inputs.length === 1 ? JSON.stringify({ ok: true, yaml: '', providers: [
        { name: 'one', url: 'https://provider.example/nodes' }
      ] }) : final;
    };
    assert.equal((await loader.parsePasted('opaque', false)).rawYaml, yaml);
    assert.deepEqual(inputs, [
      { body: 'opaque', providers: [] },
      { body: 'opaque', providers: [{ name: 'one', body: 'provider-body' }] }
    ]);
    assert.equal(syncCalls, 0);
    delete native.normalizeSubscriptionAsync;
    assert.equal((await loader.parsePasted('legacy', false)).rawYaml, yaml);
    assert.equal(syncCalls, 1);
    native.normalizeSubscriptionAsync = async () => { throw Error('worker failed'); };
    assert.equal((await loader.parsePasted(yaml)).ok, true);
    assert.equal(syncCalls, 1, 'worker failure uses the existing ArkTS parser');
  });

  await test('oversized normalization payloads are rejected before either native bridge call', async native => {
    let syncCalls = 0;
    let asyncCalls = 0;
    native.normalizeSubscription = () => { syncCalls++; return '{}'; };
    native.normalizeSubscriptionAsync = async () => { asyncCalls++; return '{}'; };
    const oversized = 'x'.repeat(32 * 1024 * 1024 + 1);
    const unicodeOversized = '\u0800'.repeat(11 * 1024 * 1024 + 1);
    for (const result of [core.normalizeSubscription(oversized),
      await core.normalizeSubscriptionAsync(oversized),
      core.normalizeSubscription(unicodeOversized),
      await core.normalizeSubscriptionAsync(unicodeOversized)]) {
      assert.equal(JSON.parse(result).ok, false);
      assert.match(JSON.parse(result).error, /exceeds native limit \(33554432 UTF-8 bytes\)/);
    }
    const embeddedNul = JSON.parse(core.normalizeSubscription('provider\u0000payload'));
    assert.match(embeddedNul.error, /embedded NUL bytes/);
    assert.equal(syncCalls, 0);
    assert.equal(asyncCalls, 0);
  });

  await test('8 MiB subscription and 16 MiB of providers reach the async bridge intact', async native => {
    const limit = 8 * 1024 * 1024;
    const sizes = [];
    native.normalizeSubscriptionAsync = async json => {
      const input = JSON.parse(json);
      sizes.push([input.body.length, ...input.providers.map(item => item.body.length)]);
      return JSON.stringify(input.providers.length === 0 ? {
        ok: true, yaml: '', providers: ['one', 'two'].map(name => ({
          name, url: 'https://provider.example/' + name
        }))
      } : {
        ok: true, yaml: 'proxies:\n  - {name: A, type: ss, server: node.example.com, port: 443}\n', providers: []
      });
    };
    providerBody = 'p'.repeat(limit);
    try {
      assert.equal((await loader.parsePasted('s'.repeat(limit), false)).ok, true);
      assert.deepEqual(sizes, [[limit], [limit, limit, limit]]);
    } finally {
      providerBody = 'provider-body';
    }
  });
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
}).finally(() => {
  Date.now = realNow;
  global.setTimeout = timers.setTimeout;
  global.clearTimeout = timers.clearTimeout;
});
