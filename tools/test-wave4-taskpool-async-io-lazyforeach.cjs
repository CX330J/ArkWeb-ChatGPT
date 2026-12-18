'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const entry = path.resolve(__dirname, '../entry');
const source = file => fs.readFileSync(path.join(entry, 'src/main', file), 'utf8');

function checkNative() {
  const cmake = source('cpp/CMakeLists.txt');
  assert.match(cmake, /target_compile_options\(mihomo PRIVATE -fvisibility=hidden -fvisibility-inlines-hidden\)/);
  assert.match(cmake, /target_link_options\(mihomo PRIVATE -Wl,--gc-sections -Wl,--exclude-libs,ALL/);
  assert.match(source('cpp/napi_init.cpp'), /constructor\)\) __attribute__\(\(visibility\("default"\)\)\) void RegisterMihomoModule/);
  const nm = path.join(process.env.DEVECO_SDK_HOME || '', 'default/openharmony/native/llvm/bin',
    process.platform === 'win32' ? 'llvm-nm.exe' : 'llvm-nm');
  const lib = path.join(entry, 'build/default/intermediates/stripped_native_libs/default/arm64-v8a/libmihomo.so');
  if (!fs.existsSync(nm) || !fs.existsSync(lib)) {
    console.log('SKIP dynamic symbols (requires SDK and assembled arm64 HAP)');
    return;
  }
  const symbols = execFileSync(nm, ['-D', '--defined-only', lib], { encoding: 'utf8' }).trim().split(/\r?\n/)
    .map(line => line.split(/\s+/).pop());
  assert.ok(symbols.includes('RegisterMihomoModule') && symbols.length <= 4, symbols.join(' '));
  for (const name of symbols) assert.match(name, /^(RegisterMihomoModule|_init|_fini)$/);
  console.log('PASS arm64 exports', symbols);
}

