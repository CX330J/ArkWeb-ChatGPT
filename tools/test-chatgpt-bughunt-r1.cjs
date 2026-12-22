'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.join(__dirname, '../entry/src/main/ets');
const read = relative => fs.readFileSync(path.join(root, relative), 'utf8').replace(/\r/g, '');
const service = read('app/WebDownloadService.ets');
const saveStart = service.indexOf('async saveCompletedFile(');
const saveEnd = service.indexOf('/** Cancel the in-flight download', saveStart);
const saveMethod = service.substring(saveStart, saveEnd)
  .replace(/^async saveCompletedFile/, 'async function saveCompletedFile');
const compiledSave = ts.transpileModule(saveMethod, {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;
let pickerResult = [];
let copyCalls = 0;
let copyFailure = false;
let deleted = 0;
let cleared = 0;
class DocumentSaveOptions {
  constructor() { this.newFileNames = []; }
}
class DocumentViewPicker {
  constructor(_context) {}
  async save(_options) { return pickerResult; }
}
const picker = { DocumentSaveOptions, DocumentViewPicker };
const saveCompletedFile = new Function('picker', 'streamCopyFile', 'CoreServices',
  'describeCatchError', 'deleteQuietly', 'extractFileName', 'TAG',
  compiledSave + '\nreturn saveCompletedFile;')(
  picker,
  async (_source, _destination) => {
    copyCalls++;
    if (copyFailure) { throw new Error('copy failed'); }
  },
  { logger: { error() {} } }, String, () => { deleted++; },
  value => value.substring(value.lastIndexOf('/') + 1), 'WebDownloadService');

function subject() {
  return {
    currentTempPath: '/cache/web_download/report.bin',
    clearSession() { cleared++; }
  };
}

(async () => {
  pickerResult = [];
  copyFailure = false;
  deleted = 0;
  cleared = 0;
  copyCalls = 0;
  const cancelledOwner = subject();
  const cancelled = await saveCompletedFile.call(cancelledOwner, {});
  assert.deepEqual(cancelled, { saved: false, cancelled: true, errorText: '已取消保存，可再次点击保存' });
  assert.equal(cancelledOwner.currentTempPath, '/cache/web_download/report.bin');
  assert.equal(deleted, 0);
  assert.equal(cleared, 0);
  assert.equal(copyCalls, 0);

  pickerResult = ['file://destination/report.bin'];
  copyFailure = true;
  const failedOwner = subject();
  const failed = await saveCompletedFile.call(failedOwner, {});
  assert.deepEqual(failed, { saved: false, cancelled: false, errorText: '保存失败，请重试' });
  assert.equal(failedOwner.currentTempPath, '/cache/web_download/report.bin');
  assert.equal(deleted, 0);
  assert.equal(cleared, 0);
  assert.equal(copyCalls, 1);

  copyFailure = false;
  const successOwner = subject();
  const success = await saveCompletedFile.call(successOwner, {});
  assert.deepEqual(success, { saved: true, cancelled: false, errorText: '' });
  assert.equal(deleted, 1);
  assert.equal(cleared, 1);

  const coordinator = read('app/AppCoordinator.ets');
  const resolveStart = coordinator.indexOf('async resolveDownloadDialog(save: boolean): Promise<void>');
  assert.ok(resolveStart >= 0, 'resolveDownloadDialog takes an explicit save intent');
  const resolve = coordinator.substring(resolveStart, coordinator.indexOf('/** Clamp the persisted', resolveStart));
  assert.match(resolve, /this\.downloadState = buildHiddenDownloadState\(\);\s*this\.publish\(\);/,
    'save picker starts with the old dialog hidden');
  assert.match(resolve, /if \(!result\.saved\)[\s\S]*?next\.visible = true[\s\S]*?next\.errorText = result\.errorText/,
    'save failure keeps a completed retry dialog with visible feedback');
  assert.match(resolve, /return;[\s\S]*?this\.downloadCompleted = false/,
    'successful save is the only completion path that clears the session');

  const ability = read('entryability/EntryAbility.ets');
  const stageStart = ability.indexOf('onWindowStageCreate(windowStage: window.WindowStage): void');
  const stage = ability.substring(stageStart, ability.indexOf('onConfigurationUpdate(', stageStart));
  const detachIndex = stage.indexOf('this.detachWindowListeners();');
  const assignIndex = stage.indexOf('this.mainWindow = windowClass;');
  assert.ok(detachIndex >= 0 && detachIndex < assignIndex,
    'old window listeners are detached before mainWindow is replaced');
  assert.match(stage, /this\.detachWindowListeners\(\);[\s\S]*?this\.mainWindow = windowClass;/);
  const vaultSource = read('core/security/HuksVault.ets');
  assert.equal((vaultSource.match(/let sessionHandle: huks\.HuksSessionHandle \| null = null/g) || []).length, 2);
  assert.equal((vaultSource.match(/await huks\.abortSession\(sessionHandle\.handle, options\)/g) || []).length, 2);
  assert.match(vaultSource, /if \(sessionHandle !== null && !finishCompleted\)/,
    'HUKS abort runs only for an initialized session whose finish did not complete');

  const manager = read('proxy/core/ProxyManager.ets');
  const admissionStart = manager.indexOf('private async admitOutOfPoolChainForProbe(');
  const admission = manager.substring(admissionStart,
    manager.indexOf('/** True while a bounded probe-and-select pass owns the kernel.', admissionStart));
  assert.match(admission, /this\.probeAdmissionRunning \|\|/,
    'a second out-of-pool probe is rejected before any async admission work');
  assert.match(admission, /const ownerToken: number = this\.probeAdmissionToken;/);
  assert.match(admission, /if \(this\.probeAdmissionToken === ownerToken\) \{\s*this\.probeAdmissionRunning = false;/,
    'only the admission owner can release the probe lock');

  const ports = read('proxy/core/ProxyListenerPorts.ets');
  const listenerStageStart = ports.indexOf('async stage(prefs: IPreferencesStore, requested: ListenerPair): Promise<void>');
  const listenerStage = ports.substring(listenerStageStart,
    ports.indexOf('\n  }\n}\n\nexport const proxyListeners', listenerStageStart));
  const lockIndex = listenerStage.indexOf('this.staging = true;');
  const firstAwaitIndex = listenerStage.indexOf('await ');
  assert.ok(lockIndex >= 0 && lockIndex < firstAwaitIndex,
    'port staging claims its lock before the first await');
  assert.match(listenerStage, /if \(this\.staging\) \{ throw new Error\('正在保存端口'\); \}/);
  console.log('PASS completed-download cancel/failure preservation and retry feedback');
})().catch(error => { console.error(error); process.exitCode = 1; });
