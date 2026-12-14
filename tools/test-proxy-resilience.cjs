// Focused long-session resilience checks for queue settlement and core-load
// single-flight races. Runs against transpiled pure ArkTS with native stubs.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

let releaseAsyncLoad;
const native = {
  loadCoreAsync: () => new Promise(resolve => { releaseAsyncLoad = resolve; }),
  loadCore: () => ({ ok: true, path: '/sync/core', version: 'sync' }),
  coreStop: () => ({ ok: true }),
  coreStart: async () => ({ ok: true }),
  coreStatus: () => ({ ok: true, running: 1 }),
  normalizeSubscription: value => value
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === 'libmihomo.so') return { default: native };
  return originalLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const { MihomoCore } = require(path.join(root, 'proxy/core/MihomoCore.ets'));
const {
  ProxyLifecycleQueue, ProxyTransitionOutcome
} = require(path.join(root, 'app/ProxyLifecycleQueue.ets'));

let count = 0;
async function test(name, body) {
  await body();
  count++;
  console.log('PASS ' + name);
}

(async () => {
  await test('late async load failure cannot clobber synchronous successful load', async () => {
    MihomoCore.loaded = false;
    MihomoCore.loadResult = null;
    MihomoCore.inFlight = null;
    const pending = MihomoCore.loadAsync('/bundle', '/safe');
    assert.equal(typeof releaseAsyncLoad, 'function');
    const sync = MihomoCore.load('/bundle', '/safe');
    assert.equal(sync.ok, true);
    releaseAsyncLoad({ ok: false, path: '', version: '', error: 'transient load failure' });
    const asyncResult = await pending;
    assert.equal(asyncResult.ok, true);
    assert.equal(MihomoCore.isAvailable(), true);
    assert.equal(MihomoCore.load('/bundle', '/safe').path, '/sync/core');
  });

  await test('cyclic native start errors settle in-band', async () => {
    MihomoCore.testHooks = {
      start: async () => {
        const cyclic = {};
        cyclic.self = cyclic;
        throw cyclic;
      },
      stop: () => {}
    };
    const result = await MihomoCore.start('/config');
    assert.equal(result.ok, false);
    assert.match(result.error, /unserializable error/);
    MihomoCore.testHooks = null;
  });

  await test('cyclic queue errors never strand an enqueue caller', async () => {
    const queue = new ProxyLifecycleQueue(() => false,
      { idlePollMs: 1, idleBudgetMs: 10, busyRetryDelayMs: 1, maxBusyRetries: 0 });
    const completion = await Promise.race([
      queue.enqueue('handoff', 'cyclic', async () => {
        const cyclic = {};
        cyclic.self = cyclic;
        throw cyclic;
      }),
      new Promise(resolve => setTimeout(() => resolve(null), 200))
    ]);
    assert.notEqual(completion, null, 'queue completion must settle');
    assert.equal(completion.result.outcome, ProxyTransitionOutcome.FAILED);
    assert.match(completion.result.error, /unserializable transition error/);
  });

  console.log('Proxy resilience: ' + count + ' focused tests passed.');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});

