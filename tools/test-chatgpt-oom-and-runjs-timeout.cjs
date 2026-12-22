'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '../entry/src/main/ets');
const indexSource = fs.readFileSync(path.join(root, 'pages/Index.ets'), 'utf8');
const coordinatorSource = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8');

function compile(source) {
  return ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
}

function extractMethod(source, name) {
  const start = source.lastIndexOf('\n  private ' + name + '(');
  assert.ok(start >= 0, 'missing method ' + name);
  const parsed = ts.createSourceFile('host.ts', 'class Host {\n' + source.slice(start), ts.ScriptTarget.Latest, true);
  return parsed.statements[0].members[0].getText();
}

function extractCallback(source, name) {
  const marker = '.' + name + '((event) => {';
  const start = source.indexOf(marker);
  assert.ok(start >= 0, 'missing callback ' + name);
  const end = source.indexOf('\n            })', start);
  assert.ok(end > start, 'unterminated callback ' + name);
  return name + '(event) {' + source.slice(start + marker.length, end) + '\n}';
}

const backoffStart = indexSource.indexOf('function renderReloadBackoffMs(');
const backoffFunction = ts.createSourceFile('backoff.ts', indexSource.slice(backoffStart),
  ts.ScriptTarget.Latest, true).statements[0].getText();
const indexMethods = [
  'noteRenderPageEnd', 'resetRenderReloadCountsAfterStablePage', 'recordRenderExitForRecovery',
  'renderRecoveryTarget', 'reloadAfterRenderExit', 'reloadAfterRenderExitChecked',
  'clearRenderReloadTimer', 'clearRenderRecoveryTimer', 'armRenderRecoveryCoverTimer'
].map(name => extractMethod(indexSource, name));
const indexCallbacks = ['onPageEnd', 'onRenderExited'].map(name => extractCallback(indexSource, name));
const indexClass = compile([
  backoffFunction,
  'class IndexHost {',
  ...indexMethods,
  ...indexCallbacks,
  '}',
  'globalThis.IndexHost = IndexHost;'
].join('\n'));

const RenderExitReason = { ProcessCrashed: 1, ProcessOom: 2, RenderProcessGone: 3 };
const HOME = 'https://chatgpt.com';
const HEAVY = HOME + '/c/large-conversation';
const noop = () => {};

function makeIndexHost() {
  let now = 0;
  let nextTimerId = 0;
  let gateOpen = true;
  const memoryLevels = [];
  const timers = new Map();
  const loads = [];
  const failures = [];
  const context = {
    HOME_ORIGIN: HOME,
    AbilityConstant: { MemoryLevel: { MEMORY_LEVEL_CRITICAL: 2 } },
    AppCoordinator: { dispatchMemoryLevel(level) { memoryLevels.push(level); } },
    RENDER_OOM_HOME_FALLBACK_COUNT: 2,
    RENDER_RELOAD_STABLE_WINDOW_MS: 60000,
    RENDER_RELOAD_BACKOFF_MS: [300, 600, 1200, 2400, 4000],
    RENDER_RECOVERY_COVER_TIMEOUT_MS: 15000,
    RenderExitReason,
    StartupPhase: { PAGE_END: 'page-end' },
    WebEgressGate: { isOpen: () => gateOpen, generation: () => 1 },
    appLogger: { warn: noop, error: noop },
    monotonicNowMs: () => now,
    isHttpOrHttpsUrl: value => value.startsWith('https://'),
    isChatGptOrigin: value => value.startsWith(HOME),
    setTimeout(fn, delayMs) {
      const id = ++nextTimerId;
      timers.set(id, { fn, due: now + delayMs });
      return id;
    },
    clearTimeout(id) { timers.delete(id); }
  };
  vm.runInNewContext(indexClass, context);
  const host = new context.IndexHost();
  Object.assign(host, {
    lastRenderPageEndAtMs: -1,
    renderReloadMaxForCrashed: 5,
    renderReloadCountForCrashed: 0,
    renderReloadMaxForOthers: 10,
    renderReloadCountForOthers: 0,
    renderOomReloadCount: 0,
    renderReloadDelayMs: 0,
    renderReloadTimerId: -1,
    renderReloadTimerEpoch: 0,
    recoveryCoverVisible: true,
    recoveryCoverTimerId: -1,
    recoveryCoverEpoch: 0,
    recoveryPageEnded: false,
    currentUrl: HEAVY,
    pageDisposed: false,
    pageVisible: true,
    webIsVisible: true,
    webAttached: true,
    benchMode: false,
    filePickerActiveCount: 0,
    needReloadWhenVisible: false,
    dispatchFailed: false,
    recoveryLoadStarted: false,
    firstPaintSeen: false,
    ui: { proxyGateReady: true, activeProfile: { id: 'profile-a' } },
    handoffNav: { present: () => true, hasFailed: () => false },
    perfMark: noop,
    markStartupPhase: noop,
    installWebTimerActivityMonitor: noop,
    schedulePostPaintPrewarm: noop,
    refreshWebLoadState: noop,
    showRenderRecoveryCover() {
      this.clearRenderRecoveryTimer();
      this.recoveryCoverVisible = true;
      this.recoveryPageEnded = false;
    },
    retireRenderRecoveryCover(failed) {
      failures.push(failed);
      this.recoveryCoverVisible = false;
    },
    dispatchBlanklessLoad(target) {
      loads.push(target);
      this.currentUrl = target;
    }
  });
  return {
    host,
    timers,
    loads,
    memoryLevels,
    failures,
    setGate(value) { gateOpen = value; },
    advance(ms) {
      now += ms;
      while (true) {
        const next = Array.from(timers.entries()).filter(([, task]) => task.due <= now)
          .sort((left, right) => left[1].due - right[1].due)[0];
        if (!next) { return; }
        timers.delete(next[0]);
        next[1].fn();
      }
    }
  };
}

