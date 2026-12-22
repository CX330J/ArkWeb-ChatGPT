'use strict';
// P1-2: the completed-download dialog must offer a discard path, and a system
// Back must resolve through the coordinator so the staged temp file is deleted
// and later downloads can reopen the dialog.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.join(__dirname, '../entry/src/main/ets');
const read = relative => fs.readFileSync(path.join(root, relative + '.ets'), 'utf8').replace(/\r/g, '');
const serviceSource = read('app/WebDownloadService');
const appSource = read('app/AppCoordinator');
const indexSource = read('pages/Index');
const compileOptions = { compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS } };

function parse(name, source) {
  return ts.createSourceFile(name, source, ts.ScriptTarget.Latest, true);
}
function topFunction(ast, name) {
  const node = ast.statements.find(s => ts.isFunctionDeclaration(s) && s.name && s.name.text === name);
  assert.ok(node, 'function ' + name + ' exists');
  return node.getText(ast).replace(/^export\s+/, '');
}
function members(ast, className, names) {
  const cls = ast.statements.find(s => ts.isClassDeclaration(s) && s.name && s.name.text === className);
  assert.ok(cls, 'class ' + className + ' exists');
  return names.map(name => {
    const member = cls.members.find(m => m.name && m.name.getText(ast) === name);
    assert.ok(member, className + '.' + name + ' exists');
    return member.getText(ast);
  }).join('\n');
}
function compileClass(name, body, params, args) {
  const output = ts.transpileModule('class ' + name + ' {\n' + body + '\n}', compileOptions).outputText;
  return new Function(...params, output + '\nreturn ' + name + ';')(...args);
}

// ---------------------------------------------------------------- dialog UI
// The dialog is an ArkUI struct (not parseable as a TS class), so slice the
// handler methods textually and compile them into a plain class.
const dialogStart = serviceSource.indexOf('export struct DownloadConfirmDialog');
const dialogEnd = serviceSource.indexOf('/** Emitter ids (string form', dialogStart);
const dialog = serviceSource.substring(dialogStart, dialogEnd);
function slice(source, startMarker, endMarker) {
  const start = source.indexOf(startMarker);
  assert.ok(start >= 0, startMarker + ' present');
  const end = source.indexOf(endMarker, start + startMarker.length);
  assert.ok(end > start, endMarker + ' follows ' + startMarker);
  return source.substring(start, end);
}
const handlers = [
  slice(dialog, '  private handleCancel(): void', '  private handleSave(): void'),
  slice(dialog, '  private handleSave(): void', '  build() {'),
  slice(dialog, '  private onSaveCompleted(): void', '\n}\n')
].join('\n');
const Dialog = compileClass('Dialog', handlers, [], []);
function dialogHarness(started) {
  const calls = [];
  const ui = new Dialog();
  ui.isDownloading = false;
  ui.dialogController = { close() { calls.push('close'); } };
  ui.onStartRequested = () => { calls.push('start'); return started; };
  ui.onSaveRequested = () => { calls.push('save'); };
  ui.onCancelRequested = () => { calls.push('cancel'); };
  return { ui, calls };
}
{
  const { ui, calls } = dialogHarness(true);
  ui.onSaveCompleted();
  assert.deepEqual(calls, ['save', 'close'], 'completed 保存 requests a save, never a cancel');
}
{
  const { ui, calls } = dialogHarness(true);
  ui.handleCancel();
  assert.deepEqual(calls, ['cancel', 'close'], '丢弃/取消下载 resolve as cancel');
}
{
  const { ui, calls } = dialogHarness(false);
  ui.handleSave();
  assert.deepEqual(calls, ['start', 'cancel', 'close'],
    'an unstartable save resolves through the coordinator instead of only closing the controller');
}
const completedStart = dialog.indexOf('if (this.completed) {');
const completedBranch = dialog.substring(completedStart, dialog.indexOf('} else if (this.isDownloading) {', completedStart));
assert.match(completedBranch, /Button\('丢弃'\)[\s\S]*?this\.handleCancel\(\)/, 'completed dialog renders a discard button');
assert.match(completedBranch, /Button\('保存'\)[\s\S]*?this\.onSaveCompleted\(\)/, 'completed dialog still renders 保存');
assert.match(dialog, /onSaveRequested: \(\) => void/, 'dialog exposes a dedicated save callback');

