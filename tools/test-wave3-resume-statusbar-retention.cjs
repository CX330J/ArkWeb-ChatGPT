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
function host(source, names, env = {}) {
  const ctx = { console, ...env };
  vm.runInNewContext(compile('class Host {\n' + names.map(n => method(source, n)).join('\n') +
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

  await test('painted page never regains an opaque startup mask during gate checks/errors', () => {
    const policy = load('web/HandoffNavigation').shouldShowStartupLoading;
    for (const ready of [false, true]) for (const failed of [false, true])
      for (const retained of [false, true]) for (const error of [0, 1]) {
        assert.equal(policy(false, error, retained, ready, true, false, failed), false);
      }
    assert.equal(policy(false, 0, false, false, false, false, false), true);
    assert.match(index, /retainedNetworkDocument \|\| this\.firstPaintSeen/);
    assert.doesNotMatch(method(index, 'onPageShow'), /\.loadUrl\(|\.refresh\(/);
  });

  await test('single PixelMap is profile/route scoped, released on replace, expiry, pressure and late capture', async () => {
    const { ContinuitySnapshot } = load('web/ContinuitySnapshot');
    const cache = new ContinuitySnapshot();
    const pixel = () => ({ releases: 0, release() { this.releases++; } });
    const first = pixel(), second = pixel();
    await cache.capture('a', 1, false, 100, async () => first, () => true);
    assert.equal(cache.matching('a', 1, 101), first);
    await cache.capture('a', 1, false, 102, async () => second, () => true);
    assert.equal(first.releases, 1);
    assert.equal(cache.matching('b', 1, 103), undefined); assert.equal(second.releases, 1);
    for (const invalidate of [
      c => c.invalidate(), c => c.memoryPressure(true), c => c.cancelCapture()
    ]) {
      cache.memoryPressure(false);
      const late = deferred(), p = pixel();
      const capturing = cache.capture('a', 2, false, 200, () => late.promise, () => true);
      invalidate(cache); late.resolve(p); await capturing; assert.equal(p.releases, 1);
    }
    cache.memoryPressure(false);
    let gets = 0;
    await cache.capture('a', 2, true, 200, async () => { gets++; return pixel(); }, () => true);
    cache.memoryPressure(true);
    await cache.capture('a', 2, false, 200, async () => { gets++; return pixel(); }, () => true);
    assert.equal(gets, 0);
    cache.memoryPressure(false);
    const expired = pixel(); await cache.capture('a', 3, false, 0, async () => expired, () => true);
    assert.equal(cache.matching('a', 3, 120001), undefined); assert.equal(expired.releases, 1);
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

  await test('renderer cover waits for FMP, open gate and next native frame; stale callbacks cannot dismiss it', () => {
    let open = false; const frames = [];
    const page = host(index, ['finishRenderRecoveryCover', 'reloadAfterRenderExitChecked'], {
      WebEgressGate: { isOpen: () => open }, Wave3Telemetry: { nativeFrame() {} },
      ContinuityFrame: class { constructor(fn) { this.onFrame = fn; } }
    });
    Object.assign(page, { recoveryCoverVisible: true, recoveryMeaningfulPaint: false,
      recoveryFrameEpoch: 0, pageVisible: true, webIsVisible: true, webAttached: true,
      ui: { proxyGateReady: false }, uiContext: { postFrameCallback: f => frames.push(f) },
      captureContinuityFrame() {} });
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
    boost.boostFor(600); storage.set('foreground', false); tick(1); assert.equal(stops, 2);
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
  console.log('Wave 3: ' + passed + ' behavioral groups passed.');
})().catch(error => { console.error(error); process.exitCode = 1; });
