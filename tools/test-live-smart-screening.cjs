'use strict';
const assert = require('node:assert/strict');
const path = require('node:path');
const fs = require('node:fs');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const fixtureText = fs.readFileSync(harnessFile, 'utf8');
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(fixtureText.slice(0, fixtureText.indexOf('(async () => {')) +
  '\nmodule.exports = { root, log, timers, ProxyManagerImpl, ticks };', harnessFile);
const { root, log, timers, ProxyManagerImpl, ticks } = harness.exports;
const load = f => require(path.join(root, f + '.ets'));
const { formatLandingChainName } = load('proxy/chain/ChainModel');
const { defaultFilterConfig, applyStaticFilters } = load('proxy/filter/FilterEngine');
const { ProxyMode, ProxyRuntimeState, ScreeningPhase } = load('contracts/ProxyContracts');
const { ScreeningPipeline, CancellationToken, DEFAULT_CONCURRENCY } = load('proxy/filter/ScreeningPipeline');
const read = f => fs.readFileSync(path.join(root, f + '.ets'), 'utf8');
const source = ts.createSourceFile('coordinator.ts', read('app/AppCoordinator'), ts.ScriptTarget.Latest, true);
const helpers = ts.createSourceFile('helpers.ts', read('app/CoordinatorHelpers'), ts.ScriptTarget.Latest, true);
const cls = source.statements.find(s => s.name?.text === 'AppCoordinator');
const methods = ['clearScreeningPublishTimer', 'updateScreeningProgress', 'setScreeningError', 'startSmartScreening', 'clearScreeningReport', 'cancelScreeningProbes', 'collectPreviouslyVettedNodes', 'buildChainedScreeningInputs',
  'applyScreeningResult', 'cancelSmartScreening', 'onPageHide', 'syncBackgroundKeeper', 'updateFilterConfigDraft', 'updateFilterToggle', 'saveFilterConfig'];
const body = methods.map(n => cls.members.find(s => s.name?.text === n).getText(source)).join('\n');
const pure = ['copyProxyNode', 'mapPurityNamesToPlain'].map(n =>
  helpers.statements.find(s => s.name?.text === n).getText(helpers).replace('export ', '')).join('\n');
const { buildNodeLookupIndexes, resolveFrontNodeForCandidate } = load('proxy/core/ProxyManager');
const deps = { SCREENING_PUBLISH_INTERVAL_MS:180, buildNodeLookupIndexes, resolveFrontNodeForCandidate, ProxyMode, ProxyRuntimeState, ScreeningPhase,
  ScreeningPipeline, CancellationToken, DEFAULT_CONCURRENCY, PROBE_OFFLINE: -2, SCREENING_SLOTS: 5,
  PRIMARY_PROBE_URL: 'https://probe.example.test', DIRECT_PREWARM_TRANSITION_DELAY_MS: 800,
  buildIdleScreeningProgress: () => ({ phase: 'idle', total: 0 }), applyStaticFilters };
