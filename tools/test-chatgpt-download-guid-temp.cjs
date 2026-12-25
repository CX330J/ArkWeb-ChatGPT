'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const source = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/app/WebDownloadService.ets'), 'utf8');
const ast = ts.createSourceFile('WebDownloadService.ets', source, ts.ScriptTarget.Latest, true);
const coordinatorDeclaration = ast.statements.find(statement =>
  ts.isClassDeclaration(statement) && statement.name && statement.name.text === 'WebDownloadCoordinator');
assert.ok(coordinatorDeclaration, 'WebDownloadCoordinator declaration is present');

const functionNames = new Set([
  'sanitizeDownloadFileName', 'buildUniqueDownloadPath', 'truncateUtf16', 'fileSuffixFor'
]);
const functionDeclarations = ast.statements.filter(statement =>
  ts.isFunctionDeclaration(statement) && statement.name && functionNames.has(statement.name.text));
assert.equal(functionDeclarations.length, functionNames.size, 'download helpers are available for the harness');

const compiled = ts.transpileModule([
  'const DOWNLOAD_SUBDIR = \'web_download\';',
  'const MAX_DOWNLOAD_NAME_LENGTH = 120;',
  'const MAX_TRACKED_SAVE_PATHS = 8;',
  'let nextDownloadSequence = 1;',
  'let nextEmitterBaseId = 77000;',
  'const TAG = \'test\';',
  ...functionDeclarations.map(declaration => declaration.getText(ast).replace(/^export\s+/, '')),
  coordinatorDeclaration.getText(ast).replace(/^export\s+/, '')
].join('\n'), { compilerOptions: {
  target: ts.ScriptTarget.ES2021,
  module: ts.ModuleKind.CommonJS
} }).outputText;

const stateEvents = [];
const deletedPaths = [];
const toastMessages = [];
const emitter = {
  emit(_id, event) {
    if (event && typeof event.data === 'number') {
      stateEvents.push(event.data);
    }
  }
};
const webview = {
  WebDownloadDelegate: class {
    onBeforeDownload(callback) { this.before = callback; }
    onDownloadUpdated(callback) { this.updated = callback; }
    onDownloadFailed(callback) { this.failed = callback; }
    onDownloadFinish(callback) { this.finish = callback; }
  }
};
const picker = {
  DocumentSaveOptions: class {},
  DocumentViewPicker: class {
    constructor() {}
    save() { return Promise.resolve([]); }
  }
};
let ingressOpen = true;
const WebEgressGate = { isOpen: () => ingressOpen };
const CoreServices = { logger: { warn() {}, error() {} } };
const describeCatchError = error => String(error);
const systemToastOptions = message => ({ message });
const ensureDownloadDir = () => {};
const deleteQuietly = value => { deletedPaths.push(value); };
const streamCopyFile = async () => {};
const DOWNLOAD_PROGRESS_EVENT_ID = 'progress';
const DOWNLOAD_STATE_EVENT_ID = 'state';
const DOWNLOAD_STATE_DOWNLOADING = 1;
const DOWNLOAD_STATE_SUCCESS = 2;
const DOWNLOAD_STATE_FAILED = 3;

const Coordinator = new Function(
  'webview', 'emitter', 'picker', 'WebEgressGate', 'CoreServices', 'describeCatchError', 'systemToastOptions',
  'ensureDownloadDir', 'deleteQuietly', 'streamCopyFile', 'DOWNLOAD_PROGRESS_EVENT_ID',
  'DOWNLOAD_STATE_EVENT_ID', 'DOWNLOAD_STATE_DOWNLOADING', 'DOWNLOAD_STATE_SUCCESS',
  'DOWNLOAD_STATE_FAILED',
  compiled + '\nreturn WebDownloadCoordinator;'
)(webview, emitter, picker, WebEgressGate, CoreServices, describeCatchError, systemToastOptions,
  ensureDownloadDir, deleteQuietly, streamCopyFile, DOWNLOAD_PROGRESS_EVENT_ID,
  DOWNLOAD_STATE_EVENT_ID, DOWNLOAD_STATE_DOWNLOADING, DOWNLOAD_STATE_SUCCESS,
  DOWNLOAD_STATE_FAILED);

const firstPath = new Function(compiled + '\nreturn buildUniqueDownloadPath;')();
const pathA = firstPath('/cache', 'report.pdf');
const pathB = firstPath('/cache', 'report.pdf');
assert.notEqual(pathA, pathB, 'same-name downloads receive distinct temp paths');
assert.match(pathA, /\/web_download\/\d+_\d+_report\.pdf$/);
assert.match(pathB, /\/web_download\/\d+_\d+_report\.pdf$/);

const sanitize = new Function(compiled + '\nreturn sanitizeDownloadFileName;')();
const emojiName = 'a'.repeat(115) + '\ud83d\ude80' + '.pdf';
const safeEmojiName = sanitize(emojiName);
assert.equal(safeEmojiName.endsWith('.pdf'), true, 'long names retain their extension');
assert.equal(safeEmojiName.length <= 120, true, 'sanitized names stay within the UTF-16 length cap');
for (let index = 0; index < safeEmojiName.length; index++) {
  const codeUnit = safeEmojiName.charCodeAt(index);
  if (codeUnit >= 0xD800 && codeUnit <= 0xDBFF) {
    assert.equal(index + 1 < safeEmojiName.length && safeEmojiName.charCodeAt(index + 1) >= 0xDC00 &&
      safeEmojiName.charCodeAt(index + 1) <= 0xDFFF, true, 'every high surrogate keeps its low pair');
  } else if (codeUnit >= 0xDC00 && codeUnit <= 0xDFFF) {
    assert.equal(index > 0 && safeEmojiName.charCodeAt(index - 1) >= 0xD800 &&
      safeEmojiName.charCodeAt(index - 1) <= 0xDBFF, true, 'every low surrogate keeps its high pair');
  }
}
assert.equal(sanitize('download', 'pdf'), 'download.pdf', 'MIME fallback adds a missing extension');
assert.equal(sanitize('', 'pdf').endsWith('.pdf'), true, 'MIME fallback can supply an extension');
const suffixFor = new Function(compiled + '\nreturn fileSuffixFor;')();
assert.equal(suffixFor('application/pdf', 'download'), 'pdf', 'MIME suffix is available for extensionless names');