function makeCoordinator() {
  const timers = new Map();
  let nextTimerId = 0;
  const context = {
    RUN_JS_TIMEOUT_MAX_MS: 3000,
    setTimeout(fn, delayMs) {
      const id = ++nextTimerId;
      timers.set(id, { fn, delayMs });
      return id;
    },
    clearTimeout(id) { timers.delete(id); }
  };
  const methods = ['rejectConcurrentAccountSwitch', 'runJs'].map(name => extractMethod(coordinatorSource, name));
  vm.runInNewContext(compile(['class Coordinator {', ...methods, '}',
    'globalThis.Coordinator = Coordinator;'].join('\n')), context);
  return { coordinator: new context.Coordinator(), timers };
}

let passed = 0;
const tests = [];
function test(name, body) { tests.push({ name, body }); }

test('pageEnd preserves OOM counters and repeated picker exits exhaust recovery', () => {
  const fixture = makeIndexHost();
  const host = fixture.host;
  host.filePickerActiveCount = 1;
  for (let exit = 0; exit < 12; exit++) {
    fixture.advance(1000);
    host.onPageEnd({ url: HEAVY });
    const allowed = host.recordRenderExitForRecovery(RenderExitReason.ProcessOom);
    assert.equal(allowed, exit < host.renderReloadMaxForOthers);
  }
  assert.equal(host.renderReloadCountForOthers, host.renderReloadMaxForOthers);
  assert.equal(host.renderOomReloadCount, host.renderReloadMaxForOthers);
});

test('the second OOM reload falls back to the home route', () => {
  const fixture = makeIndexHost();
  const host = fixture.host;
  host.onRenderExited({ renderExitReason: RenderExitReason.ProcessOom });
  assert.deepEqual(fixture.memoryLevels, [2]);
  fixture.advance(300);
  assert.deepEqual(fixture.loads, [HEAVY]);
  host.onPageEnd({ url: HEAVY });
  host.onRenderExited({ renderExitReason: RenderExitReason.ProcessOom });
  assert.deepEqual(fixture.memoryLevels, [2, 2]);
  fixture.advance(600);
  assert.deepEqual(fixture.loads, [HEAVY, HOME]);
});

test('picker-time OOM exits are charged before recovery is deferred', () => {
  const fixture = makeIndexHost();
  fixture.host.filePickerActiveCount = 1;
  fixture.host.onRenderExited({ renderExitReason: RenderExitReason.ProcessOom });
  assert.equal(fixture.host.renderReloadCountForOthers, 1);
  assert.equal(fixture.host.renderOomReloadCount, 1);
  assert.equal(fixture.host.renderReloadDelayMs, 300);
  assert.equal(fixture.host.needReloadWhenVisible, true);
});