const Coordinator = Function(...Object.keys(deps), ts.transpileModule(pure + '\nclass C {\n' + body + '\n} return C;', {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText)(...Object.values(deps));
const node = name => ({ name, type: 'ss', server: name + '.example.test', airport: 'test', port: 443, lines: [],
  regionCode: '', regionLabel: '', regionTier: 'normal', delayMs: -1, alive: false });
const route = name => formatLandingChainName('test', name);
const pause = () => { let resolve; const promise = new Promise(r => { resolve = r; }); return { resolve, promise }; };
function fixture(chained = true) {
  const c = new Coordinator();
  const m = new ProxyManagerImpl(log);
  m.isAutoSelecting = () => false;
  const raw = ['Japan Tokyo', 'United States California'].map(node);
  const probes = [], writes = [], notices = [], messages = [];
  m.getLoadedNodes = () => raw;
  m.state = m.snapshot.state = ProxyRuntimeState.IDLE;
  m.snapshot.activeSubscriptionId = 'test';
  m.mode = m.snapshot.mode = ProxyMode.DIRECT;
  m.standbyProbeActive = true;
  m.standbyProbeMode = chained ? ProxyMode.CHAINED : ProxyMode.STANDARD;
  m.fetchGroupMembers = async () => raw.map(n => route(n.name));
  m.poolTasksStopped = false;
  m.scheduleValidatedPoolSave = m.persistStickyState = () => {};
  m.probeDelay = async (name, url, ms, cache) => {
    assert.equal(cache, false);
    probes.push(name);
    return name.includes('Japan') ? 101 : 105;
  };
  m.selectNode = async (group, name) => { writes.push(name); return true; };
  Object.assign(c, { screeningPublishTimerId:-1, snapshot:{}, proxyManager: m, proxySnapshot: m.snapshot, disposed: false, filterSaving: false,
    screeningActive: false, screeningProbeCancels: new Set(), pageVisible: true, autoSelecting: false, batchTesting: false,
    nodes: raw, filterDraft: defaultFilterConfig(), applyingScreeningResult: false,
    cloneFilterConfig: structuredClone, clampMinAliveThreshold: x => x ?? 10, cancelDirectPrewarm() {},
    scheduleDirectPrewarm() {}, publish() {}, refreshProxyData() {}, ensureProbeAdmission: async () => true,
    publishScreeningNotification(n) { notices.push(n); }, toast(s) { messages.push(s); }
  });
  return { c, m, raw, probes, writes, notices, messages };
}
(async () => {
  // Background scan entry points are pairwise exclusive, including a scan
  // cancelled while its in-flight Promise batch is still settling.
  for (const blocked of ['autoSelecting', 'batchTesting', 'screeningActive']) {
    const f = fixture();
    f.c[blocked] = true;
    await f.c.startSmartScreening();
    assert.equal(f.probes.length, 0, blocked + ' must block screening admission');
  }
  {
    const f = fixture();
    f.m.isAutoSelecting = () => true;
    await f.c.startSmartScreening();
    assert.equal(f.probes.length, 0, 'ProxyManager auto-select must block screening admission');
  }
  for (const chained of [true, false]) {
    const f = fixture(chained);
    const { c, m, raw, probes, notices, writes } = f;
    const fresh = structuredClone(raw);
    await c.startSmartScreening();
    assert.equal(c.filterError, '');
    assert.deepEqual(probes, raw.map(n => chained ? route(n.name) : n.name));
    assert.deepEqual(raw, fresh, 'input subscription rows stay pristine');
    assert.equal(c.screeningTopNodes.length, 2);
    assert.ok(c.screeningTopNodes[0].name.includes('United States'), 'US preference wins a close comparison');
    assert.equal(c.purityEntries[0].nodeName, raw[1].name);
    assert.equal(m.getLiveAliveNodeCount(), 2);
    assert.deepEqual(notices, [2]);
    await c.applyScreeningResult('not-an-offered-route');
    assert.deepEqual(writes, []);
    await c.applyScreeningResult();
    assert.deepEqual(writes, [raw[1].name], 'idle choice becomes a plain pending preference');
    const preferred = defaultFilterConfig();
    preferred.preferredRegions = ['JP', 'SG', 'US'];
    await c.startSmartScreening(preferred);
    assert.ok(c.screeningTopNodes[0].name.includes('Japan'));
    m.networkHandoffEpoch++;
    await c.applyScreeningResult();
    assert.equal(writes.length, 1);
    assert.equal(c.screeningTopNodes.length, 0);
    preferred.nativeOnly = true;
    await c.startSmartScreening(preferred);
    assert.deepEqual(c.screeningTopNodes, []);
    assert.equal(c.hasPendingScreeningResult, false);
  }
  for (const interrupt of ['network', 'subscription', 'manual', 'stop', 'dispose']) {
    const { m, c, notices } = fixture();
    const gate = pause();
    let ownedPending = null;
    let ownedCancels = 0;
    m.probeDelay = async (name, url, timeoutMs, cache, pending) => {
      ownedPending = pending;
      const cancel = () => { ownedCancels++; gate.resolve(40); };
      if (pending) { pending.add(cancel); }
      return gate.promise.finally(() => { if (pending) { pending.delete(cancel); } });
    };
    const run = c.startSmartScreening();
    await ticks();
    assert.equal(c.screeningActive, true);
    if (interrupt === 'network') m.networkHandoffEpoch++;
    if (interrupt === 'subscription') m.snapshot.activeSubscriptionId = 'replacement';
    if (interrupt === 'manual') m.manualSelectionRevision++;
    if (interrupt === 'stop') c.cancelSmartScreening();
    if (interrupt === 'dispose') c.disposed = true;
    gate.resolve(40);
    await run;
    assert.deepEqual(notices, [], interrupt);
    assert.equal(m.measuredDelays.size, 0, interrupt);
    assert.equal(c.screeningTopNodes.length, 0, interrupt);
    if (interrupt === 'stop') {
      assert.equal(ownedCancels, 2, 'cancel invokes each screening-owned in-flight probe callback');
      assert.equal(ownedPending.size, 0, 'probe ownership is released after settlement');
    }
  }
  const empty = fixture(false);
  empty.c.nodes = [{ ...empty.raw[0], delayMs: 50, alive: true }];
  empty.m.recordMeasuredDelay(empty.raw[0].name, 50);
  empty.m.probeDelay = async () => -1;
  await empty.c.startSmartScreening();
  assert.equal(empty.c.screeningReport.preservedPrevious, true);
  assert.equal(empty.m.measuredDelays.get(empty.raw[0].name), 50);
  assert.deepEqual(empty.writes, []);
  const boot = fixture();
  const admission = pause();
  boot.c.ensureProbeAdmission = () => admission.promise;
  const pending = boot.c.startSmartScreening();
  assert.equal(boot.c.screeningActive, true);
  boot.c.cancelSmartScreening();
  assert.equal(boot.c.screeningActive, true, 'cancel keeps ownership until admission settles');
  admission.resolve(true);
  await pending;
  assert.equal(boot.c.screeningActive, false);
  assert.equal(boot.probes.length, 0);

  const settling = fixture();
  const inFlight = pause();
  let cancelCalled = false;
  settling.m.probeDelay = async (name, url, timeoutMs, cache, pending) => {
    const cancel = () => { cancelCalled = true; };
    pending.add(cancel);
    return inFlight.promise.finally(() => { pending.delete(cancel); });
  };
  const firstScreen = settling.c.startSmartScreening();
  await ticks();
  const ownedSet = settling.c.screeningProbeCancels;
  const ownedCount = ownedSet.size;
  assert.ok(ownedCount > 0);
  settling.c.cancelSmartScreening();
  assert.equal(cancelCalled, true);
  assert.equal(settling.c.screeningActive, true, 'cancel retains scan ownership until in-flight work settles');
  assert.equal(ownedSet.size, ownedCount, 'cancel retains probe ownership until Promise finally');
  await settling.c.startSmartScreening();
  assert.equal(ownedSet, settling.c.screeningProbeCancels, 'a second scan cannot replace in-flight ownership');
  assert.equal(settling.probes.length, 0);
  assert.equal(timers.size, 0, 'cancelled screening does not schedule direct prewarm');
  inFlight.resolve(120);
  await firstScreen;
  assert.equal(settling.c.screeningActive, false);
  assert.equal(ownedSet.size, 0);
  assert.equal(timers.size, 0, 'settling cancelled screening does not schedule direct prewarm');

  const hidden = fixture();
  hidden.c.pageVisible = false;
  await hidden.c.startSmartScreening();
  assert.equal(hidden.probes.length, 0, 'hidden page cannot start screening probes');

  const pageHide = fixture();
  const hiddenBatch = pause();
  let pageHideCancel = false;
  pageHide.m.probeDelay = async (name, url, timeoutMs, cache, pending) => {
    const cancel = () => { pageHideCancel = true; };
    pending.add(cancel);
    return hiddenBatch.promise.finally(() => { pending.delete(cancel); });
  };
  Object.assign(pageHide.c, { context: null, clearUpdateCheckTimer() {}, clearBfCacheRelax() {}, clearIdlePrefetch() {},
    cancelDirectPrewarm() {}, stopTrafficRefresh() {} });
  pageHide.m.setAppForeground = () => {};
  const hiddenScreen = pageHide.c.startSmartScreening();
  await ticks();
  pageHide.c.onPageHide();
  assert.equal(pageHide.c.pageVisible, false);
  assert.equal(pageHideCancel, true, 'onPageHide cancels in-flight screening-owned probes');
  assert.equal(pageHide.c.screeningActive, true, 'hidden page retains scan ownership until Promise settlement');
  hiddenBatch.resolve(140);
  await hiddenScreen;
  assert.equal(pageHide.c.screeningReport, null, 'hidden page cannot commit a screening report');
  assert.equal(timers.size, 0, 'hidden page cannot schedule direct prewarm on settlement');

  const coordinatorSource = read('app/AppCoordinator');
  assert.match(coordinatorSource, /async runSmartAutoSelect\(\): Promise<void> \{\s*if \(this\.disposed \|\| this\.pageVisible === false \|\| this\.screeningActive \|\| this\.batchTesting/);
  assert.match(coordinatorSource, /async batchPingVisibleNodes\(\): Promise<void> \{[\s\S]*?if \(this\.autoSelecting \|\| this\.screeningActive/);
  assert.match(coordinatorSource, /async startSmartScreening\(overrideConfig\?: NodeFilterConfig\): Promise<void> \{\s*if \(this\.disposed \|\| this\.pageVisible === false \|\| this\.screeningActive \|\| this\.autoSelecting \|\| this\.batchTesting/);
  const live = fixture();
  live.m.snapshot.mode = ProxyMode.CHAINED;
  live.m.snapshot.state = ProxyRuntimeState.RUNNING;
  const strict = defaultFilterConfig();
  strict.nativeOnly = true;
  await live.c.saveFilterConfig(strict);
  assert.match(live.c.filterError, /已保留原设置/);
  assert.equal(live.c.filterSaving, false);
  const far = fixture(false);
  far.m.probeDelay = async name => name.includes('Japan') ? 50 : 130;
  await far.c.startSmartScreening();
  assert.match(far.c.screeningTopNodes[0].name, /Japan/);
  assert.equal(timers.size, 0);
  assert.match(coordinatorSource, /const owns = \(\): boolean => !this\.disposed && this\.pageVisible !== false/);
  console.log('PASS scan mutual exclusion, scoped probes, in-flight cancellation convergence, hidden guard, effective standby routing and screening results');
})().catch(error => { console.error(error); process.exitCode = 1; });
