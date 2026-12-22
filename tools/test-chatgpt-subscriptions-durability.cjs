'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const disk = new Map();
const events = [];
const logger = { info() {}, debug() {}, warn() {}, error() {}, fatal() {}, errorObject() {} };
const fileIo = {
  OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
  async access(filePath) { return disk.has(filePath); },
  async mkdir() {},
  async unlink(filePath) { events.push('unlink:' + filePath); disk.delete(filePath); },
  async readText(filePath) { return disk.get(filePath); },
  async open(filePath) { return { fd: filePath }; },
  async write(filePath, text) { disk.set(filePath, text); },
  async fsync() {},
  async close() {},
  async rename(source, destination) {
    disk.set(destination, disk.get(source));
    disk.delete(source);
  }
};

require.extensions['.ets'] = (loaded, filename) => {
  loaded._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const originalLoad = Module._load;
const subscriptionLoader = {
  fetchAndParse: async () => { throw Error('fixture did not set fetch response'); }
};
Module._load = function(request, parent, isMain) {
  const parentPath = parent ? parent.filename.replace(/\\/g, '/') : '';
  if (request === '@kit.CoreFileKit') return { fileIo };
  if (request === '@kit.PerformanceAnalysisKit') return { hilog: logger };
  if (parentPath.endsWith('/proxy/subscription/Subscriptions.ets')) {
    if (request.endsWith('/chain/ChainModel')) return { decodeYamlUnicodeEscapes: value => value };
    if (request.endsWith('/chain/ChainBuilder')) return {
      GROUP_FALLBACK: 'Fallback', GROUP_NEAR: 'Near', GROUP_PRIMARY: 'Primary',
      GROUP_REMOTE: 'Remote', GROUP_PROBE_ONLY: 'Probe'
    };
    if (request.endsWith('/config/ConfigBuilder')) return {
      AUTO_GROUP: 'Auto', STANDARD_EXIT_GROUP: 'Exit', q: value => String(value)
    };
    if (request.endsWith('/filter/RegionDict')) {
      return { classifyNodeRegion: () => ({ code: '', label: '', tier: 0 }) };
    }
    if (request.endsWith('/subscription/SubscriptionLoader')) {
      return { SubscriptionLoader: subscriptionLoader, parseSubscriptionYamlAsync: async () => ({}) };
    }
    if (request.endsWith('/logging/SafeLogger')) return { appLogger: logger };
  }
  return originalLoad.call(this, request, parent, isMain);
};

const { Subscriptions, KEY_ACTIVE_ID, KEY_REGISTRY, SUB_DIR } =
  require(path.join(root, 'proxy/subscription/Subscriptions.ets'));

function makePrefs(shouldFail) {
  const values = new Map();
  return {
    getString(key, fallback) { return values.has(key) ? values.get(key) : fallback; },
    async putString(key, value) { values.set(key, value); },
    async putStringDurable(key, value) {
      events.push('persist:' + key);
      if (shouldFail) throw Error('simulated durable registry failure');
      values.set(key, value);
    },
    async putNumber() {},
    getNumber(_key, fallback) { return fallback; },
    async putBoolean() {},
    getBoolean(_key, fallback) { return fallback; },
    async remove() {},
    values
  };
}

function makeSubscription(prefs) {
  const subs = new Subscriptions(prefs, '/offline', logger);
  subs.records = [{ id: 'one', name: 'one', url: 'https://provider.example/one',
    updatedAt: 10, nodeCount: 1, updateIntervalHours: 6, active: true, enabled: true }];
  subs.activeId = 'one';
  subs.initialized = true;
  return subs;
}

function seedCache(subs) {
  const yaml = 'proxies:\n  - name: good\n';
  disk.set('/offline/' + SUB_DIR + '/one.yaml', yaml);
  disk.set('/offline/' + SUB_DIR + '/one.parsed.json', '{}');
  return {
    yamlPath: subs.cachePath('one'),
    parsedPath: subs.parsedCachePath('one')
  };
}

async function testDurableRegistryPrecedesCacheDeletion() {
  disk.clear();
  events.length = 0;
  const prefs = makePrefs(false);
  const subs = makeSubscription(prefs);
  const paths = seedCache(subs);
  await subs.remove('one');
  const firstUnlink = events.findIndex(event => event.startsWith('unlink:'));
  assert.notEqual(firstUnlink, -1);
  assert.ok(events.slice(0, firstUnlink).every(event => event.startsWith('persist:')),
    'registry persistence must complete before cache deletion starts');
  assert.equal(prefs.values.get(KEY_REGISTRY), '[]');
  assert.equal(prefs.values.get(KEY_ACTIVE_ID), '');
  assert.equal(disk.has(paths.yamlPath), false);
  assert.equal(disk.has(paths.parsedPath), false);
}

async function testFailedDurableRegistryKeepsCacheFiles() {
  disk.clear();
  events.length = 0;
  const prefs = makePrefs(true);
  const subs = makeSubscription(prefs);
  const paths = seedCache(subs);
  await subs.remove('one');
  assert.equal(events.some(event => event.startsWith('unlink:')), false,
    'a failed registry write must not delete either cache file');
  assert.equal(disk.get(paths.yamlPath), 'proxies:\n  - name: good\n');
  assert.equal(disk.get(paths.parsedPath), '{}');
}

(async () => {
  await testDurableRegistryPrecedesCacheDeletion();
  console.log('PASS durable registry persistence precedes subscription cache deletion');
  await testFailedDurableRegistryKeepsCacheFiles();
  console.log('PASS failed durable registry persistence keeps subscription caches');
})().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
}).finally(() => {
  Module._load = originalLoad;
});
