'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.join(__dirname, '../entry/src/main/ets');
const read = relative => fs.readFileSync(path.join(root, relative + '.ets'), 'utf8');
const index = read('pages/Index');
const app = read('app/AppCoordinator');
const service = read('app/WebDownloadService');
const legacy = read('delegate/IWebDownloadFile');

assert.doesNotMatch(index, /setDownloadDelegate|ensureDownloadDelegate|WebDownloadFileHelper/,
  'the page must not replace the coordinator delegate');
assert.match(app, /coordinator\.attachToController\(\)/);
assert.equal((service.match(/\.setDownloadDelegate\(this\.delegate\)/g) || []).length, 1,
  'WebDownloadCoordinator is the sole controller delegate owner');
assert.match(app, /this\.syncDownloadKeeper\(next\.isDownloading\)/,
  'coordinator state transitions synchronize the background download keeper');
assert.match(legacy, /setDownloadDelegate\(controller:/,
  'legacy helper API may remain, but it is no longer attached by the page');

const start = index.indexOf('private syncDownloadDialog(): void');
const end = index.indexOf('// BFCache', start);
const method = index.substring(start, end);
assert.match(method, /if \(this\.ui\.downloadState\.visible\)/);
assert.match(method, /downloadState: this\.ui\.downloadState/);
assert.match(method, /this\.coordinator\.confirmDownloadDialog\(\)/);
assert.match(method, /this\.coordinator\.resolveDownloadDialog\(true\)/);
assert.match(method, /this\.coordinator\.resolveDownloadDialog\(false\)/);
assert.match(index, /this\.syncDownloadDialog\(\);/);

const compiled = ts.transpileModule('class Host { ' + method + ' }', { compilerOptions: {
  target: ts.ScriptTarget.ES2021
} }).outputText;
let builderOptions;
let openCount = 0;
const Host = new Function('CoordinatorDownloadConfirmDialog', 'CustomDialogController', 'DialogAlignment', 'Curve', 'PlayMode',
  compiled + '\nreturn Host;')((props) => { builderOptions = props; return props; }, class {
  constructor(options) { this.options = options; }
  open() { openCount++; }
  close() {}
}, { Bottom: 1 }, { Ease: 1 }, { Normal: 1 });
const visibleState = { visible: true, fileName: 'early.pdf', mimeType: 'application/pdf', totalBytes: 0,
  receivedBytes: 0, percent: 0, isDownloading: true, completed: false, errorText: '' };
const page = new Host();
page.ui = { downloadState: visibleState };
page.coordinator = { confirmDownloadDialog: () => true, resolveDownloadDialog() {} };
page.downloadDialogOpen = false;
page.downloadWebLoading = null;
page.syncDownloadDialog();
assert.equal(openCount, 1, 'a pre-FCP coordinator state opens the mounted confirmation/progress UI');
assert.equal(page.downloadWebLoading.options.builder.downloadState, visibleState);
assert.equal(builderOptions.onStartRequested(), true);
builderOptions.onCancelRequested();
assert.equal(page.downloadDialogOpen, true, 'the coordinator owns dismissal after resolving the download');
console.log('PASS single download delegate owner and pre-FCP dialog mounting');
