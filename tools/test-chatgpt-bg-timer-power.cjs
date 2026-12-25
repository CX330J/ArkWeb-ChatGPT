'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file + '.ets'), 'utf8');
const abilitySource = read('entryability/EntryAbility');
const indexSource = read('pages/Index');
const lifecycleSource = read('app/WebLifecycle');
const keys = {
  foreground: 'foreground',
  busy: 'timerBusy',
  activity: 'timerActivity',
  picker: 'pickerActive',
  retention: 'deferInactive'
};

function compileModule(source) {
  return ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021,
    module: ts.ModuleKind.CommonJS
  } }).outputText;
}

function extractMethod(source, name) {
  const start = source.search(new RegExp('^  (?:private )?' + name + '\\(', 'm'));
  assert.ok(start >= 0, 'production method exists: ' + name);
  const parsed = ts.createSourceFile('method.ets', 'class Host {\n' + source.slice(start),
    ts.ScriptTarget.Latest, true);
  return parsed.statements[0].members[0].getText();
}

const lifecycleExports = {};
vm.runInNewContext(compileModule(lifecycleSource), { exports: lifecycleExports });
const shouldPauseWebTimers = lifecycleExports.shouldPauseWebTimers;

function abilityFixture(overrides = {}) {
  const storage = new Map([
    [keys.foreground, true],
    [keys.busy, false],
    [keys.activity, 'idle'],
    [keys.picker, false],
    [keys.retention, false]
  ]);
  const calls = { pause: 0, resume: 0 };
  let coordinator = {
    getSnapshot: () => ({ downloadState: {
      visible: overrides.downloadVisible === true,
      isDownloading: overrides.downloading === true
    } }),
    hasTransientTailWork: () => overrides.transientWork === true
  };
  if (overrides.noCoordinator === true) {
    coordinator = null;
  }
  for (const [key, value] of Object.entries(overrides.storage || {})) {
    storage.set(key, value);
  }
  const AppStorage = {
    get: key => storage.get(key),
    setOrCreate: (key, value) => storage.set(key, value)
  };
  const methods = [extractMethod(abilitySource, 'onBackground'), extractMethod(abilitySource, 'onForeground')];
  const output = ts.transpileModule('class AbilityHarness {\n' +
    'webTimersPausedByAbility: boolean = false; contentReady: boolean = false;\n' +
    methods.join('\n') + '\n}', { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText;
  const Harness = new Function('AppStorage', 'AppCoordinator', 'APP_FOREGROUND_KEY',
    'DEFER_INACTIVE_BACKGROUND_KEY', 'WEB_TIMER_ACTIVITY_STATE_KEY', 'WEB_TIMER_BACKGROUND_BUSY_KEY',
    'WEB_TIMER_PICKER_ACTIVE_KEY', 'WebTimerActivityState', 'shouldPauseWebTimers', 'webview', 'appLogger',
    output + '\nreturn AbilityHarness;')(
    AppStorage,
    { peekShared: () => coordinator },
    keys.foreground,
    keys.retention,
    keys.activity,
    keys.busy,
    keys.picker,
    { UNKNOWN: 'unknown', BUSY: 'busy', IDLE: 'idle' },
    shouldPauseWebTimers,
    { WebviewController: {
      pauseAllTimers() { calls.pause++; },
      resumeAllTimers() { calls.resume++; }
    } },
    { info() {} }
  );
  const ability = new Harness();
  ability.transientTail = { cancel() {}, onBackground() {} };
  ability.logError = () => {};
  return { ability, calls, storage };
}

const idleGate = {
  appIsBackground: true,
  busySignal: false,
  activityState: 'idle',
  pickerActive: false,
  transferActive: false,
  backgroundRetention: false,
  transientWork: false
};
assert.equal(shouldPauseWebTimers(idleGate), true, 'fully known idle background may pause');
for (const [label, patch] of [
  ['foreground', { appIsBackground: false }],
  ['unknown busy signal', { busySignal: undefined }],
  ['active web state', { activityState: 'busy' }],
  ['unknown web state', { activityState: 'unknown' }],
  ['active picker', { pickerActive: true }],
  ['unknown picker', { pickerActive: undefined }],
  ['active transfer', { transferActive: true }],
  ['unknown transfer', { transferActive: undefined }],
  ['background retention', { backgroundRetention: true }],
  ['unknown retention', { backgroundRetention: undefined }],
  ['transient work', { transientWork: true }],
  ['unknown transient state', { transientWork: undefined }]
]) {
  assert.equal(shouldPauseWebTimers({ ...idleGate, ...patch }), false, label + ' must block pause');
}

{
  const fixture = abilityFixture();
  fixture.ability.onBackground();
  fixture.ability.onBackground();
  assert.equal(fixture.calls.pause, 1, 'repeated background callback pauses only once');
  fixture.ability.onForeground();
  fixture.ability.onForeground();
  assert.equal(fixture.calls.resume, 2, 'every foreground callback calls resumeAllTimers');
  fixture.ability.onBackground();
  assert.equal(fixture.calls.pause, 2, 'a later idle background can pause after foreground resume');
}

for (const [label, overrides] of [
  ['streaming/unknown page state', { storage: { [keys.busy]: true, [keys.activity]: 'busy' } }],
  ['active picker', { storage: { [keys.picker]: true } }],
  ['visible download transfer', { downloadVisible: true }],
  ['in-flight download transfer', { downloading: true }],
  ['background retention', { storage: { [keys.retention]: true } }],
  ['transient network tail', { transientWork: true }],
  ['unknown coordinator', { noCoordinator: true }],
  ['missing busy signal', { storage: { [keys.busy]: undefined } }]
]) {
  const fixture = abilityFixture(overrides);
  fixture.ability.onBackground();
  assert.equal(fixture.calls.pause, 0, label + ' must not pause timers');
}

{
  const storage = new Map([
    [keys.picker, false],
    [keys.retention, false]
  ]);
  const AppStorage = {
    get: key => storage.get(key),
    setOrCreate: (key, value) => storage.set(key, value)
  };
  const syncMethod = extractMethod(indexSource, 'syncWebTimerBackgroundBusy');
  const output = ts.transpileModule('class IndexHarness {\n' + syncMethod + '\n}', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  const IndexHarness = new Function('AppStorage', 'WEB_TIMER_PICKER_ACTIVE_KEY',
    'DEFER_INACTIVE_BACKGROUND_KEY', 'WEB_TIMER_BACKGROUND_BUSY_KEY',
    output + '\nreturn IndexHarness;')(
    AppStorage, keys.picker, keys.retention, keys.busy);
  const page = new IndexHarness();
  page.webTimerActivityState = 'idle';
  page.filePickerActiveCount = 0;
  const hiddenDownload = { visible: false, isDownloading: false };
  page.syncWebTimerBackgroundBusy({ downloadState: hiddenDownload });
  assert.equal(storage.get(keys.busy), false, 'known idle signals publish synchronous false');
  page.filePickerActiveCount = 1;
  page.syncWebTimerBackgroundBusy({ downloadState: hiddenDownload });
  assert.equal(storage.get(keys.busy), true, 'picker hop immediately publishes busy');
  page.filePickerActiveCount = 0;
  page.syncWebTimerBackgroundBusy({ downloadState: { visible: true, isDownloading: false } });
  assert.equal(storage.get(keys.busy), true, 'visible download state publishes busy');
  page.webTimerActivityState = 'unknown';
  page.syncWebTimerBackgroundBusy({ downloadState: hiddenDownload });
  assert.equal(storage.get(keys.busy), true, 'unknown web activity publishes busy');
  storage.set(keys.retention, undefined);
  page.webTimerActivityState = 'idle';
  page.syncWebTimerBackgroundBusy({ downloadState: hiddenDownload });
  assert.equal(storage.get(keys.busy), true, 'unknown retention publishes busy');
}

{
  const warnings = [];
  const source = extractMethod(indexSource, 'installWebTimerActivityMonitor');
  const Host = new Function('WEB_TIMER_ACTIVITY_MONITOR_JS', 'appLogger',
    compileModule('class Host {\n' + source + '\n}') + '\nreturn Host;')(
    lifecycleExports.WEB_TIMER_ACTIVITY_MONITOR_JS, {warn: () => warnings.push('warning')});
  const page = new Host();
  const callbacks = [];
  page.controller = {runJavaScript(script, callback) {
    assert.equal(script, lifecycleExports.WEB_TIMER_ACTIVITY_MONITOR_JS);
    callbacks.push(callback);
  }};
  page.setWebTimerActivityState = state => { page.activity = state; };
  page.installWebTimerActivityMonitor();
  assert.equal(page.activity, 'unknown');
  page.installWebTimerActivityMonitor();
  page.setWebTimerActivityState('idle');
  callbacks[1](null, '');
  callbacks[0](new Error('old callback'), '');
  assert.equal(page.activity, 'idle', 'a late script error must not invalidate a newer bridge report');
  page.controller.runJavaScript = () => { throw Error('detached'); };
  page.installWebTimerActivityMonitor();
  assert.equal(page.activity, 'unknown', 'synchronous injection failure cannot permit timer suspension');
  assert.equal(warnings.length, 2);
}

{
  const monitor = lifecycleExports.WEB_TIMER_ACTIVITY_MONITOR_JS;
  new vm.Script(monitor);
  function runMonitor(options = {}) {
    const reported = [];
    const handlers = {};
    let time = 1000, nextTimer = -1;
    const timers = new Map();
    const events = {};
    const advance = delay => {
      time += delay;
      for (const [key, job] of timers) {
        if (job.due > time) continue;
        timers.delete(key);
        job.callback();
      }
    };
    const state = {
      hasMain: options.hasMain !== false,
      hasComposer: options.hasComposer !== false,
      hasSendControl: options.hasSendControl !== false,
      hasBusyMarker: options.hasBusyMarker === true,
      inspections: 0, observers: 0, subscriptions: 0
    };
    const main = { closest: () => main };
    const composer = {};
    const sendControl = {};
    const document = {
      documentElement: options.noRoot ? null : {},
      body: {},
      querySelector(selector) {
        if (selector === 'main') return state.hasMain ? main : null;
        if (selector.includes('textarea')) return state.hasComposer ? composer : null;
        if (selector.includes('aria-busy')) {
          state.inspections++;
          return state.hasBusyMarker ? state.marker : null;
        }
        if (selector.includes('send-button')) return state.hasSendControl ? sendControl : null;
        return null;
      },
      querySelectorAll() { return []; },
      addEventListener(name, callback, capture) {
        assert.equal(capture, true);
        state.subscriptions++;
        handlers[name] = callback;
      },
      removeEventListener(name, callback, capture) {
        assert.equal(capture, true);
        assert.equal(handlers[name], callback);
        delete handlers[name];
      }
    };
    state.marker = { get isConnected() { return state.hasBusyMarker || options.keepMarker; } };
    class Observer {
      constructor(callback) { state.observers++; state.notify = callback; }
      observe(root) {
        if (!root || options.failSetup) throw Error('monitor cannot attach');
        state.attached = true;
      }
      disconnect() { state.attached = false; }
    }
    const window = {
      ohosBridge: { onWebTimerActivity: busy => reported.push(busy) },
      addEventListener(name, handler) { events[name] = handler; }
    };
    const context = {
      window,
      document,
      location: { hostname: options.hostname || 'chatgpt.com', protocol: options.protocol || 'https:', port: options.port || '' },
      MutationObserver: Observer,
      setTimeout(callback, delay) {
        timers.set(++nextTimer, { callback, due: time + delay });
        return nextTimer;
      },
      clearTimeout(key) { timers.delete(key); },
      Date: { now: () => time }
    };
    vm.runInNewContext(monitor, context);
    return { reported, handlers, state, window, document, events, timers, advance,
      reinject: () => vm.runInNewContext(monitor, context) };
  }
  const idle = runMonitor();
  assert.deepEqual(idle.reported, [true, false], 'trusted, recognized idle page reports idle only after monitor setup');
  idle.state.hasBusyMarker = true;
  idle.window.__ohosWebTimerActivityInspect();
  assert.equal(idle.reported.at(-1), true, 'stream/progress marker reports busy');
  idle.state.hasBusyMarker = false;
  idle.window.__ohosWebTimerActivityInspect();
  assert.equal(idle.reported.at(-1), false, 'observed stream marker disappearance confirms idle');
  const generations = runMonitor();
  generations.state.marker = { isConnected: true, id: 'old-stream' };
  generations.state.hasBusyMarker = true;
  generations.window.__ohosWebTimerActivityInspect();
  generations.handlers.submit({ type: 'submit', target: { closest: selector => selector === 'main' } });
  generations.state.hasBusyMarker = false;
  generations.advance(20);
  generations.window.__ohosWebTimerActivityInspect();
  assert.equal(generations.reported.at(-1), true,
    'old stream completion 20ms after a new submit keeps the new request busy');
  generations.state.marker = { isConnected: true, id: 'new-stream' };
  generations.state.hasBusyMarker = true;
  generations.window.__ohosWebTimerActivityInspect();
  generations.state.hasBusyMarker = false;
  generations.window.__ohosWebTimerActivityInspect();
  assert.equal(generations.reported.at(-1), false, 'new stream completion clears the matching request');
  const signal = (view, kind) => view.handlers[kind]({ type: kind,
    target: { closest: selector => selector === 'main', matches: selector => selector === 'input[type="file"]' } });
  const inspectMarker = (view, marker) => {
    view.state.hasBusyMarker = !!marker;
    if (marker) view.state.marker = marker;
    view.window.__ohosWebTimerActivityInspect();
  };
  for (const kind of ['submit', 'change']) {
    const view = runMonitor({ hasBusyMarker: true });
    signal(view, kind);
    view.advance(120);
    view.events.pagehide({ persisted: true });
    view.events.pageshow({ persisted: true });
    inspectMarker(view, null);
    assert.equal(view.reported.at(-1), true, kind + ': restored old marker cannot acknowledge newer work');
    inspectMarker(view, { isConnected: true });
    view.events.pagehide({ persisted: true });
    view.state.hasBusyMarker = false;
    view.events.pageshow({ persisted: true });
    assert.equal(view.reported.at(-1), false, kind + ': matching work finished while away');
    assert.equal(view.timers.size, 0);
  }
  for (const first of ['submit', 'change']) {
    const second = first === 'submit' ? 'change' : 'submit';
    const pair = runMonitor();
    signal(pair, first);
    signal(pair, second);
    inspectMarker(pair, { isConnected: true });
    inspectMarker(pair, null);
    assert.equal(pair.reported.at(-1), false, 'one observed busy interval settles both preceding signals: ' + first);
    signal(pair, first);
    inspectMarker(pair, { isConnected: true });
    signal(pair, second);
    inspectMarker(pair, null);
    assert.equal(pair.reported.at(-1), true, 'first interval cannot settle a newer ' + second);
    inspectMarker(pair, { isConnected: true });
    inspectMarker(pair, null);
    assert.equal(pair.reported.at(-1), false, 'second interval releases the last pending ' + second);
  }
  const typing = runMonitor();
  const input = { target: { closest: () => true } };
  for (let index = 0; index < 500; index++) typing.handlers.input(input);
  assert.equal(typing.timers.size, 1, '500 inputs share one timer');
  typing.advance(120); typing.advance(279);
  assert.deepEqual(typing.reported, [true, false, true], 'typing remains busy without repeated calls');
  assert.equal(typing.state.inspections, 1, 'typing does not scan the document before the idle deadline');
  typing.advance(1);
  assert.equal(typing.reported.at(-1), false, 'typing clears after 400ms even without further DOM mutations');
  const textOnly = { type: 'childList', addedNodes: [{nodeType: 3}], removedNodes: [{nodeType: 3}] };
  typing.state.notify(Array(2000).fill(textOnly));
  assert.equal(typing.timers.size, 0, 'text-only replacements never rescan controls');
  typing.state.notify([{type: 'attributes'}]);
  assert.equal(typing.timers.size, 1);
  typing.reinject();
  assert.equal(typing.timers.size, 0, 'immediate inspection cancels the previous deadline');
  assert.deepEqual(typing.reported, [true, false, true, false, false], 'reinject synchronizes native unknown exactly once');
  typing.handlers.input(input);
  typing.events.pagehide({persisted: true});
  assert.equal(typing.timers.size, 0);
  assert.equal(typing.state.attached, false);
  assert.deepEqual(Object.keys(typing.handlers), []);
  typing.advance(1000);
  typing.events.pageshow({persisted: true});
  typing.events.pageshow({persisted: true});
  assert.equal(typing.state.attached, true);
  assert.equal(Object.keys(typing.handlers).length, 4);
  assert.equal(typing.state.subscriptions, 8);
  assert.equal(typing.state.observers, 1);
  assert.deepEqual(typing.reported.slice(-2), [true, false], 'BFCache restore publishes once');
  const restarted = runMonitor();
  restarted.handlers.input(input);
  restarted.advance(399);
  restarted.handlers.input(input);
  restarted.advance(1);
  assert.equal(restarted.timers.size, 1, 'the last input moves the deadline without polling');
  restarted.advance(398);
  assert.equal(restarted.reported.at(-1), true);
  restarted.advance(1);
  assert.equal(restarted.reported.at(-1), false);
  assert.equal(restarted.timers.size, 0);
  const swapped = runMonitor();
  swapped.handlers.input(input);
  swapped.handlers.click(input);
  swapped.state.hasSendControl = false;
  swapped.state.hasBusyMarker = true;
  swapped.advance(120);
  assert.equal(swapped.state.inspections, 2, 'a send preempts the typing deadline even without the send button');
  const replacement = { type: 'childList', addedNodes: [{nodeType: 1}], removedNodes: [{nodeType: 1}] };
  swapped.state.notify(Array(2000).fill(replacement));
  assert.equal(swapped.timers.size, 0, 'a connected stream marker suppresses token replacement scans');
  swapped.state.hasBusyMarker = false;
  swapped.state.notify([replacement]);
  swapped.advance(120);
  assert.equal(swapped.reported.at(-1), true, 'missing send button still fails closed');
  swapped.state.hasSendControl = true;
  swapped.state.notify([{ type: 'childList', addedNodes: [{nodeType: 1}], removedNodes: [] }]);
  swapped.advance(160);
  assert.equal(swapped.reported.at(-1), false, 'late send button restores idle after a known stream');
  const toggled = runMonitor({hasBusyMarker: true, keepMarker: true});
  toggled.state.notify([{type: 'attributes', target: {}, attributeName: 'data-testid'}]);
  assert.equal(toggled.timers.size, 0, 'unrelated labels do not rescan an active stream');
  toggled.state.hasBusyMarker = false;
  toggled.state.notify([{type: 'attributes', target: toggled.state.marker, attributeName: 'aria-busy'}]);
  toggled.advance(120);
  assert.deepEqual(toggled.reported, [true, false], 'attribute-only completion on the same element is detected');
  const service = runMonitor();
  service.window.ohosBridge = {onWebTimerActivity() { throw Error('bridge temporarily unavailable'); }};
  service.handlers.input(input);
  service.window.ohosBridge = {onWebTimerActivity: busy => service.reported.push(busy)};
  service.handlers.input(input);
  service.advance(400);
  assert.deepEqual(service.reported, [true, false, true, false], 'failed reports do not poison deduplication');
  const rebound = runMonitor();
  const fresh = [];
  rebound.window.ohosBridge = { onWebTimerActivity: busy => fresh.push(busy) };
  for (let cycle = 0; cycle < 20; cycle++) rebound.reinject();
  assert.deepEqual(fresh, Array(20).fill(false), 'exactly one state per native reset, sent to the current bridge');
  assert.equal(rebound.state.observers, 1);
  assert.equal(rebound.state.subscriptions, 4);
  rebound.events.pagehide({ persisted: true });
  rebound.reinject();
  rebound.state.notify([replacement]);
  assert.equal(rebound.timers.size, 0);
  assert.equal(fresh.length, 20, 'hidden reinjection cannot resurrect an inactive document');
  const early = runMonitor({noRoot: true});
  assert.deepEqual(early.reported, [true]);
  early.document.documentElement = {};
  early.state.notify([replacement]);
  early.advance(120);
  assert.deepEqual(early.reported, [true, false], 'a late root is monitored');
  const setup = {failSetup: true};
  const failed = runMonitor(setup);
  assert.deepEqual(Object.keys(failed.handlers), [], 'failed setup must not strand handlers');
  setup.failSetup = false;
  failed.reinject();
  assert.equal(failed.reported.at(-1), false, 'failed setup can be retried');
  for (const options of [{protocol: 'http:'}, {port: '8080'}, {hostname: 'chatgpt.com.example'}]) {
    const rejected = runMonitor(options);
    assert.deepEqual(rejected.reported, [true]);
    assert.equal(rejected.state.observers, 0);
  }
  const unknownHost = runMonitor({ hostname: 'unknown.example' });
  assert.deepEqual(unknownHost.reported, [true], 'unrecognized page remains busy');
  assert.deepEqual(Object.keys(unknownHost.handlers), [], 'untrusted pages have no monitor listeners');
  assert.equal(unknownHost.state.notify, undefined, 'untrusted pages have no monitor observer');
  const interrupted = runMonitor();
  interrupted.handlers.submit({ target: { closest: () => true } });
  interrupted.events.pagehide({persisted: true});
  interrupted.events.pageshow({persisted: true});
  assert.equal(interrupted.reported.at(-1), true, 'BFCache cannot mark an unresolved send idle');
  const missingComposer = runMonitor({ hasComposer: false });
  assert.deepEqual(missingComposer.reported, [true], 'unrecognized web structure remains busy');
  const submitted = runMonitor();
  submitted.handlers.submit({ type: 'submit', target: { closest: selector => selector === 'main' } });
  submitted.window.__ohosWebTimerActivityInspect();
  assert.equal(submitted.reported.at(-1), true, 'pending form submission remains busy without explicit completion');
  submitted.state.hasBusyMarker = true;
  submitted.window.__ohosWebTimerActivityInspect();
  submitted.state.hasBusyMarker = false;
  submitted.window.__ohosWebTimerActivityInspect();
  assert.equal(submitted.reported.at(-1), false, 'observed stream completion clears pending request');
  const uploading = runMonitor();
  uploading.handlers.change({ target: { matches: () => true } });
  uploading.window.__ohosWebTimerActivityInspect();
  assert.equal(uploading.reported.at(-1), true, 'pending upload remains busy without explicit completion');
  uploading.state.hasBusyMarker = true;
  uploading.window.__ohosWebTimerActivityInspect();
  uploading.state.hasBusyMarker = false;
  uploading.window.__ohosWebTimerActivityInspect();
  assert.equal(uploading.reported.at(-1), false, 'observed upload completion clears pending upload');
}

assert.match(indexSource, /onWebTimerActivityChanged/);
assert.match(indexSource, /methodList: \[[^\]]*'onWebTimerActivity'\]/);
assert.match(indexSource, /\.onPageBegin\(\(event\) => \{\s*(?:this\.cancelWebOverlayBackRequest\(\);\s*)?this\.setWebTimerActivityState\('unknown'\)/);
assert.match(indexSource, /this\.installWebTimerActivityMonitor\(\)/);
assert.match(indexSource, /AppStorage\.setOrCreate\(WEB_TIMER_PICKER_ACTIVE_KEY, true\)/);
assert.match(abilitySource, /AppStorage\.setOrCreate\(WEB_TIMER_PICKER_ACTIVE_KEY, false\)/);
assert.match(abilitySource, /webview\.WebviewController\.pauseAllTimers\(\)/);
assert.match(extractMethod(abilitySource, 'onForeground'), /webview\.WebviewController\.resumeAllTimers\(\)/);

console.log('PASS ChatGPT background WebView timer gate, activity bridge, and idempotent lifecycle policy');
