// Executes the real ArkTS watcher, ingress service and manager queue with
// simulated OS/native boundaries. No internet, device state or account data.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
const callbacks = {};
const timers = new Map();
let timerSeq = 0, nativeBlocks = 0, applied = 0, lastNativeRoute = -1, lastDirectNetwork = 0;
let lastPauseFlag = null;
let environment = { netId: 1, bearer: 1, ssid: 'fixture-wifi', validated: true };
const originalTimeout = global.setTimeout;
const originalClear = global.clearTimeout;
global.setTimeout = (callback, delay) => { timers.set(++timerSeq, { callback, delay }); return timerSeq; };
global.clearTimeout = id => timers.delete(id);
const log = { info() {}, debug() {}, warn() {}, error() {}, fatal() {} };
const native = {
  webEgressPort: () => 31999,
  // The argument distinguishes the PAUSED handoff (`true`) from a hard block
  // (`undefined`): holding a handoff must never issue the latter.
  webEgressBlock: paused => {
    nativeBlocks++;
    lastPauseFlag = paused === true;
    lastNativeRoute = -1;
  },
  webEgressRoute: (port, networkId) => {
    lastNativeRoute = port;
    lastDirectNetwork = networkId;
    return port >= 0 && port <= 65535;
  }
};
const connection = {
  NetBearType: { BEARER_WIFI: 1, BEARER_CELLULAR: 2, BEARER_ETHERNET: 3 },
  NetCap: { NET_CAPABILITY_VALIDATED: 1 },
  getDefaultNetSync: () => ({ netId: environment.netId }),
  getNetCapabilitiesSync: () => ({ bearerTypes: [environment.bearer],
    networkCap: environment.validated !== false ? [connection.NetCap.NET_CAPABILITY_VALIDATED] : [] }),
  createNetConnection: () => ({
    on(name, callback) { callbacks[name] = callback; },
    register(callback) { callback(null); },
    unregister(callback) { callback(null); }
  })
};
class ProxyConfig {
  clearImplicitRules() { this.implicitCleared = true; }
  insertProxyRule(rule) { this.rule = rule; }
}
let ingressConfig;
const kit = {
  '@kit.ArkUI': {}, '@kit.ArkGraphics2D': {},
  '@kit.ArkWeb': { webview: { ProxyConfig, ProxyController: {
    applyProxyOverride(config, callback) { applied++; ingressConfig = config; callback(); }
  } } },
  '@kit.NetworkKit': { connection, http: { RequestMethod: { GET: 'GET', PUT: 'PUT' } } },
  '@kit.ConnectivityKit': { wifiManager: {
    getLinkedInfoSync: () => ({ ssid: environment.ssid }),
    isConnected: () => environment.bearer === 1 && environment.netId > 0,
    isWifiActive: () => environment.bearer === 1,
    on(name, callback) { callbacks[name] = callback; }, off() {}
  } },
  '@kit.BasicServicesKit': { systemDateTime: { TimeType: { STARTUP: 0 }, getUptime: () => Date.now() } },
  '@kit.PerformanceAnalysisKit': { hilog: log },
  '@kit.CoreFileKit': { fileIo: { OpenMode: {} } },
  '@kit.ArkTS': { util: { generateRandomUUID: () => 'fixture-random',
    TextEncoder, TextDecoder } },
  'libmihomo.so': { default: native }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.hasOwn(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};
const root = path.resolve(__dirname, '../entry/src/main/ets');
const { WebEgressGate } = require(path.join(root, 'proxy/core/WebEgressGate.ets'));
WebEgressGate.setAdvancedSecurityReady(true);
const { NetworkWatcher } = require(path.join(root, 'proxy/core/NetworkWatcher.ets'));
const { ProxyManagerImpl, shouldWaitForSelectionIdle, shouldCommitAutoSelection } = require(path.join(root, 'proxy/core/ProxyManager.ets'));
const { ProxyRuntimeState, ProxyMode } = require(path.join(root, 'contracts/ProxyContracts.ets'));
const {
  HandoffNavigation, shouldPreserveDocumentAcrossHandoff, shouldPublishWebNetworkOffline,
  shouldReloadOnGateOpen, shouldShowStartupLoading
} = require(path.join(root, 'web/HandoffNavigation.ets'));
const { GateHoldAction, resolveGateHoldAction } = require(path.join(root, 'proxy/core/ProxyRecoveryPolicy.ets'));
const flush = () => {
  const pending = [...timers.values()];
  timers.clear();
  for (const timer of pending) timer.callback();
};
const ticks = async () => { for (let i = 0; i < 12; i++) await Promise.resolve(); };
let count = 0;
async function test(name, body) {
  NetworkWatcher.stop();
  timers.clear();
  environment = { netId: 1, bearer: 1, ssid: 'fixture-wifi', validated: true };
  try { await body(); } catch (error) { console.error('FAIL ' + name); throw error; }
  count++;
  console.log('PASS ' + name);
}
async function managerFixture() {
  const manager = new ProxyManagerImpl(log);
  manager.state = ProxyRuntimeState.RUNNING;
  manager.mode = ProxyMode.CHAINED;
  manager.snapshot.state = ProxyRuntimeState.RUNNING;
  manager.snapshot.mode = ProxyMode.CHAINED;
  manager.snapshot.verifiedExitReady = true;
  manager.verifiedNetworkEpoch = 0;
  const controller = manager.control.bind(manager);
  manager.control = async (requestPath, method, body, probe, readTimeoutMs, pending) => {
    if (requestPath === '/configs?force=false' && method === 'PUT' &&
      body === JSON.stringify({ path: 'codex-hot-reload-capability-probe' })) {
      return { ok: false, body: 'path is not a absolute path', statusCode: 400 };
    }
    return controller(requestPath, method, body, probe, readTimeoutMs, pending);
  };
  manager.evaluateAndApply = async () => ({ action: 'KEEP' });
  manager.verifyAndSelectInitialExit = async () => true;
  manager.startNetworkWatcher();
  await manager.networkEvaluationTail;
  return manager;
}
function cellular() {
  environment = { netId: 2, bearer: 2, ssid: '', validated: true };
  callbacks.netAvailable({ netId: 2 });
}
(async () => {
  await test('page painted before page-end survives a cut and rejects old errors', () => {
    const { HandoffNavigation } = require(path.join(root, 'web/HandoffNavigation.ets'));
    const page = new HandoffNavigation();
    const chat = 'https://chatgpt.com/chat/fixture';
    const home = 'https://chatgpt.com/';
    page.request(chat, 1);
    page.present(chat);
    assert.equal(page.hasContent, true);
    page.request(home, 1);
    assert.equal(page.hasContent, true);
    assert.equal(page.acceptsError(home, 2), false);
    page.request(home, 2);
    assert.equal(page.acceptsError(chat, 2), false);
    assert.equal(page.acceptsError(home, 2), true);
    page.clear();
    page.present('about:blank');
    assert.equal(page.hasContent, false);
  });
  await test('ingress is installed once and clears implicit bypass rules', async () => {
    await Promise.all([WebEgressGate.initialize(), WebEgressGate.initialize()]);
    assert.equal(applied, 1);
    assert.equal(ingressConfig.implicitCleared, true);
    assert.equal(ingressConfig.rule, 'http://127.0.0.1:31999');
  });
  await test('invalid proxy port cannot become direct fallback', async () => {
    assert.equal(WebEgressGate.open(true, 0, 1), false);
    assert.equal(lastNativeRoute, -1);
    assert.equal(WebEgressGate.open(false, 0, 17), false, 'netId is not a grant');
    environment.netId = 17;
    const manager = new ProxyManagerImpl(log);
    manager.evaluateAndApply = async () => ({ action: 'keep' });
    await manager.applyAutomationNow(false);
    assert.equal(WebEgressGate.open(false, 0, 17, '', undefined, manager.snapshot.directGrant), true);
    assert.equal(lastNativeRoute, 0);
    assert.equal(lastDirectNetwork, 17);
    WebEgressGate.block();
    assert.equal(lastNativeRoute, -1);
  });
  await test('missing approved direct network never uses the OS default', () => {
    assert.equal(WebEgressGate.open(false, 0, 0), false);
    assert.equal(lastNativeRoute, -1);
    assert.equal(WebEgressGate.open(false, 0, Number.NaN), false);
    assert.equal(lastNativeRoute, -1);
  });
  await test('raw bearer event blocks before any debounce timer', () => {
    const events = [];
    NetworkWatcher.start(() => events.push('settled'), () => events.push('blocked'));
    cellular();
    assert.deepEqual(events, ['blocked']);
    flush();
    assert.deepEqual(events, ['blocked', 'settled']);
  });
  await test('cellular handoff waits for VALIDATED and then settles for the handoff window', () => {
    const events = [];
    NetworkWatcher.start(() => events.push('settled'), () => events.push('blocked'));
    cellular();
    environment.validated = false;
    flush();
    assert.deepEqual(events, ['blocked'], 'unvalidated cellular cannot release the handoff barrier');
    environment.validated = true;
    callbacks.netCapabilitiesChange({});
    flush();
    assert.deepEqual(events, ['blocked', 'settled'], 'validated cellular settles after the bounded recheck');
  });
  await test('silent cellular validation is confirmed for a full settle window', () => {
    const events = [];
    NetworkWatcher.start(() => events.push('settled'), () => events.push('blocked'));
    cellular();
    environment.validated = false;
    flush();
    environment.validated = true;
    flush();
    assert.deepEqual(events, ['blocked'], 'first validated observation still arms a settle recheck');
    flush();
    assert.deepEqual(events, ['blocked', 'settled'], 'handoff settles only after the full recheck window');
  });
  await test('metadata-only capability event does not interrupt a stable route', () => {
    let cuts = 0, policies = 0;
    NetworkWatcher.start(() => policies++, () => cuts++);
    callbacks.netCapabilitiesChange({});
    flush();
    assert.equal(cuts, 0);
    assert.equal(policies, 0);
  });
  await test('same-key network bounce still settles an armed barrier', () => {
    let cuts = 0, policies = 0;
    NetworkWatcher.start(() => policies++, () => cuts++);
    callbacks.netLost({});
    flush();
    assert.equal(cuts, 1);
    assert.equal(policies, 1);
  });
  await test('SSID stabilization keeps the barrier until bounded retry completes', () => {
    const events = [];
    NetworkWatcher.start(() => events.push('settled'), () => events.push('blocked'));
    environment = { netId: 2, bearer: 1, ssid: '' };
    callbacks.netAvailable({});
    flush();
    assert.deepEqual(events, ['blocked']);
    assert.equal(timers.get(NetworkWatcher.pendingTimer).delay, 80);
    environment.ssid = 'fixture-second-wifi';
    flush();
    assert.deepEqual(events, ['blocked']);
    flush();
    assert.deepEqual(events, ['blocked', 'settled']);
  });
  await test('stop invalidates pending timers and old barrier callbacks', () => {
    let policies = 0;
    NetworkWatcher.start(() => policies++, () => {});
    cellular();
    NetworkWatcher.stop();
    flush();
    assert.equal(policies, 0);
  });
  await test('queued stale callbacks cannot steal the current timer or rearm after restart', () => {
    let published = 0;
    NetworkWatcher.start(() => published++);
    const oldWifi = callbacks.wifiConnectionChange;
    cellular();
    const oldTimer = [...timers.values()][0];
    callbacks.netCapabilitiesChange({});
    const currentId = NetworkWatcher.pendingTimer;
    oldTimer.callback();
    assert.equal(NetworkWatcher.pendingTimer, currentId, 'stale callback cannot consume the live slot');
    assert.equal(timers.size, 1, 'only one debounce/SSID timer is live');
    assert.equal(published, 0);
    NetworkWatcher.stop();
    assert.equal(timers.size, 0, 'stop must still own and cancel the current timer');
    NetworkWatcher.start(() => published++);
    oldWifi(0);
    oldTimer.callback();
    assert.equal(timers.size, 0);
    assert.equal(published, 0);
  });
  await test('manual refresh consumes SSID retry and coalesces reentrant refresh', () => {
    let published = 0;
    NetworkWatcher.start(() => { if (++published === 1) NetworkWatcher.refreshNow(); });
    environment.ssid = '';
    callbacks.netAvailable({});
    flush();
    assert.equal(timers.size, 1);
    const retry = [...timers.values()][0];
    assert.equal(retry.delay, 80);
    NetworkWatcher.refreshNow();
    environment.ssid = 'fixture-new';
    retry.callback();
    assert.equal(published, 0, 'refresh cannot bypass the stepped identity confirmation');
    flush();
    flush();
    assert.equal(published, 1);
    assert.equal(timers.size, 0);
  });
  await test('stopping inside the raw barrier prevents stale scheduling', () => {
    NetworkWatcher.start(() => assert.fail('stale publish'), () => NetworkWatcher.stop());
    cellular();
    NetworkWatcher.refreshNow();
    assert.equal(timers.size, 0);
    NetworkWatcher.start(() => assert.fail('unexpected publish'), () => {
      NetworkWatcher.stop();
      NetworkWatcher.start(() => assert.fail('old barrier cannot schedule into new registration'));
    });
    environment.netId = 3;
    callbacks.netAvailable({ netId: 3 });
    assert.equal(timers.size, 0);
  });
  await test('manager native cut precedes snapshot publication', async () => {
    const manager = await managerFixture();
    const before = nativeBlocks;
    let publishedAfterCut = false;
    manager.subscribe(snapshot => {
      if (snapshot.networkTransitionPending) publishedAfterCut = nativeBlocks > before;
    });
    cellular();
    assert.equal(publishedAfterCut, true);
    assert.equal(manager.snapshot.verifiedExitReady, false);
    flush();
    await manager.networkEvaluationTail;
    assert.equal(manager.snapshot.networkTransitionPending, false);
    manager.stopNetworkWatcher();
  });
  await test('Wi-Fi standby is stopped before a cellular promotion can reuse its kernel', () => {
    environment = { netId: 2, bearer: 2, ssid: '' };
    const manager = new ProxyManagerImpl(log);
    manager.standbyProbeActive = true;
    manager.standbyProbeTransport = 'wifi';
    let stops = 0;
    manager.stopStandbyProbeKernel = () => { stops++; };
    manager.prepareStandbyPromotion();
    assert.equal(stops, 1, 'cross-bearer promotion stops the Wi-Fi standby kernel first');
  });
  await test('Wi-Fi direct to cellular boot keeps the ingress paused and retains the loaded document', async () => {
    // Wi-Fi with proxy intentionally off: the gate is OPEN in DIRECT mode.
    environment = { netId: 1, bearer: 1, ssid: 'fixture-wifi' };
    const m = new ProxyManagerImpl(log);
    m.state = ProxyRuntimeState.IDLE;
    m.snapshot.state = ProxyRuntimeState.IDLE;
    m.snapshot.mode = ProxyMode.DIRECT;
    // The cellular policy boots the proxy: the runtime is STARTING while the
    // exit is verified, exactly the window that used to hard-block the gate.
    m.evaluateAndApply = async env => {
      if (env.transport === 'cellular') {
        m.state = ProxyRuntimeState.STARTING;
        m.snapshot.state = ProxyRuntimeState.STARTING;
      }
      return { action: 'keep' };
    };
    m.startNetworkWatcher();
    await m.networkEvaluationTail;
    assert.equal(m.snapshot.state, ProxyRuntimeState.IDLE);
    assert.equal(WebEgressGate.open(false, 0, 1, '', undefined, m.snapshot.directGrant), true);
    assert.equal(WebEgressGate.isOpen(), true);
    assert.equal(WebEgressGate.isWaitingForRoute(), false);
    const blocksBefore = nativeBlocks;
    cellular();
    // The raw transition listener cut + paused BEFORE any debounce/policy work.
    assert.equal(m.snapshot.networkTransitionPending, true);
    assert.equal(WebEgressGate.isWaitingForRoute(), true);
    assert.equal(WebEgressGate.isOpen(), false);
    assert.equal(nativeBlocks, blocksBefore + 1);
    assert.equal(lastPauseFlag, true, 'handoff must PAUSE the ingress, not hard-block it');
    flush();
    await m.networkEvaluationTail;
    assert.equal(m.snapshot.state, ProxyRuntimeState.STARTING);
    assert.equal(m.snapshot.networkTransitionPending, true);

    // The coordinator projection (AppCoordinator.refreshGateView) holds the
    // pause instead of calling block() while the boot owns the route.
    assert.equal(resolveGateHoldAction(m.snapshot.networkTransitionPending === true,
      m.snapshot.state, WebEgressGate.isWaitingForRoute()), GateHoldAction.HOLD);
    assert.equal(resolveGateHoldAction(false, ProxyRuntimeState.STARTING, false), GateHoldAction.HOLD);
    assert.equal(resolveGateHoldAction(false, ProxyRuntimeState.RUNNING, true), GateHoldAction.HOLD);
    assert.equal(resolveGateHoldAction(false, ProxyRuntimeState.RUNNING, false), GateHoldAction.BLOCK);
    assert.equal(resolveGateHoldAction(false, ProxyRuntimeState.IDLE, false), GateHoldAction.BLOCK);
    assert.equal(resolveGateHoldAction(false, ProxyRuntimeState.ERROR, true), GateHoldAction.BLOCK);
    const blocksBeforeHold = nativeBlocks;
    if (resolveGateHoldAction(m.snapshot.networkTransitionPending === true,
      m.snapshot.state, WebEgressGate.isWaitingForRoute()) === GateHoldAction.HOLD) {
      if (!WebEgressGate.isWaitingForRoute()) { WebEgressGate.beginHandoff(); }
    } else {
      WebEgressGate.block();
    }
    assert.equal(nativeBlocks, blocksBeforeHold, 'holding an already-paused gate issues no extra cut');
    assert.equal(WebEgressGate.isWaitingForRoute(), true);

    // The loaded conversation is retained in place: no reload is scheduled and
    // no bogus setNetworkAvailable(false) is emitted while the route is paused.
    const nav = new HandoffNavigation();
    const chat = 'https://chatgpt.com/chat/fixture';
    nav.request(chat, 1);
    nav.present(chat);
    assert.equal(nav.hasContent, true);
    assert.equal(shouldPreserveDocumentAcrossHandoff(nav.hasContent, WebEgressGate.isProtected()), true);
    assert.equal(shouldReloadOnGateOpen(true, true, nav.hasContent), false);
    assert.equal(shouldPublishWebNetworkOffline(true, WebEgressGate.isWaitingForRoute()), false);
    // No full-screen opaque loading mask over a retained, error-free document.
    assert.equal(shouldShowStartupLoading(false, 0, true, false, true, false, false), false);
    assert.equal(shouldShowStartupLoading(false, 0, false, false, true, false, false), false);

    // Contrast: a hard block drops the waiting state and would emit the bogus
    // offline signal / force the destructive path.
    WebEgressGate.block();
    assert.equal(WebEgressGate.isWaitingForRoute(), false);
    assert.equal(shouldPublishWebNetworkOffline(true, WebEgressGate.isWaitingForRoute()), true);
    m.stopNetworkWatcher();
  });
  await test('old verified flag on a new bearer cannot skip re-verification', async () => {
    const manager = await managerFixture();
    let probes = 0;
    manager.verifyAndSelectInitialExit = async () => { probes++; return true; };
    cellular();
    manager.snapshot.verifiedExitReady = true; // late old boot callback
    flush();
    await manager.networkEvaluationTail;
    assert.equal(probes, 1);
    assert.equal(manager.verifiedNetworkEpoch, manager.networkHandoffEpoch);
    manager.stopNetworkWatcher();
  });
  await test('failed exit verification remains blocked without direct fallback', async () => {
    const manager = await managerFixture();
    manager.verifyAndSelectInitialExit = async () => false;
    cellular();
    flush();
    await manager.networkEvaluationTail;
    assert.equal(manager.state, ProxyRuntimeState.ERROR);
    assert.equal(manager.snapshot.networkTransitionPending, true);
    assert.equal(lastNativeRoute, -1);
    manager.stopNetworkWatcher();
  });
  await test('late successful verification cannot reopen a newer transition', async () => {
    const manager = await managerFixture();
    let finish;
    manager.verifyAndSelectInitialExit = () => new Promise(resolve => { finish = resolve; });
    cellular();
    flush();
    await ticks();
    assert.equal(typeof finish, 'function');
    environment = { netId: 3, bearer: 1, ssid: 'fixture-next-network' };
    callbacks.netAvailable({});
    finish(true);
    await manager.networkEvaluationTail;
    assert.equal(manager.snapshot.networkTransitionPending, true);
    assert.equal(lastNativeRoute, -1);
    manager.stopNetworkWatcher();
  });
  await test('late lost events and callbacks from a stopped watcher leave both approved paths intact', async () => {
    for (const reverse of [false, true]) {
      const wifi = { netId: 1, bearer: 1, ssid: 'fixture' };
      const mobile = { netId: 2, bearer: 2, ssid: '' };
      environment = reverse ? mobile : wifi;
      const previous = environment.netId;
      const m = await managerFixture();
      environment = reverse ? wifi : mobile;
      callbacks.netAvailable({ netId: environment.netId });
      flush();
      await m.networkEvaluationTail;
      const before = nativeBlocks;
      callbacks.netLost({ netId: previous });
      assert.equal(nativeBlocks, before);
      const stale = callbacks.netLost;
      m.stopNetworkWatcher();
      m.startNetworkWatcher();
      stale({ netId: environment.netId });
      assert.equal(nativeBlocks, before);
      await m.networkEvaluationTail;
      m.stopNetworkWatcher();
    }
  });
  await test('a silent default-network replacement invalidates the outstanding proof and requires a fresh one', async () => {
    const m = await managerFixture();
    const resolvers = [];
    m.verifyAndSelectInitialExit = () => new Promise(resolve => resolvers.push(resolve));
    cellular();
    flush();
    await ticks();
    environment = { netId: 3, bearer: 2, ssid: '' };
    resolvers.shift()(true);
    await ticks();
    assert.equal(m.snapshot.networkTransitionPending, true);
    assert.equal(m.snapshot.verifiedExitReady, false);
    flush();
    await ticks();
    resolvers.shift()(true);
    await m.networkEvaluationTail;
    assert.equal(m.snapshot.approvedDirectNetworkId, 3);
    assert.equal(m.snapshot.networkTransitionPending, false);
    let probes = 0;
    m.verifyAndSelectInitialExit = async () => { probes++; return true; };
    environment.netId = 4;
    m.recordManualOverride();
    await m.applyAutomationNow(false);
    assert.equal(probes, 1);
    assert.ok(m.manualOverrideNetworkKey);
    m.stopNetworkWatcher();
  });
  await test('successful manual retry releases a previously failed handoff', async () => {
    const m = await managerFixture();
    m.verifyAndSelectInitialExit = async () => false;
    cellular();
    flush();
    await m.networkEvaluationTail;
    assert.equal(m.state, ProxyRuntimeState.ERROR);
    m.mode = ProxyMode.STANDARD;
    const cfg = { mode: m.mode, chainAdvanced: { enabled: false } };
    m.settings = { getCached: () => cfg, loadAll: async () => cfg, saveEnabled: async () => {} };
    m.subs = {};
    m.startCore = async () => {
      m.snapshot.verifiedExitReady = true;
      m.verifiedNetworkEpoch = m.networkHandoffEpoch;
      return { ok: true };
    };
    assert.equal(await m.enable(), true);
    await ticks();
    await m.networkEvaluationTail;
    assert.equal(m.snapshot.networkTransitionPending, false);
    assert.equal(m.snapshot.verifiedExitReady, true);
    m.stopNetworkWatcher();
  });
  await test('route proof requires both writes, both readbacks and a working web proxy', async () => {
    const m = await managerFixture();
    m.snapshot.activeGroup = 'outer';
    const calls = [];
    m.putSelection = async (group, name) => { calls.push([group, name]); return { ok: group !== 'outer' }; };
    let probes = 0;
    m.probeWebRoute = async () => { probes++; return 32; };
    const prove = () => m.writeRoute('inner', 'B', m.lifecycleGeneration, m.networkHandoffEpoch, 1);
    assert.equal(await prove(), -1);
    assert.deepEqual(calls, [['inner', 'B'], ['outer', 'inner']]);
    m.putSelection = async () => ({ ok: true });
    m.fetchGroupNow = async g => g === 'outer' ? 'wrong' : 'B';
    assert.equal(await prove(), -1);
    assert.equal(probes, 0);
    m.fetchGroupNow = async g => g === 'outer' ? 'inner' : 'B';
    assert.equal(await prove(), 32);
    m.probeWebRoute = async () => -1;
    assert.equal(await prove(), -1);
    m.stopNetworkWatcher();
  });
  await test('settled handoff verifies a remembered candidate on the new route before release', async () => {
    const m = await managerFixture();
    m.mode = ProxyMode.STANDARD;
    m.snapshot.activeGroup = 'G';
    m.snapshot.activeNode = '';
    m.snapshot.networkTransitionPending = true;
    m.snapshot.verifiedExitReady = false;
    m.bootPlanCache = { candidates: ['A'], targetGroup: 'G' };
    m.preferredBootPlainNode = () => '';
    m.stickyHealth.getLastGoodNode = () => 'A';
    const events = [];
    m.putSelection = async () => { events.push('select'); return { ok: true }; };
    m.fetchGroupNow = async () => { events.push('read'); return 'A'; };
    m.schedulePostBootPoolReplenish = m.schedulePostBootSilentWarmup = () => {};
    const clock = Date.now;
    let now = clock();
    m.probeWebRoute = async () => { events.push('web'); now += 150; return 150; };
    try {
      Date.now = () => now;
      m.networkObservationSettled = false;
      assert.equal(await m.tryPipelinedRememberedBoot(m.lifecycleGeneration), false);
      assert.deepEqual(events, []);
      m.networkObservationSettled = true;
      assert.equal(await m.tryPipelinedRememberedBoot(m.lifecycleGeneration), true);
      assert.deepEqual(events, ['select', 'read', 'web', 'read']);
      assert.equal(m.snapshot.verifiedExitReady, false);
      assert.equal(m.snapshot.networkTransitionPending, true);
    } finally { Date.now = clock; m.stopNetworkWatcher(); }
  });
  await test('remembered boot consumes one fresh sample and a failed manual choice leaves the old route alone', async () => {
    const m = await managerFixture();
    m.mode = ProxyMode.STANDARD;
    m.snapshot.activeGroup = 'G';
    m.snapshot.verifiedExitReady = false;
    m.buildAutoSelectPlan = async () => ({ candidates: ['A', 'B'], targetGroup: 'G' });
    m.preferredBootPlainNode = () => '';
    m.stickyHealth.getLastGoodNode = () => 'A';
    let samples = 0, puts = 0, proofs = 0;
    m.stickyHealth.recordProbe = () => samples++;
    m.putSelection = async () => { puts++; return { ok: true }; };
    m.fetchGroupNow = async () => 'A';
    const clock = Date.now;
    let now = clock();
    m.probeWebRoute = async () => { proofs++; now += 40; return 40; };
    m.schedulePostBootPoolReplenish = m.schedulePostBootSilentWarmup = () => {};
    try {
      Date.now = () => now;
      assert.equal(await m.tryPipelinedRememberedBoot(m.lifecycleGeneration), true);
      assert.equal(m.snapshot.verifiedExitReady, false);
    } finally { Date.now = clock; }
    flush(); await ticks();
    assert.equal(proofs, 1, 'cold start performs exactly one remembered-route live proof');
    assert.equal(samples, 0, 'the gate proof is never recorded as a controller latency sample');
    m.snapshot.verifiedExitReady = true;
    m.fetchGroupMembers = async () => ['A', 'B'];
    let failedProofs = 0;
    m.selectVerifiedRoute = async () => { failedProofs++; return -1; };
    m.probeDelay = async () => { throw new Error('manual node switch must not wait for a delay probe'); };
    assert.equal(await m.selectNode('G', 'B'), false);
    assert.equal(failedProofs, 1, 'the fresh route proof remains the admission check');
    assert.equal(m.snapshot.activeNode, 'A');
    assert.equal(puts, 1);
    m.probeDelay = async () => -1;
    m.measuredDelays.set('B', 90);
    assert.equal(await m.stickySwitch('B', 'near', 'proactive'), false);
    assert.equal(m.snapshot.activeNode, 'A');
    let finish;
    m.probeDelay = () => new Promise(resolve => { finish = resolve; });
    const pending = m.stickySwitch('B', 'near', 'proactive');
    m.lifecycleGeneration++;
    m.publish(ProxyRuntimeState.IDLE);
    finish(25);
    assert.equal(await pending, false);
    assert.equal(m.state, ProxyRuntimeState.IDLE);
    m.stopNetworkWatcher();
  });
  await test('deadline stops new probes and late samples; labels never cross providers', async () => {
    const { resolveChainedSelectionTarget } = require(path.join(root, 'proxy/core/ProxyManager.ets'));
    const { formatLandingChainName } = require(path.join(root, 'proxy/chain/ChainModel.ets'));
    assert.equal(resolveChainedSelectionTarget(formatLandingChainName('one', 'same', ''),
      [formatLandingChainName('two', 'same', '')], []), '');
    const m = new ProxyManagerImpl(log);
    let issued = 0, samples = 0, finish;
    const wave = m.stickyHealth.runFastWaveBounded(['A', 'B'], () => {
      issued++; return new Promise(resolve => { finish = resolve; });
    }, 1, 1, 0, 5500, () => samples++, 'fixture', Date.now() + 500);
    flush(); await wave;
    finish(18); await ticks();
    assert.equal(issued, 1);
    assert.equal(samples, 0);
  });
  await test('only a confirmed automatic stop clears the previous proxy failure', async () => {
    const { MihomoCore } = require(path.join(root, 'proxy/core/MihomoCore.ets'));
    const stop = MihomoCore.stop;
    try {
      for (const ok of [false, true]) {
        const m = await managerFixture();
        m.fail('无法确认代理配置，请重试');
        MihomoCore.stop = () => ({ ok });
        let removed = false;
        m.removeWebProxy = async () => { removed = true; };
        await m.disableInternal(false);
        assert.equal(removed, ok);
        assert.equal(m.state, ok ? ProxyRuntimeState.IDLE : ProxyRuntimeState.ERROR);
        assert.equal(m.snapshot.mode, ok ? ProxyMode.DIRECT : ProxyMode.CHAINED);
        assert.equal(m.snapshot.lastError, ok ? '' : 'kernel stop failed');
        assert.equal(m.lastError, m.snapshot.lastError);
        assert.equal(m.snapshot.verifiedExitReady, false);
        m.stopNetworkWatcher();
      }
    } finally { MihomoCore.stop = stop; }
  });
  await test('candidate files and selected route commit together or roll back under rejection, timeout and stop', async () => {
    const io = kit['@kit.CoreFileKit'].fileIo;
    const oldIo = { ...io };
    const sleep = ProxyManagerImpl.sleep;
    ProxyManagerImpl.sleep = async () => {};
    try {
      for (const failure of ['none', 'reassert', 'timeout', 'stop', 'rollback', 'rename', 'transient', 'proofRetry', 'cancelRetry']) {
        const m = await managerFixture();
        let renamed = false, applied = 0, proofs = 0;
        Object.assign(io, { openSync: () => ({ fd: 1 }), closeSync() {}, writeSync() {}, unlinkSync() {},
          open: async () => ({ fd: 1 }), close: async () => {}, write: async () => {}, unlink: async () => {},
          rename: async (from, to) => {
            if (!from.endsWith('.candidate')) return;
            if (failure === 'rename') throw Error('disk');
            renamed = true;
          },
          renameSync() { if (failure === 'rename') throw Error('disk'); renamed = true; } });
        m.filesDir = '/fixture';
        m.snapshot.activeGroup = 'G'; m.snapshot.activeNode = 'A';
        m.snapshot.controllerPort = 22; m.snapshot.mixedPort = 33;
        m.fetchGroupMembersDetailed = async () => ({ ok: true, members: ['A'] });
        m.applyKernelConfig = async file => {
          applied++;
          assert.equal(file.endsWith('.candidate'), applied === 1);
          assert.equal(m.snapshot.verifiedExitReady, false);
          assert.equal(renamed, false);
          if (failure === 'stop') { m.lifecycleGeneration++; m.publish(ProxyRuntimeState.IDLE); }
          if (failure === 'cancelRetry' && applied === 2) { m.lifecycleGeneration++; }
          if (['transient', 'cancelRetry'].includes(failure) && applied <= 2) return false;
          if (failure === 'proofRetry' && applied === 1) return false;
          return failure !== 'rollback' && !(failure === 'timeout' && applied === 1);
        };
        m.writeRoute = async () => { proofs++; return ['reassert', 'proofRetry'].includes(failure) && proofs === 1 ? -1 : 41; };
        m.applyChainPolicy = m.applyAutoScheduleValues = m.restoreValidatedPool = () => {};
        const ok = await m.hotReloadConfig({ candidateSettings: { chainAdvanced: {} }, candidateNodes: [],
          candidateYaml: 'fixture', candidateRevision: m.selectionRevision, controllerPort: 22,
          mixedPort: 33, exitGroup: 'G', signature: 'new' });
        assert.equal(ok, failure === 'none');
        assert.equal(renamed, ok);
        assert.equal(m.configRevision, ok ? 1 : 0);
        assert.equal(m.snapshot.verifiedExitReady, !['stop', 'rollback', 'cancelRetry'].includes(failure));
        assert.equal(applied, ok || failure === 'stop' ? 1 : failure === 'rollback' ? 4 : failure === 'transient' ? 3 : 2);
        if (failure === 'proofRetry') assert.equal(proofs, 2);
        if (failure === 'rollback') assert.equal(m.state, ProxyRuntimeState.ERROR);
        if (failure === 'transient') assert.equal(m.state, ProxyRuntimeState.RUNNING);
        m.stopNetworkWatcher();
      }
    } finally { ProxyManagerImpl.sleep = sleep; Object.assign(io, oldIo); }
  });
  await test('same URL retry ignores old request objects, early errors, local content and non-GET replays', () => {
    const { HandoffNavigation } = require(path.join(root, 'web/HandoffNavigation.ets'));
    const nav = new HandoffNavigation();
    const u = 'https://example.invalid/a';
    const old = { getRequestMethod: () => 'GET' };
    const current = { getRequestMethod: () => 'GET' };
    nav.request(u, 1, old); nav.begin(u, 1); nav.clear(); nav.request(u, 2, current);
    assert.equal(nav.acceptsError(u, 2), false);
    nav.begin(u, 2);
    assert.equal(nav.acceptsError(u, 2, old), false);
    assert.equal(nav.acceptsError(u, 2, current), true);
    nav.present('resource://rawfile/web_error.html');
    assert.equal(nav.hasContent, false);
    nav.present(u);
    assert.equal(nav.acceptsError(u, 2, current), false);
    nav.clear(); nav.request(u, 3, { getRequestMethod: () => 'POST' });
    assert.equal(nav.canReplay(), false);
  });
  await test('busy lifecycle defers handoff verification and drains afterwards', async () => {
    const manager = await managerFixture();
    manager.busy = true;
    cellular();
    flush();
    await manager.networkEvaluationTail;
    assert.equal(manager.pendingAutomationEval, true);
    assert.equal(manager.snapshot.networkTransitionPending, true);
    manager.busy = false;
    manager.drainPendingLifecycleWork();
    await ticks();
    await manager.networkEvaluationTail;
    assert.equal(manager.snapshot.networkTransitionPending, false);
    manager.stopNetworkWatcher();
  });
  await test('manual tap supersedes auto-select and pool preparation, waits on route write, and reports handoff error', async () => {
    assert.equal(shouldWaitForSelectionIdle(true, false, false), true);
    assert.equal(shouldWaitForSelectionIdle(false, true, true), false);
    assert.equal(shouldCommitAutoSelection(false, 2, 2), true);
    assert.equal(shouldCommitAutoSelection(false, 2, 3), false);
    assert.equal(shouldCommitAutoSelection(true, 2, 3), true);

    const manager = await managerFixture();
    const sleep = ProxyManagerImpl.sleep;
    try {
      ProxyManagerImpl.sleep = async () => { manager.routeWriting = false; };
      manager.mode = ProxyMode.STANDARD;
      manager.snapshot.mode = ProxyMode.STANDARD;
      manager.snapshot.activeGroup = 'PROXY';
      manager.snapshot.activeNode = 'old-node';
      manager.autoSelecting = true;
      manager.replenishingPool = true;
      manager.routeWriting = true;
      manager.fetchGroupMembers = async () => ['old-node', 'node-b', 'node-c'];
      manager.probeDelay = async () => 85;
      manager.selectVerifiedRoute = async (g, n) => (g === 'PROXY' && n === 'node-b' ? 85 : -1);
      manager.persistStickyState = () => {};
      manager.schedulePendingLifecycleDrain = () => {};
      const revBefore = manager.manualSelectionRevision;
      const ok = await manager.selectNode('PROXY', 'node-b');
      assert.equal(ok, true);
      assert.equal(manager.manualSelectionRevision, revBefore + 1);
      assert.equal(manager.snapshot.activeNode, 'node-b');
      assert.equal(manager.snapshot.activeDelayMs, 85);
      assert.equal(shouldCommitAutoSelection(false, revBefore, manager.manualSelectionRevision), false);

      // Network transition in progress returns concrete Chinese error instead of silent false.
      manager.snapshot.networkTransitionPending = true;
      const blocked = await manager.selectNode('PROXY', 'node-c');
      assert.equal(blocked, false);
      assert.equal(manager.snapshot.lastError, '网络切换中，完成后可重试节点切换');
    } finally {
      ProxyManagerImpl.sleep = sleep;
      manager.stopNetworkWatcher();
    }
  });
  await test('manual node switch does not wait for a redundant RTT probe after fresh route proof', async () => {
    const manager = await managerFixture();
    manager.mode = ProxyMode.STANDARD;
    manager.snapshot.mode = ProxyMode.STANDARD;
    manager.snapshot.activeGroup = 'PROXY';
    manager.snapshot.activeNode = 'old-node';
    manager.snapshot.activeDelayMs = 110;
    manager.snapshot.verifiedExitReady = true;
    manager.fetchGroupMembers = async () => ['new-node'];
    let resolveProbe;
    let probeStarted = false;
    let proofs = 0;
    let proofArguments = [];
    manager.probeDelay = () => {
      probeStarted = true;
      return new Promise(resolve => { resolveProbe = resolve; });
    };
    manager.selectVerifiedRoute = async (...args) => { proofs++; proofArguments = args; return 180; };
    manager.persistStickyState = () => {};
    manager.schedulePendingLifecycleDrain = () => {};
    try {
      assert.equal(await manager.selectNode('PROXY', 'new-node'), true);
      assert.equal(proofs, 1, 'the selector change still requires fresh web-route proof');
      assert.equal(proofArguments[5], 4000, 'manual proof uses a bounded shared candidate budget');
      assert.equal(proofArguments[8] - proofArguments[7], 4000,
        'failed proof reserves a separate bounded rollback window');
      assert.equal(probeStarted, true, 'RTT measurement starts after route admission');
      assert.equal(manager.snapshot.activeNode, 'new-node');
      assert.equal(manager.snapshot.activeDelayMs, 0, 'unmeasured latency is not fabricated');
      resolveProbe(84);
      await ticks();
      assert.equal(manager.snapshot.activeDelayMs, 84, 'the background RTT fills the snapshot later');
    } finally {
      manager.stopNetworkWatcher();
    }
  });
  await test('proxy status projection never reports connected before verified exit and clears stale busy error', async () => {
    const uiModels = require(path.join(root, 'ui/proxy/ProxyUiModels.ets'));
    const base = {
      state: ProxyRuntimeState.RUNNING,
      mode: ProxyMode.CHAINED,
      activeNode: '',
      activeDelayMs: 0,
      verifiedExitReady: false,
      networkTransitionPending: false
    };
    assert.equal(uiModels.hasVerifiedProxyRoute(base), false);
    assert.equal(uiModels.isProxyStatusTransitional(base), true);
    assert.equal(uiModels.formatHubProxyStatusText(base, true), '链式 · 验证出口中');
    assert.equal(uiModels.resolveHeroProxyStateText(base), '验证中');

    const handoff = { ...base, activeNode: 'exit | sub | JP 01', activeDelayMs: 120, verifiedExitReady: true, networkTransitionPending: true };
    assert.equal(uiModels.hasVerifiedProxyRoute(handoff), false);
    assert.equal(uiModels.formatHubProxyStatusText(handoff, true), '链式 · 切网验证中');
    assert.equal(uiModels.resolveHeroProxyStateText(handoff), '切网中');

    const verified = { ...handoff, networkTransitionPending: false };
    assert.equal(uiModels.hasVerifiedProxyRoute(verified), true);
    assert.equal(uiModels.isProxyStatusTransitional(verified), false);
    assert.equal(uiModels.formatHubProxyStatusText(verified, true), '链式 · 120ms');
    assert.equal(uiModels.resolveHeroProxyStateText(verified), '运行中');

    const verifiedUnmeasured = { ...verified, activeDelayMs: 0 };
    assert.equal(uiModels.formatHubProxyStatusText(verifiedUnmeasured, true), '链式 · 已连接');
  });
  await test('automation card state carries manual-override suppression for the current network', () => {
    const { mapAutomationConfig } = require(path.join(root, 'app/ProxyAutomationMapper.ets'));
    const config = {
      enabled: true,
      respectManualOverrideUntilNetworkChanges: true,
      cellularAction: 'keep',
      defaultWifiAction: 'disable_proxy',
      ethernetAction: 'keep',
      offlineAction: 'disable_proxy',
      ssidRules: []
    };
    const suppressed = mapAutomationConfig(config, {
      matched: true,
      ruleLabel: 'Wi-Fi: Home',
      action: 'disable_proxy',
      suppressedByManualOverride: true,
      networkKey: 'wifi:Home'
    });
    assert.equal(suppressed.suppressedByManualOverride, true);
    assert.equal(suppressed.lastDecisionText, '手动操作优先，自动化在本网络暂停');
    const active = mapAutomationConfig(config, {
      matched: true,
      ruleLabel: 'Wi-Fi: Home',
      action: 'disable_proxy',
      suppressedByManualOverride: false,
      networkKey: 'wifi:Home'
    });
    assert.equal(active.suppressedByManualOverride, false);
    assert.equal(active.lastDecisionText, '匹配 Wi-Fi: Home → 关闭代理（直连）');
  });
  await test('auto-select favors lower latency, demotes frequently failing nodes, ignores offline probes, and recovers', async () => {
    const { StickyHealthController, PoolTier, STICKY_PROBE_OFFLINE } = require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
    let fakeSec = 1000;
    const ctrl = new StickyHealthController(() => fakeSec);
    ctrl.setTopology([
      { name: 'JP-Fast', frontName: 'JP-Fast', frontHost: 'h1', provider: 'p1', tier: PoolTier.NEAR },
      { name: 'JP-Slow', frontName: 'JP-Slow', frontHost: 'h2', provider: 'p2', tier: PoolTier.NEAR },
      { name: 'JP-Flaky', frontName: 'JP-Flaky', frontHost: 'h3', provider: 'p3', tier: PoolTier.NEAR }
    ], []);
    // 1. Frequently failing node gets heavily demoted.
    for (let i = 0; i < 4; i++) {
      fakeSec += 5;
      ctrl.recordProbe('JP-Flaky', -1);
      ctrl.recordProbe('JP-Fast', 95);
      ctrl.recordProbe('JP-Slow', 260);
    }
    const fastBefore = ctrl.computeStats('JP-Fast');
    const slowBefore = ctrl.computeStats('JP-Slow');
    const flakyBefore = ctrl.computeStats('JP-Flaky');
    assert.ok(fastBefore.score < slowBefore.score, 'lower latency should beat higher latency');
    assert.ok(slowBefore.score < flakyBefore.score, 'frequently failing node must be demoted behind clean slower node');

    // 2. Offline probes (-2) must not penalize healthy node.
    for (let i = 0; i < 5; i++) {
      fakeSec += 5;
      ctrl.recordProbe('JP-Fast', STICKY_PROBE_OFFLINE);
    }
    const fastAfterOffline = ctrl.computeStats('JP-Fast');
    assert.equal(fastAfterOffline.score, fastBefore.score);

    // 3. Race prefers clean low-latency node even if flaky node answers fast once.
    const delays = { 'JP-Fast': 100, 'JP-Slow': 260, 'JP-Flaky': 80 };
    const pick = await ctrl.selectInitialBestFast(async name => delays[name], 3, 3, 50, 1000, undefined, 3, 5000, 0);
    assert.equal(pick.selected, 'JP-Fast');

    // 4. Previously failing node recovers after sustained successes.
    for (let i = 0; i < 10; i++) {
      fakeSec += 60;
      ctrl.recordProbe('JP-Flaky', 70);
    }
    const flakyRecovered = ctrl.computeStats('JP-Flaky');
    assert.ok(flakyRecovered.score < flakyBefore.score, 'recovered node score should improve');
  });
  await test('dramatic latency drop fast-upgrades after 60s instead of the full proactive cooldown', async () => {
    const { StickyHealthController, PoolTier } = require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
    let fakeSec = 5000;
    const ctrl = new StickyHealthController(() => fakeSec);
    ctrl.setTopology([
      { name: 'JP-Slow', frontName: 'JP-Slow', frontHost: 'h1', provider: 'p1', tier: PoolTier.NEAR },
      { name: 'JP-Fast', frontName: 'JP-Fast', frontHost: 'h2', provider: 'p2', tier: PoolTier.NEAR }
    ], []);
    // 20 clean samples each: active ~270ms, candidate ~60ms → >=150ms and >=40% score advantage.
    for (let i = 0; i < 20; i++) {
      fakeSec += 5;
      ctrl.recordProbe('JP-Slow', 270);
      ctrl.recordProbe('JP-Fast', 60);
    }
    ctrl.observeActive('JP-Slow', PoolTier.NEAR);
    let probes = 0, switches = 0;
    const probeFn = async () => { probes++; return 60; };
    const switchFn = async () => { switches++; return true; };

    // 59s: still inside the accelerated gate → deferred, zero verification probes.
    fakeSec += 59;
    // Refresh both routes so this assertion isolates cooldown from sample freshness.
    ctrl.recordProbe('JP-Slow', 270);
    ctrl.recordProbe('JP-Fast', 60);
    const early = await ctrl.evaluateProactiveOrPromote(probeFn, switchFn);
    assert.equal(early.action, 'proactive-deferred');
    assert.equal(early.switched, false);
    assert.equal(probes, 0);
    assert.equal(switches, 0);

    // 61s: accelerated gate passed → multi-probe verification then seamless switch.
    fakeSec += 2;
    ctrl.recordProbe('JP-Slow', 270);
    ctrl.recordProbe('JP-Fast', 60);
    const late = await ctrl.evaluateProactiveOrPromote(probeFn, switchFn);
    assert.equal(late.action, 'proactive-switched');
    assert.equal(late.switched, true);
    assert.equal(late.switchedTo, 'JP-Fast');
    assert.equal(late.isEmergencyFailover, false);
    assert.equal(probes, 2, 'proven candidate needs the 2/3 verification probes');
    assert.equal(switches, 1);
    assert.equal(ctrl.getActiveNode(), 'JP-Fast');
  });
  await test('small latency advantage never fast-upgrades even after the cooldown', async () => {
    const { StickyHealthController, PoolTier } = require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
    let fakeSec = 6000;
    const ctrl = new StickyHealthController(() => fakeSec);
    ctrl.setTopology([
      { name: 'JP-Slow', frontName: 'JP-Slow', frontHost: 'h1', provider: 'p1', tier: PoolTier.NEAR },
      { name: 'JP-Fast', frontName: 'JP-Fast', frontHost: 'h2', provider: 'p2', tier: PoolTier.NEAR }
    ], []);
    // ~50ms score advantage is below the 80ms / 25% fast-upgrade gate.
    for (let i = 0; i < 20; i++) {
      fakeSec += 5;
      ctrl.recordProbe('JP-Slow', 270);
      ctrl.recordProbe('JP-Fast', 220);
    }
    ctrl.observeActive('JP-Slow', PoolTier.NEAR);
    fakeSec += 1000;
    let probes = 0, switches = 0;
    const decision = await ctrl.evaluateProactiveOrPromote(async () => { probes++; return 220; },
      async () => { switches++; return true; });
    assert.equal(decision.action, 'no-candidate');
    assert.equal(decision.switched, false);
    assert.equal(probes, 0);
    assert.equal(switches, 0);
    assert.equal(ctrl.getActiveNode(), 'JP-Slow');
  });
  await test('fixed mode never switches even for a dramatic latency drop', async () => {
    const { StickyHealthController, PoolTier, DEFAULT_MOBILE_STICKY_POLICY } = require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
    let fakeSec = 7000;
    // Keep proactiveEnabled true: ONLY the autoSwitchEnabled strict guard may
    // suppress the switch.
    const fixedPolicy = Object.assign({}, DEFAULT_MOBILE_STICKY_POLICY,
      { autoSwitchEnabled: false, proactiveEnabled: true });
    const ctrl = new StickyHealthController(() => fakeSec, fixedPolicy);
    ctrl.setTopology([
      { name: 'JP-Slow', frontName: 'JP-Slow', frontHost: 'h1', provider: 'p1', tier: PoolTier.NEAR },
      { name: 'JP-Fast', frontName: 'JP-Fast', frontHost: 'h2', provider: 'p2', tier: PoolTier.NEAR }
    ], []);
    for (let i = 0; i < 20; i++) {
      fakeSec += 5;
      ctrl.recordProbe('JP-Slow', 270);
      ctrl.recordProbe('JP-Fast', 60);
    }
    ctrl.observeActive('JP-Slow', PoolTier.NEAR);
    fakeSec += 1000;
    let probes = 0, switches = 0;
    const switchFn = async () => { switches++; return true; };
    const decision = await ctrl.evaluateProactiveOrPromote(async () => { probes++; return 60; }, switchFn);
    assert.equal(decision.action, 'skipped');
    assert.equal(decision.switched, false);
    assert.equal(probes, 0);
    assert.equal(switches, 0);
    // Emergency failover is suppressed in fixed mode too.
    for (let round = 0; round < 4; round++) {
      fakeSec += 10;
      await ctrl.tickActiveHealth(async () => -1, switchFn);
    }
    assert.equal(switches, 0, 'fixed mode must never call the switch callback');
    assert.equal(ctrl.getActiveNode(), 'JP-Slow');
  });
  await test('HTTP 405 unsupported PUT /configs preserves live proxy without error overlay and caches fast-skip', async () => {
    const { fileIo: io } = require('@kit.CoreFileKit');
    const oldIo = { ...io };
    const oldBegin = WebEgressGate.beginHandoff;
    let handoffs = 0;
    WebEgressGate.beginHandoff = () => { handoffs++; return oldBegin.call(WebEgressGate); };
    Object.assign(io, { openSync: () => ({ fd: 1 }), closeSync() {}, writeSync() {}, unlinkSync() {}, renameSync() {},
    open: async () => ({ fd: 1 }), close: async () => {}, write: async () => {}, unlink: async () => {}, rename: async () => {} });
    try {
      const m = await managerFixture();
      m.filesDir = '/fixture';
      m.snapshot.activeGroup = 'G'; m.snapshot.activeNode = 'A';
      m.snapshot.controllerPort = 22; m.snapshot.mixedPort = 33;
      let controlCalls = 0, proofs = 0;
      m.control = async (reqPath) => {
        controlCalls++;
        assert.ok(reqPath.startsWith('/configs'));
        return { ok: false, body: '405 method not allowed', error: 'controller request failed (405)', statusCode: 405 };
      };
      m.writeRoute = async () => { proofs++; return 55; };
      const cfg = () => ({
        candidateSettings: { chainAdvanced: {} }, candidateNodes: [],
        candidateYaml: 'fixture', candidateRevision: m.selectionRevision,
        controllerPort: 22, mixedPort: 33, exitGroup: 'G', signature: 'new'
      });
      // A preflight 405 proves PUT /configs is unavailable before any route cut.
      const ok1 = await m.hotReloadConfig(cfg(), true);
      assert.equal(ok1, false);
      assert.equal(controlCalls, 1, 'capability rejection requires exactly one probe');
      assert.equal(proofs, 0, 'a pre-handoff rejection does not need to re-prove the unchanged exit');
      assert.equal(m.state, ProxyRuntimeState.RUNNING);
      assert.equal(m.snapshot.verifiedExitReady, true);
      assert.equal(m.snapshot.lastError, '');
      assert.equal(m.hotReloadSupported, false);
      assert.equal(m.lastHotReloadRejectReason, 'unsupported405');
      assert.equal(handoffs, 0, 'HTTP 405 must cause zero beginHandoff calls');

      // Subsequent refill skips before another controller call or route cut.
      const ok2 = await m.hotReloadConfig(cfg(), true);
      assert.equal(ok2, false);
      assert.equal(controlCalls, 1, 'subsequent call must skip controller entirely');
      assert.equal(handoffs, 0, 'subsequent call must not pause WebEgressGate');
      assert.equal(m.state, ProxyRuntimeState.RUNNING);
      m.stopNetworkWatcher();
    } finally {
      WebEgressGate.beginHandoff = oldBegin;
      Object.assign(io, oldIo);
    }
  });
  console.log('Network handoff: ' + count + ' behavior tests passed.');
})().catch(error => { console.error(error); process.exitCode = 1; }).finally(() => {
  NetworkWatcher.stop();
  global.setTimeout = originalTimeout;
  global.clearTimeout = originalClear;
  Module._load = originalLoad;
});
