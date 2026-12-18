const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(process.env.DOWNLOAD_TEST_ROOT || path.join(__dirname, '../entry/src/main/ets'));
const read = file => fs.readFileSync(path.join(root, file + '.ets'), 'utf8').replaceAll('\r\n', '\n');
const dialog = read('component/DownloadConfirmDialog');
const page = read('pages/Index');
const body = dialog.slice(dialog.indexOf('  private handleCancel('), dialog.indexOf('  @Builder', dialog.indexOf('  private handleCancel(')));
const host = page.slice(page.indexOf('  private readonly onDownloadEvent:'), page.indexOf('  aboutToAppear()', page.indexOf('  private readonly onDownloadEvent:')));
const script = [read('contants/EventIdConstants'), read('delegate/IWebDownloadFile'), read('delegate/WebDownloadFileImpl'),
  `export class Dialog { ${body} }`, `export class Host { ${host} }`].join('\n').replace(/^import .*$/gm, '');
const api = {};
const events = [];
class Delegate {
  onBeforeDownload(fn) { this.before = fn; }
  onDownloadUpdated(fn) { this.update = fn; }
  onDownloadFinish(fn) { this.finish = fn; }
  onDownloadFailed(fn) { this.fail = fn; }
}
const bus = { post(key, data) { if (key === 'affffa') hostPage.onDownloadEvent({data}); } };
vm.runInNewContext(ts.transpileModule(script, { compilerOptions: {
  module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021
} }).outputText, {exports: api, webview: {WebDownloadDelegate: Delegate}, EmitterUtil: bus,
  ProgressThrottle: class { reset() {} }, systemToastOptions: message => ({message}), promptAction: {showToast() {}}, console,
  getContext: () => ({cacheDir:'/cache'}), fileIo: {accessSync: () => false, unlink: async () => {}}});
const hostPage = new api.Host();
let visible = false;
hostPage.onDownloadEvent = event => {
  if (event.data === 1 && !visible) { visible = true; hostPage.downloadWebLoading.open(); }
  else if (event.data === 2 && visible) { visible = false; hostPage.downloadWebLoading.close(); }
};
hostPage.downloadWebLoading = {open() {events.push('open');}, close() {events.push('close');}};
const ui = new api.Dialog();
const helper = api.WebDownloadFileHelper.getInstance();
let delegate;
helper.setDownloadDelegate({setDownloadDelegate(d) {delegate = d;}});
const item = guid => ({getGuid: () => guid, getFullPath: () => '', cancel() {delegate.fail(this);}});
async function check() {
  const first = item('first');
  delegate.before(first);
  ui.handleCancel(); // No controller is injected into the dialog.
  delegate.fail(first);
  await delegate.finish(first);
  assert.deepEqual(events, ['open', 'close']);
  events.length = 0;
  const second = item('second');
  delegate.before(second);
  let release;
  helper.saveFile = () => new Promise(resolve => {release = resolve;});
  const saving = delegate.finish(item('second'));
  assert.equal(typeof release, 'function');
  delegate.before(item('third'));
  release(); await saving;
  delegate.fail(item('second')); delegate.fail(item(''));
  assert.equal(helper.hasPendingItem(), true);
  assert.deepEqual(events, ['open']);
  helper.saveFile = async () => {};
  await delegate.finish(item('third'));
  assert.equal(helper.hasPendingItem(), false);
  assert.deepEqual(events, ['open', 'close']);
  console.log('PASS cancel, synchronous failure, replacement during save, GUID wrappers and stale callbacks');
}
check().catch(e => {console.error(e); process.exitCode = 1;});
