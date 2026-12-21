'use strict';

// Wave 5 regression coverage: stage routing, safe pressure trims, bounded
// document-start array reuse, and coordinator/sink teardown. No device needed.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const Module = require('node:module');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const memoryLevels = {
  MEMORY_LEVEL_MODERATE: 0,
  MEMORY_LEVEL_LOW: 1,
  MEMORY_LEVEL_CRITICAL: 2,
  MEMORY_LEVEL_UI_HIDDEN: 3,
  MEMORY_LEVEL_BACKGROUND_MODERATE: 4,
  MEMORY_LEVEL_BACKGROUND_LOW: 5,
  MEMORY_LEVEL_BACKGROUND_CRITICAL: 6
};
const trimCalls = [];
const clearTimerCalls = [];
const scheduledTimers = new Map();
let nextTimerId = 1;
const realSetTimeout = global.setTimeout;
const realClearTimeout = global.clearTimeout;
global.setTimeout = (callback) => {
  const id = nextTimerId++;
  scheduledTimers.set(id, callback);
  return id;
};
global.clearTimeout = (id) => {
  clearTimerCalls.push(id);
  scheduledTimers.delete(id);
};

class BackForwardCacheOptions {
  size = 0;
  timeToLive = 0;
}
const webview = {
  PressureLevel: {
    MEMORY_PRESSURE_LEVEL_MODERATE: 'moderate',
    MEMORY_PRESSURE_LEVEL_CRITICAL: 'critical'
  },
  BackForwardCacheOptions,
  WebviewController: {
    trimMemoryByPressureLevel(level) { trimCalls.push(level); }
  }
};
const originalLoad = Module._load;
Module._load = function (request, parent, isMain) {
  if (request === '@kit.ArkWeb') return { webview };
  if (request === '@kit.AbilityKit') return { AbilityConstant: { MemoryLevel: memoryLevels } };
  if (request === '@kit.PerformanceAnalysisKit') return { hilog: { info() {}, warn() {}, error() {} } };
  return originalLoad.call(this, request, parent, isMain);
};
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 }
  }).outputText, filename);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
