'use strict';

// Real preferences + proxy settings, with only the platform's in-memory XML
// snapshot and disk acknowledgements simulated. No account or live network.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = module.paths;
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { root, kit, log };', file);
const { root, kit, log } = harness.exports;
kit['@kit.ArkData'] = { preferences: {} };
const { PreferencesStore } = require(path.join(root, 'core/storage/PreferencesStore.ets'));
const { ProxySettingsStore, KEY_CHAIN_ADVANCED: key } = require(path.join(root, 'proxy/core/ProxySettings.ets'));
const turn = () => new Promise(resolve => setImmediate(resolve));
function fixture() {
  const prefs = new PreferencesStore();
  const settings = new ProxySettingsStore(prefs, log);
  const old = structuredClone(settings.getCached().chainAdvanced);
  old.landing.server = 'previous.invalid';
  const memory = new Map([[key, JSON.stringify(old)]]);
  let disk = new Map(memory);
  const gates = [];
  prefs.store = {
    getSync: (k, fallback) => typeof memory.get(k) === typeof fallback ? memory.get(k) : fallback,
    hasSync: k => memory.has(k), putSync: (k, v) => memory.set(k, v), deleteSync: k => memory.delete(k),
    flush: () => new Promise((resolve, reject) => {
      const snapshot = new Map(memory);
      gates.push({ commit() { disk = snapshot; resolve(); }, fail() { reject(Error('simulated disk failure')); } });
    })
  };
  return { prefs, settings, memory, disk: () => disk, gates };
}
let finished = false;
process.on('beforeExit', () => {
  if (!finished && !process.exitCode) throw Error('unsettled persistence operation');
});
(async () => {
  const { prefs, settings, memory, gates, disk } = fixture();
  await settings.loadAll();
  const generation = settings.loadedGeneration;
  const draft = structuredClone(settings.getCached().chainAdvanced);
  draft.landing.server = 'draft.invalid';
  const rejected = assert.rejects(settings.saveChainAdvanced(draft), /保存失败/);
  await turn();
  assert.equal(JSON.parse(memory.get(key)).landing.server, 'draft.invalid');
  assert.equal(JSON.parse(prefs.getString(key, '')).landing.server, 'previous.invalid');
  assert.equal(settings.getCached().chainAdvanced.landing.server, 'previous.invalid');
  gates.shift().fail();
  await rejected;
  assert.equal(settings.loadedGeneration, generation);
  assert.equal((await settings.loadAll(true)).chainAdvanced.landing.server, 'previous.invalid');
  const unrelated = prefs.putString('other', 'ok');
  await turn();
  gates.shift().commit();
  await unrelated;
  assert.equal(JSON.parse(disk().get(key)).landing.server, 'previous.invalid');
  const retried = settings.saveChainAdvanced(draft);
  await turn();
  gates.shift().commit();
  await retried;
  assert.equal(settings.getCached().chainAdvanced.landing.server, 'draft.invalid');
  assert.equal(JSON.parse(disk().get(key)).landing.server, 'draft.invalid');
  await assert.rejects(new ProxySettingsStore(null, log).saveChainAdvanced(draft));
  await assert.rejects(new ProxySettingsStore({ putString: async () => {} }, log).saveChainAdvanced(draft));
  const first = prefs.putStringDurable('serial', 'confirmed');
  await turn();
  const second = assert.rejects(prefs.putStringDurable('serial', 'rejected'), /保存失败/);
  assert.equal(memory.get('serial'), 'confirmed');
  gates.shift().commit();
  await first;
  await turn();
  assert.equal(prefs.getString('serial', 'missing'), 'confirmed');
  gates.shift().fail();
  await second;
  assert.equal(memory.get('serial'), 'confirmed');
  const a = prefs.putStringDurable('early', 'committed');
  await turn();
  const b = assert.rejects(prefs.putStringDurable('late', 'rejected'), /保存失败/);
  gates.shift().commit();
  await turn();
  gates.shift().fail();
  await Promise.all([a, b]);
  assert.equal(memory.has('late'), false);
  assert.equal(disk().get('early'), 'committed');
  memory.set('blank', '');
  const blank = assert.rejects(prefs.putStringDurable('blank', 'draft'), /保存失败/);
  await turn();
  gates.shift().fail();
  await blank;
  assert.equal(memory.get('blank'), '');
  assert.equal(gates.length, 0);
  finished = true;
  console.log('PASS chain flush failure, retry, read isolation, concurrent writers and cold read');
})().catch(error => { console.error(error); process.exitCode = 1; });
