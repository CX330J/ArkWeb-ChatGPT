// Exercise real registry, fetch, cache and merge code under reordered completions.
'use strict';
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
const load = name => require(path.join(root, 'proxy', name + '.ets'));
const { Subscriptions } = load('subscription/Subscriptions');
const { SubscriptionLoader } = load('subscription/SubscriptionLoader');
const disk = new Map();
const writes = [];
Object.assign(kit['@kit.CoreFileKit'].fileIo, {
  accessSync: key => disk.has(key), mkdirSync() {}, closeSync() {},
  openSync: key => ({ fd: key }), readTextSync: key => disk.get(key),
  writeSync(key, body) { writes.push(key); disk.set(key, body); },
  renameSync(from, to) { disk.set(to, disk.get(from)); disk.delete(from); },
  unlinkSync: key => disk.delete(key)
});
const asyncIo = kit['@kit.CoreFileKit'].fileIo;
for (const op of ['access', 'mkdir', 'close', 'open', 'readText', 'write', 'rename', 'unlink']) {
  asyncIo[op] = async (...args) => asyncIo[op + 'Sync'](...args);
}
asyncIo.fsync = async () => {};


const cases = [];
const test = (name, run) => cases.push({ name, run });
const settle = () => new Promise(resolve => setImmediate(resolve));
function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { resolve, promise };
}
const node = name => ({ name, type: 'ss', server: 'proxy.example.org', port: 443, airport: 'fixture',
  regionCode: '', regionLabel: '', regionTier: 'other', isNativeTag: false, delayMs: -1, alive: false,
  lines: ['- name: ' + name, '  type: ss', '  server: proxy.example.org', '  port: 443'] });
const parsed = name => ({ proxies: [node(name)], groups: [], rules: [], ruleProviders: [] });
const response = name => ({ ok: true, rawYaml: 'proxies: [' + name + ']', data: parsed(name), updateIntervalHours: 6 });
function subscriptions(...ids) {
  const subs = new Subscriptions(null, '/offline', log);
  subs.records = ids.map(id => ({ id, name: id, url: 'https://fixture.invalid/' + id,
    enabled: true, updatedAt: 0, nodeCount: 0 }));
  subs.activeId = ids[0];
  return subs;
}
test('P1-2 removed provider cannot write YAML or parsed cache from a late response', async () => {
  const subs = subscriptions('one');
  const late = deferred();
  SubscriptionLoader.fetchAndParse = () => late.promise;
  const task = subs.refreshSubscription('one');
  await settle();
  await subs.remove('one');
  late.resolve(response('stale'));
  assert.equal((await task).ok, false);
  assert.equal(writes.length, 0);
  assert.equal(disk.size, 0);
  assert.equal(subs.dataCache.size, 0);
  assert.deepEqual(subs.getLoadedNodes(), []);
});
test('P1-2 latest request wins and queued batch items cannot revive a removed provider', async () => {
  const subs = subscriptions('one', 'two', 'three');
  const late = deferred();
  let calls = 0;
  SubscriptionLoader.fetchAndParse = async () => ++calls === 1 ? late.promise : response('fresh' + calls);
  const batch = subs.refreshAllSubscriptions(1);
  await settle();
  await subs.remove('two');
  assert.ok((await subs.refreshSubscription('one')).ok);
  assert.ok((await subs.refreshSubscription('three')).ok);
  late.resolve(response('stale'));
  assert.equal((await batch).succeeded, 0);
  assert.equal(calls, 3);
  assert.equal(subs.dataCache.get('one').proxies[0].name, 'fresh2');
  assert.equal(disk.get(subs.cachePath('one')), response('fresh2').rawYaml);
  assert.equal(disk.get(subs.cachePath('three')), response('fresh3').rawYaml);
  assert.equal(disk.has(subs.cachePath('two')), false);
});
test('P1-2 deletion after atomic rename and before the cache continuation stays final', async () => {
  const subs = subscriptions('one');
  const gate = deferred();
  const write = subs.writeRawYaml.bind(subs);
  subs.writeRawYaml = async (...args) => { const ok = await write(...args); await gate.promise; return ok; };
  SubscriptionLoader.fetchAndParse = async () => response('will-delete');
  const task = subs.refreshSubscription('one');
  await settle();
  assert.ok(disk.has(subs.cachePath('one')));
  await subs.remove('one');
  gate.resolve();
  assert.equal((await task).ok, false);
  assert.equal(subs.dataCache.size + disk.size, 0);
});

