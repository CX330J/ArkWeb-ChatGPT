const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (m, f) => {
  m._compile(ts.transpileModule(fs.readFileSync(f, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, f);
};

let failWrite = false;
const files = new Map();
const fakeFileIo = {
  OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
  async open(filePath) {
    if (failWrite) throw new Error('disk full');
    return { fd: filePath };
  },
  async write(fd, data) {
    files.set(fd, String(data)); return Buffer.byteLength(data);
  },
  async close() {},
  async fsync() {},
  async rename(tmp, path) { files.set(path, files.get(tmp)); files.delete(tmp); },
  async readText(filePath) {
    if (!files.has(filePath)) throw new Error('ENOENT');
    return files.get(filePath);
  },
  async unlink(filePath) {
    files.delete(filePath);
  }
};

const origLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.CoreFileKit') return { fileIo: fakeFileIo };
  return origLoad.call(this, name, parent, main);
};

const {
  ProxyDiagnostics,
  PROXY_DIAG_FILENAME,
  PROXY_DIAG_MAX_ENTRIES,
  PROXY_DIAG_MAX_BYTES,
  classifyControlRoute,
  sanitizeDiagDetail
} = require(path.resolve(__dirname, '../entry/src/main/ets/proxy/core/ProxyDiagnostics.ets'));

(async () => {
try {
  // 1. Privacy & sanitization
  assert.equal(classifyControlRoute('/proxies/%E9%A6%99%E6%B8%AF01/delay?url=https://x'), 'delay');
  assert.equal(classifyControlRoute('/proxies/%E9%A6%99%E6%B8%AF01'), 'proxies');
  assert.equal(classifyControlRoute('/configs?force=false'), 'configs');
  assert.equal(sanitizeDiagDetail('https://secret.example.com/sub?token=abc'), 'redacted');
  assert.equal(sanitizeDiagDetail('node 203.0.113.7 failed'), 'redacted');
  assert.equal(sanitizeDiagDetail('Bearer supersecret'), 'redacted');
  assert.equal(sanitizeDiagDetail('香港节点 01 rollback_put'), '01 rollback_put');

  // 2. Persistence & reload
  const dir = path.join(os.tmpdir(), 'diag-sim');
  await ProxyDiagnostics.configure(dir);
  ProxyDiagnostics.clear();
  ProxyDiagnostics.record('hot_reload_start', true, 0, 12, 'bg');
  ProxyDiagnostics.record('hot_reload_fail', false, 3, 450, 'rollback_put');
  ProxyDiagnostics.record('evil_unlisted_event', false, 500, 10, 'https://leak.invalid');
  assert.equal(ProxyDiagnostics.count(), 3);
  const rows = ProxyDiagnostics.list(10);
  assert.equal(rows[0].event, 'unknown');
  assert.equal(rows[0].detail, 'redacted');
  assert.equal(rows[1].event, 'hot_reload_fail');
  assert.equal(rows[1].code, 3);

  // Reload from disk after simulated restart
  await ProxyDiagnostics.flush();
  await ProxyDiagnostics.configure('');
  await ProxyDiagnostics.configure(dir);
  assert.equal(ProxyDiagnostics.count(), 3);
  const text = ProxyDiagnostics.exportText(10);
  assert.ok(text.includes('hot_reload_fail code=3 450ms (rollback_put)'));
  assert.ok(!text.includes('leak.invalid'));

  // 3. Capacity & byte caps
  for (let i = 0; i < PROXY_DIAG_MAX_ENTRIES + 80; i++) {
    ProxyDiagnostics.record('control_fail', false, 500, 100 + i, 'configs');
  }
  assert.ok(ProxyDiagnostics.count() <= PROXY_DIAG_MAX_ENTRIES);
  await ProxyDiagnostics.flush();
  const stored = files.get(dir + PROXY_DIAG_FILENAME) || '';
  assert.ok(stored.length <= PROXY_DIAG_MAX_BYTES);

  // 4. Storage failure resilience
  failWrite = true;
  assert.doesNotThrow(() => ProxyDiagnostics.record('handoff_start', true, 1, 0, 'raw'));
  await ProxyDiagnostics.flush();
  failWrite = false;

  // 5. Clear
  ProxyDiagnostics.clear();
  assert.equal(ProxyDiagnostics.count(), 0);
  await ProxyDiagnostics.flush();
  assert.equal(files.has(dir + PROXY_DIAG_FILENAME), false);

  console.log('Proxy diagnostics: 5 behavior tests passed.');
} finally {
  Module._load = origLoad;
}
})().catch(err => { console.error(err); process.exitCode = 1; });
