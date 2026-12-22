'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));

require.extensions['.ets'] = (mod, filePath) => {
  mod._compile(ts.transpileModule(fs.readFileSync(filePath, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filePath);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const logger = { debug() {}, info() {}, warn() {}, error() {}, errorObject() {} };
let activeStore = null;
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.ArkData') {
    return { preferences: { getPreferencesSync: () => activeStore } };
  }
  if (name === '@kit.AbilityKit') return { common: {} };
  if (name === '@kit.BasicServicesKit') return { BusinessError: Error };
  if (name === '../logging/SafeLogger') return { appLogger: logger };
  return originalLoad.call(this, name, parent, main);
};

const { PreferencesStore } = require(path.join(root, 'core/storage/PreferencesStore.ets'));
Module._load = originalLoad;

function deferred() {
  let resolve;
  const promise = new Promise(ok => { resolve = ok; });
  return { promise, resolve };
}

function tick() {
  return new Promise(resolve => setImmediate(resolve));
}

function makeFakeStore(initialEntries = []) {
  const values = new Map(initialEntries);
  const state = { flushCalls: 0, gates: [], failCalls: new Set() };
  const store = {
    hasSync(key) {
      return values.has(key);
    },
    getSync(key, fallback) {
      if (!values.has(key)) return fallback;
      const value = values.get(key);
      return typeof value === typeof fallback ? value : fallback;
    },
    putSync(key, value) {
      values.set(key, value);
    },
    deleteSync(key) {
      values.delete(key);
    },
    async flush() {
      const callIndex = state.flushCalls++;
      const gate = deferred();
      state.gates.push(gate);
      await gate.promise;
      if (state.failCalls.has(callIndex)) throw new Error('fixture flush failed');
    }
  };
  return { state, store, values };
}

async function createPreferences(initialEntries = []) {
  const fake = makeFakeStore(initialEntries);
  activeStore = fake.store;
  const prefs = new PreferencesStore();
  await prefs.init({});
  return { prefs, fake };
}

let passed = 0;
async function test(name, body) {
  await body();
  passed++;
  console.log('PASS ' + name);
}

(async () => {
  await test('ordinary scalar writes share a single flush', async () => {
    const { prefs, fake } = await createPreferences();
    const writes = [
      prefs.putString('label', 'saved'),
      prefs.putNumber('count', 12),
      prefs.putBoolean('enabled', true)
    ];
    await tick();
    assert.equal(fake.state.flushCalls, 1);
    fake.state.gates[0].resolve();
    await Promise.all(writes);
    assert.equal(fake.values.get('label'), 'saved');
    assert.equal(fake.values.get('count'), 12);
    assert.equal(fake.values.get('enabled'), true);
  });

  await test('failed scalar writes restore exact prior types and remove new keys', async () => {
    const { prefs, fake } = await createPreferences([
      ['label', ''], ['count', 7], ['enabled', false]
    ]);
    fake.state.failCalls.add(0);
    const writes = [
      prefs.putString('label', 'draft'),
      prefs.putNumber('count', 8),
      prefs.putBoolean('enabled', true),
      prefs.putString('new-label', 'draft')
    ];
    await tick();
    fake.state.gates[0].resolve();
    const results = await Promise.allSettled(writes);
    assert.equal(results.every(result => result.status === 'rejected'), true);
    assert.equal(fake.values.get('label'), '');
    assert.equal(typeof fake.values.get('label'), 'string');
    assert.equal(fake.values.get('count'), 7);
    assert.equal(typeof fake.values.get('count'), 'number');
    assert.equal(fake.values.get('enabled'), false);
    assert.equal(typeof fake.values.get('enabled'), 'boolean');
    assert.equal(fake.values.has('new-label'), false);
  });

  await test('type-mismatched prior values reject before mutation or flush', async () => {
    const { prefs, fake } = await createPreferences([
      ['count-as-string', 4], ['enabled-as-number', false], ['label-as-boolean', 'old']
    ]);
    const results = await Promise.allSettled([
      prefs.putString('count-as-string', 'bad'),
      prefs.putNumber('enabled-as-number', 1),
      prefs.putBoolean('label-as-boolean', true)
    ]);
    assert.equal(results.every(result => result.status === 'rejected'), true);
    assert.equal(fake.values.get('count-as-string'), 4);
    assert.equal(fake.values.get('enabled-as-number'), false);
    assert.equal(fake.values.get('label-as-boolean'), 'old');
    assert.equal(fake.state.flushCalls, 0);
  });

  await test('a successful coalesced follow-up certifies earlier writes', async () => {
    const { prefs, fake } = await createPreferences();
    fake.state.failCalls.add(0);
    const first = prefs.putNumber('epoch', 3);
    await tick();
    const second = prefs.putBoolean('ready', true);
    await tick();
    assert.equal(fake.state.flushCalls, 1);
    fake.state.gates[0].resolve();
    await tick();
    assert.equal(fake.state.flushCalls, 2);
    fake.state.gates[1].resolve();
    await Promise.all([first, second]);
    assert.equal(fake.values.get('epoch'), 3);
    assert.equal(fake.values.get('ready'), true);
  });

  await test('same-key writes serialize so rollback cannot overwrite a newer value', async () => {
    const { prefs, fake } = await createPreferences([['shared', 'old']]);
    fake.state.failCalls.add(0);
    const first = prefs.putString('shared', 'first');
    await tick();
    const firstRejected = assert.rejects(first, /保存失败/);
    const second = prefs.putString('shared', 'second');
    assert.equal(prefs.getString('shared', 'fallback'), 'old');
    assert.equal(fake.state.flushCalls, 1);
    fake.state.gates[0].resolve();
    await tick();
    assert.equal(fake.state.flushCalls, 2);
    fake.state.gates[1].resolve();
    await second;
    await firstRejected;
    assert.equal(fake.values.get('shared'), 'second');
  });

  console.log('PASS ' + passed + ' ChatGPT preferences durability tests');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