// -------------------------------------------------------- coordinator resolve
const appAst = parse('AppCoordinator.ets', appSource);
const helpers = [topFunction(appAst, 'buildHiddenDownloadState'), topFunction(appAst, 'copyDownloadState')]
  .map(text => ts.transpileModule(text, compileOptions).outputText).join('\n');
const resolveText = members(appAst, 'AppCoordinator', ['resolveDownloadDialog']);
assert.match(resolveText, /async resolveDownloadDialog\(save: boolean\): Promise<void>/);
const App = new Function(helpers + '\n' + ts.transpileModule('class App {\n' + resolveText + '\n}', compileOptions).outputText +
  '\nreturn App;')();
function appHarness(completed, saveResult) {
  const calls = [];
  const app = new App();
  app.context = {};
  app.downloadCompleted = completed;
  app.downloadState = { visible: true, fileName: 'report.pdf', mimeType: '', totalBytes: 0, receivedBytes: 0,
    percent: completed ? 100 : 40, isDownloading: !completed, completed, errorText: '' };
  app.downloadCoordinator = {
    cancelQuietly() { calls.push('cancelQuietly'); },
    async saveCompletedFile() { calls.push('saveCompletedFile'); return saveResult; }
  };
  app.publish = () => { calls.push('publish:' + app.downloadState.visible); };
  app.syncDownloadKeeper = () => {};
  return { app, calls };
}

