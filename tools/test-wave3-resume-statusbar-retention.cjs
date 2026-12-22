'use strict';

// Execute production policies with controllable OS promises and native frames.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file + '.ets'), 'utf8');
const index = read('pages/Index'), ability = read('entryability/EntryAbility');
const app = read('app/AppCoordinator');
const compile = text => ts.transpileModule(text, {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;
function load(file, env = {}) {
  const ctx = { exports: {}, console, ...env };
  vm.runInNewContext(compile(read(file).replace(/^import[\s\S]*?;\r?\n/gm, '')), ctx);
  return ctx.exports;
}
function method(source, name) {
  const start = source.search(new RegExp('^  (?:private |async )*' + name + '\\(', 'm'));
  assert.ok(start >= 0, name);
  return ts.createSourceFile('host.ts', 'class Host {\n' + source.slice(start),
    ts.ScriptTarget.Latest, true).statements[0].members[0].getText();
}
function callback(source, name) {
  const marker = '.' + name + '((event) => {';
  const start = source.indexOf(marker);
  assert.ok(start >= 0, name);
  const end = source.indexOf('\n            })', start);
  assert.ok(end > start, name);
  return name + '(event) {' + source.slice(start + marker.length, end) + '\n}';
}
function host(source, names, env = {}, events = []) {
  const ctx = { console, appLogger: { info() {}, warn() {}, error() {} }, ...env };
  vm.runInNewContext(compile('class Host {\n' + names.map(n => method(source, n))
    .concat(events.map(n => callback(source, n))).join('\n') +
    '\n}globalThis.Host=Host;'), ctx);
  return new ctx.Host();
}
function deferred() {
  let resolve, reject;
  const promise = new Promise((r, j) => { resolve = r; reject = j; });
  return { promise, resolve, reject };
}
const flush = async () => { for (let i = 0; i < 12; i++) await Promise.resolve(); };
let passed = 0;
async function test(name, fn) { await fn(); passed++; console.log('PASS', name); }
const chrome = load('web/WindowChromePolicy');
const keys = load('core/constants/StorageKeys');
function recoveryFixture(target = 'https://chatgpt.com/c/test') {
  const frames = [], timers = new Map(), timerDelays = new Map(), captures = [], loads = [];
  let timerId = 0, open = true;
  const page = host(index, ['showRenderRecoveryCover', 'clearRenderRecoveryTimer',
    'retireRenderRecoveryCover', 'finishRenderRecoveryCover', 'reloadAfterRenderExitChecked',
    'armRenderRecoveryCoverTimer', 'clearRenderReloadTimer', 'reloadDeferredRenderExit',
    'reloadAfterRenderExit', 'renderRecoveryTarget', 'resetRenderReloadCountsAfterStablePage',
    'recordRenderExitForRecovery',
    'captureContinuityFrame', 'isRetryableDocument', 'currentUrlSafe'], {
    console: { error() {}, info() {}, warn() {} }, RENDER_RECOVERY_COVER_TIMEOUT_MS: 15000,
    RENDER_OOM_HOME_FALLBACK_COUNT: 2,
    monotonicNowMs: () => 100, canonicalHandoffUrl: s => s,
    isChatGptOrigin: load('app/WebHostBridge').isChatGptOrigin,
    WebEgressGate: { isOpen: () => open },
    Wave3Telemetry: { nativeFrame() {}, meaningfulPaint() {}, renderExited() {} },
      continuitySnapshot: { cancelCapture() {}, matching() {}, capture(...args) { captures.push(args); return Promise.resolve(true); } },
    ContinuityFrame: class { constructor(fn) { this.onFrame = fn; } },
    RenderExitReason: { ProcessCrashed: 1 },
    renderReloadBackoffMs: attempt => [300, 600, 1200, 2400, 4000][Math.min(attempt - 1, 4)],
    setTimeout(fn, ms) { timerDelays.set(++timerId, ms); timers.set(timerId, fn); return timerId; },
    clearTimeout: id => timers.delete(id)
  }, ['onFirstMeaningfulPaint', 'onRenderExited']);
  Object.assign(page, { pageDisposed: false, pageVisible: true, webIsVisible: true, webAttached: true,
    recoveryCoverVisible: false, recoveryLoadStarted: false, recoveryMeaningfulPaint: false,
    recoveryFrameEpoch: 0, recoveryCoverEpoch: 0, recoveryCoverTimerId: -1,
    renderReloadTimerId: -1, renderReloadTimerEpoch: 0, renderReloadDelayMs: 0,
    recoveryPageEnded: false,
    continuityRoute: target, continuityRouteEpoch: 1, capturedRouteEpoch: -1,
    dispatchFailed: false, firstPaintSeen: true, showingPreview: false, retainedNetworkDocument: false,
    currentUrl: target, needReloadWhenVisible: false, filePickerActiveCount: 0, renderReloadCountForCrashed: 0,
    renderReloadCountForOthers: 0, renderReloadMaxForCrashed: 5, renderReloadMaxForOthers: 10,
    lastRenderPageEndAtMs: -1, renderOomReloadCount: 0,
    ui: { proxyGateReady: true, activeProfile: { id: 'a', isIncognito: false } },
    uiContext: { postFrameCallback: f => frames.push(f) }, handoffNav: { hasFailed: () => false },
    coordinator: { canCaptureContinuitySnapshot: () => true }, controller: { getUrl: () => target },
    syncStatusBarContrast() {}, noteGatePresentation() {}, perfMark() {},
    dispatchBlanklessLoad: (...args) => loads.push(args) });
  return { page, frames, timers, timerDelays, captures, loads, gate(value) { open = value; } };
}

(async () => {
  await test('system-bar writes serialize latest intent, deduplicate and survive window replacement', async () => {
    const writer = new chrome.SystemBarStyleQueue(), calls = [], pending = [];
    const window = { setWindowSystemBarProperties(p) {
      calls.push(p.statusBarContentColor); const d = deferred(); pending.push(d); return d.promise;
    } };
    writer.request(window, false);
    writer.request(window, true);
    writer.request(window, false);
    writer.request(window, true);
    assert.deepEqual(calls, ['#000000'], 'one IPC only while the old promise is pending');
    pending.shift().resolve(); await flush();
    assert.deepEqual(calls, ['#000000', '#FFFFFF']);
    pending.shift().resolve(); await flush();
    writer.request(window, true);
    assert.equal(calls.length, 2, 'unchanged foreground has no redundant IPC');
    writer.invalidate();
    writer.request(window, false);
    writer.invalidate();
    const next = [];
    const replacement = { setWindowSystemBarProperties(p) {
      next.push(p.statusBarContentColor); return Promise.resolve();
    } };
    writer.request(replacement, true);
    pending.shift().reject(Error('destroyed')); await flush();
    assert.deepEqual(next, ['#FFFFFF'], 'old failure cannot drop a new window intent');
    writer.request(replacement, true); assert.equal(next.length, 1);
    const retry = new chrome.SystemBarStyleQueue(); let attempts = 0;
    const failing = { setWindowSystemBarProperties() {
      attempts++; return attempts === 1 ? Promise.reject(Error('temporary')) : Promise.resolve();
    } };
    retry.request(failing, true); await flush();
    retry.request(failing, true); await flush(); assert.equal(attempts, 2);
  });

  await test('all sheets and startup use native contrast then restore effective Web theme', () => {
    for (const webDark of [false, true]) for (const systemDark of [false, true]) {
      assert.equal(chrome.resolveChromeDark(webDark, true, systemDark), systemDark);
      assert.equal(chrome.resolveChromeDark(webDark, false, systemDark), webDark);
      for (const sheet of ['hubVisible', 'fpVisible', 'subVisible', 'oauthVisible']) {
        const storage = new Map(), events = [];
        const page = host(index, ['nativeChromeCover', 'syncStatusBarContrast'], {
          ...keys, AppStorage: { get: k => storage.get(k), setOrCreate: (k, v) => storage.set(k, v) },
          shouldShowStartupLoading: () => false
        });
        Object.assign(page, { pageDisposed: false, sysIsDark: systemDark, webIsDark: webDark,
          hubVisible: false, fpVisible: false, subVisible: false, oauthVisible: false,
          ui: { proxyGateError: '' }, context: { eventHub: { emit: e => events.push(e) } } });
        page[sheet] = true; page.syncStatusBarContrast();
        assert.equal(storage.get(keys.STATUS_BAR_OVERLAY_COVERS_KEY), true);
        assert.equal(storage.get(keys.STATUS_BAR_OVERLAY_DARK_KEY), systemDark);
        const count = events.length; page.syncStatusBarContrast(); assert.equal(events.length, count);
        page[sheet] = false; page.syncStatusBarContrast();
        assert.equal(storage.get(keys.STATUS_BAR_OVERLAY_COVERS_KEY), false);
      }
    }
    assert.match(index, /if \(this\.nativeChromeCover\(\)\)[\s\S]*?height\(this\.statusBarTopVp\(\)\)/);
    assert.match(method(ability, 'onConfigurationUpdate'), /COLOR_MODE_DARK[\s\S]*COLOR_MODE_LIGHT/);
    assert.match(method(ability, 'onForeground'), /transientTail\.cancel\(\)/);
    assert.doesNotMatch(method(ability, 'onForeground'), /applyImmersiveLayout|applyChromeAfterContent/);
  });

  await test('Blankless commit, dispatch, failure and gate-boundary mutations publish chrome contrast immediately', () => {
    const storage = new Map(); let failLoad = false;
    const page = host(index, ['commitBlanklessLoad', 'dispatchBlanklessLoad', 'syncBlanklessBoundaries',
      'nativeChromeCover', 'syncStatusBarContrast', 'retireRenderRecoveryCover', 'clearRenderRecoveryTimer'], {
      ...keys, AppStorage: { get: k => storage.get(k), setOrCreate: (k, v) => storage.set(k, v) },
      console: { error() {} }, shouldShowStartupLoading: load('web/HandoffNavigation').shouldShowStartupLoading,
      isStableBlanklessLanding: () => false, StartupPhase: { LOAD_DISPATCH: 1 },
      shouldDeferSpinnerForActivatedBlankless: activated => activated,
      beginPostGatePrewarmEpoch: () => 2
    });
    Object.assign(page, { pageDisposed: false, webAttached: true, benchMode: false, sysIsDark: false,
      ui: { proxyGateReady: true, proxyGateError: '', activeProfile: { isIncognito: false },
        proxySnapshot: { pipelinedSwitchTick: 0 }, blanklessTransitionTick: 0 },
      context: { eventHub: { emit() {} } }, recoveryCoverVisible: false,
      recoveryCoverTimerId: -1, recoveryCoverEpoch: 0, recoveryFrameEpoch: 0,
      firstPaintSeen: false, showingPreview: false, dispatchFailed: false, failedTarget: '',
      blanklessSession: { commitAfterLoad: () => ({ activated: true, reason: 'hit', errorCode: 0 }) },
      perfMark() {}, markStartupPhase() {}, refreshWebLoadState() {},
      handoffNav: { hasContent: true, clear() {} },
      markHandoffLoadStarted() { this.retainedNetworkDocument = false; },
      controller: { loadUrl() { if (failLoad) throw Error('detached'); } },
      isRetryableDocument: () => true,
      lastBlanklessTransitionTick: 0, lastGateReady: true, lastRouteTick: 0,
      clearPostGatePrewarmTimer() {}, schedulePostPaintPrewarm() {}, invalidateBlankless() {},
      onProxyGateOpened() { this.retainedNetworkDocument = false; },
      onProxyGateClosed() { this.retainedNetworkDocument = true; }
    });
    page.syncStatusBarContrast(); assert.equal(storage.get(keys.STATUS_BAR_OVERLAY_COVERS_KEY), true);
    page.commitBlanklessLoad({ prepared: true, info: { similarity: 1 }, generation: 1 });
    assert.equal(storage.get(keys.STATUS_BAR_OVERLAY_COVERS_KEY), false);
    page.dispatchBlanklessLoad('https://chatgpt.com/');
    assert.equal(storage.get(keys.STATUS_BAR_OVERLAY_COVERS_KEY), true);
    page.recoveryCoverVisible = true; page.firstPaintSeen = true; failLoad = true;
    page.dispatchBlanklessLoad('https://chatgpt.com/');
    assert.equal(page.recoveryCoverVisible, false, 'synchronous load failure retires recovery immediately');
    assert.equal(page.dispatchFailed, true); assert.equal(storage.get(keys.STATUS_BAR_OVERLAY_COVERS_KEY), true);
    page.ui.proxyGateReady = false; page.syncBlanklessBoundaries();
    assert.equal(storage.get(keys.STATUS_BAR_OVERLAY_COVERS_KEY), false);
    page.ui.proxyGateReady = true; page.syncBlanklessBoundaries();
    assert.equal(storage.get(keys.STATUS_BAR_OVERLAY_COVERS_KEY), true);
    page.ui.blanklessTransitionTick++;
    page.invalidateBlankless = () => { page.showingPreview = true; page.dispatchFailed = false; };
    page.syncBlanklessBoundaries();
    assert.equal(storage.get(keys.STATUS_BAR_OVERLAY_COVERS_KEY), false, 'same-gate early return also synchronizes');
  });

  await test('resume publishes foreground, reconciles coordinator then activates only app-inactivated Web', () => {
    const order = [], storage = new Map();
    const page = host(index, ['onPageShow', 'setWebActive'], {
      ...keys, APP_FOREGROUND_KEY: 'foreground',
      AppStorage: { get: k => storage.get(k), setOrCreate(k, v) { storage.set(k, v); order.push(k); } },
      Wave3Telemetry: { phase: () => order.push('duration') }, monotonicNowMs: () => 50,
      WebEgressGate: { isOpen: () => false }
    });
    Object.assign(page, { handoffToast: { setVisible() {} }, perfMark() {}, pageVisible: false,
      webAttached: true, weMarkedItInactive: true, inactiveAt: 10, firstShowDone: false,
      ui: { proxyGateReady: false }, coordinator: { onPageShow() {
        assert.equal(page.pageVisible, true); assert.equal(storage.get('foreground'), true);
        order.push('coordinator');
      } }, controller: { onActive() { order.push('active'); }, onInactive() { order.push('inactive'); } },
      reloadDeferredRenderExit() {}, finishRenderRecoveryCover() {}, noteGatePresentation() {} });
    page.onPageShow();
    assert.ok(order.indexOf('coordinator') < order.indexOf('active'));
    assert.equal(page.weMarkedItInactive, false);
    page.setWebActive(true); assert.equal(order.filter(x => x === 'active').length, 1);
    storage.set(keys.DEFER_INACTIVE_BACKGROUND_KEY, true);
    page.setWebActive(false); assert.ok(!order.includes('inactive'), 'A/B active retention does not call inactive');
    storage.set(keys.DEFER_INACTIVE_BACKGROUND_KEY, false);
    page.setWebActive(false); page.setWebActive(false);
    assert.equal(order.filter(x => x === 'inactive').length, 1);
    assert.match(index, /onVisibleAreaChange\(\[0, 1\.0\], \(isExpanding: boolean, currentRatio: number\)/);
    assert.match(index, /const isVisible: boolean = currentRatio > 0/);
  });

  await test('foreground and active WindowStage refresh the system avoid area without leaking listeners', () => {
    assert.match(method(ability, 'onForeground'), /this\.refreshForegroundAvoidArea\(\)/);
    const subscribe = method(ability, 'subscribeWindowStageEvents');
    assert.match(subscribe, /windowStage\.on\('windowStageEvent', callback\)/);
    assert.match(subscribe, /WindowStageEventType\.ACTIVE/);
    assert.match(subscribe, /this\.refreshForegroundAvoidArea\(\)/);
    const refresh = method(ability, 'refreshForegroundAvoidArea');
    assert.match(refresh, /this\.publishAvoidAreaInsets\(windowClass\)/);
    const detach = method(ability, 'detachWindowStageListener');
    assert.match(detach, /stage\.off\('windowStageEvent', callback\)/);
    assert.match(method(ability, 'onWindowStageDestroy'), /this\.detachWindowStageListener\(\)/);
    assert.match(method(ability, 'onWindowStageCreate'), /this\.subscribeWindowStageEvents\(windowStage\)/);
  });

  await test('painted page never regains an opaque startup mask during gate checks/errors', () => {
    const policy = load('web/HandoffNavigation').shouldShowStartupLoading;
    for (const ready of [false, true]) for (const failed of [false, true])
      for (const retained of [false, true]) for (const error of [0, 1]) {
        assert.equal(policy(false, error, retained, ready, true, false, failed), false);
      }
    assert.equal(policy(false, 0, false, false, false, false, false), true);
    assert.match(index, /this\.retainedNetworkDocument &&\s*!this\.hubVisible && this\.ui\.proxyGateError\.length > 0/);
    assert.match(index, /proxyGateError\.length > 0 && !this\.retainedNetworkDocument/);
    assert.match(index, /accessibilityText\(this\.ui\.proxyGateError \+ '，点击重试'\)/);
    assert.doesNotMatch(method(index, 'onPageShow'), /\.loadUrl\(|\.refresh\(/);
  });

  await test('single PixelMap is profile/route scoped, released on replace, expiry, pressure and late capture', async () => {
    const { ContinuitySnapshot } = load('web/ContinuitySnapshot');
    const cache = new ContinuitySnapshot();
    const pixel = () => ({ releases: 0, release() { this.releases++; return Promise.resolve(); } });
    const first = pixel(), second = pixel();
    await cache.capture('a', 1, false, 100, async () => first, () => true);
    assert.equal(cache.matching('a', 1, 101), first);
    await cache.capture('a', 1, false, 102, async () => second, () => true);
    assert.equal(first.releases, 1);
    assert.equal(cache.matching('b', 1, 103), undefined); assert.equal(second.releases, 1);
    for (const invalidate of [
      c => c.invalidate(), c => c.memoryPressure(true), c => c.cancelCapture()
    ]) {
      const cache = new ContinuitySnapshot();
      const late = deferred(), p = pixel();
      const capturing = cache.capture('a', 2, false, 200, () => late.promise, () => true);
      invalidate(cache); late.resolve(p); await capturing; assert.equal(p.releases, 1);
    }
    let gets = 0;
    await cache.capture('a', 2, true, 200, async () => { gets++; return pixel(); }, () => true);
    cache.memoryPressure(true);
    await cache.capture('a', 2, false, 200, async () => { gets++; return pixel(); }, () => true);
    assert.equal(gets, 0);
    const fresh = new ContinuitySnapshot();
    const expired = pixel(); await fresh.capture('a', 3, false, 0, async () => expired, () => true);
    assert.equal(fresh.matching('a', 3, 120001), undefined); assert.equal(expired.releases, 1);
    assert.match(method(app, 'clearBlanklessOnTransition'), /continuitySnapshot\.invalidate/);
    assert.ok(method(app, 'beginCookieJarTransition').indexOf('continuitySnapshot.invalidate()') <
      method(app, 'beginCookieJarTransition').indexOf('await '), 'privacy pixels clear before any durable await');
    const owner = host(app, ['canCaptureContinuitySnapshot']);
    Object.assign(owner, { disposed: false, switching: false, cookieJarRestoreHealthy: true,
      activeProfile: { id: 'a', isIncognito: false } });
    assert.equal(owner.canCaptureContinuitySnapshot('a'), true);
    assert.equal(owner.canCaptureContinuitySnapshot('b'), false);
    owner.switching = true; assert.equal(owner.canCaptureContinuitySnapshot('a'), false);
    owner.switching = false; owner.cookieJarRestoreHealthy = false;
    assert.equal(owner.canCaptureContinuitySnapshot('a'), false, 'old FCP cannot recapture a transitioning jar');
    assert.doesNotMatch(read('web/ContinuitySnapshot'), /fileIo|Preferences|\.encode|writeSync/);
    for (const level of ['LOW', 'CRITICAL', 'BACKGROUND_LOW', 'BACKGROUND_CRITICAL'])
      assert.match(method(app, 'handleMemoryLevel'), new RegExp('MEMORY_LEVEL_' + level));
    assert.match(index, /getComponentSnapshot\(\)\.get\('chatgpt-primary-web'\)/);
  });

  await test('throwing snapshot validators always release unowned pixels and release rejection is handled', async () => {
    const { ContinuitySnapshot } = load('web/ContinuitySnapshot');
    const cache = new ContinuitySnapshot(), unhandled = [];
    const onUnhandled = error => unhandled.push(error);
    process.on('unhandledRejection', onUnhandled);
    try {
      let validations = 0, releases = 0, gets = 0;
      const pixels = { release() { releases++; return Promise.reject(Error('released')); } };
      await cache.capture('a', 1, false, 0, async () => pixels, () => {
        if (++validations === 2) throw Error('disposed during snapshot');
        return true;
      });
      assert.equal(releases, 1); assert.equal(cache.matching('a', 1, 1), undefined);
      await cache.capture('a', 1, false, 0, async () => { gets++; return pixels; },
        () => { throw Error('disposed before snapshot'); });
      assert.equal(gets, 0);
      await cache.capture('a', 1, false, 0, async () => pixels, () => true);
      cache.invalidate(); cache.invalidate(); assert.equal(releases, 2, 'stored pixels release exactly once');
      const late = deferred();
      const capture = cache.capture('a', 1, false, 0, () => late.promise, () => true);
      cache.cancelCapture(); late.resolve(pixels); await capture;
      assert.equal(releases, 3, 'stale capture handles a rejected release too');
      await new Promise(resolve => setImmediate(resolve));
      assert.deepEqual(unhandled, []);
    } finally { process.off('unhandledRejection', onUnhandled); }
  });

  await test('LOW pressure stays blocked until foreground recovery, then permits a fresh capture', async () => {
    const { ContinuitySnapshot } = load('web/ContinuitySnapshot'), cache = new ContinuitySnapshot();
    const MemoryLevel = { MEMORY_LEVEL_MODERATE: 0, MEMORY_LEVEL_LOW: 1, MEMORY_LEVEL_CRITICAL: 2,
      MEMORY_LEVEL_UI_HIDDEN: 3, MEMORY_LEVEL_BACKGROUND_MODERATE: 4,
      MEMORY_LEVEL_BACKGROUND_LOW: 5, MEMORY_LEVEL_BACKGROUND_CRITICAL: 6 };
    const owner = host(app, ['handleMemoryLevel'], { continuitySnapshot: cache, AbilityConstant: { MemoryLevel } });
    Object.assign(owner, { disposed: false, memoryPressurePolicy: { evaluate: () => null } });
    let gets = 0, releases = 0;
    const get = async () => { gets++; return { release() { releases++; return Promise.resolve(); } }; };
    await cache.capture('a', 1, false, 0, get, () => true);
    owner.handleMemoryLevel(MemoryLevel.MEMORY_LEVEL_LOW); assert.equal(releases, 1);
    for (const level of [MemoryLevel.MEMORY_LEVEL_UI_HIDDEN, MemoryLevel.MEMORY_LEVEL_MODERATE,
      MemoryLevel.MEMORY_LEVEL_BACKGROUND_MODERATE]) {
      owner.handleMemoryLevel(level);
      await cache.capture('a', 1, false, 1, get, () => true);
    }
    cache.memoryPressure(false);
    await cache.capture('a', 1, false, 1, get, () => true);
    assert.equal(gets, 2);
    assert.ok(cache.matching('a', 1, 2), 'foreground recovery allows a fresh snapshot');
    assert.match(method(app, 'onPageShow'), /continuitySnapshot\.memoryPressure\(false\)/);
  });

  await test('renderer cover waits for FMP, open gate and next native frame; stale callbacks cannot dismiss it', () => {
    let open = false; const frames = [];
    const page = host(index, ['finishRenderRecoveryCover', 'retireRenderRecoveryCover',
      'clearRenderRecoveryTimer', 'armRenderRecoveryCoverTimer', 'reloadAfterRenderExitChecked'], {
      WebEgressGate: { isOpen: () => open }, Wave3Telemetry: { nativeFrame() {} },
      ContinuityFrame: class { constructor(fn) { this.onFrame = fn; } },
      setTimeout: () => 1, clearTimeout() {}
    });
    Object.assign(page, { recoveryCoverVisible: true, recoveryMeaningfulPaint: false,
      recoveryFrameEpoch: 0, pageVisible: true, webIsVisible: true, webAttached: true,
      ui: { proxyGateReady: false }, uiContext: { postFrameCallback: f => frames.push(f) },
      recoveryCoverEpoch: 0, recoveryCoverTimerId: -1,
      syncStatusBarContrast() {}, captureContinuityFrame() {} });
    page.finishRenderRecoveryCover(); assert.equal(frames.length, 0);
    page.recoveryMeaningfulPaint = true;
    page.finishRenderRecoveryCover(); assert.equal(frames.length, 0);
    open = true; page.ui.proxyGateReady = true; page.finishRenderRecoveryCover();
    assert.equal(page.recoveryCoverVisible, true);
    page.recoveryFrameEpoch++; frames.shift().onFrame(); assert.equal(page.recoveryCoverVisible, true);
    page.finishRenderRecoveryCover(); frames.shift().onFrame(); assert.equal(page.recoveryCoverVisible, false);
    page.pageVisible = false; let reloads = 0; page.reloadAfterRenderExit = () => reloads++;
    page.reloadAfterRenderExitChecked(); assert.equal(reloads, 0); assert.equal(page.needReloadWhenVisible, true);
    page.pageVisible = true; open = false; page.reloadAfterRenderExitChecked(); assert.equal(reloads, 0);
    open = true; page.reloadAfterRenderExitChecked(); assert.equal(reloads, 1);
    assert.match(index, /\.onFirstMeaningfulPaint\(/);
    assert.match(index, /hitTestBehavior\(HitTestMode\.Block\)/);
  });

  await test('FMP dismisses login/local recovery on next frame while stale, hidden and failed FMP stays ignored', () => {
    for (const target of ['https://auth.openai.com/log-in', 'https://chatgpt.com/auth/callback',
      'resource://rawfile/fp_selftest.html']) {
      const { page, frames, timers, captures } = recoveryFixture(target);
      page.showRenderRecoveryCover(); page.onFirstMeaningfulPaint({});
      assert.equal(frames.length, 0, 'pre-recovery FMP cannot retire the cover');
      page.recoveryLoadStarted = true;
      for (const field of ['pageDisposed', 'pageVisible', 'webIsVisible']) {
        const original = page[field]; page[field] = !original;
        page.onFirstMeaningfulPaint({}); assert.equal(frames.length, 0); page[field] = original;
      }
      page.onFirstMeaningfulPaint({}); assert.equal(page.recoveryCoverVisible, true);
      frames.shift().onFrame();
      assert.equal(page.recoveryCoverVisible, false, target); assert.equal(timers.size, 0);
      assert.equal(captures.length, 0, 'paint completion never permits auth/local pixel capture');
      page.dispatchFailed = true; page.recoveryMeaningfulPaint = false;
      page.onFirstMeaningfulPaint({}); assert.equal(page.recoveryMeaningfulPaint, false);
    }
  });

  await test('snapshot latches after genuine meaningful paint, including cover retirement, never at FCP', async () => {
    assert.doesNotMatch(callback(index, 'onFirstContentfulPaint'), /captureContinuityFrame/);
    const { page, frames, captures } = recoveryFixture();
    page.recoveryMeaningfulPaint = false; page.captureContinuityFrame();
    assert.equal(captures.length, 0);
    page.onFirstMeaningfulPaint({}); assert.equal(captures.length, 1);
    await flush();
    page.onFirstMeaningfulPaint({}); assert.equal(captures.length, 1, 'one capture per painted route');
    page.showRenderRecoveryCover(); page.recoveryLoadStarted = true;
    page.onFirstMeaningfulPaint({}); assert.equal(captures.length, 1, 'cover is never captured');
    for (const frame of frames.splice(0)) frame.onFrame();
    await flush();
    assert.equal(captures.length, 2, 'recovered meaningful content replaces the old route frame');
  });

  await test('cancelled in-flight capture can be replaced and never latches an uncaptured route', async () => {
    const { page, captures } = recoveryFixture();
    let resolveOld;
    let accepting = false;
    page.continuityRouteEpoch = 1;
    page.continuitySnapshot = {
      cancelCapture() {}, matching() {},
      capture(...args) { captures.push(args); return accepting ? Promise.resolve(true) : new Promise(resolve => { resolveOld = resolve; }); }
    };
    page.recoveryMeaningfulPaint = true;
    const captureFrame = method(index, 'captureContinuityFrame');
    const harness = host(index, ['captureContinuityFrame'], {
      continuitySnapshot: page.continuitySnapshot,
      monotonicNowMs: () => 100,
      canonicalHandoffUrl: value => value
    });
    Object.assign(harness, page, { continuitySnapshot: page.continuitySnapshot, capturedRouteEpoch: -1,
      pageDisposed: false, pageVisible: true, webIsVisible: true, webAttached: true, recoveryCoverVisible: false,
      coordinator: { canCaptureContinuitySnapshot: () => true },
      isRetryableDocument: () => true, currentUrlSafe: () => 'https://chatgpt.com/c/test' });
    const oldCapture = harness.captureContinuityFrame();
    await flush();
    assert.equal(harness.capturedRouteEpoch, -1);
    harness.continuityRouteEpoch = 2;
    accepting = true;
    await harness.captureContinuityFrame();
    assert.equal(harness.capturedRouteEpoch, 2, 'accepted replacement route is latched');
    resolveOld(false);
    await oldCapture;
    assert.equal(harness.capturedRouteEpoch, 2, 'late cancelled capture cannot overwrite the accepted epoch');
    assert.match(captureFrame, /if \(accepted && epoch === this\.continuityRouteEpoch\)/);
  });

  await test('exhausted/failed recovery and bounded timeout retire the cover without changing egress', () => {
    const policy = load('web/HandoffNavigation').shouldShowStartupLoading;
    for (const reason of [1, 2]) {
      const { page, timers, loads } = recoveryFixture();
      page.renderReloadCountForCrashed = page.renderReloadMaxForCrashed;
      page.renderReloadCountForOthers = page.renderReloadMaxForOthers;
      page.onRenderExited({ renderExitReason: reason });
      assert.equal(page.recoveryCoverVisible, false); assert.equal(timers.size, 0); assert.equal(loads.length, 0);
      assert.equal(page.dispatchFailed, true); assert.equal(page.firstPaintSeen, false);
      assert.equal(policy(false, 0, false, true, page.firstPaintSeen, page.showingPreview, page.dispatchFailed), true,
        'native retry UI replaces the non-interactive cover');
    }
    const { page, timers, gate, loads } = recoveryFixture();
    page.showRenderRecoveryCover(); page.handoffNav.hasFailed = () => true;
    page.reloadAfterRenderExit(); assert.equal(page.recoveryCoverVisible, false); assert.equal(timers.size, 0);
    page.handoffNav.hasFailed = () => false; page.dispatchFailed = false;
    page.showRenderRecoveryCover(); const staleTimeout = [...timers.values()][0];
    page.showRenderRecoveryCover(); staleTimeout(); assert.equal(page.recoveryCoverVisible, true);
    gate(false); [...timers.values()][0]();
    assert.equal(page.recoveryCoverVisible, false); assert.equal(page.dispatchFailed, true);
    assert.equal(timers.size, 0); assert.equal(loads.length, 0, 'timeout cannot open the gate or replay a URL');
    page.showRenderRecoveryCover(); page.retireRenderRecoveryCover(); assert.equal(timers.size, 0);
    assert.match(method(index, 'aboutToDisappear'), /pageDisposed = true;\s*this\.clearRenderReloadTimer\(\);\s*this\.retireRenderRecoveryCover\(\)/);
    assert.match(method(index, 'handleDocumentFailure'), /retireRenderRecoveryCover\(true\)/);
    assert.match(method(index, 'dispatchBlanklessLoad'), /catch \(error\)[\s\S]*retireRenderRecoveryCover\(true\)/);
  });

  await test('picker and hidden renderer recovery keep their cover alive until recovery can dispatch', () => {
    const picker = recoveryFixture();
    picker.page.filePickerActiveCount = 1;
    picker.page.onRenderExited({ renderExitReason: 1 });
    assert.equal(picker.page.recoveryCoverVisible, true);
    assert.equal(picker.timers.size, 0, 'deferred picker recovery has no failure deadline');
    assert.equal(picker.page.dispatchFailed, false);
    assert.equal(picker.page.renderReloadDelayMs, 300);
    picker.page.filePickerActiveCount = 0;
    picker.page.reloadDeferredRenderExit();
    assert.equal(picker.loads.length, 0, 'picker return still observes the first crash backoff');
    const pickerReloadTimerId = picker.page.renderReloadTimerId;
    assert.equal(picker.timerDelays.get(pickerReloadTimerId), 300);
    picker.timers.get(pickerReloadTimerId)();
    assert.equal(picker.loads.length, 1, 'picker return dispatches the deferred reload');
    assert.equal(picker.timerDelays.get(picker.page.recoveryCoverTimerId), 15000,
      'deadline begins with the actual dispatch');

    const hidden = recoveryFixture();
    hidden.page.webIsVisible = false;
    hidden.page.onRenderExited({ renderExitReason: 1 });
    assert.equal(hidden.page.needReloadWhenVisible, true);
    assert.equal(hidden.page.renderReloadDelayMs, 300);
    assert.equal(hidden.timers.size, 0, 'hidden recovery has no armed timer');
    hidden.page.webIsVisible = true;
    hidden.page.reloadDeferredRenderExit();
    assert.equal(hidden.loads.length, 0, 'the first crash retry waits for the backoff');
    const reloadTimerId = hidden.page.renderReloadTimerId;
    assert.equal(hidden.timerDelays.get(reloadTimerId), 300);
    hidden.timers.get(reloadTimerId)();
    assert.equal(hidden.loads.length, 1);
    assert.equal(hidden.page.dispatchFailed, false);
    assert.match(index, /this\.showRenderRecoveryCover\(false\)/);
    assert.match(method(index, 'reloadAfterRenderExitChecked'), /this\.armRenderRecoveryCoverTimer\(\)/);
  });

  await test('renderer retries use the capped backoff ladder and successful page end clears failure state', () => {
    const ladder = [300, 600, 1200, 2400, 4000];
    for (let attempt = 1; attempt <= ladder.length; attempt++) {
      const fixture = recoveryFixture();
      fixture.page.renderReloadCountForCrashed = attempt - 1;
      fixture.page.onRenderExited({ renderExitReason: 1 });
      const timerId = fixture.page.renderReloadTimerId;
      assert.equal(fixture.timerDelays.get(timerId), ladder[attempt - 1]);
      fixture.timers.get(timerId)();
      assert.equal(fixture.loads.length, 1);
      assert.equal(fixture.timerDelays.get(fixture.page.recoveryCoverTimerId), 15000);
    }
    assert.match(index, /if \(attempt > RENDER_RELOAD_BACKOFF_MS\.length\)[\s\S]*return RENDER_RELOAD_BACKOFF_MS\[RENDER_RELOAD_BACKOFF_MS\.length - 1\]/);

    const timers = new Map([[7, () => {}]]);
    const page = host(index, ['clearRenderRecoveryTimer', 'noteRenderPageEnd'], {
      StartupPhase: { PAGE_END: 1 }, monotonicNowMs: () => 100,
      isHttpOrHttpsUrl: () => false, isChatGptOrigin: () => false,
      WebEgressGate: { isOpen: () => true }, clearTimeout: id => timers.delete(id)
    }, ['onPageEnd']);
    Object.assign(page, { pageDisposed: false, benchMode: true, recoveryLoadStarted: true,
      dispatchFailed: true, recoveryCoverTimerId: 7, recoveryCoverEpoch: 0, recoveryPageEnded: false,
      renderReloadCountForCrashed: 1, renderReloadCountForOthers: 0, firstPaintSeen: false,
      ui: { activeProfile: { id: 'profile-A' } }, perfMark() {}, markStartupPhase() {},
      schedulePostPaintPrewarm() {}, refreshWebLoadState() {}, prefetchNextPage() {} });
    page.onPageEnd({ url: 'resource://rawfile/recovered.html' });
    assert.equal(page.dispatchFailed, false);
    assert.equal(page.recoveryPageEnded, true, 'successful page end is recorded for the cover timeout');
    assert.equal(timers.size, 1, 'cover deadline remains as the no-paint fallback');
    let recoveryTimeout;
    const coverPage = host(index, ['armRenderRecoveryCoverTimer', 'retireRenderRecoveryCover',
      'clearRenderRecoveryTimer'], {
      RENDER_RECOVERY_COVER_TIMEOUT_MS: 15000,
      setTimeout: fn => { recoveryTimeout = fn; return 9; }, clearTimeout() {},
      syncStatusBarContrast() {}
    });
    Object.assign(coverPage, { recoveryCoverVisible: true, recoveryPageEnded: true,
      recoveryCoverTimerId: -1, recoveryCoverEpoch: 3, recoveryFrameEpoch: 0,
      pageDisposed: false, dispatchFailed: false, recoveryPixels: {}, needReloadWhenVisible: false });
    coverPage.syncStatusBarContrast = () => {};
    coverPage.armRenderRecoveryCoverTimer(); recoveryTimeout();
    assert.equal(coverPage.recoveryCoverVisible, false);
    assert.equal(coverPage.dispatchFailed, false, 'post-page-end timeout only reveals the page');
    assert.match(method(index, 'markHandoffLoadStarted'), /this\.clearRenderReloadTimer\(\)/,
      'a user navigation cancels a pending crash retry');
  });

  await test('retained resume records the next native frame only for its current gate epoch', () => {
    const frames = []; let presents = 0;
    const page = host(index, ['noteGatePresentation'], {
      WebEgressGate: { isOpen: () => true },
      Wave3Telemetry: { nativeFrame() { presents++; } },
      ContinuityFrame: class { constructor(fn) { this.onFrame = fn; } }
    });
    Object.assign(page, { pageVisible: true, firstPaintSeen: true, gateOpenEpoch: 1,
      recoveryCoverVisible: false, ui: { proxyGateReady: true },
      uiContext: { postFrameCallback: frame => frames.push(frame) } });
    page.noteGatePresentation(); assert.equal(presents, 0);
    page.gateOpenEpoch++; frames.shift().onFrame(); assert.equal(presents, 0);
    page.noteGatePresentation(); frames.shift().onFrame(); assert.equal(presents, 1);
    page.noteGatePresentation(); page.pageVisible = false;
    frames.shift().onFrame(); assert.equal(presents, 1, 'hidden callbacks are not visible presentation');
  });

  await test('UIAbility transient task checks quota, bounds grant and cancels every completion path', async () => {
    let now = 10, id = 0, work = true, callback, quotaWait;
    const calls = [], timers = new Map();
    const manager = {
      getTransientTaskInfo() { calls.push('quota'); return quotaWait ? quotaWait.promise :
        Promise.resolve({ remainingQuota: 60000, transientTasks: [] }); },
      requestSuspendDelay(_reason, fn) { calls.push('request'); callback = fn;
        return { requestId: ++id, actualDelayTime: 120000 }; },
      getRemainingDelayTime: async () => 45000,
      cancelSuspendDelay: n => calls.push(['cancel', n])
    };
    const { TransientTailTask } = load('web/TransientTailTask', {
      backgroundTaskManager: manager, monotonicNowMs: () => now,
      setTimeout(fn, ms) { assert.ok(ms <= 30000); timers.set(++id, fn); return id; },
      clearTimeout: n => timers.delete(n)
    });
    const task = new TransientTailTask();
    await task.onBackground(() => false); assert.deepEqual(calls, []);
    await task.onBackground(() => { throw Error('work owner disposed'); });
    assert.deepEqual(calls, [], 'throwing work predicate never leaks a rejected lifecycle Promise');
    quotaWait = deferred(); const pending = task.onBackground(() => work);
    assert.deepEqual(calls, ['quota']); task.cancel();
    quotaWait.resolve({ remainingQuota: 60000, transientTasks: [] }); await pending;
    assert.ok(!calls.includes('request'), 'foreground during quota IPC prevents grant');
    quotaWait = undefined;
    for (const quota of [{ remainingQuota: 0, transientTasks: [] },
      { remainingQuota: 60000, transientTasks: [{}] }]) {
      manager.getTransientTaskInfo = async () => quota;
      await task.onBackground(() => true); assert.ok(!calls.includes('request'));
    }
    manager.getTransientTaskInfo = async () => ({ remainingQuota: 60000, transientTasks: [] });
    for (const finish of [() => task.cancel(), () => callback(), () => [...timers.values()][0]()]) {
      await task.onBackground(() => work);
      const before = calls.filter(Array.isArray).length;
      finish(); task.cancel(); assert.equal(timers.size, 0);
      assert.equal(calls.filter(Array.isArray).length, before + 1, 'cancel is idempotent');
    }
    assert.match(method(ability, 'onBackground'), /transientTail\.onBackground/);
    assert.match(ability, /onTailCompleted[\s\S]*?transientTail\.cancel/);
    assert.match(method(app, 'hasTransientTailWork'), /networkTransitionPending === true/);
    quotaWait = deferred();
    manager.getTransientTaskInfo = () => quotaWait.promise;
    const noLongerNeeded = task.onBackground(() => work);
    work = false;
    const requests = calls.filter(c => c === 'request').length;
    quotaWait.resolve({ remainingQuota: 500, transientTasks: [] }); await noLongerNeeded;
    assert.equal(calls.filter(c => c === 'request').length, requests, 'completed tail never consumes late quota');
    work = true;
    manager.getTransientTaskInfo = async () => ({ remainingQuota: 500, transientTasks: [] });
    manager.requestSuspendDelay = (_reason, fn) => { fn(); return { requestId: 1000, actualDelayTime: 500 }; };
    await task.onBackground(() => work);
    assert.equal(timers.size, 0, 'synchronous OS timeout cannot leave a late-owned grant');
    assert.ok(calls.some(c => Array.isArray(c) && c[1] === 1000));
    manager.requestSuspendDelay = () => ({ requestId: 1001, actualDelayTime: 500 });
    manager.getRemainingDelayTime = async () => { throw Error('expired'); };
    await task.onBackground(() => work);
    assert.equal(timers.size, 0); assert.ok(calls.some(c => Array.isArray(c) && c[1] === 1001));
    manager.getRemainingDelayTime = async () => 500;
    await task.onBackground(() => work);
    const lifecycle = host(ability, ['onForeground'], {
      hilog: { info() {} }, DOMAIN: 0, TAG: 'test', APP_FOREGROUND_KEY: 'foreground',
      webview: { WebviewController: { resumeAllTimers() {} } },
      AppStorage: { setOrCreate() {}, get: () => false }
    });
    Object.assign(lifecycle, { transientTail: task, contentReady: false });
    lifecycle.onForeground(); assert.equal(timers.size, 0);
    assert.equal(calls.filter(c => Array.isArray(c) && c[1] === 1001).length, 2);
  });

  await test('DATA_TRANSFER requires both real visible transfer and real progress; no renewal heartbeat', async () => {
    const calls = [], pending = deferred();
    let wait = false;
    const ctx = { abilityInfo: { name: 'EntryAbility', bundleName: 'test.bundle' } };
    const { BackgroundKeeper: keeper } = load('proxy/core/BackgroundKeeper', {
      appLogger: { info() {}, warn() {} }, wantAgent: {
        OperationType: { START_ABILITY: 1 }, WantAgentFlags: { UPDATE_PRESENT_FLAG: 1 },
        getWantAgent: async () => ({})
      }, backgroundTaskManager: {
        BackgroundMode: { DATA_TRANSFER: 1 }, on() {},
        startBackgroundRunning: async () => { calls.push('start'); if (wait) await pending.promise; },
        stopBackgroundRunning: async () => calls.push('stop'),
        getAllContinuousTasks: async () => []
      }
    });
    await keeper.acquire(ctx); await keeper.acquire(ctx, false, true); await keeper.acquire(ctx, true, false);
    assert.deepEqual(calls, []);
    await keeper.acquire(ctx, true, true); assert.equal(keeper.isActive(), true);
    await keeper.release(ctx); assert.deepEqual(calls, ['start', 'stop']);
    wait = true;
    const acquiring = keeper.acquire(ctx, true, true); await flush();
    const stopping = keeper.release(ctx); pending.resolve(); await acquiring; await stopping;
    assert.equal(keeper.isActive(), false);
    assert.deepEqual(calls, ['start', 'stop', 'start', 'stop'], 'stop during start IPC cannot resurrect task');
    assert.doesNotMatch(read('proxy/core/BackgroundKeeper'), /setInterval\(|\.updateBackgroundRunning\(/);
    assert.doesNotMatch(method(app, 'syncBackgroundKeeper'), /RUNNING/);
    assert.match(method(app, 'syncBackgroundKeeper'), /hasUserVisibleTransfer, false/);
  });

  await test('adaptive high refresh is toggleable and hidden/frame-idle requests stop', () => {
    const storage = new Map([[keys.HIGH_REFRESH_REQUESTS_KEY, 'system-default']]);
    const frame = load('core/performance/FrameRateHelper', {
      ...keys, APP_FOREGROUND_KEY: 'foreground',
      AppStorage: { get: k => storage.get(k) }
    });
    assert.equal(frame.FRAME_RATE_120HZ.expected, 0, 'direct animation consumers also obey system-default');
    let starts = 0, stops = 0, tick, timer;
    const pump = { setFrameRateRange() {}, onFrame(fn) { tick = fn; }, offFrame() {},
      start() { starts++; }, stop() { stops++; } };
    const boost = new frame.DisplaySync120HzBooster(undefined, {
      nowMs: () => 0, armTimeout(fn) { timer = fn; return 1; }, clearTimeout() {}
    }, () => pump);
    boost.boostFor(600); assert.equal(starts, 0);
    storage.set(keys.HIGH_REFRESH_REQUESTS_KEY, 'adaptive');
    assert.equal(frame.FRAME_RATE_120HZ.expected, 120);
    boost.boostFor(600); assert.equal(starts, 1); timer(); assert.equal(stops, 1);
    // Listener-less boosters (every production call site) subscribe a stable
    // no-op frame callback since dbfb738; they release through the idle timer
    // and refuse to re-arm while hidden instead of checking every frame.
    boost.boostFor(600); assert.equal(starts, 2);
    storage.set('foreground', false); tick(1); assert.equal(stops, 1, 'no-op frame callback does not stop');
    timer(); assert.equal(stops, 2, 'idle timer still releases a backgrounded boost');
    boost.boostFor(600); assert.equal(starts, 2, 'hidden app never re-arms');
    storage.set('foreground', true);
    // A booster with a frame listener stops on the first frame after backgrounding.
    let frames = 0;
    const observed = new frame.DisplaySync120HzBooster(() => { frames++; }, {
      nowMs: () => 0, armTimeout(fn) { timer = fn; return 1; }, clearTimeout() {}
    }, () => pump);
    observed.boostFor(600); assert.equal(starts, 3); tick(1); assert.equal(frames, 1);
    storage.set('foreground', false); tick(2); assert.equal(stops, 3); assert.equal(frames, 1);
    let options;
    frame.animateAt120Hz({ animateTo(o, fn) { options = o; fn(); } }, 200, {}, () => {});
    assert.equal(options.expectedFrameRateRange, undefined);
    assert.match(method(ability, 'applyWave3Flags'), /highRefreshRequests/);
  });

  await test('Blankless is attempted once at real static-shell navigation and unsupported devices stay disabled', () => {
    let calls = 0;
    const source = read('web/BlanklessLoadingPolicy').replace(/^import[\s\S]*?;\r?\n/gm, '');
    const ctx = {
      exports: {}, SuppressWarnings: () => () => {}, SuppressWarningsType: { SYSCAP: 1 },
      webview: { WebviewController: { setBlanklessLoadingCacheCapacity() { calls++; throw { code: 801 }; } } }
    };
    vm.runInNewContext(compile(source), ctx);
    const policy = ctx.exports;
    for (const target of ['https://chatgpt.com/c/private', 'https://auth.openai.com/',
      'https://chatgpt.com/?token=private', 'https://chatgpt.com/auth/callback', 'http://chatgpt.com'])
      assert.equal(policy.isStableBlanklessLanding(target), false);
    assert.equal(policy.isStableBlanklessLanding('https://chatgpt.com/'), true);
    assert.equal(policy.prepareBlanklessNavigationCapacity(), false);
    assert.equal(policy.prepareBlanklessNavigationCapacity(), false);
    assert.equal(calls, 1, '801 is not retried on a later navigation');
    assert.match(method(index, 'dispatchBlanklessLoad'),
      /isStableBlanklessLanding\(target\) &&\s*prepareBlanklessNavigationCapacity\(\)/);
    assert.doesNotMatch(method(index, 'onPageShow'), /BlanklessNavigationCapacity|setBlanklessLoading/);
  });

  await test('recovery serializes only neutral shell state; phase schema is numeric and monotonic', () => {
    assert.match(read('application/MyAbilityStage'), /SAVE_WHEN_ERROR \| appRecovery\.SaveOccasionFlag\.SAVE_WHEN_BACKGROUND/);
    const state = method(ability, 'onSaveState');
    assert.match(state, /wantParam\['wave3Schema'\] = 1/);
    assert.match(state, /wantParam\['pageStack'\] = ''/);
    assert.match(method(ability, 'onCreate'), /context\.setRestoreEnabled\(true\)/);
    let now = 100; const logs = [];
    const { Wave3Telemetry: telemetry } = load('core/performance/Wave3Telemetry', {
      systemDateTime: { TimeType: { STARTUP: 0 }, getUptime: () => now },
      appLogger: { info: (_tag, line) => logs.push(line) }
    });
    telemetry.resume(); now += 3; telemetry.networkChange(); now += 7; telemetry.gateOpened();
    now += 5; telemetry.meaningfulPaint(); telemetry.nativeFrame(); telemetry.renderExited();
    telemetry.phase(4, -1); telemetry.phase(4, NaN);
    assert.ok(logs.includes('phase=1 value=10')); assert.ok(logs.includes('phase=5 value=7'));
    assert.ok(logs.includes('phase=6 value=5')); assert.ok(logs.includes('phase=7 value=1'));
    assert.ok(logs.every(line => /^phase=\d+ value=\d+$/.test(line)));
  });

  await test('resume gate telemetry stamps once for transitions and once for an already-open gate', () => {
    let now = 10, stamps = 0; const logs = [];
    const { Wave3Telemetry: telemetry } = load('core/performance/Wave3Telemetry', {
      systemDateTime: { TimeType: { STARTUP: 0 }, getUptime: () => now },
      appLogger: { info: (_tag, line) => logs.push(line) }
    });
    const gateOpened = telemetry.gateOpened;
    telemetry.gateOpened = () => { stamps++; gateOpened(); };
    telemetry.resume(); now = 15; telemetry.gateOpened(); now = 18; telemetry.gateReadyOnResume();
    assert.equal(stamps, 1); telemetry.nativeFrame();
    assert.ok(logs.includes('phase=6 value=3'), 'resume helper cannot overwrite the actual open timestamp');
    now = 20; telemetry.resume(); now = 25; telemetry.gateReadyOnResume();
    assert.equal(stamps, 2); telemetry.gateReadyOnResume(); assert.equal(stamps, 2);
    assert.equal(logs.filter(line => line === 'phase=1 value=5').length, 2);
    assert.match(method(app, 'onPageShow'), /if \(this\.proxyGateReady\) \{ Wave3Telemetry\.gateReadyOnResume\(\); \}/);
    assert.doesNotMatch(method(app, 'onPageShow'), /Wave3Telemetry\.gateOpened\(/);
  });
  console.log('Wave 3: ' + passed + ' behavioral groups passed.');
})().catch(error => { console.error(error); process.exitCode = 1; });