(async () => {
  const controller = { setDownloadDelegate(delegate) { this.delegate = delegate; } };
  const abilityContext = {
    windowStage: {
      getMainWindowSync() {
        return {
          getUIContext: () => ({
            getPromptAction: () => ({ showToast: options => toastMessages.push(options.message) })
          })
        };
      }
    }
  };
  let proxyRequired = true, proxyReady = true;
  const coordinator = new Coordinator(controller, '/cache', () => proxyRequired, () => proxyReady, abilityContext);
  coordinator.attachToController();
  const delegate = controller.delegate;
  const makeItem = (guid, url, name = 'report.pdf', mimeType = 'application/pdf') => ({
    guid,
    url,
    name,
    mimeType,
    cancelCount: 0,
    startPath: '',
    getGuid() { return this.guid; },
    getUrl() { return this.url; },
    getSuggestedFileName() { return this.name; },
    getMimeType() { return this.mimeType; },
    getPercentComplete() { return 42; },
    cancel() { this.cancelCount += 1; },
    start(value) { this.startPath = value; }
  });

  for (const [open, required, ready, allowed] of [
    [false, false, false, false], [false, false, true, false],
    [false, true, false, false], [false, true, true, false],
    [true, false, false, true], [true, false, true, true],
    [true, true, false, false], [true, true, true, true]
  ]) {
    ingressOpen = open;
    proxyRequired = required;
    proxyReady = ready;
    const item = makeItem('gate-check', 'https://cdn.example.test/file.pdf');
    delegate.before(item);
    assert.equal(item.startPath.length > 0, allowed);
    assert.equal(item.cancelCount, allowed ? 0 : 1);
    if (allowed) coordinator.cancelQuietly();
  }
  ingressOpen = proxyRequired = proxyReady = true;
  console.log('PASS all eight native ingress, required proxy and UI readiness combinations for downloads');

  const first = makeItem('guid-first', 'https://cdn.example.test/report.pdf');
  delegate.before(first);
  assert.equal(first.cancelCount, 0);
  assert.equal(first.startPath.length > 0, true);
  assert.equal(stateEvents.at(-1), DOWNLOAD_STATE_DOWNLOADING);

  delegate.updated({
    getGuid() { return 'guid-first'; },
    getPercentComplete() { return 42; }
  });
  assert.equal(coordinator.percent, 42, 'updated callbacks match a wrapper with the same GUID');
  const refusedWhileActive = makeItem('guid-first', 'blob:https://chat.openai.com/export');
  delegate.before(refusedWhileActive);
  assert.equal(refusedWhileActive.cancelCount, 1);
  assert.equal(first.cancelCount, 0, 'a refused second download does not cancel the active download');
  assert.equal(coordinator.currentGuid, 'guid-first', 'refusal cannot clear even a same-GUID active session');
  assert.equal(toastMessages.at(-1), '暂不支持 blob/data 下载，请尝试直接下载文件');
  delegate.finish({ getGuid() { return 'guid-first'; } });
  assert.equal(stateEvents.at(-1), DOWNLOAD_STATE_SUCCESS);

  let resolvePicker;
  picker.DocumentViewPicker.prototype.save = () => new Promise(resolve => {
    resolvePicker = resolve;
  });
  const savePromise = coordinator.saveCompletedFile({});
  await new Promise(resolve => setImmediate(resolve));

  const second = makeItem('guid-second', 'https://cdn.example.test/report.pdf');
  delegate.before(second);
  assert.equal(first.cancelCount, 1, 'an accepted replacement cancels the superseded item');
  assert.notEqual(first.startPath, second.startPath, 'same-name replacement receives a distinct temp path');
  assert.equal(deletedPaths.includes(first.startPath), false, 'a temp file owned by a save picker is retained');

  resolvePicker(['/documents/report.pdf']);
  const saved = await savePromise;
  assert.equal(saved.saved, true, 'the original download remains saveable after same-name replacement');
  assert.equal(deletedPaths.includes(first.startPath), true, 'the saved temp file is cleaned up by its own save');
  assert.equal(deletedPaths.includes(second.startPath), false, 'saving the old file does not delete the new transfer');

  coordinator.cancelQuietly();
  const refusedData = makeItem('guid-refused-data', 'data:text/plain,export', 'download', 'text/plain');
  delegate.before(refusedData);
  assert.equal(refusedData.cancelCount, 1, 'data downloads are actively refused');
  assert.equal(toastMessages.at(-1), '暂不支持 blob/data 下载，请尝试直接下载文件');
  assert.equal(stateEvents.at(-1), DOWNLOAD_STATE_FAILED,
    'refused blob/data downloads publish visible failure feedback when no active session remains');

  console.log('PASS GUID identity, refused-download isolation, unique temp paths, save retention, and UTF-16 filename checks');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
