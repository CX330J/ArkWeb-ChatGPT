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
  '\nmodule.exports = { ProxyManagerImpl, ProxyMode, ProxyRuntimeState, timers };', harnessFile);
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
  await test('higher live target starts bounded replenishment without restarting the kernel', () => {
    timers.clear();
    const manager = new ProxyManagerImpl(log);
    manager.state = ProxyRuntimeState.RUNNING;
    manager.mode = ProxyMode.CHAINED;
    manager.getLiveAliveNodeCount = () => 10;
    manager.setAutoSilentScreenEnabled(true, 15);
    assert.equal(manager.autoSilentScreenMinAlive, 15);
    assert.ok(timers.has(manager.postBootWarmupTimerId));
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
  console.log('RESULT passed=' + passed);
})().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
});
