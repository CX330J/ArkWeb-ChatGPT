// Production-script execution: CSS chunk protection, focus safety and row identity.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.join(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
function load(file) {
  const exports = {};
  vm.runInNewContext(ts.transpileModule(read(file), { compilerOptions: { module: ts.ModuleKind.CommonJS } }).outputText, { exports });
  return exports;
}
const perf = load('component/WebPerformanceScripts.ets');
const interaction = load('component/WebInteractionScripts.ets');
const overlay = load('component/WebOverlayNavigation.ets').WEB_OVERLAY_NAVIGATION_JS;
const index = read('pages/Index.ets');
const stage = read('application/MyAbilityStage.ets');
const oauth = read('component/OAuthSheet.ets');
const explorer = read('ui/proxy/NodeExplorerView.ets');
function method(source, name, visibility) {
  const candidates = visibility === undefined ? ['private ', 'public ', ''] : [visibility];
  const start = candidates.map(prefix => source.indexOf('  ' + prefix + name + '(')).find(offset => offset >= 0);
  assert.ok(start !== undefined && start >= 0, name);
  const parsed = ts.createSourceFile('h.ts', 'class Harness {\n' + source.slice(start), ts.ScriptTarget.Latest, true);
  return parsed.statements[0].members[0].getText(parsed);
}
function harness(methods, globals = {}) {
  const compiled = ts.transpileModule('class Harness {\n' + methods.join('\n') + '\n}', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  return new (new Function(...Object.keys(globals), compiled + '\nreturn Harness;')(...Object.values(globals)))();
}
function sheet() {
  const safe = { selectorText: '.ordinary' };
  const risky = () => ({ selectorText: '.thread-scroll-layout:has(.pending)' });
  const nested = { cssRules: [risky(), safe], deleteRule(i) { this.cssRules.splice(i, 1); } };
  return { cssRules: [risky(), safe, nested], deletes: 0,
    deleteRule(i) { this.deletes++; this.cssRules.splice(i, 1); } };
}
for (const large of [false, true]) {
  const initial = sheet(), style = sheet(), link = sheet(), waiting = sheet();
  const callbacks = [], events = {};
  let countReads = 0;
  const unloaded = { nodeType: 1, tagName: 'LINK', sheet: null, relList: { contains: () => true },
    addEventListener(type, callback) { events.pending = callback; } };
  const document = { readyState: 'complete', documentElement: {}, styleSheets: [initial],
    getElementsByTagName() { countReads++; return { length: large ? 25001 : 100 }; },
    querySelectorAll: () => [unloaded] };
  class MutationObserver { constructor(callback) { callbacks.push(callback); } observe() {} }
  const window = {};
  vm.runInNewContext(perf.HAS_INVALIDATION_GUARD_JS, { window, document, MutationObserver, WeakSet });
  assert.equal(initial.deletes, large ? 0 : 1, 'large cold sheets alone retain the guard');
  const append = node => callbacks[0]([{ target: {}, addedNodes: [node] }]);
  append({ nodeType: 1, tagName: 'STYLE', sheet: style });
  assert.equal(style.deletes, 1);
  assert.equal(style.cssRules[1].cssRules.length, 1, 'nested has rule removed');
  assert.equal(style.cssRules[0].selectorText, '.ordinary', 'unrelated CSS preserved');
  append({ nodeType: 1, tagName: 'STYLE', sheet: style });
  assert.equal(style.deletes, 1, 'sheet identity processed once');
  append({ nodeType: 1, tagName: 'LINK', sheet: null, relList: { contains: () => true },
    addEventListener(type, callback) { events.link = callback; this.sheet = link; } });
  events.link(); assert.equal(link.deletes, 1, 'async link stripped on load');
  unloaded.sheet = waiting; events.pending();
  assert.equal(waiting.deletes, 1, 'already-mounted pending links are protected on load');
  const late = { cssRules: [], deleteRule(i) { this.cssRules.splice(i, 1); } };
  const el = { nodeType: 1, tagName: 'STYLE', sheet: late };
  append(el); late.cssRules.push({ selectorText: '.composer-expand:has(.open)' });
  callbacks[0]([{ target: el, addedNodes: [] }]);
  assert.equal(late.cssRules.length, 0, 'empty style populated in a later task is protected');
  style.cssRules.push({ selectorText: '.composer-expand:has(.later)' });
  append({ nodeType: 1, tagName: 'STYLE', sheet: style });
  assert.equal(style.deletes, 2, 'same sheet with more rules is revisited');
  style.cssRules[0] = { selectorText: '.thread-scroll-layout:has(.replacement)' };
  callbacks[0]([{ target: { tagName: 'STYLE', sheet: style }, addedNodes: [] }]);
  assert.equal(style.deletes, 3, 'same-count text replacement is revisited');
  const readsBeforeStream = style.deletes;
  callbacks[0](Array.from({ length: 2000 }, () => ({ target: { tagName: 'ARTICLE' },
    addedNodes: [{ nodeType: 1, tagName: 'P' }] })));
  assert.equal(style.deletes, readsBeforeStream, 'streamed text does not revisit sheets');
  assert.equal(countReads, 1, 'new chunks never recount the large DOM');
}
console.log('PASS :has() initial guard, late STYLE/LINK, pending loads, nested rules, replacements, growth and streaming isolation');
function focusFixture(options = {}) {
  const events = new Map(), tasks = [], calls = [];
  const body = {}, main = { isConnected: !options.detached, isContentEditable: !!options.editable,
    closest(selector) {
      assert.equal(selector, 'input,textarea,select,[contenteditable]:not([contenteditable=false]),[hidden],[aria-hidden=true],[inert]');
      return options.blocked && selector.includes(options.blocked) ? main : null;
    }, hasAttribute: () => options.tabindex !== undefined, getAttribute: () => options.tabindex,
    setAttribute: (key, value) => calls.push([key, value]),
    focus: opts => calls.push(['focus', opts.preventScroll]) };
  const document = { readyState: options.loading ? 'loading' : 'complete', body, documentElement: {},
    visibilityState: options.hidden ? 'hidden' : 'visible', activeElement: options.active ? {} : body,
    querySelector: () => main,
    addEventListener(type, callback) { events.set(type, callback); },
    removeEventListener(type) { events.delete(type); } };
  const window = { getSelection: () => ({ isCollapsed: !options.selection }) };
  if (!options.fallback) window.requestIdleCallback = callback => tasks.push(callback);
  vm.runInNewContext(interaction.IDLE_FOCUS_PREWARM_JS, { document, window, setTimeout: callback => tasks.push(callback) });
  return { events, tasks, calls, document, window, main };
}
for (const options of [{}, { fallback: true }, { loading: true }]) {
  const f = focusFixture(options);
  if (options.loading) { assert.equal(f.tasks.length, 0); f.events.get('DOMContentLoaded')(); }
  assert.equal(f.calls.length, 0, 'prewarm never runs on the readiness critical path');
  f.tasks.shift()();
  assert.deepEqual(f.calls, [['tabindex', '-1'], ['focus', true]]);
  assert.equal(f.events.has('focusin'), false, 'intent listeners cleaned up');
}
for (const options of [{ editable: true }, { blocked: '[inert]' }, { blocked: '[hidden]' }, { blocked: 'input' }, { blocked: '[aria-hidden=true]' }, { detached: true }, { tabindex: '0' }, { hidden: true }, { active: true }, { selection: true }]) {
  const f = focusFixture(options); f.tasks.shift()(); assert.deepEqual(f.calls, []);
}
for (const event of ['pointerdown', 'touchstart', 'keydown', 'focusin']) {
  const f = focusFixture(); f.events.get(event)(); f.tasks.shift()(); assert.deepEqual(f.calls, []);
}
console.log('PASS idle focus readiness/fallback, preventScroll, editable/hidden/selection guards and user-intent cancellation');
assert.equal(interaction.ENABLE_IDLE_FOCUS_PREWARM, false, 'unmeasured focus experiment defaults off');
assert.match(index, /\.defaultFocus\(ENABLE_IDLE_FOCUS_PREWARM\)/);
const existingTabIndex = focusFixture({ tabindex: '-1' });
existingTabIndex.tasks.shift()();
assert.deepEqual(existingTabIndex.calls, [['focus', true]], 'existing negative tabindex is not rewritten');
const injection = index.slice(index.indexOf('const DOC_START_SCRIPTS:'), index.indexOf('// BFCache'));
for (const enabled of [false, true]) {
  const context = { ...perf, ...interaction, ENABLE_IDLE_FOCUS_PREWARM: enabled,
    SCRIPT_RULES: ['prod'], CHATGPT_PERF_RULES: ['chat'], BENCH_SCRIPT_RULES: ['bench'],
    THEME_JS: 'theme', VIEWPORT_FIX_JS: 'viewport', HIDE_DOWNLOAD_STYLE_JS: 'hide',
    SIDEBAR_TOUCH_JS: 'touch', WEB_OVERLAY_NAVIGATION_JS: overlay, SVG_EVENODD_FIX_JS: 'svg',
    buildStyleInjectJs: (id, css) => css };
  vm.runInNewContext(ts.transpileModule(injection, {}).outputText +
    ';globalThis.items = { prod: DOC_END_SCRIPTS, bench: BENCH_END_SCRIPTS };', context);
  assert.equal(context.items.prod.some(item => item.script === interaction.IDLE_FOCUS_PREWARM_JS), enabled);
  assert.equal(context.items.bench.some(item => item.script === interaction.IDLE_FOCUS_PREWARM_JS), false,
    'focus prewarm never contaminates the DOM benchmark');
}
assert.match(index, /\.gestureFocusMode\(GestureFocusMode\.GESTURE_TAP_AND_LONG_PRESS\)/);
const proxy = index.match(/private jsProxyConfig: JavaScriptProxy = \{([\s\S]*?)\n  \};/)[1];
assert.match(proxy, /name: 'ohosBridge'/);
assert.match(proxy, /methodList: \['onWebTheme', 'onPullRefresh', 'onWebOverlayState', 'onWebTimerActivity'\]/);
assert.doesNotMatch(proxy, /asyncMethodList:/, 'synchronous methods must not be shadowed by async registrations');
assert.match(proxy, /permission: buildChatGptBridgePermission\(\)/);
assert.doesNotMatch(index, /\.bypassVsyncCondition\s*\(/);
assert.match(index, /enableScrollDirectionalLock\(true, ScrollDirectionalLockType\.NESTED_SCROLL\)/);
assert.match(index, /Web\(\{ src: '', controller: this\.controller, renderMode: RenderMode\.SYNC_RENDER \}\)/,
  'primary ChatGPT Web uses synchronous surface commits');
assert.doesNotMatch(index, /renderMode: RenderMode\.ASYNC_RENDER/,
  'primary page no longer uses the asynchronous render mode');
assert.match(index, /\.keyboardAvoidMode\(WebKeyboardAvoidMode\.RESIZE_VISUAL\)/,
  'primary Web keeps its visual-viewport keyboard avoidance');
assert.match(index, /\.bindSheet\(\$\$this\.oauthVisible,/, 'OAuth sheet remains outside the primary Web node');
assert.doesNotMatch(method(index, 'startScriptsForWeb') + method(index, 'composedEndScripts'), /setTimeout|this\.\w+\s*=(?!=)/);
assert.ok(stage.indexOf('setAutoPreconnect(false);') < stage.indexOf('initializeWebEngine();'));
assert.doesNotMatch(stage, /setWebDestroyMode\(/, 'unvalidated global FAST_MODE is not enabled');
for (const setting of ['renderMode: RenderMode.ASYNC_RENDER', 'enableMediaNetworkProxy(true)',
  'optimizeParserBudget(true)', 'overScrollMode(OverScrollMode.NEVER)', 'enableDrag(false)']) {
  assert.ok(oauth.includes(setting), setting);
}
assert.match(oauth, /cacheMode\(this\.incognito \? CacheMode\.None : CacheMode\.Default\)/,
  'OAuth disables the cache for incognito profiles');
const beforeDismiss = overlay.slice(0, overlay.indexOf('window.__ohosDismissWebOverlay=function'));
assert.doesNotMatch(beforeDismiss, /elementFromPoint/);
assert.match(overlay, /for\(var p=n;p;p=p\.parentElement\)/, 'tracked attributes include body/html ancestors');
assert.doesNotMatch(overlay.slice(overlay.indexOf('"transitionend"'), overlay.indexOf('"pageshow"')), /buttons\[/);
console.log('PASS native focus, synchronous theme bridge, pure script getters, startup ordering, OAuth parity and HitTest scope');
const nav = { BACK: 'back', FORWARD: 'forward', RELOAD: 'reload', HOME: 'home' };
function navFixture() {
  const calls = [], publications = [];
  const page = harness([method(index, 'handleNavCommand'), method(index, 'refreshWebHistoryState')], {
    WebNavCommand: nav, WebEgressGate: { isWaitingForRoute: () => true }
  });
  Object.assign(page, { webAttached: true, currentUrl: 'home', ui: { proxyGateReady: true },
    handoffNav: { hasFailed: () => false }, failedTarget: '', dispatchFailed: false,
    webLoadState: { currentUrl: 'home', title: 'existing', isLoading: true, progress: 37,
      canGoBack: true, canGoForward: false, hasError: false, errorDescription: '' },
    historyBack: true, historyForward: false,
    coordinator: { noteWebLoadState(state) { publications.push(state); } }, perfMark() {},
    controller: { accessStep(step) { calls.push(step); return step < 0 ? page.historyBack : page.historyForward; },
      backward() { calls.push('backward'); page.historyBack = false; page.historyForward = true; },
      forward() { calls.push('forward'); page.historyBack = true; page.historyForward = false; },
      refresh() { calls.push('refresh'); } } });
  return { page, calls, publications };
}
for (const command of [nav.BACK, nav.FORWARD, nav.RELOAD]) {
  const f = navFixture();
  if (command === nav.FORWARD) f.page.historyForward = true;
  f.page.handleNavCommand(command);
  const action = { back: 'backward', forward: 'forward', reload: 'refresh' }[command];
  assert.ok(f.calls.includes(action), 'the navigation actually executes');
  assert.deepEqual(f.calls.slice(-2), [-1, 1], 'both history directions sampled after execution');
  assert.equal(f.page.webLoadState.isLoading, true); assert.equal(f.page.webLoadState.progress, 37);
  assert.equal(f.page.webLoadState.title, 'existing');
  assert.equal(f.page.webLoadState.canGoBack, f.page.historyBack);
  assert.equal(f.page.webLoadState.canGoForward, f.page.historyForward);
  const publications = f.publications.length;
  f.page.refreshWebHistoryState();
  assert.equal(f.publications.length, publications, 'unchanged history does not fan out');
}
for (const configure of [
  page => { page.ui.proxyGateReady = false; },
  page => { page.handoffNav = { hasFailed: () => true, hasContent: true }; page.showToast = () => {}; },
  page => { page.failedTarget = 'failed'; page.retryUnpaintedDocument = () => {}; }
]) {
  const f = navFixture(); configure(f.page); const before = f.page.webLoadState;
  f.page.handleNavCommand(nav.RELOAD);
  assert.equal(f.page.webLoadState, before, 'refused/recovery reload never clears loading state');
  assert.deepEqual(f.calls, []); assert.deepEqual(f.publications, []);
}
const waitingHome = navFixture(); waitingHome.page.handleNavCommand(nav.HOME);
assert.equal(waitingHome.page.pendingHandoffHome, true); assert.deepEqual(waitingHome.calls, []);
console.log('PASS actual navigation, post-command BFCache history, loading preservation and refusal paths');
const modelStart = explorer.indexOf('class NodeExplorerRowModel');
const modelEnd = explorer.indexOf('\n@Component', modelStart);
const modelClass = ts.transpileModule(explorer.slice(modelStart, modelEnd), {}).outputText;
const Model = new Function(modelClass + ';return NodeExplorerRowModel;')();
const page = harness([method(explorer, 'updateRowModel'), method(explorer, 'updateRowModels'), method(explorer, 'windowRowIdentities')], { NodeExplorerRowModel: Model });
Object.assign(page, { rowModels: new Map(), duplicateNames: new Set(), pingingNodeName: '',
  rowVisualFor: node => ({ badge: { text: 'JP', pill: true }, flagPrefix: '', displayName: node.name,
    subTag: 'test', delayText: String(node.delayMs), active: page.active, purity: page.purity,
    showPoolBadges: true, eligible: page.eligible }) });
const rows = [{ name: 'node-a', delayMs: 100 }];
const first = page.updateRowModels(rows, page.windowRowIdentities(rows, false))[0];
for (let tick = 0; tick < 100; tick++) {
  rows[0].delayMs = tick; page.active = tick % 2 === 0; page.purity = tick; page.eligible = tick % 2 !== 0;
  page.pingingNodeName = tick % 2 === 0 ? 'node-a' : '';
  const updated = page.updateRowModels(rows, page.windowRowIdentities(rows, false))[0];
  assert.equal(updated, first); assert.equal(updated.delayMs, tick); assert.equal(updated.active, page.active);
  assert.equal(updated.purity, tick); assert.equal(updated.eligible, page.eligible);
  assert.equal(updated.pinging, page.pingingNodeName === 'node-a');
}
assert.match(explorer, /@ObjectLink model: NodeExplorerRowModel/);
assert.match(explorer, /\}, \(model: NodeExplorerRowModel\) => model\.nodeName\)/);
assert.match(explorer, /\}, \(model: NodeExplorerRowModel\) => 't_' \+ model\.nodeName\)/);
assert.doesNotMatch(explorer, /=>[^\n]*buildNodeRowSnapshotKey/);
console.log('PASS 100 row updates retain identity and update latency, pinging, active, purity and pool badges in place');

// Execute the actual selection/publication methods rather than directly assigning model.active.
const modelSource = read('ui/proxy/NodeListModel.ets');
const modelAst = ts.createSourceFile('model.ts', modelSource, ts.ScriptTarget.Latest, true);
const functionNames = ['activeNodeMatchKeys', 'nodeMatchesActiveKeys', 'isNodeMatchingActive', 'buildNodeRowSnapshotKey'];
const functions = modelAst.statements.filter(node => ts.isFunctionDeclaration(node) && functionNames.includes(node.name.text))
  .map(node => node.getText(modelAst).replace(/^export /, '')).join('\n');
const pure = new Function(ts.transpileModule('const ACTIVE_NAME_DELIMITER = "|";\n' + functions, {}).outputText +
  ';return {' + functionNames.join(',') + '};')();
const explorerMethods = ['selectNode', 'isRowActive', 'reconcilePendingActive', 'refreshActiveSegments',
  'clearPendingActiveTimer', 'publishVisibleWindows', 'windowRowIdentities', 'windowRowKeys',
  'windowModelKeys', 'windowKeysEqual', 'updateRowModel', 'updateRowModels', 'patchRowModelsInPlace', 'releaseCaches'];
function selectionFixture() {
  const timers = new Map(); let nextTimer = 1;
  const h = harness(explorerMethods.map(name => method(explorer, name)), { ...pure,
    NodeExplorerRowModel: Model, OPTIMISTIC_ACTIVE_TIMEOUT_MS: 2000,
    sliceVisibleWindow: (nodes, count) => nodes.slice(0, count),
    setTimeout(callback, ms) { assert.equal(ms, 2000); const id = nextTimer++; timers.set(id, callback); return id; },
    clearTimeout(id) { timers.delete(id); } });
  Object.assign(h, { rowModels: new Map(), disposed: false, lifecycleEpoch: 1,
    pendingActiveName: '', pendingActiveTimer: -1, activeNodeName: 'old', activeSegments: [], activeSegmentsSource: '',
    primaryRowsAll: [{ name: 'old', delayMs: 10, alive: true }, { name: 'new', delayMs: 20, alive: true }],
    timedOutRows: [{ name: 'timeout', delayMs: 0, alive: false }], visibleCount: 2, timedOutVisibleCount: 1,
    visibleRowsKeys: [], visibleRowsIdentityKeys: [], visibleRowsState: [],
    visibleTimedOutRowsKeys: [], visibleTimedOutRowsIdentityKeys: [], visibleTimedOutRowsState: [], pingingNodeName: '',
    purityByName: new Map(), chainedEligibleSet: new Set(), regionMemo: new Map(),
    purityFor: () => -1, poolMarkFor: () => '-',
    rowVisualFor(node) { return { badge: { text: '', pill: false }, flagPrefix: '', displayName: node.name,
      subTag: '', delayText: String(node.delayMs), active: h.isRowActive(node.name), purity: -1,
      showPoolBadges: false, eligible: false }; },
    onSelectNode(name) { assert.equal(h.rowModels.get(name).active, true, 'highlight is published before host callback'); } });
  h.refreshActiveSegments(); h.publishVisibleWindows();
  return { h, timers, expire() { const callback = timers.values().next().value; timers.clear(); callback(); } };
}
let selection = selectionFixture();
const selectedModel = selection.h.rowModels.get('new');
selection.h.selectNode('new');
assert.equal(selection.h.rowModels.get('new'), selectedModel);
assert.equal(selectedModel.active, true, 'tap synchronously updates the observable built row');
selection.expire(); assert.equal(selectedModel.active, false, '2s fallback publishes the reverted model');
assert.equal(selection.h.pendingActiveName, ''); assert.equal(selection.h.rowModels.get('old').active, true);
selection = selectionFixture(); selection.h.selectNode('new');
selection.h.activeNodeName = 'route | airport | new';
selection.h.reconcilePendingActive(); selection.h.refreshActiveSegments(); selection.h.publishVisibleWindows();
assert.equal(selection.h.pendingActiveName, ''); assert.equal(selection.timers.size, 0);
assert.equal(selection.h.rowModels.get('new').active, true, 'host confirmation retains the highlight');
selection = selectionFixture(); selection.h.selectNode('new');
const staleTimeout = selection.timers.values().next().value;
selection.h.selectNode('timeout');
assert.equal(selection.h.rowModels.get('timeout').active, true, 'timed-out window also receives optimistic selection');
assert.equal(selection.h.rowModels.get('new').active, false, 'next pick retires earlier optimistic model');
selection.h.visibleCount = 1; selection.h.timedOutRows = []; selection.h.publishVisibleWindows();
assert.deepEqual([...selection.h.rowModels.keys()], ['old'], 'models outside both windows are pruned');
selection.h.clearPendingActiveTimer(); selection.h.disposed = true; selection.h.lifecycleEpoch++;
selection.h.releaseCaches(); staleTimeout();
assert.equal(selection.h.rowModels.size, 0); assert.deepEqual(selection.h.visibleRowsState, []);
assert.deepEqual(selection.h.visibleTimedOutRowsState, []); assert.equal(selection.h.pendingActiveName, '');
console.log('PASS optimistic tap before host, 2s fallback, chained confirmation, timed-out rows, pruning and teardown');