test('an old batch slot cannot replace a newer manual result even if its worker starts later', async () => {
  const subs = subscriptions('a', 'b');
  await subs.init();
  const gate = deferred();
  let calls = 0;
  SubscriptionLoader.fetchAndParse = async () => ++calls === 1 ? gate.promise : response('manual');
  const batch = subs.refreshAllSubscriptions(1);
  await settle();
  assert.equal((await subs.refreshSubscription('b')).ok, true);
  gate.resolve(response('batch'));
  const summary = await batch;
  assert.equal(summary.succeeded, 1);
  assert.equal(calls, 2);
  assert.equal(subs.dataCache.get('b').proxies[0].name, 'manual');
});
test('deletion during URL decryption prevents dispatch, publication and stale pool reads', async () => {
  const subs = subscriptions('one', 'two');
  await subs.init();
  subs.dataCache.set('one', parsed('old'));
  subs.dataCache.set('two', parsed('remaining'));
  await subs.getPooledData();
  const gate = deferred();
  let calls = 0;
  subs.resolveRecordUrl = () => gate.promise;
  SubscriptionLoader.fetchAndParse = async () => { calls++; return response('unexpected'); };
  const request = subs.refreshSubscription('one');
  await settle();
  const record = subs.records[0];
  const removal = subs.remove('one');
  await settle();
  assert.equal(subs.getLoadedNodes().some(n => n.name === 'old'), false);
  gate.resolve('https://fixture.invalid/one');
  await removal;
  assert.equal((await request).ok, false);
  assert.equal((await subs.fetchInto(record)).ok, false);
  assert.equal(calls, 0);
});
test('first URL and paste registrations cannot alias or report success after disk failure', async () => {
  const subs = subscriptions();
  await subs.init();
  subs.activeId = '';
  const oldNow = Date.now, oldRandom = Math.random;
  Date.now = () => 144000;
  Math.random = () => 0;
  try {
    SubscriptionLoader.fetchAndParse = async () => response('url');
    SubscriptionLoader.parsePasted = async () => response('paste');
    const [a, b] = await Promise.all([subs.addSubscriptionFromUrl('https://fixture.invalid/url', 'one'),
      subs.addSubscriptionFromText('fixture', 'two')]);
    assert.equal(a.ok && b.ok, true);
    assert.notEqual(a.record.id, b.record.id);
    assert.equal(subs.dataCache.size, 2);
    subs.writeRawYaml = async () => false;
    assert.equal((await subs.addSubscriptionFromUrl('https://fixture.invalid/next', 'bad')).ok, false);
    assert.equal((await subs.addSubscriptionFromText('fixture', 'bad')).ok, false);
    assert.equal(subs.records.length, 2);
    assert.equal(subs.dataCache.size, 2);
  } finally { Date.now = oldNow; Math.random = oldRandom; }
});
test('a merge invalidated on all three attempts never publishes an obsolete provider', async () => {
  const subs = subscriptions('one');
  await subs.init();
  let attempts = 0;
  subs.loadCached = async () => { attempts++; subs.invalidatePoolCache(); return parsed('deleted'); };
  assert.equal(await subs.getPooledData(), null);
  assert.equal(attempts, 3, 'the complete view must not trigger a second merge');
  assert.equal(await subs.getEnabledPooledData(), null);
  assert.equal(attempts, 6, 'three bounded attempts for each of the complete and enabled pools');
  assert.deepEqual(subs.getLoadedNodes(), []);
  assert.deepEqual(subs.getEnabledLoadedNodes(), []);
});
test('active fallback remains usable and a late read cannot publish a different subscription', async () => {
  const subs = subscriptions('one', 'two');
  await subs.init();
  subs.activeId = 'removed';
  subs.dataCache.set('one', parsed('first'));
  assert.equal((await subs.getActiveData()).proxies[0].name, 'first');
  const gate = deferred();
  subs.loadCached = () => gate.promise;
  const read = subs.getActiveData();
  subs.activeId = 'two';
  gate.resolve(parsed('old'));
  assert.equal(await read, null);
});
let complete = false;
process.on('beforeExit', () => {
  if (!complete && !process.exitCode) throw Error('subscription race fixture did not settle');
});
(async () => {
  for (const { name, run } of cases) {
    disk.clear();
    writes.length = 0;
    await run();
    console.log('PASS ' + name);
  }
  complete = true;
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