(async () => {
  {
    const { app, calls } = appHarness(true, { saved: true, cancelled: false, errorText: '' });
    await app.resolveDownloadDialog(false);
    assert.deepEqual(calls, ['cancelQuietly', 'publish:false'], 'discarding a completed file never opens the picker');
    assert.equal(app.downloadCompleted, false);
    assert.equal(app.downloadState.visible, false);
  }
  {
    const { app, calls } = appHarness(false, { saved: true, cancelled: false, errorText: '' });
    await app.resolveDownloadDialog(false);
    assert.deepEqual(calls, ['cancelQuietly', 'publish:false'], 'cancel stops an in-flight transfer');
  }
  {
    const { app, calls } = appHarness(true, { saved: false, cancelled: true, errorText: '已取消保存，可再次点击保存' });
    await app.resolveDownloadDialog(true);
    assert.deepEqual(calls, ['publish:false', 'saveCompletedFile', 'publish:true'],
      'a cancelled picker keeps the completed dialog retriable');
    assert.equal(app.downloadState.completed, true);
    assert.equal(app.downloadCompleted, true);
    // The retry dialog can now be discarded; this used to loop back to 保存.
    calls.length = 0;
    await app.resolveDownloadDialog(false);
    assert.deepEqual(calls, ['cancelQuietly', 'publish:false']);
    assert.equal(app.downloadCompleted, false);
  }
  {
    const { app, calls } = appHarness(true, { saved: true, cancelled: false, errorText: '' });
    await app.resolveDownloadDialog(true);
    assert.deepEqual(calls, ['publish:false', 'saveCompletedFile', 'publish:false']);
    assert.equal(app.downloadCompleted, false);
  }

  // ---------------------------------------------------- host back-press flow
  const hostStart = indexSource.indexOf('private syncDownloadDialog(): void');
  const hostMethods = indexSource.substring(hostStart, indexSource.indexOf('// BFCache', hostStart));
  assert.match(hostMethods, /onWillDismiss: \(action: DismissDialogAction\): void =>/);
  assert.match(hostMethods, /onSaveRequested: \(\): void => \{ void this\.coordinator\.resolveDownloadDialog\(true\); \}/);
  assert.match(hostMethods, /onCancelRequested: \(\): void => \{ void this\.coordinator\.resolveDownloadDialog\(false\); \}/);
  const DismissReason = { PRESS_BACK: 0, TOUCH_OUTSIDE: 1, CLOSE_BUTTON: 2, SLIDE_DOWN: 3 };
  const controllers = [];
  const Host = compileClass('Host', hostMethods,
    ['CoordinatorDownloadConfirmDialog', 'CustomDialogController', 'DialogAlignment', 'Curve', 'PlayMode', 'DismissReason'],
    [props => props, class {
      constructor(options) { this.options = options; this.opened = 0; this.closed = 0; controllers.push(this); }
      open() { this.opened++; }
      close() { this.closed++; }
    }, { Bottom: 1 }, { Ease: 1 }, { Normal: 1 }, DismissReason]);
  const resolves = [];
  const page = new Host();
  page.downloadDialogOpen = false;
  page.downloadWebLoading = null;
  page.coordinator = {
    confirmDownloadDialog: () => true,
    resolveDownloadDialog(save) {
      resolves.push(save);
      page.ui = { downloadState: Object.assign({}, page.ui.downloadState, { visible: false }) };
      page.syncDownloadDialog();
    }
  };
  page.ui = { downloadState: { visible: true, fileName: 'report.pdf', mimeType: '', totalBytes: 0, receivedBytes: 0,
    percent: 100, isDownloading: false, completed: true, errorText: '' } };
  page.syncDownloadDialog();
  assert.equal(controllers.length, 1);
  const first = controllers[0];
  assert.equal(first.opened, 1);
  first.options.onWillDismiss({ reason: DismissReason.TOUCH_OUTSIDE, dismiss() {} });
  assert.deepEqual(resolves, [], 'only Back dismisses; autoCancel stays off');
  assert.equal(page.downloadDialogOpen, true);
  first.options.onWillDismiss({ reason: DismissReason.PRESS_BACK, dismiss() {} });
  assert.deepEqual(resolves, [false], 'Back discards through the coordinator');
  assert.equal(page.downloadDialogOpen, false, 'Back clears the host open flag');
  assert.equal(page.downloadWebLoading, null);
  assert.ok(first.closed >= 1);
  page.ui = { downloadState: Object.assign({}, page.ui.downloadState, { visible: true, completed: false, isDownloading: true }) };
  page.syncDownloadDialog();
  assert.equal(controllers.length, 2, 'the next download reopens a fresh dialog after Back');
  assert.equal(controllers[1].opened, 1);
  controllers[1].options.builder.onSaveRequested();
  assert.deepEqual(resolves, [false, true]);

  // ------------------------------------------- discard deletes the temp file
  const serviceAst = parse('WebDownloadService.ets', serviceSource);
  const deleteQuietly = ts.transpileModule(topFunction(serviceAst, 'deleteQuietly'), compileOptions).outputText;
  const sessionMethods = members(serviceAst, 'WebDownloadCoordinator',
    ['cancelQuietly', 'deleteTempQuietly', 'clearSession']);
  const pending = [];
  const fileIo = { unlink(p) { const done = fs.promises.unlink(p); pending.push(done); return done; } };
  const logger = { warn() {} };
  const Coordinator = new Function('fileIo', 'CoreServices', 'describeCatchError', 'TAG',
    deleteQuietly + '\n' + ts.transpileModule('class Coordinator {\n' + sessionMethods + '\n}', compileOptions).outputText +
    '\nreturn Coordinator;')(fileIo, { logger }, String, 'test');
  const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'arkchat-discard-'));
  try {
    const tempPath = path.join(tempDir, 'report.pdf');
    fs.writeFileSync(tempPath, Buffer.alloc(4096, 7));
    const owner = new Coordinator();
    let cancelled = 0;
    owner.activeSavePaths = new Set();
    owner.activeSaveOrder = [];
    owner.currentItem = { cancel() { cancelled++; } };
    owner.currentTempPath = tempPath;
    owner.percent = 100;
    owner.cancelQuietly();
    await Promise.all(pending);
    assert.equal(fs.existsSync(tempPath), false, 'discard removes the staged temp file');
    assert.equal(cancelled, 1);
    assert.equal(owner.currentItem, null);
    assert.equal(owner.currentTempPath, '');
  } finally {
    fs.rmSync(tempDir, { recursive: true, force: true });
  }
  console.log('PASS completed-download discard, Back-press cleanup, and dialog reopen');
})().catch(error => { console.error(error); process.exitCode = 1; });
