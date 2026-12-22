// Execute production save/runtime methods with isolated persistence and timers.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const Module = require('node:module');
const ts = require('D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const text = fs.readFileSync(harnessFile, 'utf8');
const boundary = text.indexOf('(async () => {');
assert.ok(boundary > 0);
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(text.slice(0, boundary) +
  '\nmodule.exports = { ProxyManagerImpl, ProxyMode, ProxyRuntimeState, timers, egressState: () => [nativeBlocks, applied, lastNativeRoute] };', harnessFile);
const { ProxyManagerImpl, ProxyMode, ProxyRuntimeState, timers } = harness.exports;
const { normalizePoolTargetCount } = require(path.join(root, 'proxy/core/PoolTargetPolicy.ets'));
const file = ['AppCoordinator.ets', 'GeminiCoordinator.ets']
  .map(name => path.join(root, 'app', name)).find(name => fs.existsSync(name));
const source = fs.readFileSync(file, 'utf8');
const ast = ts.createSourceFile(file, source, ts.ScriptTarget.Latest, true);
const declaration = ast.statements.find(node => ts.isClassDeclaration(node) &&
  /Coordinator$/.test(node.name?.text || ''));
const methods = ['clampMinAliveThreshold', 'syncSilentScreenPolicy', 'setMinAliveThreshold',
  'shouldStartDirectPrewarm', 'runDirectStandbyPrewarm', 'scheduleDirectPrewarm', 'cancelDirectPrewarm',
  'setAutoSilentScreenEnabled'].map(name => {
  const method = declaration.members.find(member => member.name?.getText(ast) === name);
  assert.ok(method, name);
  return method.getText(ast);
});
const jobs = new Map();
let ticks = 1;
const sandbox = {
  module: { exports: {} }, normalizePoolTargetCount, ProxyRuntimeState,
  ...require(path.join(root, 'proxy/core/ProxyManager.ets')),
  setTimeout: (fn, ms) => { const id = ticks++; jobs.set(id, {fn, ms}); return id; },
  clearTimeout: id => jobs.delete(id),
  FILTER_CONFIG_JSON: 'fixture.filter', TAG: 'fixture',
  CoreServices: { prefs: {}, logger: { warn() {}, info() {} } }
};
vm.runInNewContext(ts.transpileModule('class Harness {' + methods.join('\n') +
  '} module.exports = Harness;', {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText, sandbox);
const Coordinator = sandbox.module.exports;
const log = { info() {}, debug() {}, warn() {}, error() {} };
let passed = 0;

function fixture() {
  const value = new Coordinator();
  const writes = [], runtime = [], messages = [];
  Object.assign(value, {
    disposed: false, filterSaving: false, filterError: '',
    filterConfig: { minAliveThreshold: 10, autoSilentScreen: true, nativeOnly: false },
    filterDraft: { minAliveThreshold: 10, autoSilentScreen: true, nativeOnly: true },
    cloneFilterConfig: config => JSON.parse(JSON.stringify(config)),
    publish() {}, toast: message => messages.push(message),
    proxyManager: {
      setAutoSelectScoreWeights() {},
      setAutoSilentScreenEnabled: (enabled, count) => runtime.push([enabled, count])
    }
  });
  sandbox.CoreServices.prefs = {
    putStringDurable: async (key, json) => writes.push([key, JSON.parse(json)]),
    putString: async () => { throw Error('Durable storage must be preferred'); }
  };
  return { value, writes, runtime, messages };
}
async function test(name, body) {
  await body();
  passed++;
  console.log('PASS ' + name);
}
(async () => {
  await test('shared target bounds accept 5, 9, 15 and clamp invalid numeric ranges', () => {
    for (const value of [5, 9, 15, 60]) assert.equal(normalizePoolTargetCount(value), value);
    assert.equal(normalizePoolTargetCount(0), 1);
    assert.equal(normalizePoolTargetCount(500), 60);
    assert.equal(normalizePoolTargetCount(9.8), 9);
    assert.equal(normalizePoolTargetCount(NaN), 10);
    assert.equal(normalizePoolTargetCount(undefined), 10);
  });
  await test('save persists only the selected target and preserves unrelated unsaved preferences', async () => {
    const f = fixture();
    await f.value.setMinAliveThreshold(9);
    assert.equal(f.writes.length, 1);
    assert.equal(f.writes[0][1].minAliveThreshold, 9);
    assert.equal(f.writes[0][1].nativeOnly, false);
    assert.equal(f.value.filterDraft.minAliveThreshold, 9);
    assert.equal(f.value.filterDraft.nativeOnly, true);
    assert.deepEqual(f.runtime, [[true, 9]]);
    assert.equal(f.value.filterSaving, false);
    assert.equal(f.value.filterError, '');
  });
  await test('durable persistence completes before changing the live target', async () => {
    const f = fixture();
    let finish;
    sandbox.CoreServices.prefs.putStringDurable = () => new Promise(ok => { finish = ok; });
    const saving = f.value.setMinAliveThreshold(15);
    assert.equal(f.value.filterSaving, true);
    assert.equal(f.value.filterConfig.minAliveThreshold, 10);
    assert.equal(f.runtime.length, 0);
    finish();
    await saving;
    assert.deepEqual(f.runtime, [[true, 15]]);
  });
  await test('failed persistence retains the old target and reports the failure', async () => {
    const f = fixture();
    sandbox.CoreServices.prefs.putStringDurable = async () => { throw Error('synthetic storage failure'); };
    await f.value.setMinAliveThreshold(5);
    assert.equal(f.value.filterConfig.minAliveThreshold, 10);
    assert.equal(f.value.filterDraft.minAliveThreshold, 10);
    assert.equal(f.runtime.length, 0);
    assert.ok(f.value.filterError.includes('保存失败'));
    assert.equal(f.value.filterSaving, false);
  });
  await test('saving the count preserves an explicitly disabled auto-screen policy', async () => {
    const f = fixture();
    f.value.filterConfig.autoSilentScreen = false;
    f.value.filterDraft.autoSilentScreen = false;
    await f.value.setMinAliveThreshold(15);
    assert.deepEqual(f.runtime, [[false, 15]]);
  });
  await test('busy or disposed coordinators cannot start duplicate writes', async () => {
    const f = fixture();
    f.value.filterSaving = true;
    await f.value.setMinAliveThreshold(5);
    f.value.filterSaving = false;
    f.value.disposed = true;
    await f.value.setMinAliveThreshold(9);
    assert.equal(f.writes.length, 0);
  });
  await test('higher live target updates policy without a warm-up sweep or kernel restart', () => {
    timers.clear();
    const manager = new ProxyManagerImpl(log);
    manager.state = ProxyRuntimeState.RUNNING;
    manager.mode = ProxyMode.CHAINED;
    manager.getLiveAliveNodeCount = () => 10;
    manager.setAutoSilentScreenEnabled(true, 15);
    assert.equal(manager.autoSilentScreenMinAlive, 15);
    // P0: full-pool probing is user-initiated; raising the target no longer
    // arms the post-boot silent warm-up timer.
    assert.equal(manager.postBootWarmupTimerId, -1);
    assert.equal(timers.size, 0);
    assert.equal(manager.state, ProxyRuntimeState.RUNNING);
    manager.setAutoSilentScreenEnabled(true, 5);
    assert.equal(timers.size, 0);
    assert.equal(manager.autoSilentScreenMinAlive, 5);
    assert.equal(manager.state, ProxyRuntimeState.RUNNING);
  });
  await test('unchanged healthy target adds no new startup screening', () => {
    timers.clear();
    const manager = new ProxyManagerImpl(log);
    manager.state = ProxyRuntimeState.RUNNING;
    manager.mode = ProxyMode.CHAINED;
    manager.getLiveAliveNodeCount = () => 10;
    manager.setAutoSilentScreenEnabled(true, 10);
    assert.equal(timers.size, 0);
  });
  await test('direct mode follows the saved target and rechecks demand between batches', async () => {
    for (const goal of [1, 5, 9, 15, 27, 60]) {
      const { value } = fixture();
      let alive = 0;
      const counts = [];
      Object.assign(value, { initialized:true, pageVisible:true, directPrewarmRunning:false,
        directPrewarmGeneration:0, directPrewarmTimerId:-1, proxySnapshot:{state:ProxyRuntimeState.IDLE},
        pauseProxyTransition: async () => {}, refreshProxyData() {} });
      Object.assign(value.proxyManager, {
        getLoadedNodes: () => Array(100), getLiveAliveNodeCount: () => alive,
        ensureStandbyProbeKernelReady: async () => true,
        runDirectPrewarmBatch: async target => {
          counts.push(target);
          const add = Math.min(6, target - alive);
          alive += add;
          return add;
        }
      });
      await value.setMinAliveThreshold(goal);
      assert.ok(jobs.has(value.directPrewarmTimerId), 'saving in IDLE must wake the probe kernel');
      const pending = jobs.get(value.directPrewarmTimerId);
      jobs.clear();
      pending.fn();
      await new Promise(resolve => setImmediate(resolve));
      assert.equal(alive, goal);
      assert.equal(counts.length, Math.ceil(goal / 6));
      assert.ok(counts.every(n => n === goal));
      await value.setMinAliveThreshold(1);
      assert.equal(jobs.size, 0, 'no extra direct timer when enough nodes exist');
      assert.equal(alive, goal, 'lowering the target does not discard working routes');
    }
  });
  await test('reducing demand while a batch is running suppresses all subsequent batches', async () => {
    const {value} = fixture();
    let calls = 0, alive = 0;
    Object.assign(value, {initialized:true, pageVisible:true, directPrewarmTimerId:-1, directPrewarmGeneration:1,
      proxySnapshot:{state:ProxyRuntimeState.IDLE}, refreshProxyData() {}, pauseProxyTransition: async () => {}});
    Object.assign(value.proxyManager, {getLoadedNodes:()=>Array(40),getLiveAliveNodeCount:()=>alive,
      ensureStandbyProbeKernelReady:async()=>true,runDirectPrewarmBatch:async n=>{
        calls++; assert.equal(n,10); alive = 6;
        await value.setMinAliveThreshold(5);
        return 6;
      }});
    await value.runDirectStandbyPrewarm(1);
    assert.equal(calls, 1); assert.equal(jobs.size, 0);
  });
  await test('auto refill toggle does not change live policy before durable storage succeeds', async () => {
    const {value,runtime}=fixture();
    sandbox.CoreServices.prefs.putStringDurable=async()=>{throw Error('storage');};
    await value.setAutoSilentScreenEnabled(false);
    assert.equal(value.filterConfig.autoSilentScreen,true);
    assert.equal(value.filterDraft.autoSilentScreen,true);
    assert.equal(runtime.length,0);
    assert.match(value.filterError,/未保存/);
  });
  await test('real manager excludes the active route and caps probes by deficit and foreground', async () => {
    for (const [target, foreground, expected] of [[1,true,1],[3,true,3],[30,true,6],[30,false,1]]) {
      const m = new ProxyManagerImpl(log);
      m.state = ProxyRuntimeState.RUNNING; m.mode = ProxyMode.STANDARD;
      m.snapshot.activeNode = 'first'; m.appForeground = foreground;
      m.getLiveAliveNodeCount = () => 0;
      m.standardProbePool = () => ['first',...Array.from({length:30},(_,i)=>'route-'+i)];
      m.getMeasuredDelays = () => new Map();
      m.probeSilentCandidates = async names => { assert.ok(!names.includes('first'));return names.length; };
      assert.equal(await m.silentScreenStandardPass(m.lifecycleGeneration,target),expected);
    }
  });
  await test('expired live chain membership never paints an empty pool over cached real samples', () => {
    const file = path.join(root, 'ui/proxy/NodeExplorerView.ets');
    const code = fs.readFileSync(file,'utf8');
    const fn = code.match(/export function nodePoolSummary\([^]*?\n}/)[0].replace('export ', '');
    const summary = new Function(ts.transpileModule(fn+'\nreturn nodePoolSummary;', {
      compilerOptions: {target:ts.ScriptTarget.ES2021}
    }).outputText)();
    const rows=[{name:'a',delayMs:160},{name:'b',delayMs:0},{name:'c',delayMs:50},{name:'d',delayMs:NaN}];
    assert.equal(summary(rows,['a','a','b'],true),'池内 2 · 可用 1');
    assert.equal(summary(rows,[],true),'已测可用 2');
    assert.equal(summary(rows,[],false),'已测可用 2');
    assert.equal(summary([],[],true),'暂无可用测速结果');
    assert.doesNotMatch(code, /'池内 ' \+ this\.chainedEligibleNames\.length/);
  });

  function makeStandby() {
    const { ProxySettingsStore } = require(path.join(root, 'proxy/core/ProxySettings.ets'));
    const { buildChainedPool } = require(path.join(root, 'proxy/chain/ChainBuilder.ets'));
    const m = new ProxyManagerImpl(log);
    m.settings = new ProxySettingsStore({}, log);
    const chain = m.settings.getCached().chainAdvanced;
    Object.assign(chain, { enabled: true, fallbackPoolSize: 3 });
    Object.assign(chain.landing, { enabled: true, protocol: 'http', server: 'landing.example.test', port: 443 });
    const raw = ['Tokyo A', 'Tokyo B', 'Tokyo C', 'Tokyo D'].map((name, i) => ({
      name, airport: 'fixture', type: 'trojan', server: 'relay' + i + '.example.test', port: 443,
      regionCode: 'JP', regionLabel: '', regionTier: 'normal', delayMs: -1, alive: false,
      lines: ['- name: ' + name, '  type: trojan', '  server: relay' + i + '.example.test', '  port: 443', '  password: fixture-only']
    }));
    m.state = m.snapshot.state = ProxyRuntimeState.IDLE;
    m.mode = m.snapshot.mode = ProxyMode.DIRECT;
    m.standbyProbeActive = true;
    m.standbyProbeMode = ProxyMode.CHAINED;
    m.autoSilentScreenMinAlive = 3;
    m.getLoadedNodes = () => raw;
    m.getCurrentNetwork = () => ({networkKey: 'wifi:fixture'});
    m.isNetworkOffline = () => false;
    m.scheduleValidatedPoolSave = m.publish = m.schedulePendingLifecycleDrain = () => {};
    const build = () => buildChainedPool(raw, chain, '', m.getMeasuredDelays(), new Set(), '').fallbackMembers;
    const initial = build();
    assert.equal(initial.length, 3);
    m.liveChainMembers = initial.slice();
    m.fetchGroupMembersDetailed = async () => ({ok:true, members: m.liveChainMembers.slice()});
    m.fetchGroupMembers = async () => m.liveChainMembers.slice();
    const f = {m, chain, raw, initial, probes: [], boots: 0, stops: 0, same: false};
    m.stopStandbyProbeKernel = () => {
      assert.equal(m.state, ProxyRuntimeState.IDLE);
      assert.equal(m.standbyProbeActive, true);
      f.stops++; m.standbyProbeGeneration++;
      m.standbyProbeActive = false; m.standbyProbeMode = ProxyMode.DIRECT;
      m.liveChainMembers = [];
    };
    m.ensureStandbyProbeKernelReady = async () => {
      f.boots++; m.standbyProbeGeneration++;
      m.standbyProbeActive = true; m.standbyProbeMode = ProxyMode.CHAINED;
      m.liveChainMembers = f.same ? initial.slice() : build();
      if (f.afterBoot) f.afterBoot();
      return true;
    };
    m.probeDelay = async name => { f.probes.push(name); return name === initial[2] ? 0 : 100; };
    return f;
  }
  await test('manual sweep owns the standby catalogue until finish, then refill resumes', async () => {
    const f = makeStandby(), {m} = f;
    const before = harness.exports.egressState();
    assert.equal(await m.runDirectPrewarmBatch(3), 3);
    assert.equal(m.getLiveAliveNodeCount(), 2);
    const plan = await m.prepareManualProbeScan(() => false);
    assert.ok(plan.current());
    const draining = await m.runDirectPrewarmBatch(3);
    console.log('MEASURE overlap boots='+f.boots+' stops='+f.stops+' valid='+plan.current());
    assert.equal(draining, 0);
    assert.deepEqual([f.stops,f.boots],[0,0]);
    assert.equal(await m.rotateStandbyCandidates(3), false);
    assert.ok(plan.current());
    assert.equal(await plan.measure(plan.targets[0]), 100);
    plan.finish();plan.finish();
    assert.equal(plan.current(), false);
    assert.equal(await m.runDirectPrewarmBatch(3), 1);
    assert.deepEqual([f.stops,f.boots],[1,1]);
    assert.equal(m.getLiveAliveNodeCount(), 3);
    assert.deepEqual(harness.exports.egressState(),before);
  });
  await test('an interrupted or failed manual catalogue read never strands automatic refill', async () => {
    for (const fail of [false,true]) {
      const f=makeStandby(), {m}=f;
      assert.equal(await m.runDirectPrewarmBatch(3),3);
      const saved=m.getProbeTargets.bind(m);
      let complete;
      m.getProbeTargets=()=>new Promise((ok,bad)=>{complete=()=>fail?bad(Error('test read')):ok([]);});
      const scan=m.prepareManualProbeScan(()=>false);
      assert.equal(await m.runDirectPrewarmBatch(3),0);
      assert.equal(f.boots,0);complete();
      if(fail)await assert.rejects(scan,/test read/);
      else {const plan=await scan;plan.finish();}
      m.getProbeTargets=saved;
      assert.equal(await m.runDirectPrewarmBatch(3),1);
      assert.equal(f.boots,1);
    }
  });
  await test('chained standby replaces only failed slots and verifies a fresh full route without changing egress', async () => {
    const f = makeStandby(), {m} = f;
    const before = harness.exports.egressState();
    assert.equal(await m.runDirectPrewarmBatch(3), 3);
    assert.equal(m.getLiveAliveNodeCount(), 2);
    assert.equal(await m.runDirectPrewarmBatch(3), 1);
    assert.equal(m.getLiveAliveNodeCount(), 3);
    assert.equal(m.liveChainMembers.includes(f.initial[2]), false);
    assert.equal(new Set(f.probes).size, 4);
    assert.deepEqual([f.stops, f.boots], [1, 1]);
    assert.equal(m.state, ProxyRuntimeState.IDLE);
    assert.equal(m.mode, ProxyMode.DIRECT);
    assert.deepEqual(harness.exports.egressState(), before);
    assert.equal(await m.runDirectPrewarmBatch(3), 0);
    assert.equal(m.directRefillRetryMs(), 0);
    m.stopStandbyProbeKernel();
    assert.equal(m.getLiveAliveNodeCount(), 3);
  });
  await test('a changed environment or manual ownership always wins over scheduled replacement', async () => {
    for (const mutate of [
      (m, f) => { f.chain.transitMode = 'single_node'; },
      m => { m.state = ProxyRuntimeState.RUNNING; },
      m => { m.appForeground = false; }, m => { m.poolTasksStopped = true; },
      m => { m.snapshot.networkTransitionPending = true; }, m => { m.isNetworkOffline = () => true; },
      m => { m.timedRefreshRunning = true; }, m => { m.routeWriting = true; },
      m => { m.setAutoSilentScreenEnabled(false); }, m => { m.setAutoSilentScreenEnabled(true, 2); },
      m => { m.manualSelectionRevision++; }, m => { m.lifecycleGeneration++; },
      m => { m.standbyProbeGeneration++; }, m => { m.networkHandoffEpoch++; }
    ]) {
      const f = makeStandby(), {m} = f;
      await m.runDirectPrewarmBatch();
      m.standbyRotationKey = m.screeningRunKey();
      m.markSilentScreenCycleDone();
      mutate(m, f);
      assert.equal(await m.runDirectPrewarmBatch(3), 0);
      assert.deepEqual([f.stops, f.boots], [0, 0], mutate.toString());
    }
    for (const mutate of [
      m => { m.setAutoSilentScreenEnabled(false); }, m => { m.setAutoSilentScreenEnabled(true, 2); },
      m => { m.manualSelectionRevision++; }, m => { m.lifecycleGeneration++; },
      m => { m.networkHandoffEpoch++; }, m => { m.snapshot.activeSubscriptionId = 'new'; },
      (m, f) => { f.owns = false; }
    ]) {
      const f = makeStandby(), {m} = f;
      f.owns = true;
      await m.runDirectPrewarmBatch();
      const read = m.fetchGroupMembersDetailed;
      m.fetchGroupMembersDetailed = async () => { mutate(m,f); return read(); };
      assert.equal(await m.runDirectPrewarmBatch(3, () => f.owns), 0);
      assert.equal(f.stops, 0, mutate.toString());
    }
  });
  await test('no spares, identical replacement, and stale reboot back off instead of reprobing', async () => {
    for (const action of ['noSpare','noChange','stale']) {
      const f = makeStandby(), {m} = f;
      if (action === 'noSpare') f.raw.pop();
      if (action === 'noChange') f.same = true;
      if (action === 'stale') f.afterBoot = () => { m.networkHandoffEpoch++; };
      assert.equal(await m.runDirectPrewarmBatch(), 3);
      assert.equal(await m.runDirectPrewarmBatch(), 0);
      assert.equal(f.boots, action === 'noSpare' ? 0 : 1);
      assert.equal(f.probes.length, 3);
      assert.ok(m.directRefillRetryMs() > 290000);
      assert.equal(await m.runDirectPrewarmBatch(), 0);
      assert.equal(f.boots, action === 'noSpare' ? 0 : 1);
    }
    const f = makeStandby(), {m} = f;
    m.standbyRotationAt = Date.now();
    await m.runDirectPrewarmBatch();
    assert.equal(await m.runDirectPrewarmBatch(), 0);
    assert.equal(f.boots, 0);
    assert.ok(m.directRefillRetryMs() > 13000 && m.directRefillRetryMs() < 16000);
    m.standbyRotationAt -= 16000;
    assert.equal(await m.runDirectPrewarmBatch(), 1);
    assert.equal(f.boots, 1);
  });
  await test('standby retry defers unavailable cores and skips an empty subscription or pinned mode', () => {
    const {m, chain, raw} = makeStandby();
    m.stopStandbyProbeKernel();
    assert.equal(m.directRefillRetryMs(), 300000);
    chain.transitMode = 'single_node';
    assert.equal(m.directRefillRetryMs(), 0);
    chain.transitMode = 'auto_fallback_pool';
    raw.length = 0;
    assert.equal(m.directRefillRetryMs(), 0);
  });
  await test('an explicit higher target preempts a scheduled long retry without duplicating it', async () => {
    jobs.clear();
    const { value } = fixture();
    Object.assign(value, { initialized:true, pageVisible:true, directPrewarmRunning:false,
      directPrewarmGeneration:0, directPrewarmTimerId:-1, proxySnapshot:{state:ProxyRuntimeState.IDLE},
      pauseProxyTransition: async () => {}, refreshProxyData() {} });
    let boots = 0;
    Object.assign(value.proxyManager, { getLoadedNodes:()=>Array(30), getLiveAliveNodeCount:()=>0,
      ensureStandbyProbeKernelReady: async () => { boots++; return false; }, directRefillRetryMs: () => 300000 });
    await value.runDirectStandbyPrewarm(0);
    const timer = jobs.get(value.directPrewarmTimerId);
    assert.equal(timer.ms, 300000);
    await value.setMinAliveThreshold(30);
    assert.equal(jobs.size, 1);
    assert.equal(jobs.get(value.directPrewarmTimerId).ms, 120);
    timer.fn();
    assert.equal(boots, 1);
    await value.setAutoSilentScreenEnabled(false);
    assert.equal(jobs.size, 0);
  });
  await test('a policy change while preparing a running refill prevents a stale hot reload', async () => {
    for (const branch of ['lower','disable','unchanged','more']) {
      const f = makeStandby(), {m} = f;
      m.state = m.snapshot.state = ProxyRuntimeState.RUNNING;
      m.mode = m.snapshot.mode = ProxyMode.CHAINED;
      m.standbyProbeActive = false;
      m.liveChainMembers = f.initial.slice(0, 2);
      m.liveChainMembers.forEach(name => m.recordMeasuredDelay(name, 125));
      let reloaded = 0;
      m.buildActiveConfig = async () => {
        if (branch === 'lower') m.setAutoSilentScreenEnabled(true, 2);
        if (branch === 'disable') m.setAutoSilentScreenEnabled(false);
        return { ok:true, preseededFallbackChains: branch === 'unchanged' ? m.liveChainMembers.slice() : f.initial };
      };
      m.hotReloadConfig = async () => { reloaded++; m.liveChainMembers = f.initial.slice(); return true; };
      m.probeDelay = async () => 100;
      const probes = await m.maybeRunSilentPoolScreen('post-boot');
      assert.equal(reloaded, branch === 'more' ? 1 : 0, branch);
      assert.equal(probes, branch === 'more' ? 1 : 0, branch);
      assert.equal(f.stops, 0);
    }
  });
  await test('a fixed transit rejects an unrelated click or test before touching the active kernel', async () => {
    for (const running of [true,false]) {
      const f = makeStandby(), {m,chain} = f;
      chain.transitMode = 'single_node';
      chain.pinnedTransitNode = f.raw[0].name;
      m.preferredChainNode = f.raw[1].name;
      if (running) {
        m.mode = ProxyMode.CHAINED;
        m.state = ProxyRuntimeState.RUNNING;
        m.standbyProbeActive = false;
      }
      assert.equal(m.getPreferredChainNode(), '');
      assert.equal(m.resolveSilentScreenTarget(30), 1);
      assert.equal(m.acceptsTransitNode(f.raw[0].name), true);
      const { formatLandingChainName } = require(path.join(root, 'proxy/chain/ChainModel.ets'));
      assert.equal(m.acceptsTransitNode(formatLandingChainName('fixture', f.raw[0].name)), true);
      assert.equal(m.acceptsTransitNode(formatLandingChainName('another', f.raw[0].name)), false);
      assert.equal(await m.selectNode('', f.raw[1].name), false);
      assert.match(m.snapshot.lastError, /固定中转/);
      assert.ok(await m.pingNode(f.raw[1].name) < 0);
      assert.equal(await m.admitOutOfPoolChainForProbe(f.raw[1].name), '');
      assert.equal(m.manualSelectionRevision, 0);
      assert.deepEqual([f.probes.length, f.boots, f.stops], [0,0,0]);
      assert.equal(chain.pinnedTransitNode, f.raw[0].name);
      chain.enabled = false;
      assert.equal(m.acceptsTransitNode(f.raw[1].name), true);
      assert.equal(m.resolveSilentScreenTarget(30), 30);
    }
  });
  await test('a saved topology invalidates only standby and clears its old measurements', async () => {
    const f = makeStandby(), {m} = f;
    m.restoreValidatedPool(f.raw, ProxyMode.CHAINED);
    await m.runDirectPrewarmBatch(3);
    assert.equal(m.getLiveAliveNodeCount(), 2);
    f.chain.landing.server='changed.example.test';
    m.invalidateStandbyChain();
    assert.equal(f.stops, 1);
    assert.equal(m.getLiveAliveNodeCount(), 0);
    m.state = ProxyRuntimeState.RUNNING;
    m.invalidateStandbyChain();
    assert.equal(f.stops, 1);
  });
  await test('tests of fixed transit aliases probe only the unique full landing chain', async () => {
    const f = makeStandby(), {m,chain} = f;
    const pin = '前置 | one | Tokyo A';
    const full = '出口 | one | Tokyo A #2';
    f.raw[0].name = pin;
    chain.transitMode = 'single_node';
    chain.pinnedTransitNode = pin;
    m.liveChainMembers = [full];
    assert.equal(m.acceptsTransitNode(full), true);
    assert.equal(await m.pingNode(pin), 100);
    assert.deepEqual(f.probes, [full]);
    m.liveChainMembers = ['出口 | other | Tokyo A #2'];
    assert.ok(await m.pingNode(pin) < 0);
    assert.deepEqual(f.probes, [full]);
    m.liveChainMembers = [full, '出口 | other | Tokyo A #2'];
    assert.ok(await m.pingNode(pin) < 0);
    assert.deepEqual(f.probes, [full]);
  });
  await test('an interrupted standby build cannot mutate the saved mode or publish obsolete chain data', async () => {
    const f = makeStandby(), {m} = f;
    m.standbyProbeActive = false;
    let builds = 0, writes = 0;
    m.settings.loadAll = async () => m.settings.getCached();
    m.settings.saveMode = async () => { writes++; };
    m.subs = {
      getEnabledSubscriptionIds: () => ['fixture'],
      getEnabledPooledData: async () => {
        m.standbyProbeGeneration++;
        return { proxies: f.raw, groups: [], rules: [] };
      }
    };
    m.chainInjectionBuilder = async () => { builds++; return null; };
    const result = await m.buildActiveConfig(false, false, m.standbyProbeGeneration);
    assert.equal(result.ok, false);
    assert.match(result.error, /canceled/);
    assert.equal(m.mode, ProxyMode.DIRECT);
    assert.equal(m.settings.getCached().mode, ProxyMode.DIRECT);
    assert.deepEqual([builds, writes], [0, 0]);
  });
  console.log('RESULT passed=' + passed);
})().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
});
