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
  const monitor = lifecycleExports.WEB_TIMER_ACTIVITY_MONITOR_JS;
  new vm.Script(monitor);
  function runMonitor(options = {}) {
    const reported = [];
    const handlers = {};
    const state = {
      hasMain: options.hasMain !== false,
      hasComposer: options.hasComposer !== false,
      hasSendControl: options.hasSendControl !== false,
      hasBusyMarker: options.hasBusyMarker === true
    };
    const main = { closest: () => main };
    const composer = {};
    const sendControl = {};
    const document = {
      documentElement: {},
      body: {},
      querySelector(selector) {
        if (selector === 'main') return state.hasMain ? main : null;
        if (selector.includes('textarea')) return state.hasComposer ? composer : null;
        if (selector.includes('aria-busy')) return state.hasBusyMarker ? {} : null;
        if (selector.includes('send-button')) return state.hasSendControl ? sendControl : null;
        return null;
      },
      querySelectorAll() { return []; },
      addEventListener(name, callback) { handlers[name] = callback; }
    };
    class Observer {
      constructor(callback) { this.callback = callback; }
      observe() {}
    }
    const window = { ohosBridge: { onWebTimerActivity: busy => reported.push(busy) } };
    const context = {
      window,
      document,
      location: { hostname: options.hostname || 'chatgpt.com' },
      MutationObserver: Observer,
      setTimeout: () => 1,
      Date
    };
    vm.runInNewContext(monitor, context);
    return { reported, handlers, state, window };
  }
  const idle = runMonitor();
  assert.deepEqual(idle.reported, [true, false], 'trusted, recognized idle page reports idle only after monitor setup');
  idle.state.hasBusyMarker = true;
  idle.window.__ohosWebTimerActivityInspect();
  assert.equal(idle.reported.at(-1), true, 'stream/progress marker reports busy');
  idle.state.hasBusyMarker = false;
  idle.window.__ohosWebTimerActivityInspect();
  assert.equal(idle.reported.at(-1), false, 'observed stream marker disappearance confirms idle');
  const unknownHost = runMonitor({ hostname: 'unknown.example' });
  assert.deepEqual(unknownHost.reported, [true], 'unrecognized page remains busy');
  const missingComposer = runMonitor({ hasComposer: false });
  assert.deepEqual(missingComposer.reported, [true], 'unrecognized web structure remains busy');
  const submitted = runMonitor();
  submitted.handlers.submit({ target: { closest: () => ({}) } });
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
