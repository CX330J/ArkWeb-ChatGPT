const assert = require('node:assert/strict');
const fs = require('node:fs');
const Module = require('node:module');
const ts = require('D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (module, filename) => module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText, filename);
const stores = new Map();
let failFlush = false;
class Store {
  data = new Map();
  getSync(key, fallback) { return this.data.has(key) ? this.data.get(key) : fallback; }
  putSync(key, value) { this.data.set(key, value); }
  async flush() { if (failFlush) throw Error('fixture disk failure'); }
}
const original = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.ArkData') return { preferences: { getPreferencesSync(context, { name }) {
    if (!stores.has(name)) stores.set(name, new Store()); return stores.get(name);
  } } };
  if (name === '@kit.PerformanceAnalysisKit') return { hilog: { info() {}, warn() {}, error() {} } };
  if (name.endsWith('/proxy/subscription/Subscriptions')) return { redactUrlSecrets: () => 'https://reserved.test/?token=<redacted>' };
  return original.call(this, name, parent, main);
};
const { migrateLegacySubscriptions } = require('../entry/src/main/ets/core/storage/LegacySubscriptions.ets');
(async () => {
  const source = new Store(); stores.set('proxy_subs_v2', source);
  const fixture = [{ id: 'old-1', name: 'one', url: 'https://reserved.test/?token=fixture', lastFetchAt: 123, nodeCount: 264 },
    { id: 'old-2', name: 'two', url: 'https://reserved.test/second', nodeCount: 10 }];
  source.putSync('subscriptions', JSON.stringify(fixture)); source.putSync('active_sub_id', 'old-1');
  const vault = { encryptString: async () => 'fixture-encrypted' };
  assert.equal(await migrateLegacySubscriptions({}, vault), 2);
  const target = stores.get('arkweb_chatgpt_prefs');
  const rows = JSON.parse(target.getSync('chatgpt.subs.registry'));
  assert.equal(rows[0].nodeCount, 264); assert.equal(rows[0].updatedAt, 123);
  assert.equal(rows[0].urlEncrypted, 'fixture-encrypted'); assert.ok(!rows[0].url.includes('token=fixture'));
  assert.equal(target.getSync('chatgpt.subs.active_id'), 'old-1');
  assert.equal(await migrateLegacySubscriptions({}, vault), 0);
  assert.equal(source.getSync('subscriptions'), JSON.stringify(fixture));
  stores.delete('arkweb_chatgpt_prefs');
  assert.equal(await migrateLegacySubscriptions({}, { encryptString: async () => { throw Error('TEE unavailable'); } }), 0);
  assert.equal(stores.get('arkweb_chatgpt_prefs').getSync('chatgpt.subs.registry', '[]'), '[]');
  assert.equal(await migrateLegacySubscriptions({}, vault), 2);
  stores.delete('arkweb_chatgpt_prefs'); failFlush = true;
  assert.equal(await migrateLegacySubscriptions({}, vault), 0);
  assert.equal(stores.get('arkweb_chatgpt_prefs').getSync('chatgpt.subs.legacy_migrated_v1', false), false);
  console.log('PASS legacy active/cache metadata migration, idempotency, original preservation, encryption failure retry, flush failure');
})().catch(error => { console.error(error); process.exitCode = 1; });