const Module = require('node:module');
const ts = require(process.env.ARKWEB_TYPESCRIPT || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript');
const disk = new Map();
const tick = () => new Promise(resolve => setImmediate(resolve));
const events = [];
const io = {
  OpenMode: { READ_WRITE: 1, CREATE: 2, TRUNC: 4 },
  async access(p) { return disk.has(p); },
  async mkdir(p) { disk.set(p, null); },
  async readText(p) { await tick(); if (!disk.has(p)) throw Error('missing'); return disk.get(p); },
  async open(p) { events.push('open ' + p); await tick(); return { fd: p }; },
  async write(p, text) { events.push('write ' + p); disk.set(p, text); return Buffer.byteLength(text); },
  async fsync(p) { events.push('fsync ' + p); },
  async close(f) { events.push('close ' + f.fd); },
  async rename(p, dest) { events.push('rename ' + p); disk.set(dest, disk.get(p)); disk.delete(p); },
  async unlink(p) { disk.delete(p); }
};
const original = Module._load;
const ark = { util: { TextEncoder, TextDecoder } };
Module._load = function(id, parent, main) {
  if (id === '@kit.ArkTS') return ark;
  if (id === '@kit.NetworkKit') return { http: {} };
  if (id === '@kit.PerformanceAnalysisKit') return { hilog: log };
  if (id === 'libmihomo.so') return { default: {} };
  if (id === '@kit.CoreFileKit') return { fileIo: io };
  if (id === '@kit.ArkWeb') return { webview: {} };
  return original.call(this, id, parent, main);
};
function compile(m, file, code) {
  m._compile(ts.transpileModule(code.replaceAll('import lazy ', 'import ').replace(/^@Concurrent\s*$/gm, ''), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, file);
}
require.extensions['.ets'] = (m, file) => compile(m, file, fs.readFileSync(file, 'utf8'));
const load = file => {
  assert.doesNotMatch(source('ets/' + file + '.ets'), /fileIo\.\w+Sync\(/);
  return require(path.join(entry, 'src/main/ets', file + '.ets'));
};
const log = { info() {}, warn() {}, error() {}, debug() {} };

async function checkProfiles() {
  const { ProfileRepository } = load('profiles/ProfileRepository');
  const vault = { async encryptString(s) { await tick(); return 'sealed:' + s; }, async decryptString(s) { return s.slice(7); } };
  const repo = new ProfileRepository(vault, log);
  await repo.init('/sandbox');
  const id = repo.getActiveProfile().id;
  const save = savedAt => repo.saveVault(id, { profileId: id, cookies: [], storage: {}, lastUrl: '', savedAt });
  events.length = 0;
  await Promise.all([save(1), save(2), save(3)]);
  assert.deepEqual(events.map(e => e.split(' ')[0]), Array(6).fill(['open','write','fsync','close','rename']).flat());
  assert.equal((await repo.loadVault(id)).savedAt, 3);
  const sync = io.fsync;
  io.fsync = async () => { throw Error('interrupted'); };
  await assert.rejects(save(4));
  io.fsync = sync;
  assert.ok(!disk.has(repo.vaultPath(id) + '.tmp'));
  await repo.init('/sandbox');
  assert.equal((await repo.loadVault(id)).savedAt, 3);
  await Promise.all([save(5), repo.clearVault(id)]);
  assert.equal(await repo.loadVault(id), null);
  console.log('PASS serialized profile transactions and fsync failure recovery');
}

async function checkDiagnostics() {
  const { ProxyDiagnostics: store, PROXY_DIAG_FILENAME } = load('proxy/core/ProxyDiagnostics');
  const path = '/diag' + PROXY_DIAG_FILENAME;
  disk.set(path, JSON.stringify({ event: 'enable_ok', ts: 1, ok: true }));
  events.length = 0;
  store.record('enable_start', true);
  const ready = store.configure('/diag');
  for (let i = 0; i < 100; i++) {
    store.record('control_fail', false, i);
    assert.equal(store.count(), i + 2);
    assert.equal(store.list(1)[0].code, i);
    assert.match(store.exportText(1), /control_fail/);
  }
  await ready;
  assert.equal(store.count(), 102);
  assert.equal(store.list(0).at(-1).event, 'enable_ok');
  assert.deepEqual(events, []);
  await store.flush();
  assert.equal(events.filter(x => x.startsWith('write ')).length, 1);
  assert.equal(disk.get(path).split('\n').length, 102);
  await store.configure('');
  const reload = store.configure('/diag');
  await Promise.resolve();
  store.clear();
  await reload;
  await store.flush();
  assert.equal(store.count(), 0);
  assert.ok(!disk.has(path));
  console.log('PASS diagnostics hydration, debounce and clear during read');
}

async function checkSubscriptions() {
  const dir = 'proxy/subscription/';
  const { Subscriptions, mergeSubscriptionPools, serializeParsedSubscriptionCache } = load(dir + 'Subscriptions');
  const { parseSubscriptionYamlAsync, SubscriptionLoader } = load(dir + 'SubscriptionLoader');
  const workers = load(dir + 'ProxyParserTask');
  const code = source('ets/' + dir + 'ProxyParserTask.ets');
  for (const name of ['parseYamlConcurrent', 'mergePoolsConcurrent', 'deserializeParsedCacheConcurrent']) {
    assert.match(code, new RegExp('@Concurrent\\s+export function ' + name + '\\('));
  }
  assert.doesNotMatch(code, /\b(this|AppStorage|ProxyManager|fileIo)\b/);
  const yaml = 'proxies:\n  - name: JP01\n    type: ss\n    server: fixture.test\n    port: 443\n' +
    'proxy-groups:\n  - name: Local\n    type: select\n    proxies: [JP01]\nrules:\n  - MATCH,Local\n';
  const big = yaml + '#' + 'x'.repeat(48 * 1024);
  const parsed = SubscriptionLoader.parseYaml(yaml);
  assert.equal(parsed.proxies.length, 1);
  assert.deepEqual(await parseSubscriptionYamlAsync(big), parsed);
  const json = serializeParsedSubscriptionCache(big, parsed);
  assert.deepEqual(await workers.deserializeCache(json, big), parsed);
  assert.equal(await workers.deserializeCache(json, yaml), null);
  const inputs = Array.from({ length: 128 }, () => ({ subscriptionName: 'same', data: parsed }));
  assert.deepEqual(await workers.mergeLargePool(inputs), mergeSubscriptionPools(inputs));
  const tasks = [];
  let unblock;
  const gate = new Promise(resolve => { unblock = resolve; });
  ark.taskpool = {
    Priority: { HIGH: 1 },
    GenericsTask: class { constructor(fn, ...args) { this.fn = fn; this.args = structuredClone(args); } },
    async execute({ fn, args }, priority) {
      assert.equal(priority, 1);
      tasks.push(fn.name);
      if (fn.name === 'serializeParsedCacheConcurrent') await gate;
      return structuredClone(fn(...args));
    }
  };
  await parseSubscriptionYamlAsync(yaml);
  assert.deepEqual(tasks, []);
  const subs = new Subscriptions(null, '/sandbox', log);
  subs.records = ['first', 'second'].map(id => ({ id, name: id, enabled: true }));
  const many = 'proxies:\n' + Array.from({ length: 128 }, (_, i) =>
    `  - name: JP${i}\n    type: ss\n    server: fixture.test\n    port: 443\n`).join('') + '#' + 'y'.repeat(49152);
  disk.set(subs.cachePath('first'), big);
  disk.set(subs.parsedCachePath('first'), json);
  disk.set(subs.cachePath('second'), many);
  let active = 0, peak = 0;
  const read = io.readText;
  io.readText = async p => {
    peak = Math.max(peak, ++active);
    try { return await read(p); } finally { active--; }
  };
  const pool = await subs.getPooledData();
  assert.ok(peak >= 2);
  assert.equal(pool.proxies.length, 129);
  assert.equal(new Set(pool.proxies.map(n => n.name)).size, 129);
  assert.equal(await subs.getEnabledPooledData(), pool);
  assert.deepEqual(tasks.sort(), ['deserializeParsedCacheConcurrent', 'mergePoolsConcurrent',
    'parseYamlConcurrent', 'serializeParsedCacheConcurrent']);
  assert.ok(!disk.has(subs.parsedCachePath('second')));
  const removal = subs.remove('second');
  unblock();
  await removal;
  assert.ok(!disk.has(subs.parsedCachePath('second')) && !disk.has(subs.cachePath('second')));
  assert.equal(subs.fileWrites.size, 0);
  io.readText = read;
  console.log('PASS parallel reads, TaskPool dispatch, Node fallback, cache validation and delete during write');

  const mixed = new Subscriptions(null, '/mixed', log);
  mixed.records = ['disabled', 'enabled-a', 'enabled-b'].map(id => ({
    id, name: id, enabled: id !== 'disabled'
  }));
  mixed.activeId = 'disabled';
  for (const record of mixed.records) mixed.dataCache.set(record.id, parsed);
  for (const activeId of ['disabled', 'enabled-a']) {
    mixed.activeId = activeId;
    mixed.invalidatePoolCache();
    assert.equal((await mixed.getPooledData()).proxies.length, 3);
    assert.equal(mixed.enabledPooledBuilt, true);
    assert.equal(mixed.getEnabledLoadedNodes().length, 2);
    assert.deepEqual(new Set(mixed.getEnabledLoadedNodes().map(n => n.airport)),
      new Set(['enabled-a', 'enabled-b']));
    assert.ok(mixed.getEnabledLoadedGroups().length > 0);
    assert.deepEqual(mixed.getEnabledLoadedGroups(), (await mixed.getEnabledPooledData()).groups);
  }
  console.log('PASS complete pool rebuild also publishes enabled nodes and groups with a disabled provider');
}

function checkExplorer() {
  const ui = source('ets/ui/proxy/NodeExplorerView.ets').replaceAll('\r\n', '\n');
  assert.match(ui, /NODE_LIST_MAX_COUNT: number = 5000/);
  assert.equal((ui.match(/List\(\{ scroller: this\.\w+Scroller, space: 6 \}\) \{\s+LazyForEach\(/g) || []).length, 2);
  assert.equal((ui.match(/\.cachedCount\(10\)/g) || []).length, 2);
  assert.match(ui, /@Observed\s+class NodeExplorerRowModel/);
  assert.match(ui, /@ObjectLink model: NodeExplorerRowModel/);
  assert.match(ui, /this\.selectNode\(model\.sourceName\)/);
  assert.match(ui, /this\.onPingNode\(model\.sourceName\)/);
  const model = ui.slice(ui.indexOf('class NodeExplorerRowModel'), ui.indexOf('\n@Component'));
  const dataSource = ui.slice(ui.indexOf('export class NodeExplorerDataSource'), ui.indexOf('export function nodePoolSummary'));
  const method = name => ui.match(new RegExp('^  private ' + name + '\\([\\s\\S]*?^  }', 'm'))[0];
  const harness = new Module('wave4-explorer');
  compile(harness, 'explorer.ts', model + '\n' + dataSource + `
    const ScrollAlign = { CENTER: 'center' };
    const activeNodeMatchKeys = name => [name];
    const nodeMatchesActiveKeys = (name, keys) => keys.includes(name);
    const isNodeMatchingActive = (a, b) => a === b;
    export class Explorer { ${method('updateRowModels')}\n${method('revealActiveRow')} }
  `);
  const { Explorer, NodeExplorerDataSource } = harness.exports;
  const view = new Explorer();
  const rows = Array.from({length: 5000}, (_, i) => ({ name: i < 3 ? 'alias' : 'n' + i,
    type: 'ss', server: 'fixture.test', port: i === 1 ? 80 : 443, airport: 'A', delayMs: i + 1 }));
  const calls = [], events = [];
  let frame;
  Object.assign(view, {
    rowModels: new Map(), duplicateNames: new Set(['alias']), primaryRowsAll: rows,
    visibleCount: 40, timedOutVisibleCount: 40, timedOutRows: [{ ...rows[0], name: 'late' }],
    primarySource: new NodeExplorerDataSource(), timeoutSource: new NodeExplorerDataSource(),
    primaryScroller: { scrollToIndex: (...args) => calls.push(['primary', ...args]) },
    timeoutScroller: { scrollToIndex: (...args) => calls.push(['timeout', ...args]) },
    expanded: true, lifecycleEpoch: 2, activeNodeName: 'n4999', getUIContext: () => ({ postFrameCallback(f) { frame = f; } }),
    rowVisualFor: n => ({ badge: {}, displayName: n.name, delayText: String(n.delayMs) }),
    publishVisibleWindows() {
      this.primarySource.replaceAll(this.updateRowModels(this.primaryRowsAll.slice(0, this.visibleCount)));
      this.timeoutSource.replaceAll(this.updateRowModels(this.timedOutRows, true));
    }
  });
  const listener = { onDataReloaded: () => events.push('reload'), onDataAdd: i => events.push('+' + i),
    onDataDelete: i => events.push('-' + i) };
  const ds = view.primarySource;
  ds.registerDataChangeListener(listener);
  ds.registerDataChangeListener(listener);
  view.revealActiveRow();
  frame.onIdle();
  assert.equal(ds.totalCount(), 5000);
  assert.equal(new Set(ds.snapshot().map(m => m.nodeName)).size, 5000);
  assert.equal(ds.getData(1).sourceName, 'alias');
  const saved = ds.getData(1);
  rows[1].delayMs = 19;
  view.publishVisibleWindows();
  assert.equal(ds.getData(1), saved);
  assert.equal(saved.delayMs, 19);
  assert.deepEqual(events, ['reload']);
  const copy = ds.snapshot().slice();
  ds.replaceAll(copy.slice(0, -1));
  ds.replaceAll(copy);
  ds.replaceAll([copy[1], copy[0], ...copy.slice(2)]);
  assert.deepEqual(events, ['reload', '-4999', '+4999', 'reload']);
  ds.unregisterDataChangeListener(listener);
  view.activeNodeName = 'late';
  view.revealActiveRow();
  frame.onIdle();
  assert.ok(view.showTimedOut);
  assert.equal(events.length, 4);
  view.lifecycleEpoch++;
  frame.onIdle();
  assert.deepEqual(calls, [['primary', 4999, true, 'center'], ['timeout', 0, true, 'center']]);
  console.log('PASS 5000 unique keys, duplicate identity, listener diffs and active-row scroll indices');
}

async function main() {
  checkNative();
  await checkProfiles();
  await checkDiagnostics();
  await checkSubscriptions();
  checkExplorer();
}
let finished = false;
process.on('beforeExit', () => { if (!finished && !process.exitCode) throw Error('Unsettled Wave 4 checks'); });
main().then(() => { finished = true; }).catch(err => { console.error(err); process.exitCode = 1; })
  .finally(() => { Module._load = original; });
