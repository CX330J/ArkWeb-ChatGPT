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
const methods = ['clearScreeningPublishTimer', 'updateScreeningProgress', 'setScreeningError', 'startSmartScreening', 'clearScreeningReport', 'collectPreviouslyVettedNodes', 'buildChainedScreeningInputs',
  'applyScreeningResult', 'cancelSmartScreening', 'updateFilterConfigDraft', 'updateFilterToggle', 'saveFilterConfig'];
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
    screeningActive: false, nodes: raw, filterDraft: defaultFilterConfig(), applyingScreeningResult: false,
    cloneFilterConfig: structuredClone, clampMinAliveThreshold: x => x ?? 10, cancelDirectPrewarm() {},
    scheduleDirectPrewarm() {}, publish() {}, refreshProxyData() {}, ensureProbeAdmission: async () => true,
    publishScreeningNotification(n) { notices.push(n); }, toast(s) { messages.push(s); }
  });
  return { c, m, raw, probes, writes, notices, messages };
}
(async () => {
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
    m.probeDelay = async () => gate.promise;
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
  assert.equal(boot.c.screeningActive, false);
  admission.resolve(true);
  await pending;
  assert.equal(boot.probes.length, 0);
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
  console.log('PASS scoped screening, effective standby routing, preferences, no-match retention and cancellation');
})().catch(error => { console.error(error); process.exitCode = 1; });
