'use strict';
// P2-7: a destination close() failure must fail the save. Document providers
// can report a deferred write error only on close; reporting success would
// delete the temp file behind a truncated destination.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/app/WebDownloadService.ets'), 'utf8')
  .replace(/\r/g, '');
const ast = ts.createSourceFile('WebDownloadService.ets', source, ts.ScriptTarget.Latest, true);
const compileOptions = { compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS } };
const copyNode = ast.statements.find(s => ts.isFunctionDeclaration(s) && s.name && s.name.text === 'streamCopyFile');
assert.ok(copyNode, 'streamCopyFile exists');
const compiledCopy = ts.transpileModule(copyNode.getText(ast).replace(/^export\s+/, ''), compileOptions).outputText;
const coordinator = ast.statements.find(s => ts.isClassDeclaration(s) && s.name && s.name.text === 'WebDownloadCoordinator');
const saveNode = coordinator.members.find(m => m.name && m.name.getText(ast) === 'saveCompletedFile');
assert.ok(saveNode, 'saveCompletedFile exists');
const compiledSave = ts.transpileModule('class Owner {\n' + saveNode.getText(ast) + '\n}', compileOptions).outputText;

// Fake fileIo: fd 1 = source, fd 2 = destination. `plan` injects failures.
function makeFileIo(plan) {
  const closed = [];
  let reads = [4, 0];
  return {
    closed,
    OpenMode: { READ_ONLY: 1, READ_WRITE: 2, CREATE: 4, TRUNC: 8 },
    async open(_p, mode) { return { fd: mode === 1 ? 1 : 2 }; },
    async read() { return reads.shift(); },
    async write(_fd, buffer) {
      if (plan.writeError) { throw plan.writeError; }
      return buffer.byteLength;
    },
    async close(file) {
      closed.push(file.fd);
      if (file.fd === 1 && plan.srcCloseError) { throw plan.srcCloseError; }
      if (file.fd === 2 && plan.dstCloseError) { throw plan.dstCloseError; }
    }
  };
}
function copyWith(fileIo, warnings) {
  return new Function('fileIo', 'CoreServices', 'describeCatchError', 'COPY_CHUNK_SIZE', 'TAG',
    compiledCopy + '\nreturn streamCopyFile;')(fileIo, { logger: { warn(_t, m) { warnings.push(m); } } },
    e => (e && e.message) || String(e), 65536, 'test');
}

(async () => {
  {
    const warnings = [];
    const io = makeFileIo({ dstCloseError: new Error('EIO deferred write') });
    await assert.rejects(copyWith(io, warnings)('/src', 'file://docs/dst'),
      /close download destination failed: EIO deferred write/, 'destination close failure rejects');
    assert.deepEqual(io.closed, [1, 2], 'both descriptors are still closed');
    assert.ok(warnings.some(w => /close dst failed/.test(w)));
  }
  {
    const warnings = [];
    const io = makeFileIo({ srcCloseError: new Error('src close') });
    await copyWith(io, warnings)('/src', 'file://docs/dst');
    assert.deepEqual(io.closed, [1, 2], 'a read-only source close failure only warns');
    assert.ok(warnings.some(w => /close src failed/.test(w)));
  }
  {
    const warnings = [];
    const io = makeFileIo({ writeError: new Error('ENOSPC'), dstCloseError: new Error('EIO deferred write') });
    await assert.rejects(copyWith(io, warnings)('/src', 'file://docs/dst'), /^Error: ENOSPC$/,
      'the original copy error is not masked by a later close failure');
    assert.deepEqual(io.closed, [1, 2]);
  }
  {
    const io = makeFileIo({});
    await copyWith(io, [])('/src', 'file://docs/dst');
    assert.deepEqual(io.closed, [1, 2], 'a clean copy resolves and closes both descriptors');
  }

  // End to end: the save reports a retriable failure and keeps the temp file.
  const io = makeFileIo({ dstCloseError: new Error('EIO deferred write') });
  const streamCopyFile = copyWith(io, []);
  let deleted = 0;
  const Owner = new Function('picker', 'extractFileName', 'streamCopyFile', 'deleteQuietly', 'CoreServices',
    'describeCatchError', 'TAG', compiledSave + '\nreturn Owner;')(
    { DocumentSaveOptions: class {}, DocumentViewPicker: class { async save() { return ['file://docs/report.pdf']; } } },
    value => value.split('/').pop(), streamCopyFile, () => { deleted++; },
    { logger: { error() {}, warn() {} } }, String, 'test');
  const owner = new Owner();
  let cleared = 0;
  owner.activeSavePaths = new Set();
  owner.activeSaveOrder = [];
  owner.currentSuggestedName = '';
  owner.trackActiveSavePath = () => {};
  owner.untrackActiveSavePath = () => {};
  owner.currentTempPath = '/cache/web_download/report.pdf';
  owner.clearSession = () => { cleared++; owner.currentTempPath = ''; };
  const result = await owner.saveCompletedFile({});
  assert.deepEqual(result, { saved: false, cancelled: false, errorText: '保存失败，请重试' },
    'a close failure is reported as a failed save');
  assert.equal(deleted, 0, 'the temp file survives for a retry');
  assert.equal(cleared, 0);
  assert.equal(owner.currentTempPath, '/cache/web_download/report.pdf');
  console.log('PASS destination close failure fails the save without masking copy errors');
})().catch(error => { console.error(error); process.exitCode = 1; });
