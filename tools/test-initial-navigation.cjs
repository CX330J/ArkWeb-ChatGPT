// Execute the production page methods with controlled attachment/gate ordering.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
const { shouldReloadOnGateOpen } = require(path.join(__dirname,
  '../entry/src/main/ets/web/HandoffNavigation.ets'));
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/pages/Index.ets'), 'utf8');
function method(name, visibility = 'private ') {
  const start = source.indexOf('  ' + visibility + name + '(');
  assert.ok(start >= 0, 'production method exists: ' + name);
  const parsed = ts.createSourceFile('page.ts', 'class Harness {\n' + source.slice(start), ts.ScriptTarget.Latest, true);
  return parsed.statements[0].members[0].getText(parsed);
}
const methods = [method('tryStartInitialNavigation'), method('onProxyGateOpened'),
  method('onColdStartUrlChange', ''), method('onBenchModeFlagChanged'), method('onUiChanged')];
const compiled = ts.transpileModule('class Harness {\n' + methods.join('\n') + '\n}', {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
}).outputText;
const gate = { open: false, isOpen() { return this.open; } };
const Harness = new Function('WebEgressGate', 'url', 'BENCH_PAGE_URL', 'BenchConsoleModifier',
  'shouldReloadOnGateOpen', 'appLogger', compiled + '\nreturn Harness;')(gate, 'https://chatgpt.com',
  'resource://rawfile/chatgpt_fluency_bench.html', class {}, shouldReloadOnGateOpen,
  { info() {}, warn() {}, error() {} });
function fixture() {
  gate.open = false;
  const page = new Harness();
  Object.assign(page, { finishRenderRecoveryCover() {}, noteGatePresentation() {}, reloadDeferredRenderExit() {},
    syncStatusBarContrast() {}, syncDownloadDialog() {}, pageDisposed: false, webAttached: false, initialNavigationStarted: false,
    benchMode: false, benchModeFlag: false, currentUrl: 'https://chatgpt.com',
    ui: { proxyGateReady: false, webMountKey: 'new', activeProfile: { lastUrl: 'https://chatgpt.com/c/latest' } },
    pendingHandoffHome: false, retainedNetworkDocument: false, webNetworkSuspended: false,
    handoffNav: { hasContent: false, clear() {} }, needsReloadOnGateOpen: false,
    handoffReloadUrl: '', calls: [], lastWebMountKey: 'old',
    controller: { getUrl: () => 'about:blank' },
    applyUaAndLoad() { this.calls.push(this.currentUrl); },
    dispatchBlanklessLoad(target) { this.calls.push(target); },
    syncBlanklessBoundaries() {}, resumeWebNetworkIfSuspended() {}, hideMenu() {},
    publishWebNetwork(available) { this.calls.push(available); }
  });
  return page;
}
let count = 0;
function test(name, body) { body(); count++; console.log('PASS ' + name); }
test('attachment before gate sends no premature remote request', () => {
  const page = fixture(); page.webAttached = true;
  page.tryStartInitialNavigation(); assert.deepEqual(page.calls, []);
  page.ui.proxyGateReady = true; gate.open = true;
  page.onProxyGateOpened(); assert.deepEqual(page.calls, ['https://chatgpt.com']);
});
test('gate before attachment waits for the controller', () => {
  const page = fixture(); page.ui.proxyGateReady = true; gate.open = true;
  page.onProxyGateOpened(); assert.deepEqual(page.calls, []);
  page.webAttached = true; page.tryStartInitialNavigation(); assert.equal(page.calls.length, 1);
});
test('both UI approval and native route are required', () => {
  const page = fixture(); page.webAttached = true; page.ui.proxyGateReady = true;
  page.tryStartInitialNavigation(); assert.deepEqual(page.calls, []);
  page.ui.proxyGateReady = false; gate.open = true;
  page.tryStartInitialNavigation(); assert.deepEqual(page.calls, []);
});
test('repeated attachment and gate callbacks dispatch once', () => {
  const page = fixture(); page.webAttached = true; page.ui.proxyGateReady = true; gate.open = true;
  page.tryStartInitialNavigation(); page.tryStartInitialNavigation(); page.onProxyGateOpened();
  assert.equal(page.calls.length, 1);
});
test('local benchmark starts with the network gate closed', () => {
  const page = fixture(); page.webAttached = true; page.benchMode = true;
  page.currentUrl = 'resource://rawfile/chatgpt_fluency_bench.html'; page.tryStartInitialNavigation();
  assert.deepEqual(page.calls, [page.currentUrl]);
});
test('deep link received while waiting replaces the first target', () => {
  const page = fixture(); page.webAttached = true; page.coldStartUrl = 'https://chatgpt.com/c/latest';
  page.onColdStartUrlChange(); assert.deepEqual(page.calls, []);
  page.ui.proxyGateReady = true; gate.open = true; page.onProxyGateOpened();
  assert.deepEqual(page.calls, [page.coldStartUrl]);
});
test('bootstrap remount cannot bypass the closed initial gate', () => {
  const page = fixture(); page.webAttached = true; page.onUiChanged();
  assert.deepEqual(page.calls, []);
  page.ui.proxyGateReady = true; gate.open = true; page.onProxyGateOpened();
  assert.deepEqual(page.calls, ['https://chatgpt.com/c/latest']);
});
test('switching to local bench while waiting starts immediately', () => {
  const page = fixture(); page.webAttached = true; page.benchModeFlag = true;
  page.onBenchModeFlagChanged(); assert.deepEqual(page.calls, ['resource://rawfile/chatgpt_fluency_bench.html']);
});
test('disposed pages cannot start when the gate opens late', () => {
  const page = fixture(); page.webAttached = true; page.pageDisposed = true;
  page.ui.proxyGateReady = true; gate.open = true; page.onProxyGateOpened();
  assert.deepEqual(page.calls, []);
});
test('later handoff preserves an already visible conversation', () => {
  const page = fixture(); page.initialNavigationStarted = true; page.retainedNetworkDocument = true;
  page.handoffNav.hasContent = true; page.needsReloadOnGateOpen = true;
  page.onProxyGateOpened(); assert.deepEqual(page.calls, [true]);
});
console.log('Initial navigation: ' + count + ' behavior tests passed.');
