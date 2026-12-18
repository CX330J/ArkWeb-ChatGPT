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
Module._load = function(id, parent, main) {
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

async function main() {
  checkNative();
  await checkProfiles();
  await checkDiagnostics();
}
main().catch(err => { console.error(err); process.exitCode = 1; }).finally(() => { Module._load = original; });