function methodFrom(relativeFile, className, methodName) {
  const source = fs.readFileSync(path.join(root, relativeFile), 'utf8');
  const parsed = ts.createSourceFile(relativeFile, source, ts.ScriptTarget.Latest, true);
  const owner = parsed.statements.find((item) => ts.isClassDeclaration(item) && item.name?.text === className);
  assert.ok(owner, 'production class exists: ' + className);
  const member = owner.members.find((item) => ts.isMethodDeclaration(item) && item.name.getText(parsed) === methodName);
  assert.ok(member, 'production method exists: ' + className + '.' + methodName);
  return member.getText(parsed);
}
function indexMethod(methodName) {
  const source = fs.readFileSync(path.join(root, 'pages/Index.ets'), 'utf8');
  const start = source.indexOf('  private ' + methodName + '(');
  assert.ok(start >= 0, 'production Index method exists: ' + methodName);
  const parsed = ts.createSourceFile('index-method.ts', 'class Harness {\n' + source.slice(start),
    ts.ScriptTarget.Latest, true);
  return parsed.statements[0].members[0].getText(parsed);
}
function buildClass(name, methods, dependencies) {
  const output = ts.transpileModule('class ' + name + ' {\n' + methods.join('\n') + '\n}', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  return new Function(...Object.keys(dependencies), output + '\nreturn ' + name + ';')(...Object.values(dependencies));
}
let passed = 0;
function test(name, body) {
  body();
  passed++;
  console.log('PASS ' + name);
}

const documentCache = require(path.join(root, 'fingerprint/DocumentStartScriptCache.ets'));
const fingerprintBuilder = require(path.join(root, 'fingerprint/FingerprintScriptBuilder.ets'));
const pressurePolicy = require(path.join(root, 'core/performance/MemoryPressurePolicy.ets'));
const { MemoryPressureBridge } = require(path.join(root, 'core/performance/MemoryPressureBridge.ets'));
const { WebMemoryTrimSink, applyWebMemoryTrim } = require(path.join(root, 'web/WebMemoryTrim.ets'));

test('composed script arrays hit the bounded profile/version/theme cache', () => {
  documentCache.resetDocumentStartScriptCache();
  const source = [{ script: 'fingerprint', scriptRules: ['*'] }];
  const defaults = [{ script: 'host enhancement', scriptRules: ['https://chatgpt.com/*'] }];
  const first = documentCache.getOrBuildDocumentStartScripts('profile-a', 'fp-1', 3,
    source, defaults, true);
  const second = documentCache.getOrBuildDocumentStartScripts('profile-a', 'fp-1', 3,
    source, defaults, true);
  assert.strictEqual(first, second, 'warm reload reuses the composed array reference');
  assert.deepEqual(first, [source[0], defaults[0]], 'source scripts keep their order before host scripts');
  assert.notStrictEqual(first, documentCache.getOrBuildDocumentStartScripts('profile-a', 'fp-1', 2,
    source, defaults, true), 'theme flag change gets a distinct entry');
  assert.notStrictEqual(first, documentCache.getOrBuildDocumentStartScripts('profile-a', 'fp-2', 3,
    source, defaults, true), 'fingerprint revision change gets a distinct entry');
  assert.notStrictEqual(first, documentCache.getOrBuildDocumentStartScripts('profile-b', 'fp-1', 3,
    source, defaults, true), 'profile change gets a distinct entry');
  assert.equal(documentCache.getDocumentStartScriptCacheStats().size, 4);
  const restoreSource = [{ script: 'one-shot session restore', scriptRules: ['*'] }];
  const beforeRestore = documentCache.getDocumentStartScriptCacheStats().size;
  const restoreFirst = documentCache.getOrBuildDocumentStartScripts('profile-c', 'fp-1', 3,
    restoreSource, defaults, false);
  const restoreSecond = documentCache.getOrBuildDocumentStartScripts('profile-c', 'fp-1', 3,
    restoreSource, defaults, false);
  assert.notStrictEqual(restoreFirst, restoreSecond, 'session restore arrays are not retained');
  assert.equal(documentCache.getDocumentStartScriptCacheStats().size, beforeRestore,
    'one-shot session data never enters the shared cache');
  assert.ok(documentCache.getDocumentStartScriptCacheStats().size <=
    documentCache.DOCUMENT_START_SCRIPT_CACHE_CAPACITY, 'profile cache has a fixed upper bound');
  documentCache.resetDocumentStartScriptCache();
});

test('rebuilt wrappers reuse arrays, changed bytes/rules invalidate, and LRU eviction is bounded', () => {
  documentCache.resetDocumentStartScriptCache();
  const defaults = [{ script: 'host', scriptRules: ['*'] }];
  const source = () => [{ script: 'fingerprint', scriptRules: ['*'] }];
  const first = documentCache.getOrBuildDocumentStartScripts('profile-a', 'fp-1', 0, source(), defaults, true);
  assert.strictEqual(documentCache.getOrBuildDocumentStartScripts('profile-a', 'fp-1', 0,
    source(), defaults, true), first, 'fresh wrappers over unchanged cached script text still hit');
  const changedRules = [{ script: 'fingerprint', scriptRules: ['https://chatgpt.com/*'] }];
  const rulesResult = documentCache.getOrBuildDocumentStartScripts('profile-a', 'fp-1', 0,
    changedRules, defaults, true);
  assert.notStrictEqual(rulesResult, first, 'changed execution rules cannot reuse old injection');
  const changedBytes = [{ script: 'new fingerprint bytes', scriptRules: ['https://chatgpt.com/*'] }];
  const bytesResult = documentCache.getOrBuildDocumentStartScripts('profile-a', 'fp-1', 0,
    changedBytes, defaults, true);
  assert.notStrictEqual(bytesResult, rulesResult, 'changed bytes invalidate even with an unchanged hash');
  assert.equal(documentCache.getDocumentStartScriptCacheStats().size, 1,
    'same-key replacement does not retain stale arrays');
  const another = documentCache.getOrBuildDocumentStartScripts('profile-b', 'fp-1', 0,
    source(), defaults, true);
  for (const id of ['profile-c', 'profile-d']) {
    documentCache.getOrBuildDocumentStartScripts(id, 'fp-1', 0, source(), defaults, true);
  }
  documentCache.getOrBuildDocumentStartScripts('profile-a', 'fp-1', 0, changedBytes, defaults, true);
  documentCache.getOrBuildDocumentStartScripts('profile-e', 'fp-1', 0, source(), defaults, true);
  assert.equal(documentCache.getDocumentStartScriptCacheStats().size,
    documentCache.DOCUMENT_START_SCRIPT_CACHE_CAPACITY);
  assert.strictEqual(documentCache.getOrBuildDocumentStartScripts('profile-a', 'fp-1', 0,
    changedBytes, defaults, true), bytesResult, 'most recently used entry survives overflow');
  assert.notStrictEqual(documentCache.getOrBuildDocumentStartScripts('profile-b', 'fp-1', 0,
    source(), defaults, true), another, 'least recently used entry is rebuilt after overflow');
  documentCache.resetDocumentStartScriptCache();
});

test('Index warm reloads and tab remounts reuse the full array and fingerprint construction', () => {
  documentCache.resetDocumentStartScriptCache();
  fingerprintBuilder.resetFingerprintScriptCache();
  const { generateUniqueMobileFingerprint } = require(path.join(root, 'fingerprint/FingerprintGenerator.ets'));
  const fingerprint = generateUniqueMobileFingerprint([], 'pixel_9_pro');
  const script = fingerprintBuilder.buildFingerprintDocumentStartScript(fingerprint);
  const source = [{ script, scriptRules: ['*'] }];
  const defaults = [{ script: 'host', scriptRules: ['*'] }];
  const Index = buildClass('IndexHarness', [indexMethod('syncComposedStartScripts'),
    indexMethod('startScriptsForWeb')], {
    getOrBuildDocumentStartScripts: documentCache.getOrBuildDocumentStartScripts,
    DOC_START_SCRIPTS: defaults,
    BENCH_START_SCRIPTS: []
  });
  const page = new Index();
  Object.assign(page, { sysIsDark: false, webIsDark: false, benchMode: false, webScriptsRevision: 0 });
  const snapshot = { activeProfile: { id: 'profile-a', fingerprint }, webMountKey: 'mount-1',
    documentStartScripts: source, documentStartScriptsCacheable: true };
  page.syncComposedStartScripts(snapshot);
  const first = page.startScriptsForWeb(page.webScriptsRevision);
  for (let i = 0; i < 1000; i++) {
    fingerprintBuilder.buildFingerprintDocumentStartScript(fingerprint);
    page.syncComposedStartScripts(snapshot);
  }
  assert.equal(page.webScriptsRevision, 1, 'ordinary snapshots do not dirty the Web modifier');
  assert.equal(fingerprintBuilder.getFingerprintScriptCacheStats().misses, 1,
    'the ~34 KB fingerprint body is only constructed once');
  assert.equal(fingerprintBuilder.getFingerprintScriptCacheStats().hits, 1000);
  snapshot.webMountKey = 'mount-2';
  page.syncComposedStartScripts(snapshot);
  assert.equal(page.webScriptsRevision, 2, 'a remount still advances the script-before-navigation barrier');
  assert.strictEqual(page.startScriptsForWeb(page.webScriptsRevision), first,
    'warm remount reuses the composed script array');
  const restoredPage = new Index();
  Object.assign(restoredPage, { sysIsDark: false, webIsDark: false, benchMode: false, webScriptsRevision: 0 });
  restoredPage.syncComposedStartScripts(snapshot);
  assert.strictEqual(restoredPage.startScriptsForWeb(1), first, 'new Index instance reuses the cached array');
  page.sysIsDark = true;
  page.syncComposedStartScripts(snapshot);
  assert.notStrictEqual(page.startScriptsForWeb(page.webScriptsRevision), first, 'theme change has its own key');
  documentCache.resetDocumentStartScriptCache();
  fingerprintBuilder.resetFingerprintScriptCache();
});

test('AbilityStage and UIAbility callbacks share the same dispatcher', () => {
  const routed = [];
  const sink = (level) => routed.push(level);
  MemoryPressureBridge.attach(sink);
  const Stage = buildClass('StageHarness', [methodFrom('application/MyAbilityStage.ets',
    'MyAbilityStage', 'onMemoryLevel')], { MemoryPressureBridge });
  const Entry = buildClass('EntryHarness', [methodFrom('entryability/EntryAbility.ets',
    'EntryAbility', 'onMemoryLevel')], {
    AppCoordinator: { dispatchMemoryLevel: (level) => MemoryPressureBridge.dispatch(level) }
  });
  new Stage().onMemoryLevel(memoryLevels.MEMORY_LEVEL_MODERATE);
  new Entry().onMemoryLevel(memoryLevels.MEMORY_LEVEL_LOW);
  assert.deepEqual(routed, [memoryLevels.MEMORY_LEVEL_MODERATE, memoryLevels.MEMORY_LEVEL_LOW]);
  MemoryPressureBridge.detach(sink);
});

test('coordinator trims derived caches by severity and preserves the live controller', () => {
  const controller = { id: 'active-chat-controller' };
  const calls = { ui: 0, fingerprint: 0, scripts: 0, web: [], continuity: 0 };
  const Coordinator = buildClass('CoordinatorHarness', [methodFrom('app/AppCoordinator.ets',
    'AppCoordinator', 'handleMemoryLevel')], {
    AbilityConstant: { MemoryLevel: memoryLevels },
    continuitySnapshot: { memoryPressure: () => { calls.continuity++; } },
    appLogger: { info() {} },
    TAG: 'test',
    resetFingerprintScriptCache: () => { calls.fingerprint++; },
    resetDocumentStartScriptCache: () => { calls.scripts++; },
    applyWebMemoryTrim: (plan, target) => calls.web.push({ plan, target })
  });
  const coordinator = new Coordinator();
  Object.assign(coordinator, {
    disposed: false,
    memoryPressurePolicy: new pressurePolicy.MemoryPressurePolicy(),
    controller,
    armBfCacheRelax() {},
    proxyManager: { trimMemoryCaches: () => { calls.ui++; } }
  });
  coordinator.handleMemoryLevel(memoryLevels.MEMORY_LEVEL_MODERATE);
  coordinator.handleMemoryLevel(memoryLevels.MEMORY_LEVEL_LOW);
  coordinator.handleMemoryLevel(memoryLevels.MEMORY_LEVEL_CRITICAL);
  assert.equal(calls.ui, 3, 'all requested severities drop derived UI caches');
  assert.equal(calls.scripts, 3, 'composed DocumentStart arrays are dropped at every pressure level');
  assert.equal(calls.fingerprint, 2, 'LOW and CRITICAL drop the rebuildable fingerprint script LRU');
  assert.equal(calls.continuity, 2, 'only admitted LOW/CRITICAL plans invalidate continuity state');
  assert.equal(calls.web.length, 2, 'LOW tightens BFCache and CRITICAL also purges inactive engine caches');
  assert.ok(calls.web.every((item) => item.target === controller), 'the live chat controller stays attached');
  assert.ok(calls.web.every((item) => item.plan.keepActiveSessionCookies && item.plan.keepLiveChatGptWebView),
    'all web trim plans preserve the active session and live WebView');
  coordinator.disposed = true;
  coordinator.handleMemoryLevel(memoryLevels.MEMORY_LEVEL_CRITICAL);
  assert.equal(calls.ui, 3, 'disposed coordinator does not trim a newer session');
  assert.equal(calls.continuity, 2, 'disposed coordinator cannot invalidate a newer continuity snapshot');
});

test('ArkWeb trim keeps persistent/session state and tolerates missing engine APIs', () => {
  const cacheCalls = [];
  const backForwardOptions = [];
  const controller = {
    setBackForwardCacheOptions(options) { backForwardOptions.push(options); },
    removeCache(clearRom) { cacheCalls.push(clearRom); },
    destroy() { assert.fail('pressure must not destroy the active WebView'); },
    loadUrl() { assert.fail('pressure must not navigate away from the active chat'); },
    clearHistory() { assert.fail('pressure must not clear session history'); }
  };
  applyWebMemoryTrim(pressurePolicy.planForMemoryLevel(memoryLevels.MEMORY_LEVEL_LOW), controller);
  assert.deepEqual(cacheCalls, [], 'LOW leaves the live renderer RAM cache intact');
  applyWebMemoryTrim(pressurePolicy.planForMemoryLevel(memoryLevels.MEMORY_LEVEL_CRITICAL), controller);
  assert.deepEqual(cacheCalls, [false], 'CRITICAL only asks ArkWeb to drop RAM, preserving disk/session state');
  assert.ok(backForwardOptions.every((options) => options.size === 1 && options.timeToLive === 30));
  const realTrim = webview.WebviewController.trimMemoryByPressureLevel;
  webview.WebviewController.trimMemoryByPressureLevel = () => { throw Error('unsupported engine API'); };
  try {
    assert.doesNotThrow(() => applyWebMemoryTrim(
      pressurePolicy.planForMemoryLevel(memoryLevels.MEMORY_LEVEL_CRITICAL), {
        setBackForwardCacheOptions() { throw Error('controller detached'); },
        removeCache() { throw Error('controller detached'); }
      }));
  } finally {
    webview.WebviewController.trimMemoryByPressureLevel = realTrim;
  }
});

test('a stale coordinator cannot detach the replacement memory listener', () => {
  const levels = [];
  const previous = () => { assert.fail('stale coordinator callback'); };
  const current = (level) => levels.push(level);
  MemoryPressureBridge.attach(previous);
  MemoryPressureBridge.attach(current);
  MemoryPressureBridge.detach(previous);
  MemoryPressureBridge.dispatch(memoryLevels.MEMORY_LEVEL_LOW);
  assert.deepEqual(levels, [memoryLevels.MEMORY_LEVEL_LOW]);
  MemoryPressureBridge.detach(current);
});

test('fallback bridge trims safely and coalesces duplicate lifecycle callbacks', () => {
  documentCache.getOrBuildDocumentStartScripts('fallback', 'fp-1', 0, [], [], true);
  assert.equal(documentCache.getDocumentStartScriptCacheStats().size, 1);
  trimCalls.length = 0;
  MemoryPressureBridge.dispatch(memoryLevels.MEMORY_LEVEL_MODERATE);
  assert.equal(documentCache.getDocumentStartScriptCacheStats().size, 0, 'MODERATE drops composed UI arrays');
  MemoryPressureBridge.dispatch(memoryLevels.MEMORY_LEVEL_LOW);
  MemoryPressureBridge.dispatch(memoryLevels.MEMORY_LEVEL_CRITICAL);
  const afterEscalation = trimCalls.length;
  MemoryPressureBridge.dispatch(memoryLevels.MEMORY_LEVEL_CRITICAL);
  assert.equal(trimCalls.length, afterEscalation, 'duplicate same-severity callbacks are cooldown suppressed');
  assert.deepEqual(trimCalls, ['moderate', 'critical'], 'fallback uses safe ArkWeb pressure levels');
});

test('Index WebMemoryTrimSink detach clears its pending BFCache timer and controller', () => {
  clearTimerCalls.length = 0;
  let restored = 0;
  const controller = { setBackForwardCacheOptions() {}, removeCache() {} };
  WebMemoryTrimSink.attach(controller, () => { restored++; });
  WebMemoryTrimSink.apply(pressurePolicy.planForMemoryLevel(memoryLevels.MEMORY_LEVEL_LOW));
  assert.equal(scheduledTimers.size, 1, 'LOW trim schedules one bounded BFCache restore');
  WebMemoryTrimSink.detach(controller);
  assert.equal(scheduledTimers.size, 0, 'detach removes the pending timer');
  assert.equal(clearTimerCalls.length, 1);
  assert.equal(WebMemoryTrimSink.hasController(), false, 'detached page controller is not retained');
  assert.equal(restored, 0, 'a detached page is never called by the old timer');
});

test('coordinator teardown unregisters memory sink, timers, listeners and script caches', () => {
  const events = [];
  const sink = () => { events.push('late-memory-callback'); };
  const Coordinator = buildClass('CoordinatorDisposeHarness', [methodFrom('app/AppCoordinator.ets',
    'AppCoordinator', 'dispose')], {
    continuitySnapshot: { invalidate: () => { events.push('snapshot-invalidate'); } },
    MemoryPressureBridge,
    resetDocumentStartScriptCache: () => { events.push('script-cache-reset'); },
    resetFingerprintScriptCache: () => { events.push('fingerprint-cache-reset'); },
    BackgroundKeeper: { release: async () => { events.push('keeper-release'); } },
    emitter: { off: (name) => events.push('off:' + name) },
    DOWNLOAD_PROGRESS_EVENT: 'progress',
    DOWNLOAD_STATE_EVENT: 'state',
    DOWNLOAD_NAME_EVENT: 'name'
  });
  const coordinator = new Coordinator();
  Object.assign(coordinator, {
    disposed: false,
    finishTransientTail: () => { events.push('tail-cancel'); },
    cancelBatchScan: null,
    screeningToken: null,
    cancelScreeningProbes: () => { events.push('probe-cancel'); },
    screeningPublishTimerId: 4,
    clearScreeningPublishTimer: () => { events.push('screening-timer-clear'); },
    clearUpdateCheckTimer: () => { events.push('update-timer-clear'); },
    cancelDirectPrewarm: () => { events.push('prewarm-cancel'); },
    clearBfCacheRelax: () => { events.push('bfcache-timer-clear'); },
    clearIdlePrefetch: () => { events.push('prefetch-timer-clear'); },
    idlePrefetchRoutes: ['route'],
    idlePrefetchIndex: 1,
    ownMemoryLevelSink: sink,
    proxyUnsubscribe: () => { events.push('proxy-unsubscribe'); },
    proxySubscribed: true,
    lifecycleQueue: { dispose: () => { events.push('lifecycle-dispose'); } },
    proxyManager: { shutdown: () => { events.push('proxy-shutdown'); } },
    context: {},
    downloadProgressListener: () => {},
    downloadStateListener: () => {},
    downloadNameListener: () => {},
    downloadEventsBound: true,
    stopTrafficRefresh: () => { events.push('traffic-timer-clear'); },
    downloadCoordinator: { detach: () => { events.push('download-detach'); } },
    listeners: [() => {}]
  });
  MemoryPressureBridge.attach(sink);
  coordinator.dispose();
  coordinator.dispose();
  MemoryPressureBridge.dispatch(memoryLevels.MEMORY_LEVEL_MODERATE);
  assert.equal(events.filter((event) => event === 'proxy-shutdown').length, 1);
  assert.ok(events.includes('proxy-unsubscribe') && events.includes('lifecycle-dispose'));
  assert.ok(events.includes('bfcache-timer-clear') && events.includes('prefetch-timer-clear') &&
    events.includes('traffic-timer-clear') && events.includes('screening-timer-clear') &&
    events.includes('update-timer-clear'), 'all coordinator timers are cleared on dispose');
  assert.ok(events.includes('off:progress') && events.includes('off:state') && events.includes('off:name'));
  assert.ok(events.includes('script-cache-reset') && events.includes('fingerprint-cache-reset'));
  assert.ok(events.includes('download-detach') && coordinator.listeners.length === 0);
  assert.equal(events.includes('late-memory-callback'), false, 'disposed coordinator no longer owns the bridge');
});

global.setTimeout = realSetTimeout;
global.clearTimeout = realClearTimeout;
console.log('Wave 5 memory/DocumentStart cache: ' + passed + ' tests passed.');
