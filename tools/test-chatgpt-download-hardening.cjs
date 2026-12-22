'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const service = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/app/WebDownloadService.ets'), 'utf8');
const callbackStart = service.indexOf('private bindDelegateCallbacks(): void');
const callbackEnd = service.indexOf('private clearSession(): void', callbackStart);
const callbacks = service.substring(callbackStart, callbackEnd);
assert.equal((callbacks.match(/if \(!this\.matchesCurrent\(item\)\)/g) || []).length,
  3, 'all item callbacks reject stale GUID sessions');
assert.match(service, /private matchesCurrent\(item: webview\.WebDownloadItem\): boolean/);
assert.match(service, /private safeDownloadGuid\(item: webview\.WebDownloadItem\): string/);
assert.match(callbacks, /WebEgressGate\.isOpen\(\)/);
assert.match(callbacks, /!this\.proxyRequired\(\) \|\| this\.proxyGateReady\(\)/);
assert.match(callbacks, /this\.safeDownloadUrl\(item\)/);
const safeUrlMethod = ts.createSourceFile('WebDownloadService.ets', service, ts.ScriptTarget.Latest, true)
  .statements.flatMap(statement => ts.isClassDeclaration(statement) ? statement.members : [])
  .find(member => ts.isMethodDeclaration(member) && member.name.getText() === 'safeDownloadUrl');
assert.ok(safeUrlMethod, 'safeDownloadUrl validator is present');
const compiledSafeUrl = ts.transpileModule('function safeDownloadUrl' + safeUrlMethod.getText().slice(
  safeUrlMethod.getText().indexOf('(')), { compilerOptions: {
  target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
} }).outputText;
const safeDownloadUrl = new Function(compiledSafeUrl + '\nreturn safeDownloadUrl;')();
for (const value of ['https://cdn.openai.com/assets/file.bin?signature=fixture',
  'http://cdn.example.test/download']) {
  assert.equal(safeDownloadUrl.call({}, { getUrl: () => value }), value);
}
for (const value of ['file:///data/private', 'https://evil.test\\@chatgpt.com/x',
  'https://user@cdn.example.test/file', 'https://bad..example/file',
  'https://cdn.example.test:443/file', 'https://cdn.example.test%00/file', ' https://cdn.example.test/file']) {
  assert.equal(safeDownloadUrl.call({}, { getUrl: () => value }), '', 'reject non-canonical download URL');
}

const saveStart = service.indexOf('async saveCompletedFile(');
const saveEnd = service.indexOf('/** Cancel the in-flight download', saveStart);
const save = service.substring(saveStart, saveEnd);
assert.match(save, /SaveCompletedFileResult/);
assert.match(save, /if \(result\.saved && this\.currentTempPath === tempPath\)/,
  'only a successful copy owned by the current session removes its temp file');
assert.match(save, /已取消保存，可再次点击保存/);
assert.match(save, /保存失败，请重试/);

const copyStart = service.indexOf('export async function streamCopyFile(');
const copyEnd = service.indexOf('/** Ensure `${cacheDir}', copyStart);
const copy = service.substring(copyStart, copyEnd);
assert.match(copy, /if \(readLen === 0\)/, 'only an empty read signals EOF');
assert.match(copy, /while \(written < readLen\)/, 'short writes are retried until the read buffer is fully written');
assert.match(copy, /offset: fileOffset \+ written/);
assert.match(copy, /buffer\.slice\(written, readLen\)/);
assert.doesNotMatch(copy, /readLen < COPY_CHUNK_SIZE/);

const ast = ts.createSourceFile('WebDownloadService.ets', service, ts.ScriptTarget.Latest, true);
const copyDeclaration = ast.statements.find(statement => ts.isFunctionDeclaration(statement) &&
  statement.name && statement.name.text === 'streamCopyFile');
assert.ok(copyDeclaration, 'streamCopyFile function is available for I/O unit harness');
const compiledCopy = ts.transpileModule(copyDeclaration.getText(ast).replace(/^export\s+/, ''), { compilerOptions: {
  target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
} }).outputText;
const readLengths = [3, 2, 0];
const writes = [];
const fileIo = {
  OpenMode: { READ_ONLY: 1, READ_WRITE: 2, CREATE: 4, TRUNC: 8 },
  async open() { return { fd: 1 }; },
  async read(_fd, _buffer) { return readLengths.shift(); },
  async write(_fd, _buffer, options) {
    writes.push({ offset: options.offset, length: options.length });
    return Math.min(1, options.length);
  },
  async close() {}
};
const streamCopyFile = new Function('fileIo', 'CoreServices', 'describeCatchError', 'COPY_CHUNK_SIZE',
  compiledCopy + '\nreturn streamCopyFile;')(fileIo, { logger: { warn() {} } }, String, 65536);
streamCopyFile('/src', '/dst').then(() => {
  assert.deepEqual(writes.map(write => [write.offset, write.length]),
    [[0, 3], [1, 2], [2, 1], [3, 2], [4, 1]], 'short writes keep a cumulative destination offset');

  const tempDir = fs.mkdtempSync(path.join(require('node:os').tmpdir(), 'arkchat-copy-'));
  const srcPath = path.join(tempDir, 'source.bin');
  const dstPath = path.join(tempDir, 'dest.bin');
  const fixture = Buffer.alloc(192 * 1024 + 17);
  for (let i = 0; i < fixture.length; i++) {
    fixture[i] = (i * 31 + 7) & 0xff;
  }
  fs.writeFileSync(srcPath, fixture);
  const descriptors = new Map();
  const realFileIo = {
    OpenMode: { READ_ONLY: 1, READ_WRITE: 2, CREATE: 4, TRUNC: 8 },
    async open(filePath, mode) {
      const fd = fs.openSync(filePath, mode === 1 ? 'r' : 'w');
      const descriptor = { fd, position: 0, readOnly: mode === 1 };
      descriptors.set(fd, descriptor);
      return { fd };
    },
    async read(fd, buffer) {
      const descriptor = descriptors.get(fd);
      const target = Buffer.from(buffer);
      const length = fs.readSync(descriptor.fd, target, 0, target.length, descriptor.position);
      descriptor.position += length;
      return length;
    },
    async write(fd, buffer, options) {
      const descriptor = descriptors.get(fd);
      const source = Buffer.from(buffer);
      const length = options.length === undefined ? source.length : options.length;
      assert.equal(typeof options.offset, 'number', 'destination offset is explicit');
      const written = fs.writeSync(descriptor.fd, source, 0, length, options.offset);
      return written;
    },
    async close(file) {
      const descriptor = descriptors.get(file.fd);
      if (descriptor) {
        fs.closeSync(descriptor.fd);
        descriptors.delete(file.fd);
      }
    }
  };
  const realStreamCopyFile = new Function('fileIo', 'CoreServices', 'describeCatchError', 'COPY_CHUNK_SIZE',
    compiledCopy + '\nreturn streamCopyFile;')(realFileIo, { logger: { warn() {} } }, String, 65536);
  return realStreamCopyFile(srcPath, dstPath).then(() => {
    assert.deepEqual(fs.readFileSync(dstPath), fixture, 'multi-chunk copy preserves every source byte');
    fs.rmSync(tempDir, { recursive: true, force: true });
    console.log('PASS download stale-callback, temp-preservation, short-I/O, and multi-chunk byte checks');
  });
}).catch(error => { console.error(error); process.exitCode = 1; });
