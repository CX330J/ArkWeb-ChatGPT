// Executes production methods with controlled OS/native boundaries and await
// ordering. No device, internet, proxy credentials or application data.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.join(__dirname, '../entry/src/main/ets');
const managerFile = 'proxy/core/ProxyManager.ets';
const coordinatorFile = 'app/AppCoordinator.ets';
const state = { IDLE: 'idle', STARTING: 'starting', STOPPING: 'stopping', RUNNING: 'running', ERROR: 'error' };
const modes = { DIRECT: 'direct', STANDARD: 'standard', CHAINED: 'chained' };
const noop = () => {};
function method(file, name, visibility = 'private ') {
  const source = fs.readFileSync(path.join(root, file), 'utf8');
  const start = source.indexOf('  ' + visibility + name + '(');
  assert.ok(start >= 0, 'production method exists: ' + name);
  const parsed = ts.createSourceFile('audit.ts', 'class Harness {\n' + source.slice(start), ts.ScriptTarget.Latest, true);
  return parsed.statements[0].members[0].getText(parsed);
}
function build(name, methods, dependencies) {
  const output = ts.transpileModule('class ' + name + ' {\n' + methods.join('\n') + '\n}', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  return new Function(...Object.keys(dependencies), output + '\nreturn ' + name + ';')(...Object.values(dependencies));
}
function deferred() {
  let resolve; const promise = new Promise(r => { resolve = r; }); return { promise, resolve };
}
const events = [];
const Manager = build('ProxyManagerImpl', [
  method(managerFile, 'cancelNetworkProbes'),
  method(managerFile, 'shutdown', ''), method(managerFile, 'init', 'async '),
  method(managerFile, 'startNetworkWatcher', ''), method(managerFile, 'ensureStandbyProbeKernelReady', 'async '),
  method(managerFile, 'restartIfRunning', 'async '), method(managerFile, 'enableInternal', 'private async '),
  method(managerFile, 'disableInternal', 'private async '),
  method(managerFile, 'drainPendingLifecycleWork'), method(managerFile, 'startCore', 'private async '),
  method(managerFile, 'prepareStandbyPromotion', 'private '),
  method(managerFile, 'promoteMatchingStandbyKernel', 'private async '),
  method(managerFile, 'standbyPromotionCurrent', 'private ')
], {
  MihomoCore: { stop() { events.push('stop'); return { ok: true }; }, status: () => ({ ok: true, running: 0 }) },
  WebEgressGate: { block() { events.push('block'); }, initialize: async () => { events.push('initialize'); } },
  NetworkWatcher: { queryCurrentEnvironment: () => ({ online: true, networkKey: 'wifi-1' }), start() { events.push('watcher'); }, currentNetId: () => 1, refreshNow: noop },
  removeActiveConfigFile() { events.push('remove-config'); }, ACTIVE_CONFIG_FILENAME: '/active.yaml',
  ProxyRuntimeState: state, ProxyMode: modes, resetRouteProjection: noop,
  resolveEffectiveProxyMode: () => modes.STANDARD
});
Manager.startKernelBounded = async () => { events.push('start'); throw Error('unexpected native start'); };
const ConfigHarness = build('ConfigHarness', [method(managerFile, 'buildActiveConfig', 'private async ')], {
  emptyConfigBuildTiming: () => ({}), DEFAULT_MIXED_PORT: 7890, DEFAULT_CONTROLLER_PORT: 9090,
  ProxyMode: modes, resolveEffectiveProxyMode: (saved, chained) => chained ? modes.CHAINED : saved,
  chainedPoolStartError: () => '', ConfigBuilder: { buildMihomoConfig() { events.push('yaml-write'); } },
  fileIo: { openSync() { events.push('file-write'); throw Error('unexpected write'); } }
});
function managerFixture() {
  events.length = 0;
  const page = new Manager();
  Object.assign(page, {
    pendingNetworkProbes: new Set(),
    shutDown: false, lifecycleGeneration: 7, networkHandoffEpoch: 1,
    mode: modes.STANDARD, state: state.IDLE, snapshot: {}, settings: {}, subs: {}, listeners: [],
    filesDir: '/app', bundleCodeDir: '/bundle', busy: false,
    ensureCoreLoadedAsync: async () => ({ ok: true }),
    buildActiveConfig: async () => ({ ok: true, configPath: '/app/active.yaml', exitGroup: 'proxy', mixedPort: 7890, controllerPort: 9090 }),
    applyWebProxy: async () => { events.push('apply'); },
    manualProgress: { flush: noop },
    probeScheduler: { invalidateFlights: noop },
    persistValidatedPool: noop, stopStandbyProbeKernel: noop, stopStickyHeartbeat: noop,
    clearPostBootPoolReplenish: noop, clearPostBootSilentWarmup: noop, stopNetworkWatcher: noop,
    logInfo: noop, logWarn: noop, schedulePendingLifecycleDrain: noop,
    publish(next) { this.state = next; events.push('publish:' + next); },
    poolViewMode: () => modes.STANDARD,
    cleanupAfterFailure() { events.push('cleanup'); },
    failBool() { events.push('fail'); return false; }
  });
  return page;
}
let tests = 0;
async function test(name, body) { await body(); tests++; console.log('PASS ' + name); }
const keeper = { acquire: async (_ctx, transfer, progress) => { events.push(transfer && progress ? 'acquire' : 'ineligible'); }, release: async () => { events.push('release'); } };
const Coordinator = build('AppCoordinator', [
  method(coordinatorFile, 'initRuntimeBranch', 'private async '), method(coordinatorFile, 'dispose', ''),
  method(coordinatorFile, 'onPageHide', ''), method(coordinatorFile, 'enableKernelWithRecovery', 'private async '),
  method(coordinatorFile, 'runInit', 'private async '), method(coordinatorFile, 'startProxyEarlyIfReady', 'private async '),
  method(coordinatorFile, 'syncBackgroundKeeper'),
  method(coordinatorFile, 'refreshGateView'), method(coordinatorFile, 'cancelSmartScreening', ''),
  method(coordinatorFile, 'cancelScreeningProbes', 'private '),
  method(coordinatorFile, 'clearScreeningPublishTimer', 'private '), method(coordinatorFile, 'clearScreeningReport', 'private ')
], {
  continuitySnapshot: { invalidate: noop }, BackgroundKeeper: keeper, ProxyRuntimeState: state,
  buildEnableOutcome: (ok, busy) => ({ ok, busy }), shouldRetryEnableAfterFailure: () => true,
  PROXY_ENABLE_RECOVERY_RETRY_MS: 150, AppStorage: { get: () => 0 }, STAGE_STARTED_AT_MS: 'stage',
  resolveStartupAnchorMs: () => 1, StartupPhase: {},
  CoreServices: { init: () => coreGate.promise, logger: { warn: noop, error: noop } },
  MemoryPressureBridge: { attach: noop, detach: noop },
  resetDocumentStartScriptCache: noop, resetFingerprintScriptCache: noop,
  applyPendingCapsuleRestore: async () => { events.push('capsule-restore'); }
});
let coreGate;
function coordinatorFixture() {
  events.length = 0;
  const page = new Coordinator();
  Object.assign(page, {
    finishTransientTail: noop, disposed: false, screeningProbeCancels: new Set(), context: {}, proxySnapshot: { state: state.RUNNING }, proxyUnsubscribe: null,
    lifecycleQueue: { dispose: noop }, listeners: [], ownMemoryLevelSink: null,
    downloadProgressListener: null, downloadStateListener: null, downloadNameListener: null,
    downloadCoordinator: null, clearUpdateCheckTimer: noop, cancelDirectPrewarm: noop,
    clearBfCacheRelax: noop, clearIdlePrefetch: noop, stopTrafficRefresh: noop,
    proxyManager: { shutdown() { events.push('shutdown'); }, setAppForeground(value) { events.push('foreground:' + value); } },
    startupTimeline: { reset: noop, markLaunch: noop, mark: noop }, downloadState: { visible: false }
  });
  return page;
}
(async () => {
  for (const boundary of ['core-load', 'config-build']) {
    await test('shutdown cancels startCore awaiting ' + boundary, async () => {
      const page = managerFixture(); const gate = deferred();
      if (boundary === 'core-load') page.ensureCoreLoadedAsync = () => gate.promise;
      else page.buildActiveConfig = () => gate.promise;
      const pending = page.startCore(7);
      await Promise.resolve(); page.shutdown();
      gate.resolve(boundary === 'core-load' ? { ok: true } : { ok: true, mixedPort: 7890 });
      assert.equal((await pending).ok, false);
      assert.equal(page.lifecycleGeneration, 8); assert.equal(page.networkHandoffEpoch, 2);
      assert.equal(page.snapshot.verifiedExitReady, false);
      assert.ok(!events.includes('apply') && !events.includes('start'));
      assert.ok(events.indexOf('block') < events.indexOf('stop'));
    });
  }
  await test('shutdown is terminal/idempotent and cannot restart watchers or probes', async () => {
    const page = managerFixture(); page.pendingAutomationEval = page.pendingPoolChanged = true;
    page.shutdown(); page.shutdown();
    await page.init({}, '/new', '/new'); page.startNetworkWatcher(); page.drainPendingLifecycleWork();
    assert.equal(await page.enableInternal(false), false);
    assert.equal(await page.ensureStandbyProbeKernelReady(), false);
    assert.equal(await page.restartIfRunning(), false);
    assert.equal(page.poolTasksStopped, true); assert.equal(page.filesDir, '/app');
    assert.equal(page.pendingAutomationEval, false); assert.equal(page.pendingPoolChanged, false);
    assert.equal(events.filter(e => e === 'stop').length, 1);
    assert.ok(!events.includes('watcher') && !events.includes('initialize'));
  });
  for (const boundary of ['settings', 'start']) {
    await test('enable canceled during ' + boundary + ' preserves saved enable preference', async () => {
      const page = managerFixture(); const gate = deferred();
      page.settings = {
        loadAll: () => boundary === 'settings' ? gate.promise : Promise.resolve({ chainAdvanced: { enabled: false } }),
        saveEnabled: async value => { events.push('save:' + value); }
      };
      page.startCore = () => { events.push('startCore'); return gate.promise; };
      const pending = page.enableInternal(false); await Promise.resolve(); page.shutdown();
      gate.resolve(boundary === 'settings' ? { chainAdvanced: { enabled: false } } : { ok: true });
      assert.equal(await pending, false); assert.ok(!events.some(e => e.startsWith('save:')));
      assert.ok(!events.includes('publish:' + state.RUNNING));
      if (boundary === 'settings') assert.ok(!events.includes('startCore'));
    });
  }
  await test('uncanceled enable still starts and persists enabled', async () => {
    const page = managerFixture();
    page.settings = { loadAll: async () => ({ chainAdvanced: { enabled: false } }), saveEnabled: async value => events.push('save:' + value) };
    page.startCore = async () => ({ ok: true });
    assert.equal(await page.enableInternal(false), true);
    assert.ok(events.includes('save:true') && events.includes('publish:' + state.RUNNING));
  });
  await test('old disable cannot remove a later session config after destroy during ingress await', async () => {
    const page = managerFixture(); const gate = deferred();
    page.settings = { saveEnabled: async () => {} }; page.removeWebProxy = () => gate.promise;
    const pending = page.disableInternal(false); await Promise.resolve(); page.shutdown();
    gate.resolve(); await pending;
    assert.equal(events.filter(e => e === 'remove-config').length, 1, 'only final shutdown removes config');
  });
  for (const boundary of ['settings', 'subscription-data', 'chain-builder']) {
    await test('config generation canceled during ' + boundary + ' never rewrites active credentials', async () => {
      const page = managerFixture(); const gate = deferred();
      const chained = boundary === 'chain-builder';
      const saved = { mode: chained ? modes.CHAINED : modes.STANDARD, chainAdvanced: { enabled: chained } };
      page.mode = saved.mode;
      page.settings = { loadAll: () => boundary === 'settings' ? gate.promise : Promise.resolve(saved) };
      page.subs = {
        getActiveData: () => gate.promise,
        getEnabledPooledData: async () => ({ proxies: [{}] }), getEnabledSubscriptionIds: () => ['one']
      };
      page.chainInjectionBuilder = () => gate.promise;
      page.applyChainPolicy = page.applyAutoScheduleValues = page.restoreValidatedPool = noop;
      page.projectRememberedCachedRoute = noop;
      page.buildActiveConfig = ConfigHarness.prototype.buildActiveConfig;
      const pending = page.buildActiveConfig(true);
      for (let i = 0; i < 4; i++) await Promise.resolve();
      page.shutdown(); gate.resolve(boundary === 'settings' ? saved : { proxies: [{}] });
      assert.equal((await pending).ok, false);
      assert.ok(!events.includes('yaml-write') && !events.includes('file-write'));
    });
  }
  for (const boundary of ['settings', 'manager-init', 'subscriptions', 'subscription-data', 'pool-data', 'core-load']) {
    await test('coordinator init stops after disposed await: ' + boundary, async () => {
      const page = coordinatorFixture(); const gate = deferred();
      const call = name => { events.push(name); return name === boundary ? gate.promise : Promise.resolve(); };
      page.proxyManager = {
        shutdown() { events.push('shutdown'); }, init: () => call('manager-init'), wireDependencies: () => events.push('wire'),
        setChainInjectionBuilder: noop,
        getSubscriptions: () => ({ init: () => call('subscriptions'), getActiveData: () => call('subscription-data'), getEnabledPooledData: () => call('pool-data') }),
        ensureCoreLoadedAsync: () => call('core-load')
      };
      page.startProxyEarlyIfReady = () => { events.push('early-start'); };
      const pending = page.initRuntimeBranch({ filesDir: '/app', bundleCodeDir: '/bundle' }, { loadAll: () => call('settings'),
        getCached: () => ({ chainAdvanced: { enabled: boundary === 'pool-data' } }) }, {}, {}, {});
      for (let i = 0; i < 12 && !events.includes(boundary); i++) await Promise.resolve();
      assert.ok(events.includes(boundary)); page.dispose(); gate.resolve(); await pending;
      assert.ok(!events.includes('early-start'));
      const at = events.indexOf('shutdown');
      assert.deepEqual(events.slice(at + 1), ['release']);
    });
  }
  await test('disposed bootstrap does not resume capsule restore after shared core init', async () => {
    const page = coordinatorFixture(); coreGate = deferred();
    const pending = page.runInit({}, 1); page.dispose(); coreGate.resolve(); await pending;
    assert.ok(!events.includes('capsule-restore'));
  });
  await test('early-start automation await cannot reattach subscriptions or enqueue after dispose', async () => {
    const page = coordinatorFixture(); const gate = deferred();
    page.loadFilterConfig = () => ({}); page.cloneFilterConfig = () => ({}); page.syncSilentScreenPolicy = noop;
    page.proxyManager.subscribe = () => { events.push('subscribe'); return () => { events.push('unsubscribe'); }; };
    page.proxyManager.getAutomationConfig = () => gate.promise;
    page.enqueueStartupEnable = () => { events.push('enqueue'); };
    const pending = page.startProxyEarlyIfReady({ getCached: () => ({ chainAdvanced: {} }) });
    page.dispose(); gate.resolve({}); await pending;
    assert.ok(events.includes('unsubscribe') && !events.includes('enqueue'));
  });
  await test('startup recovery canceled during retry delay cannot enable again', async () => {
    const page = coordinatorFixture(); const gate = deferred();
    let enables = 0;
    page.proxyManager.isBusy = () => false;
    page.proxyManager.enableForStartup = async () => { enables++; return false; };
    page.proxyManager.getSnapshot = () => ({ state: state.ERROR });
    page.pauseProxyTransition = () => gate.promise;
    const pending = page.enableKernelWithRecovery(false); await Promise.resolve();
    page.dispose(); gate.resolve(); await pending;
    assert.equal(enables, 1);
  });
  await test('idle running proxy cannot acquire DATA_TRANSFER; final destruction releases keeper once', async () => {
    const page = coordinatorFixture(); page.onPageHide();
    assert.ok(events.includes('foreground:false') && events.includes('ineligible'));
    assert.ok(!events.includes('acquire'));
    assert.ok(!events.includes('shutdown') && !events.includes('release'));
    page.dispose(); page.dispose(); page.onPageHide();
    assert.deepEqual(events.filter(e => ['shutdown', 'acquire', 'release'].includes(e)), ['shutdown', 'release']);
  });
  await test('disposed gate projection cannot reopen process-global egress', async () => {
    const page = coordinatorFixture(); page.dispose();
    assert.doesNotThrow(() => page.refreshGateView());
  });
  const exports = {};
  vm.runInNewContext(ts.transpileModule(fs.readFileSync(path.join(root, 'app/ProxyLifecycleQueue.ets'), 'utf8'), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 }
  }).outputText, { exports, setTimeout, Date, Promise, Map });
  await test('disposed lifecycle queue never executes after awaited idle resumes', async () => {
    let executes = 0;
    const queue = new exports.ProxyLifecycleQueue(() => true, { idlePollMs: 1, idleBudgetMs: 100, busyRetryDelayMs: 1, maxBusyRetries: 0 });
    const pending = queue.enqueue('startup', 'audit', async () => { executes++; return exports.proxyTransitionDone(); });
    queue.dispose(); assert.equal((await pending).result.outcome, exports.ProxyTransitionOutcome.SUPERSEDED);
    assert.equal(executes, 0);
  });
  await test('active lifecycle queue still executes normally', async () => {
    let executes = 0;
    const queue = new exports.ProxyLifecycleQueue();
    await queue.enqueue('startup', 'audit', async () => { executes++; return exports.proxyTransitionDone(); });
    assert.equal(executes, 1);
  });
  console.log('Final lifecycle: ' + tests + ' behavior tests passed.');
})().catch(error => { console.error(error); process.exitCode = 1; });
