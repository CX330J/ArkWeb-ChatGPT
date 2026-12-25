// Drive the real ArkWeb callbacks, navigation tracker and page methods in a
// deterministic clock. No network, account data, device or Web controller.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || process.env.TYPESCRIPT_MODULE || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = name => fs.readFileSync(path.join(__dirname, '../entry/src/main/ets', name + '.ets'), 'utf8');
const index = source('pages/Index');
const compile = text => ts.transpileModule(text, {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;
function library(file) {
  const ctx = { exports: {}, require() { return {}; } };
  vm.runInNewContext(compile(source(file)), ctx);
  return ctx.exports;
}
const nav = library('web/HandoffNavigation');
const helpers = library('component/WebNavigationHelpers');
const bridge = library('app/WebHostBridge');
const home = 'https://chatgpt.com';
const chat = home + '/c/fixture';
const next = home + '/c/another';
function method(name) {
  const start = Math.max(index.lastIndexOf('\n  private ' + name + '('), index.lastIndexOf('\n  ' + name + '('));
  assert.ok(start >= 0, name);
  const ast = ts.createSourceFile('host.ts', 'class Host {\n' + index.slice(start), ts.ScriptTarget.Latest, true);
  return ast.statements[0].members[0].getText(ast);
}
function callback(name) {
  const marker = '.' + name + '((event) => {';
  const start = index.indexOf(marker);
  assert.ok(start >= 0, name);
  const end = index.indexOf('\n            })', start);
  assert.ok(end > start, name);
  return name + '(event) {' + index.slice(start + marker.length, end) + '\n}';
}
const methods = [
  'onProxyGateOpened', 'onProxyGateClosed', 'syncBlanklessBoundaries', 'cancelDocumentRetry',
  'isRetryableDocument', 'retryUnpaintedDocument', 'noteHandoffNavigation', 'markHandoffLoadStarted',
  'allowHandoffNavigation', 'handoffErrorIsCurrent', 'noteHandoffNavigationCut', 'dispatchBlanklessLoad',
  'handleDocumentFailure', 'handleNavCommand', 'fallbackWebOverlayBack', 'onPageShow', 'onPageHide', 'aboutToDisappear', 'releaseWebBridge',
  'onUiChanged', 'currentUrlSafe', 'onPullRefresh', 'reloadAfterRenderExit', 'onBackPress',
  'retireRenderRecoveryCover', 'clearRenderRecoveryTimer', 'clearRenderReloadTimer',
  'armRenderRecoveryCoverTimer', 'showRenderRecoveryCover', 'noteRenderPageEnd'
  , 'hasPaintedChatGptDocument'
].map(method);
const events = ['onErrorReceive', 'onHttpErrorReceive', 'onPageBegin', 'onPageEnd', 'onFirstContentfulPaint'].map(callback);
const compiled = compile('class Host {\n' + methods.concat(events).join('\n') + '\n}globalThis.Host = Host;');
const noop = () => {};
let total = 0;
function test(label, body) {
  body();
  total++;
  console.log('PASS', label);
}
function req(target, method = 'GET', main = true) {
  return { getRequestUrl: () => target, isMainFrame: () => main,
    getRequestMethod() { if (method === 'throw') throw Error('unavailable'); return method; } };
}
function fixture(target = chat, verb = 'GET') {
  const queue = new Map(), loads = [], states = [], toasts = [];
  let now = 0, id = 0, epoch = 3, open = true, live = target;
  const ctx = {
    Date: { now: () => now },
    appLogger: { info: noop, warn: noop, error: noop },
    continuitySnapshot: { invalidate: noop, cancelCapture: noop, matching: noop },
    Wave3Telemetry: { renderExited: noop }, monotonicNowMs: () => now,
    RENDER_RECOVERY_COVER_TIMEOUT_MS: 15000,
    APP_FOREGROUND_KEY: 'foreground', WEB_TIMER_PICKER_ACTIVE_KEY: 'picker', AppStorage: { setOrCreate: noop },
    ...nav, ...helpers, ...bridge, url: home,
    WebEgressGate: { generation: () => epoch, isOpen: () => open, isProtected: () => true,
      isWaitingForRoute: () => target === 'resource://rawfile/fp_selftest.html' ? false : true },
    console: { error: noop, warn: noop, info: noop },
    WebMemoryTrimSink: { detach: noop }, EmitterUtil: { off: noop }, webview: { WebCookieManager: { saveCookieAsync: noop } },
    WebNavCommand: { HOME: 'home', RELOAD: 'reload' }, StartupPhase: {}, ERR_ABORTED: -3, ERR_CACHE_MISS: -400,
    setTimeout(fn, delay) { queue.set(++id, { fn, due: now + delay }); return id; },
    clearTimeout(key) { queue.delete(key); }
  };
  vm.runInNewContext(compiled, ctx);
  const h = new ctx.Host();
  const current = req(target, verb);
  Object.assign(h, {
    setWebTimerActivityState: noop, installWebTimerActivityMonitor: noop, syncWebTimerBackgroundBusy: noop,
    webIsVisible: true, lastPullRefreshAt: 0, pullRefreshCooldownMs: 3000, jsProxyConfig: { name: 'ohosBridge' },
    advanceContinuityRoute: noop, captureContinuityFrame: noop, finishRenderRecoveryCover: noop, noteGatePresentation: noop,
    reloadDeferredRenderExit: noop, syncStatusBarContrast: noop, syncDownloadDialog: noop,
    handoffToast: { setVisible: noop, dispose: noop },
    pageDisposed: false, pageVisible: true, firstShowDone: false, benchMode: false, webAttached: true,
    initialNavigationStarted: true, failedTarget: '', retriedInitialGet: false, deferredDocumentRetry: false,
    documentRetryTimerId: -1, dispatchFailed: false, firstPaintSeen: false, showingPreview: false,
    recoveryCoverVisible: false, recoveryCoverTimerId: -1, recoveryCoverEpoch: 0, recoveryFrameEpoch: 0,
    renderReloadTimerId: -1, renderReloadTimerEpoch: 0, renderReloadDelayMs: 0,
    handoffNav: new nav.HandoffNavigation(), handoffReloadUrl: '', needsReloadOnGateOpen: false,
    paintedDocumentProfileId: '',
    paintedDocumentUrl: '',
    currentUrl: target, retainedNetworkDocument: false, webNetworkSuspended: false, pendingHandoffHome: false,
    webLoadState: { currentUrl: target, title: '', progress: 100, isLoading: false,
      canGoBack: false, canGoForward: false, hasError: false, errorDescription: '' },
    lastGateReady: true, lastRouteTick: 0, lastBlanklessTransitionTick: 0,
    ui: { activeProfile: { id: 'profile-A', isIncognito: true, lastUrl: next }, webMountKey: 'profile-A',
      proxyGateReady: true, proxySnapshot: { pipelinedSwitchTick: 0 }, blanklessTransitionTick: 0 },
    lastWebMountKey: 'profile-A', perfMark: noop, markStartupPhase: noop, ensureDownloadDelegate: noop,
    schedulePostPaintPrewarm: noop, prefetchNextPage: noop, resumeWebNetworkIfSuspended: noop,
    publishWebNetwork: noop, clearPostGatePrewarmTimer: noop, invalidateBlankless: noop, warmConnections: noop,
    clearWarmConnectionsTimer: noop, setWebActive: noop, reloadDeferredRenderExit: noop, hideMenu: noop,
    dismissCapsuleSettings: () => false, dismissWebOverlay: () => false,
    cancelWebOverlayBackRequest: noop,
    selfTestBarVisible: () => target === 'resource://rawfile/fp_selftest.html',
    fpVisible: false, subVisible: false, hubVisible: false, oauthVisible: false, showMenu: false,
    filePickerActiveCount: 0, jsBridge: { onNavigation: noop }, coordinatorUnsub: null, coordinator: { onPageShow: noop, onPageHide: noop },
    showToast(message) { toasts.push(message); }, refreshWebLoadState(loading, error) { states.push([loading, error]); },
    controller: { getUrl: () => live, stop: noop, accessStep: () => false, backward: noop,
      deleteJavaScriptRegister: noop, refresh() { throw Error('unexpected Web refresh'); },
      loadUrl(url) { assert.ok(open && h.ui.proxyGateReady && h.pageVisible && !h.pageDisposed); loads.push(url); live = url; } }
  });
  if (target.startsWith('http')) { h.noteHandoffNavigation(target, current); }
  h.onPageBegin({ url: target });
  return {
    h, current, loads, queue, states, toasts,
    get visibleFailure() { return h.dispatchFailed && nav.shouldShowStartupLoading(false, 0,
      h.retainedNetworkDocument, h.ui.proxyGateReady, h.firstPaintSeen, h.showingPreview, h.dispatchFailed); },
    fail(request = current, code = -100) { h.onErrorReceive({ request, error: { getErrorCode: () => code } }); },
    http(request = current, code = 503) { h.onHttpErrorReceive({ request, response: { getResponseCode: () => code } }); },
    end(url = target) { h.onPageEnd({ url }); },
    paint(url = target) { live = url; h.onFirstContentfulPaint({ firstContentfulPaintMs: 12, navigationStartTick: 44 }); },
    begin(url = target, method = 'GET') {
      const nextReq = req(url, method);
      live = url;
      h.allowHandoffNavigation(url, true, nextReq);
      h.onPageBegin({ url });
      return nextReq;
    },
    tick(ms) {
      now += ms;
      for (const [key, task] of queue) {
        if (task.due <= now) { queue.delete(key); task.fn(); }
      }
    },
    cut() { epoch++; open = false; h.ui.proxyGateReady = false; h.syncBlanklessBoundaries(); },
    open() { open = true; h.ui.proxyGateReady = true; h.syncBlanklessBoundaries(); },
    replaceAndOpen() { open = true; h.ui.proxyGateReady = true; h.ui.webMountKey = 'profile-B'; h.onUiChanged(); },
    route(n = 1) { h.ui.proxySnapshot.pipelinedSwitchTick = n; h.syncBlanklessBoundaries(); }
  };
}

test('terminal error fences late End/FCP in either order and retries one safe GET at 180 ms', () => {
  for (const code of [-100, -101, -21, -118, -324]) {
    for (const order of [['end', 'paint'], ['paint', 'end']]) {
      const f = fixture();
      f.fail(f.current, code);
      f.fail(f.current, code);
      f.http();
      for (const event of order) f[event]();
      assert.equal(f.h.handoffNav.hasContent, false);
      assert.equal(f.h.firstPaintSeen, false);
      assert.deepEqual(f.states.at(-1), [false, true]);
      assert.equal(f.queue.size, 1);
      f.tick(179); assert.deepEqual(f.loads, []);
      f.tick(1); f.tick(5000); assert.deepEqual(f.loads, [chat]);
      f.end(); f.paint(); assert.equal(f.h.handoffNav.hasContent, false, 'same URL still awaits a new begin');
      const fresh = f.begin();
      f.fail(f.current);
      assert.equal(f.h.handoffNav.hasFailed(), false);
      f.end();
      assert.equal(f.h.handoffNav.hasContent, true);
      assert.deepEqual(f.states.at(-1), [false, false]);
      f.fail(fresh); f.tick(5000);
      assert.deepEqual(f.loads, [chat]);
    }
  }
});

test('local fingerprint self-test completes page lifecycle and Back falls back to Home', () => {
  const selfTest = 'resource://rawfile/fp_selftest.html';
  const f = fixture(selfTest);
  assert.deepEqual(f.states, [[true, false]], 'resource pages still publish pageBegin loading state');
  f.end(selfTest);
  assert.equal(f.h.firstPaintSeen, true, 'resource pageEnd retires the startup overlay');
  assert.deepEqual(f.states.at(-1), [false, false]);
  assert.equal(nav.shouldShowStartupLoading(false, 0, false, true, f.h.firstPaintSeen, false, false), false);
  f.paint(selfTest);
  assert.equal(f.h.firstPaintSeen, true, 'resource FCP is accepted after the pageEnd path');
  assert.equal(f.h.onBackPress(), true, 'Back is consumed by the self-test fallback');
  assert.equal(f.loads.at(-1), home, 'the self-test fallback dispatches the Home document');
  assert.match(index, /const httpDocument: boolean = isHttpOrHttpsUrl\(event\.url\)/);
  assert.match(index, /httpDocument && !this\.handoffNav\.present\(event\.url/);
});

test('both a paused gate and a live route tick can win without replaying a pending retry', () => {
  for (const cut of [true, false]) {
    const f = fixture();
    f.fail();
    const late = Array.from(f.queue.values())[0].fn;
    f.tick(70);
    if (cut) { f.cut(); f.end(); f.paint(); f.tick(250); assert.equal(f.loads.length, 0); f.open(); }
    else { f.route(); }
    late(); f.tick(800); f.route(); f.route();
    assert.deepEqual(f.loads, [chat]);
    assert.equal(f.h.retainedNetworkDocument, false);
    f.begin(); f.paint(); f.end(); f.cut(); f.open();
    assert.deepEqual(f.loads, [chat]);
  }
});

test('a later route can recover an exhausted failure once and stale route publications are ignored', () => {
  for (const cut of [true, false]) {
    const f = fixture();
    f.fail(); f.tick(180);
    f.route(); assert.deepEqual(f.loads, [chat], 'a live retry is not restarted by a route tick');
    const fresh = f.begin();
    f.fail(fresh); f.end(); f.paint(); f.tick(5000);
    assert.equal(f.visibleFailure, true);
    assert.equal(f.h.handoffNav.hasContent, false);
    assert.deepEqual(f.loads, [chat]);
    if (cut) { f.cut(); f.open(); f.open(); } else { f.route(2); f.route(2); }
    assert.deepEqual(f.loads, [chat, chat]);
    const last = f.begin(); f.fail(last); f.end(); f.tick(5000);
    assert.equal(f.visibleFailure, true, 'a route retry must not create another timer loop');
    assert.deepEqual(f.loads, [chat, chat]);
  }
});

test('manual retry renews the short retry budget, including a synchronous controller failure', () => {
  const f = fixture();
  f.fail(); f.tick(180); f.fail(f.begin()); f.tick(500);
  assert.equal(f.visibleFailure, true);
  f.h.handleNavCommand('reload');
  assert.equal(f.visibleFailure, false);
  f.fail(f.begin()); f.tick(180);
  assert.deepEqual(f.loads, [chat, chat, chat]);
  const controller = f.h.controller, load = controller.loadUrl;
  controller.loadUrl = () => { throw Error('controller detached'); };
  f.fail(f.begin()); f.h.retryUnpaintedDocument(true);
  assert.equal(f.visibleFailure, true);
  controller.loadUrl = load; f.h.retryUnpaintedDocument(true);
  assert.equal(f.visibleFailure, false);
  assert.equal(f.loads.at(-1), chat);
});

test('POST, unknown, unreadable and inconsistent methods never turn into an automatic GET', () => {
  for (const method of ['POST', 'PUT', '', null, 'throw']) {
    for (const kind of ['fail', 'http']) {
      for (const mismatch of [true, false]) {
        const f = fixture(chat, mismatch ? 'GET' : method);
        f[kind](mismatch ? req(chat, method) : f.current);
        f.end(); f.paint(); f.tick(1000);
        assert.equal(f.visibleFailure, true);
        assert.equal(f.h.failedTarget, '');
        f.cut(); f.open(); f.route(); f.tick(1000);
        assert.deepEqual(f.loads, []);
        f.h.retryUnpaintedDocument(true);
        assert.deepEqual(f.loads, [home], 'user may leave the failed submission via Home only');
      }
    }
  }
});

test('a redirect without method, external site and auth callback are not automatically replayable', () => {
  const unknown = fixture();
  unknown.h.onPageBegin({ url: next });
  assert.equal(unknown.h.handoffNav.canReplay(), false);
  unknown.fail(req(next)); unknown.cut(); unknown.open(); unknown.route();
  assert.deepEqual(unknown.loads, []);
  for (const target of ['https://example.invalid/', home + '/auth/callback', home + '/?code=fixture',
    home + '/oauth2', home + '/logout', home + '/signin', home + '/#access_token=fixture',
    home + '/?ticket=fixture', home + '/?refresh_token=fixture']) {
    const f = fixture(target);
    f.fail(); f.tick(300); f.cut(); f.open(); f.route();
    assert.deepEqual(f.loads, []);
    assert.equal(f.visibleFailure, true);
  }
});

test('normal End-only, FCP-only and already visible chats remain intact through errors and handoffs', () => {
  for (const signal of ['end', 'paint']) {
    const f = fixture();
    f[signal](); f.fail(); f.cut();
    assert.equal(f.h.retainedNetworkDocument, true);
    f.open(); f.route(); f.tick(500);
    assert.equal(f.h.firstPaintSeen, true);
    assert.deepEqual(f.loads, []);
    const child = f.begin(next);
    f.fail(child); f.end(next); f.paint(next);
    assert.equal(f.h.handoffNav.hasContent, true);
    assert.equal(f.h.dispatchFailed, false);
    assert.deepEqual(f.states.at(-1), [false, true]);
    assert.equal(f.toasts.length, 1);
    f.cut(); f.open(); f.route(2); f.tick(1000);
    assert.deepEqual(f.loads, []);
  }
});

test('painted ChatGPT frame survives a transient main-frame navigation failure and gate handoff', () => {
  const f = fixture();
  f.end();
  f.paint();
  assert.equal(f.h.paintedDocumentProfileId, 'profile-A');
  f.h.markHandoffLoadStarted(next);
  assert.equal(f.h.paintedDocumentProfileId, 'profile-A',
    'same-session host navigation must not erase ownership of the still-painted frame');
  const destination = f.begin(next);
  f.h.recoveryCoverVisible = true;
  f.h.recoveryPixels = {};
  f.cut();
  assert.equal(f.h.retainedNetworkDocument, true,
    'a same-profile ChatGPT frame stays retained when the in-flight route is interrupted');
  f.fail(destination, -100);
  assert.equal(f.h.retainedNetworkDocument, true);
  assert.equal(f.h.recoveryCoverVisible, true, 'transient disconnect does not retire the retained recovery surface');
  assert.equal(f.h.firstPaintSeen, true);
  f.open(); f.route(); f.tick(1000);
  assert.deepEqual(f.loads, [], 'opening the strict gate resumes the visible frame without reloading');
  assert.equal(f.h.paintedDocumentProfileId, 'profile-A');
});

test('painted frame ownership is cleared on account replacement and cold boot keeps the error cover', () => {
  const painted = fixture(); painted.end(); painted.paint();
  painted.h.ui.webMountKey = 'profile-B';
  painted.h.ui.activeProfile.id = 'profile-B';
  painted.h.onUiChanged();
  assert.equal(painted.h.paintedDocumentProfileId, '');
  assert.equal(painted.h.paintedDocumentUrl, '');
  assert.equal(painted.h.retainedNetworkDocument, false);
  const cold = fixture(); cold.fail(cold.current, -105);
  assert.equal(cold.h.firstPaintSeen, false);
  assert.equal(cold.visibleFailure, true, 'offline cold boot exposes the native error surface');
});

test('an unrelated end/error or a stale request object cannot replace a new navigation', () => {
  const f = fixture();
  f.fail();
  const late = Array.from(f.queue.values())[0].fn;
  f.begin(next);
  f.end(); f.paint(); f.fail(); late(); f.tick(1000);
  assert.equal(f.h.handoffNav.hasContent, false);
  assert.ok(f.h.handoffNav.matches(next));
  f.end(next);
  assert.equal(f.h.handoffNav.hasContent, true);
  assert.deepEqual(f.loads, []);
});

test('pause holds recovery until foreground, and destruction invalidates queued callbacks', () => {
  for (const timing of ['before', 'after', 'open-while-hidden']) {
    const f = fixture();
    if (timing === 'before') f.h.onPageHide();
    f.fail();
    if (timing !== 'before') f.h.onPageHide();
    if (timing === 'open-while-hidden') { f.cut(); f.open(); }
    f.tick(5000);
    assert.deepEqual(f.loads, []);
    f.h.onPageShow(); f.h.onPageShow(); f.tick(1000);
    assert.deepEqual(f.loads, [chat]);
  }
  const f = fixture();
  f.fail(); const late = Array.from(f.queue.values())[0].fn;
  f.h.aboutToDisappear(); late(); f.end(); f.paint(); f.fail(); f.route(); f.tick(5000);
  assert.equal(f.queue.size, 0);
  assert.equal(f.h.firstPaintSeen, false);
  assert.deepEqual(f.loads, []);
});

test('account changes drop stale errors, retries and targets', () => {
  const f = fixture();
  f.fail(); const late = Array.from(f.queue.values())[0].fn;
  f.h.ui.webMountKey = 'profile-B';
  f.h.onUiChanged(); late(); f.tick(1000);
  assert.deepEqual(f.loads, []);
  assert.equal(f.h.failedTarget, '');
  f.h.pendingScriptNavigation();
  assert.deepEqual(f.loads, [next]);
});

test('ignore subresources, cancelled loads and stale errors while a valid main frame completes', () => {
  const f = fixture();
  f.fail(req(chat, 'GET', false)); f.fail(req(chat, 'GET', false), -324);
  f.http(req(chat, 'GET', false)); f.http(f.current, 404);
  for (const code of [-3, -400]) f.fail(f.current, code);
  f.tick(2000); f.end();
  assert.equal(f.h.handoffNav.hasContent, true);
  assert.equal(f.h.dispatchFailed, false);
  assert.deepEqual(f.loads, []);
});

test('profile replacement and gate recovery in the same snapshot cannot replay the prior profile', () => {
  const f = fixture();
  f.fail(); f.cut(); f.replaceAndOpen(); f.tick(2000);
  assert.deepEqual(f.loads, []);
  f.h.pendingScriptNavigation(); f.end(); f.fail(f.current); f.tick(1000);
  assert.deepEqual(f.loads, [next]);
  assert.equal(f.h.handoffNav.hasContent, false);
});

test('stale intercept and old begin do not reopen a failed revision or replace a newer URL', () => {
  const f = fixture();
  f.fail(); f.begin(); f.end(); f.paint();
  assert.equal(f.h.handoffNav.hasContent, false);
  assert.equal(f.queue.size, 1);
  const second = f.begin(next);
  f.h.onPageBegin({ url: chat }); f.end(); f.tick(500);
  assert.ok(f.h.handoffNav.matches(next));
  f.fail(second); f.tick(180);
  assert.deepEqual(f.loads, [next]);
});

function trackRefreshes(page) {
  const calls = [];
  page.controller.refresh = () => calls.push(page.lastPullRefreshAt);
  return calls;
}

test('pull refresh reserves its cooldown before reentry and rolls back a failed dispatch', () => {
  const view = fixture();
  const page = view.h;
  view.end(); view.paint(); view.tick(3000);
  page.controller.refresh = noop;
  assert.equal(page.onPullRefresh(), true);
  view.tick(3000);
  page.webLoadState.isLoading = true;
  assert.equal(page.onPullRefresh(), false, 'a pull must not interrupt a loading document');
  page.webLoadState.isLoading = false;
  const currentUrl = page.controller.getUrl;
  page.controller.getUrl = () => { throw Error('not attached'); };
  assert.equal(page.onPullRefresh(), false);
  assert.equal(page.lastPullRefreshAt, 3000);
  page.controller.getUrl = currentUrl;
  const attempts = [];
  page.controller.refresh = () => {
    attempts.push(page.lastPullRefreshAt);
    if (attempts.length === 1) attempts.push(page.onPullRefresh());
    throw Error('refresh failed synchronously');
  };
  assert.equal(page.onPullRefresh(), false);
  assert.deepEqual(attempts, [6000, false]);
  assert.equal(page.lastPullRefreshAt, 3000, 'preserve the prior accepted timestamp');
  const retried = trackRefreshes(page);
  assert.equal(page.onPullRefresh(), true);
  assert.equal(page.onPullRefresh(), false);
  assert.deepEqual(retried, [6000]);
});

test('hidden page or Web surface cannot refresh or spend the visible pull cooldown', () => {
  const view = fixture();
  const page = view.h;
  const refreshes = trackRefreshes(page);
  view.end(); view.paint(); view.tick(page.pullRefreshCooldownMs);
  page.onPageHide();
  page.onPullRefresh();
  assert.deepEqual(refreshes, []);
  page.webIsVisible = false;
  page.onPageShow();
  page.onPullRefresh();
  assert.deepEqual(refreshes, [], 'page show may precede Web visibility');
  assert.equal(page.lastPullRefreshAt, 0);
  page.webIsVisible = true;
  page.onPullRefresh();
  assert.deepEqual(refreshes, [3000], 'the first visible pull is available immediately');
  view.tick(page.pullRefreshCooldownMs - 1);
  page.onPullRefresh();
  assert.deepEqual(refreshes, [3000]);
  view.tick(1);
  page.onPullRefresh();
  assert.deepEqual(refreshes, [3000, 6000]);
  page.aboutToDisappear();
  view.tick(page.pullRefreshCooldownMs);
  page.onPullRefresh();
  assert.deepEqual(refreshes, [3000, 6000]);
});

test('manual double taps are consumed once and a failed POST cannot escape through other reload paths', () => {
  const f = fixture(chat, 'POST');
  const refreshes = trackRefreshes(f.h);
  f.tick(f.h.pullRefreshCooldownMs);
  f.fail(); f.h.onPullRefresh(); f.h.reloadAfterRenderExit();
  assert.deepEqual(refreshes, []);
  assert.deepEqual(f.loads, []);
  f.h.retryUnpaintedDocument(true); f.h.retryUnpaintedDocument(true);
  assert.deepEqual(f.loads, [home]);
  const g = fixture();
  g.route(); g.route(2); g.route(3);
  assert.deepEqual(g.loads, [chat]);
  g.fail(g.begin()); g.tick(5000);
  assert.equal(g.visibleFailure, true);
  assert.deepEqual(g.loads, [chat]);
});

test('a failed dispatch cannot fall back to unchecked startup when a new gate opens', () => {
  const f = fixture();
  const load = f.h.controller.loadUrl;
  f.h.controller.loadUrl = () => { throw Error('detached'); };
  f.h.dispatchBlanklessLoad('https://example.invalid/');
  f.h.controller.loadUrl = load;
  f.cut(); f.open(); f.route();
  assert.equal(f.visibleFailure, true);
  assert.deepEqual(f.loads, []);
});

test('an intercepted retry failing before pageBegin shows an error but an old request cannot claim it', () => {
  const f = fixture();
  f.fail(); f.tick(180);
  f.fail(f.current); f.fail(req(chat));
  assert.equal(f.visibleFailure, false);
  const fresh = req(chat);
  f.h.allowHandoffNavigation(chat, true, fresh);
  f.fail(fresh); f.end(); f.paint(); f.tick(500);
  assert.equal(f.visibleFailure, true);
  assert.deepEqual(f.loads, [chat]);
});

test('current recovery errors retire the cover and cancel its deadline while stale failures cannot', () => {
  for (const target of [chat, 'https://auth.openai.com/log-in']) {
    const f = fixture(target);
    f.h.showRenderRecoveryCover(); assert.equal(f.queue.size, 1);
    f.fail(req(next), -105); assert.equal(f.h.recoveryCoverVisible, true, 'unrelated error is ignored');
    f.fail(f.current, -105);
    assert.equal(f.h.recoveryCoverVisible, false); assert.equal(f.queue.size, 0);
    assert.equal(f.h.dispatchFailed, true); assert.equal(f.visibleFailure, true);
    f.end(); f.paint(); assert.equal(f.h.firstPaintSeen, false, 'error document cannot reopen the paint fence');
  }
  const disposed = fixture(); disposed.h.showRenderRecoveryCover();
  const lateTimeout = [...disposed.queue.values()][0].fn;
  disposed.h.aboutToDisappear(); assert.equal(disposed.queue.size, 0);
  lateTimeout(); assert.equal(disposed.h.recoveryCoverVisible, false);
});

test('failed renderer recovery of a painted chat can return home once without replaying its prior route', () => {
  const f = fixture(chat, 'POST'); f.paint();
  assert.equal(f.h.handoffNav.hasContent, true);
  f.h.showRenderRecoveryCover(); f.h.retireRenderRecoveryCover(true);
  f.h.retryUnpaintedDocument(); assert.deepEqual(f.loads, [], 'no automatic replay after cover failure');
  f.h.retryUnpaintedDocument(true); f.h.retryUnpaintedDocument(true);
  assert.deepEqual(f.loads, [home], 'the explicit native retry returns home once');
});

test('a synchronous route publication while reporting the error wins over its timer', () => {
  const f = fixture();
  f.h.refreshWebLoadState = (_, error) => { if (error) f.route(); };
  f.fail(); f.end(); f.tick(1000);
  assert.deepEqual(f.loads, [chat]);
  assert.equal(f.queue.size, 0);
  assert.equal(f.h.dispatchFailed, false);
  f.begin(); f.end();
  assert.equal(f.h.handoffNav.hasContent, true);
});

console.log('Main-document recovery:', total, 'behavior groups passed');
