'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const entry = path.resolve(__dirname, '../entry');
const source = file => fs.readFileSync(path.join(entry, 'src/main', file), 'utf8');
const subscriptionLoaderSource = source('ets/proxy/subscription/SubscriptionLoader.ets');
const parserTaskSource = source('ets/proxy/subscription/ProxyParserTask.ets');
assert.doesNotMatch(parserTaskSource, /@kit\.NetworkKit|libmihomo\.so|SubscriptionHttpEgress/,
  'TaskPool worker module stays independent of HTTP and native egress');
assert.doesNotMatch(subscriptionLoaderSource, /^import .*(@kit\.NetworkKit|libmihomo\.so|MihomoCore)/m,
  'pure parser imports do not eagerly load network or native modules');
assert.match(subscriptionLoaderSource, /await import\('\.\/SubscriptionHttpEgress'\)/,
  'network transport is lazy and only reached from fetch paths');
assert.match(subscriptionLoaderSource, /await import\('\.\.\/core\/MihomoCore'\)/,
  'native normalization is lazy and does not enter pure parser workers');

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
const taskpoolStats = { executed: 0 };
class TestGenericsTask {
  constructor(worker, ...args) { this.worker = worker; this.args = args; }
}
const taskpool = {
  GenericsTask: TestGenericsTask,
  Priority: { HIGH: 1 },
  async execute(task) {
    taskpoolStats.executed++;
    return task.worker(...task.args);
  }
};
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
const ark = { taskpool, util: { TextEncoder: class extends TextEncoder {
  encodeInto(text) { return this.encode(text); }
}, TextDecoder } };
let rejectWorkerImport = false;
Module._load = function(id, parent, main) {
  if (rejectWorkerImport && id === './ProxyParserTask') throw Error('fixture-private-content');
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
const warnings = [];
const log = { info() {}, warn(...args) { warnings.push(args.join(' ')); }, error() {}, debug() {} };

async function checkProfiles() {
  const { ProfileRepository } = load('profiles/ProfileRepository');
  const vault = { async encryptString(s) { await tick(); return 'sealed:' + s; }, async decryptString(s) { return s.slice(7); } };
  const repo = new ProfileRepository(vault, log);
  await repo.init('/sandbox');
  const id = repo.getActiveProfile().id;
  const save = savedAt => repo.saveVault(id, { profileId: id, cookies: [],
    storage: { origin: '', localStorage: [], sessionStorage: [], capturedAt: 0 }, lastUrl: '', savedAt });
  events.length = 0;
  await Promise.all([save(1), save(2), save(3)]);
  assert.deepEqual(events.map(e => e.split(' ')[0]), Array(6).fill(['open','write','fsync','close','rename']).flat());
  assert.equal((await repo.loadVault(id)).savedAt, 3);
  assert.equal(taskpoolStats.executed, 0, 'small profile payloads stay inline');
  const largeStorage = Array.from({ length: 120 }, (_, i) => ({
    key: 'key-' + i, value: 'v'.repeat(700)
  }));
  const largePayload = {
    profileId: id, cookies: [], lastUrl: 'https://chatgpt.com/', savedAt: 6,
    storage: { origin: 'https://chatgpt.com', localStorage: largeStorage,
      sessionStorage: [], capturedAt: 6 }
  };
  const workerCountBefore = taskpoolStats.executed;
  await repo.saveVault(id, largePayload);
  assert.equal(taskpoolStats.executed, workerCountBefore + 1,
    'large profile JSON serialization runs through TaskPool');
  assert.equal((await repo.loadVault(id)).savedAt, 6);
  assert.equal(taskpoolStats.executed, workerCountBefore + 2,
    'large decrypted profile JSON parsing runs through TaskPool');
  const executeTask = taskpool.execute;
  taskpool.execute = async () => { throw new Error('worker unavailable'); };
  largePayload.savedAt = 7;
  await repo.saveVault(id, largePayload);
  assert.equal((await repo.loadVault(id)).savedAt, 7,
    'worker failures fall back to the existing inline JSON behavior');
  taskpool.execute = executeTask;
  const sync = io.fsync;
  io.fsync = async () => { throw Error('interrupted'); };
  await assert.rejects(save(4));
  io.fsync = sync;
  assert.ok(!disk.has(repo.vaultPath(id) + '.tmp'));
  await repo.init('/sandbox');
  assert.equal((await repo.loadVault(id)).savedAt, 7,
    're-init retains the successfully offloaded large payload after a failed write');
  await Promise.all([save(5), repo.clearVault(id)]);
  assert.equal(await repo.loadVault(id), null);
  console.log('PASS serialized profile transactions and fsync failure recovery');
}

async function checkDiagnostics() {
  const { ProxyDiagnostics: store, PROXY_DIAG_FILENAME, PROXY_DIAG_MAX_BYTES } = load('proxy/core/ProxyDiagnostics');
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

  store.record('enable_ok', true);
  await store.flush();
  store.record('enable_start', true);
  assert.notEqual(store.timer, -1);
  store.clear();
  assert.equal(store.timer, -1, 'clear cancels the debounce timer');
  await tick();
  assert.ok(!disk.has(path), 'clear unlinks without an explicit flush or timer delay');

  // A blocked hydration must not delay clear or resurrect its old snapshot.
  const read = io.readText;
  let finishRead;
  disk.set(path, JSON.stringify({ event: 'enable_ok', ts: 1, ok: true }));
  io.readText = p => p === path ? new Promise(resolve => { finishRead = resolve; }) : read(p);
  await store.configure('');
  const blocked = store.configure('/diag');
  await tick();
  assert.equal(typeof finishRead, 'function');
  store.clear();
  await tick();
  assert.ok(!disk.has(path), 'clear does not await an outstanding hydration read');
  finishRead(JSON.stringify({ event: 'enable_ok', ts: 1, ok: true }));
  await blocked;
  assert.equal(store.count(), 0);
  io.readText = read;

  // Exercise multibyte and surrogate accounting below the public sanitization layer.
  const row = { event: 'enable_ok', ts: 1, ok: true, code: 0, durationMs: 0,
    detail: '\u4e2d\u00e9\ud83d\ude80\ud800' };
  store.append(row);
  assert.equal(store.bytes, Buffer.byteLength(JSON.stringify(row)) + 1);
  await store.persistToDisk(path, [row]);
  assert.equal(disk.get(path), JSON.stringify(row), 'UTF-8 byte count accepts a complete multibyte write');
  store.evictOldest();
  assert.equal(store.bytes, 0);
  const write = io.write;
  io.write = async (p, payload) => { await write(p, payload); return payload.length; };
  disk.set(path, 'last-good');
  await store.persistToDisk(path, [row]);
  assert.equal(disk.get(path), 'last-good', 'UTF-16 length cannot pass as a UTF-8 write count');
  assert.ok(!disk.has(path + '.tmp'));
  io.write = write;

  for (let i = 0; i < 20; i++) store.record('control_fail', false, i);
  await store.flush();
  store.trimForMemoryPressure(5);
  assert.notEqual(store.timer, -1, 'trim schedules persistence even with no later record');
  const pendingTimer = store.timer;
  store.trimForMemoryPressure(3);
  assert.equal(store.timer, pendingTimer, 'repeated trims coalesce into one bounded flush');
  await store.flush();
  assert.equal(disk.get(path).split('\n').length, 3);
  assert.ok(Buffer.byteLength(disk.get(path)) <= PROXY_DIAG_MAX_BYTES);
  store.clear();
  await store.flush();

  const oversized = JSON.stringify({ event: 'enable_ok', ts: 1, detail: '\u4e2d'.repeat(12 * 1024) });
  assert.ok(oversized.length < PROXY_DIAG_MAX_BYTES && Buffer.byteLength(oversized) > PROXY_DIAG_MAX_BYTES);
  await store.configure('');
  disk.set(path, oversized);
  await store.configure('/diag');
  assert.equal(store.count(), 0, 'hydration enforces byte cap before parsing');
  store.clear();
  await store.flush();
  console.log('PASS diagnostics hydration, immediate clear, UTF-8 accounting, short writes and bounded trim flush');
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

async function checkParserFailures() {
  const dir = 'proxy/subscription/';
  const loader = load(dir + 'SubscriptionLoader');
  const { SubscriptionLoader, parseSubscriptionYamlAsync, parseSubscriptionTextFallback } = loader;
  const { Subscriptions, mergeSubscriptionPools, serializeParsedSubscriptionCache } = load(dir + 'Subscriptions');
  const workers = load(dir + 'ProxyParserTask');
  const yaml = 'proxies:\n  - name: fixture\n    type: ss\n    server: fixture.test\n    port: 443\n';
  const big = '#' + 'x'.repeat(48 * 1024) + '\n' + yaml;
  const data = SubscriptionLoader.parseYaml(yaml);
  const inputs = [{ subscriptionName: 'fixture', data }];
  const json = serializeParsedSubscriptionCache(big, data);
  const tasks = [], unhandled = [];
  const onUnhandled = reason => unhandled.push(reason);
  process.on('unhandledRejection', onUnhandled);
  const execute = ark.taskpool.execute;
  const parseYaml = SubscriptionLoader.parseYaml;
  const parsePasted = SubscriptionLoader.parsePasted;
  const fetchAndParse = SubscriptionLoader.fetchAndParse;
  const normalize = SubscriptionLoader.normalize;
  const mergeLargePool = workers.mergeLargePool;
  const parseLargeYaml = workers.parseLargeYaml;
  const parseLargeFallback = workers.parseLargeFallback;
  const reject = async () => { throw Error('fixture-private-content'); };
  const failed = result => {
    assert.equal(result.ok, false);
    assert.equal(typeof result.error, 'string');
    assert.ok(result.error.length > 0);
    assert.ok(!result.error.includes('fixture-private-content'));
  };
  try {
    ark.taskpool.execute = async ({ fn }) => { tasks.push(fn.name); return reject(); };
    assert.deepEqual(await workers.parseLargeYaml(big), data);
    assert.deepEqual(await workers.parseLargeFallback(big), parseSubscriptionTextFallback(big));
    assert.deepEqual(await workers.mergeLargePool(inputs), mergeSubscriptionPools(inputs));
    assert.deepEqual(await workers.deserializeCache(json, big), data);
    assert.equal(await workers.serializeCache(big, data), json);
    assert.deepEqual(tasks, ['parseYamlConcurrent', 'parseFallbackConcurrent', 'mergePoolsConcurrent',
      'deserializeParsedCacheConcurrent', 'serializeParsedCacheConcurrent']);
    tasks.length = 0;
    const tiny = serializeParsedSubscriptionCache(yaml, data);
    assert.equal(await workers.serializeCache(yaml, data), tiny);
    assert.deepEqual(await workers.deserializeCache(tiny, yaml), data);
    assert.deepEqual(tasks, [], 'tiny caches stay inline');
    const multibyte = '#' + '\u4e2d'.repeat(20 * 1024) + '\n' + yaml;
    assert.ok(multibyte.length < 48 * 1024 && Buffer.byteLength(multibyte) > 48 * 1024);
    const unicodeJson = await workers.serializeCache(multibyte, data);
    assert.deepEqual(await workers.deserializeCache(unicodeJson, multibyte), data);
    assert.deepEqual(tasks, ['serializeParsedCacheConcurrent', 'deserializeParsedCacheConcurrent']);

    rejectWorkerImport = true;
    assert.deepEqual(await parseSubscriptionYamlAsync(big), data, 'YAML import failure parses inline');
    SubscriptionLoader.normalize = reject;
    failed(await SubscriptionLoader.normalizeAndParse(big));
    rejectWorkerImport = false;
    workers.parseLargeFallback = reject;
    failed(await SubscriptionLoader.normalizeAndParse(big));
    workers.parseLargeYaml = reject;
    assert.deepEqual(await parseSubscriptionYamlAsync(big), data, 'YAML wrapper rejection parses inline');
    SubscriptionLoader.normalize = async () => ({ ok: true, yaml: big, providers: [] });
    SubscriptionLoader.parseYaml = () => { throw Error('fixture-private-content'); };
    failed(await SubscriptionLoader.normalizeAndParse(big));
    SubscriptionLoader.parseYaml = parseYaml;
    workers.parseLargeYaml = parseLargeYaml;
    workers.parseLargeFallback = parseLargeFallback;

    SubscriptionLoader.parsePasted = reject;
    SubscriptionLoader.fetchAndParse = reject;
    const subs = new Subscriptions(null, '/failures', log, {
      async encryptString() { return 'fixture-cipher'; },
      async decryptString() { return 'https://fixture.test/sub'; }
    });
    failed(await subs.addSubscriptionFromText(big, 'fixture'));
    failed(await subs.addSubscriptionFromUrl('https://fixture.test/sub', 'fixture'));
    assert.equal(subs.records.length + subs.requestGenerations.size + subs.encryptedUrls.size, 0);
    subs.records = [{ id: 'existing', name: 'existing', enabled: true, url: 'https://fixture.test/sub' }];
    subs.encryptedUrls.set('existing', 'fixture-cipher');
    failed(await subs.refreshSubscription('existing'));
    assert.equal(subs.requestGenerations.size, 0);
    assert.equal(subs.encryptedUrls.get('existing'), 'fixture-cipher', 'registered URL must remain refreshable');
    failed(await subs.fetchInto(subs.records[0]));
    assert.equal(subs.requestGenerations.size, 0);
    assert.equal((await subs.refreshAllSubscriptions()).failed, 1);
    assert.equal(subs.requestGenerations.size, 0);

    const many = SubscriptionLoader.parseYaml('proxies:\n' + Array.from({ length: 128 }, (_, i) =>
      `  - name: n${i}\n    type: ss\n    server: fixture.test\n    port: 443\n`).join(''));
    subs.dataCache.set('existing', many);
    workers.mergeLargePool = reject;
    assert.equal((await subs.getPooledData()).proxies.length, 128);
    rejectWorkerImport = true;
    subs.invalidatePoolCache();
    assert.equal((await subs.buildPooledData(false)).proxies.length, 128);
    await subs.setActive('existing');
    await subs.remove('existing');
    assert.equal(subs.records.length, 0, 'persisted mutations complete even when the worker is unavailable');
    await tick();
    assert.deepEqual(unhandled, []);
    assert.ok(warnings.length >= 10);
    assert.ok(warnings.every(warning => !warning.includes('fixture-private-content')));
  } finally {
    rejectWorkerImport = false;
    ark.taskpool.execute = execute;
    SubscriptionLoader.parseYaml = parseYaml;
    SubscriptionLoader.parsePasted = parsePasted;
    SubscriptionLoader.fetchAndParse = fetchAndParse;
    SubscriptionLoader.normalize = normalize;
    workers.mergeLargePool = mergeLargePool;
    workers.parseLargeYaml = parseLargeYaml;
    workers.parseLargeFallback = parseLargeFallback;
    process.removeListener('unhandledRejection', onUnhandled);
  }
  console.log('PASS all five rejected workers, byte thresholds, import/parser error contracts and request cleanup');
}

function checkExplorer() {
  const ui = source('ets/ui/proxy/NodeExplorerView.ets').replaceAll('\r\n', '\n');
  assert.match(ui, /NODE_LIST_MAX_COUNT: number = 5000/);
  assert.match(ui, /@State private visibleRowsState: Array<NodeExplorerRowModel> = \[\];/);
  assert.match(ui, /@State private visibleTimedOutRowsState: Array<NodeExplorerRowModel> = \[\];/);
  assert.match(ui, /ForEach\(this\.visibleRowsState,[\s\S]*?NodeExplorerLazyRow\(\{/);
  assert.match(ui, /ForEach\(this\.visibleTimedOutRowsState,[\s\S]*?NodeExplorerLazyRow\(\{/);
  assert.doesNotMatch(ui, /List\(\{ scroller: this\.(primary|timeout)Scroller/);
  assert.doesNotMatch(ui, /LazyForEach\(this\.(primary|timeout)Source/);
  assert.match(ui, /@Observed\s+class NodeExplorerRowModel/);
  assert.match(ui, /@ObjectLink model: NodeExplorerRowModel/);
  assert.match(ui, /this\.selectNode\(model\.sourceName\)/);
  assert.match(ui, /this\.onPingNode\(model\.sourceName\)/);
  const model = ui.slice(ui.indexOf('class NodeExplorerRowModel'), ui.indexOf('\n@Component'));
  const dataSource = ui.slice(ui.indexOf('export class NodeExplorerDataSource'), ui.indexOf('export function nodePoolSummary'));
  const method = name => ui.match(new RegExp('^  private ' + name + '\\([\\s\\S]*?^  }', 'm'))[0];
  const harness = new Module('wave4-explorer');
  compile(harness, 'explorer.ts', model + '\n' + dataSource + `
    export class Explorer { ${method('updateRowModel')}\n${method('updateRowModels')}\n${method('windowRowIdentities')} }
  `);
  const { Explorer, NodeExplorerDataSource } = harness.exports;
  const dataSourceCompat = new NodeExplorerDataSource();
  const compatibilityRows = Array.from({ length: 40 }, (_, i) => ({
    nodeName: 'compat-' + i, sourceName: 'compat-' + i, delayText: '未测', badgeText: 'US', active: false
  }));
  dataSourceCompat.replaceAll(compatibilityRows);
  assert.equal(dataSourceCompat.totalCount(), 40, 'compatibility data source remains available to existing imports');
  assert.equal(dataSourceCompat.getData(1), compatibilityRows[1], 'compatibility source keeps indexed access');
  const view = new Explorer();
  const rows = Array.from({ length: 5000 }, (_, i) => ({ name: i < 3 ? 'alias' : 'n' + i,
    type: 'ss', server: 'fixture.test', port: i === 1 ? 80 : 443, airport: 'A', delayMs: i + 1 }));
  Object.assign(view, {
    rowModels: new Map(), duplicateNames: new Set(['alias']), primaryRowsAll: rows,
    visibleCount: 5000, timedOutVisibleCount: 40, timedOutRows: [{ ...rows[0], name: 'late' }],
    visibleRowsState: [], visibleTimedOutRowsState: [],
    rowVisualFor: n => ({ badge: {}, displayName: n.name, delayText: String(n.delayMs) }),
    publishVisibleWindows() {
      const primary = this.primaryRowsAll.slice(0, this.visibleCount);
      this.visibleRowsState = this.updateRowModels(primary, this.windowRowIdentities(primary, false));
      this.visibleTimedOutRowsState = this.updateRowModels(this.timedOutRows,
        this.windowRowIdentities(this.timedOutRows, true));
    }
  });
  view.publishVisibleWindows();
  assert.equal(view.visibleRowsState.length, 5000);
  assert.equal(new Set(view.visibleRowsState.map(m => m.nodeName)).size, 5000);
  assert.equal(view.visibleRowsState[1].sourceName, 'alias');
  const saved = view.visibleRowsState[1];
  rows[1].delayMs = 19;
  view.publishVisibleWindows();
  assert.equal(view.visibleRowsState[1], saved, 'state publication retains row identity for an in-window update');
  assert.equal(saved.delayMs, 19, 'state-backed model updates latency in place');
  assert.equal(view.visibleTimedOutRowsState.length, 1);
  console.log('PASS 5000 unique keys, duplicate identity, compatibility source and state-backed row publication');
}

async function main() {
  checkNative();
  await checkProfiles();
  await checkDiagnostics();
  await checkSubscriptions();
  await checkParserFailures();
  checkExplorer();
}
let finished = false;
process.on('beforeExit', () => { if (!finished && !process.exitCode) throw Error('Unsettled Wave 4 checks'); });
main().then(() => { finished = true; }).catch(err => { console.error(err); process.exitCode = 1; })
  .finally(() => { Module._load = original; });