test('reload counters clear only after a 60-second stable page', () => {
  const short = makeIndexHost();
  short.host.filePickerActiveCount = 1;
  short.host.recordRenderExitForRecovery(RenderExitReason.ProcessOom);
  short.host.onPageEnd({ url: HEAVY });
  short.advance(59999);
  short.host.recordRenderExitForRecovery(RenderExitReason.ProcessOom);
  assert.equal(short.host.renderReloadCountForOthers, 2);

  const stable = makeIndexHost();
  stable.host.filePickerActiveCount = 1;
  stable.host.recordRenderExitForRecovery(RenderExitReason.ProcessOom);
  stable.host.onPageEnd({ url: HEAVY });
  stable.advance(60000);
  stable.host.recordRenderExitForRecovery(RenderExitReason.ProcessOom);
  assert.equal(stable.host.renderReloadCountForOthers, 1);
  assert.equal(stable.host.renderOomReloadCount, 1);
});

test('a closed proxy gate cannot leave the recovery cover indefinitely', () => {
  const fixture = makeIndexHost();
  fixture.setGate(false);
  fixture.host.ui.proxyGateReady = false;
  fixture.host.reloadAfterRenderExitChecked();
  assert.equal(fixture.timers.size, 1);
  fixture.advance(15000);
  assert.deepEqual(fixture.failures, [true]);
});

test('a hung or late runJs callback resolves empty at its bounded deadline', async () => {
  const { coordinator, timers } = makeCoordinator();
  let callback;
  coordinator.controller = { runJavaScript(script, complete) { callback = complete; } };
  const pending = coordinator.runJs('capture()', 25);
  const timer = Array.from(timers.values())[0];
  assert.equal(timer.delayMs, 25);
  timer.fn();
  callback(null, 'late result');
  assert.equal(await pending, '');
  assert.equal(timers.size, 0);
});

test('runJs returns callback values, handles synchronous throws, and caps custom deadlines', async () => {
  const success = makeCoordinator();
  success.coordinator.controller = { runJavaScript(script, complete) { complete(null, 'captured'); } };
  assert.equal(await success.coordinator.runJs('capture()'), 'captured');
  assert.equal(success.timers.size, 0);

  const thrown = makeCoordinator();
  thrown.coordinator.controller = { runJavaScript() { throw new Error('renderer detached'); } };
  assert.equal(await thrown.coordinator.runJs('capture()'), '');

  const bounded = makeCoordinator();
  bounded.coordinator.controller = { runJavaScript() {} };
  const pending = bounded.coordinator.runJs('capture()', 9000);
  const timer = Array.from(bounded.timers.values())[0];
  assert.equal(timer.delayMs, 3000);
  timer.fn();
  assert.equal(await pending, '');

  const defaulted = makeCoordinator();
  defaulted.coordinator.controller = { runJavaScript() {} };
  const defaultPending = defaulted.coordinator.runJs('capture()');
  const defaultTimer = Array.from(defaulted.timers.values())[0];
  assert.equal(defaultTimer.delayMs, 3000);
  defaultTimer.fn();
  assert.equal(await defaultPending, '');
});

test('a concurrent account-switch tap receives the busy toast', () => {
  const { coordinator } = makeCoordinator();
  const toasts = [];
  coordinator.switching = true;
  coordinator.toast = message => toasts.push(message);
  assert.equal(coordinator.rejectConcurrentAccountSwitch(), true);
  assert.deepEqual(toasts, ['正在切换账号，请稍候']);
  coordinator.switching = false;
  assert.equal(coordinator.rejectConcurrentAccountSwitch(), false);
  assert.equal((coordinatorSource.match(/this\.rejectConcurrentAccountSwitch\(\)/g) || []).length, 2);
});

assert.match(coordinatorSource, /private runJs\(script: string, timeoutMs: number = RUN_JS_TIMEOUT_MAX_MS\)/);
(async () => {
  for (const entry of tests) {
    await entry.body();
    passed++;
    console.log('PASS ' + entry.name);
  }
  console.log('Passed ' + passed + ' targeted ChatGPT OOM/runJs regression tests.');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
