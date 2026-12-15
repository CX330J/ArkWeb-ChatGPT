// Real route scoring, selection and durable settings against isolated OS boundaries.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const Module = require('node:module');
const ts = require('D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const setup = fs.readFileSync(harnessFile, 'utf8');
const boundary = setup.indexOf('(async () => {');
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(setup.slice(0, boundary) +
  '\nmodule.exports = { ProxyManagerImpl, timers };', harnessFile);
const { ProxyManagerImpl, timers } = harness.exports;
const policy = require(path.join(root, 'proxy/core/AutoSelectScorePolicy.ets'));
const { StickyHealthController, PoolTier } =
  require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
const file = ['AppCoordinator.ets', 'GeminiCoordinator.ets']
  .map(name => path.join(root, 'app', name)).find(name => fs.existsSync(name));
const source = fs.readFileSync(file, 'utf8');
const ast = ts.createSourceFile(file, source, ts.ScriptTarget.Latest, true);
const decl = ast.statements.find(n => ts.isClassDeclaration(n) && /Coordinator$/.test(n.name?.text));
const methods = ['setAutoSelectScoreWeights', 'mergeFilterConfig', 'mergeScoreWeights',
  'readBoolOr', 'readStringOr', 'readNumberOr', 'readStringArrayOr', 'clampMinAliveThreshold']
  .map(name => {
    const method = decl.members.find(n => n.name?.getText(ast) === name);
    assert.ok(method, name);
    return method.getText(ast);
  });
const sandbox = {
  ...policy, module: { exports: {} }, FILTER_CONFIG_JSON: 'fixture.filter', TAG: 'fixture',
  normalizePoolTargetCount: v => Number.isFinite(v) ? Math.min(60, Math.max(1, Math.floor(v))) : 10,
  resolveAdvancedRulesOnLoad: value => value !== false,
  CoreServices: { prefs: {}, logger: { warn() {} } }
};
vm.runInNewContext(ts.transpileModule('class Harness {' + methods.join('\n') +
  '} module.exports = Harness;', {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText, sandbox);
const Coordinator = sandbox.module.exports;
const defaults = policy.defaultAutoSelectScoreWeights;
const latencyOnly = () => ({
  latency: 100, success: 0, jitter: 0, nodeFailure: 0, hostFailure: 0, sampleConfidence: 0
});
const zero = () => ({ ...latencyOnly(), latency: 0 });
const log = { info() {}, debug() {}, warn() {}, error() {} };
let count = 0;
async function test(name, body) {
  timers.clear();
  await body();
  console.log('PASS ' + name);
  count++;
}
function health() {
  let now = 10000;
  const c = new StickyHealthController(() => now);
  c.setTopology(['fast', 'stable'].map(name => ({
    name, frontName: name, frontHost: name + '.reserved.test',
    provider: name, tier: PoolTier.NEAR
  })), []);
  return { c, tick() { now++; } };
}
function fixture() {
  const c = new Coordinator();
  const writes = [], runtime = [];
  Object.assign(c, {
    disposed: false, filterSaving: false, filterError: '',
    filterConfig: { minAliveThreshold: 30, nativeOnly: false, autoSelectWeights: defaults() },
    filterDraft: { minAliveThreshold: 35, nativeOnly: true, autoSelectWeights: defaults() },
    cloneFilterConfig: v => JSON.parse(JSON.stringify(v)), publish() {}, toast() {},
    proxyManager: { setAutoSelectScoreWeights: w => runtime.push(w) }
  });
  sandbox.CoreServices.prefs = {
    putStringDurable: async (key, json) => writes.push(JSON.parse(json)),
    putString: async () => { throw Error('Prefer durable persistence'); }
  };
  return { c, writes, runtime };
}
(async () => {
  await test('verification counts both jitter tails and breaks live ties without replacing a healthy incumbent', async () => {
    const m = new ProxyManagerImpl(log);
    const health = m.stickyHealth;
    for (let i = 0; i < 12; i++) {
      health.recordProbe('A', 330);
      health.recordProbe('Z', 30);
    }
    const rows = await health.compareVerified(['A', 'Z'], async () => 60, () => true, 3000, 500);
    assert.deepEqual(rows.map(r => r.name), ['Z', 'A']);
    assert.ok(rows[0].score < rows[1].score);
    assert.ok(health.computeStats('A').jitter > health.computeStats('Z').jitter);
    assert.ok(rows[0].historyCost < rows[1].historyCost);
    const samples = (a, z) => [{ name: 'A', delay:a, score:0 }, { name: 'Z', delay:z, score:0 }];
    health.applyScoreWeights(latencyOnly());
    assert.equal(health.liveRouteCost('A', 60), health.liveRouteCost('Z', 60));
    assert.equal(m.bestLiveSample(samples(60, 60), '').name, 'Z');
    assert.equal(m.bestLiveSample(samples(60, 60), 'A').name, 'A');
    assert.equal(m.bestLiveSample(samples(59, 60), '').name, 'A');
    assert.equal(m.bestLiveSample(samples(60, 61), 'A').name, 'A');
  });
  await test('default selection uses a 100 point budget and migrates legacy ratios', () => {
    const f = health();
    const w = defaults();
    assert.deepEqual(w, { latency: 42, success: 28, jitter: 5, nodeFailure: 18, hostFailure: 4, sampleConfidence: 3 });
    assert.equal(policy.autoSelectWeightTotal(w), 100);
    assert.deepEqual(policy.normalizeAutoSelectScoreWeights(Object.fromEntries(Object.keys(w).map(k => [k, 100]))), w);
    for (let n = 1; n < 301; n++) {
      const normalized = policy.normalizeAutoSelectScoreWeights({ ...w, latency: n, jitter: n % 21 });
      assert.equal(policy.autoSelectWeightTotal(normalized), 100);
      assert.deepEqual(policy.normalizeAutoSelectScoreWeights(normalized), normalized);
    }
    for (let i = 0; i < 4; i++) { f.c.recordProbe('fast', 100); f.tick(); }
    const stats = f.c.computeStats('fast');
    assert.equal(stats.score, 12);
    assert.equal(stats.quality, 88);
    assert.equal(stats.quality + stats.score, 100);
  });
  await test('each production term independently affects the live score and stays bounded', () => {
    const zeroCost = [1, 1, 0, 0, 0, 10];
    for (const [idx, field] of Object.keys(zero()).entries()) {
      const weights = { ...zero(), [field]: 100 };
      const good = policy.evaluateRouteScore(weights, ...zeroCost);
      const worse = [...zeroCost];
      worse[idx] = [600, .6, 55, .2, .2, 1][idx];
      const bad = policy.evaluateRouteScore(weights, ...worse);
      assert.ok(good.quality > bad.quality && good.quality <= 100 && bad.quality >= 0, field);
      assert.equal(bad.cost + bad.quality, 100);
    }
    const f = health();
    for (const delay of [100, -1, 200, 400]) { f.c.recordProbe('fast', delay); f.tick(); }
    const before = f.c.computeStats('fast');
    assert.ok(before.failPenalty > 0 && before.ewmaPenalty > 0 && before.hostPenalty > 0);
    const normal = f.c.backoffSecondsFor(1);
    f.c.applyScoreWeights({ ...zero(), nodeFailure: 100 });
    assert.ok(f.c.backoffSecondsFor(1) > normal);
    assert.equal(f.c.backoffSecondsFor(100), 3600);
    f.c.applyScoreWeights(latencyOnly());
    const after = f.c.computeStats('fast');
    assert.ok(Math.abs(after.score - 100 * before.median / (250 + before.median)) < 1e-8);
    for (const key of ['samplePenalty', 'failPenalty', 'jitterPenalty', 'ewmaPenalty', 'hostPenalty'])
      assert.equal(after[key], 0);
  });
  await test('changing live weights changes the actual manual race winner', async () => {
    const f = health();
    for (const delay of [100, -1, 100, 100]) { f.c.recordProbe('fast', delay); f.tick(); }
    for (let i = 0; i < 8; i++) { f.c.recordProbe('stable', 300); f.tick(); }
    const race = () => f.c.selectInitialBestFast(async name => name === 'fast' ? 100 : 300,
      2, 2, 1200, 4500, undefined, 2, 10000, 0);
    assert.equal((await race()).selected, 'stable');
    f.c.applyScoreWeights(latencyOnly());
    assert.equal((await race()).selected, 'fast');
  });
  await test('latency-only weights cannot select a failed or offline route', async () => {
    const f = health();
    f.c.applyScoreWeights(latencyOnly());
    const result = await f.c.selectInitialBestFast(async name => name === 'fast' ? -1 : 300,
      2, 2, 1200, 4500, undefined, 2, 10000, 0);
    assert.equal(result.selected, 'stable');
    const offline = health();
    offline.c.applyScoreWeights(latencyOnly());
    assert.equal((await offline.c.selectInitialBestFast(async () => -2,
      2, 2, 1200, 4500, undefined, 2, 10000, 0)).selected, null);
  });
  await test('normalization repairs legacy, malformed, out-of-range and all-zero data', () => {
    for (const input of [undefined, null, {}, zero(), 'invalid'])
      assert.deepEqual(policy.normalizeAutoSelectScoreWeights(input), defaults());
    const normalized = policy.normalizeAutoSelectScoreWeights({
      latency: 999, success: -1, jitter: NaN, nodeFailure: 'bad', hostFailure: 25.6, sampleConfidence: 0
    });
    assert.deepEqual(normalized, {
      latency: 92, success: 0, jitter: 0, nodeFailure: 0, hostFailure: 8, sampleConfidence: 0
    });
  });
  await test('save preserves the pool target and unrelated committed/draft preferences', async () => {
    const f = fixture();
    await f.c.setAutoSelectScoreWeights(latencyOnly());
    assert.equal(f.writes[0].minAliveThreshold, 30);
    assert.equal(f.writes[0].nativeOnly, false);
    assert.equal(f.c.filterDraft.minAliveThreshold, 35);
    assert.equal(f.c.filterDraft.nativeOnly, true);
    assert.deepEqual(f.runtime[0], latencyOnly());
    assert.deepEqual(f.c.filterDraft.autoSelectWeights, latencyOnly());
  });
  await test('runtime applies only after durable storage completes', async () => {
    const f = fixture();
    let finish;
    sandbox.CoreServices.prefs.putStringDurable = () => new Promise(resolve => { finish = resolve; });
    const saving = f.c.setAutoSelectScoreWeights(latencyOnly());
    assert.equal(f.runtime.length, 0);
    assert.deepEqual(f.c.filterConfig.autoSelectWeights, defaults());
    assert.equal(f.c.filterSaving, true);
    finish();
    await saving;
    assert.equal(f.runtime.length, 1);
    assert.equal(f.c.filterSaving, false);
  });
  await test('failed persistence, zero weights and duplicate writes keep the old runtime', async () => {
    const f = fixture();
    sandbox.CoreServices.prefs.putStringDurable = async () => { throw Error('fixture'); };
    await f.c.setAutoSelectScoreWeights(latencyOnly());
    assert.deepEqual(f.c.filterConfig.autoSelectWeights, defaults());
    assert.equal(f.runtime.length, 0);
    assert.ok(f.c.filterError.includes('保存失败'));
    await f.c.setAutoSelectScoreWeights(zero());
    assert.ok(f.c.filterError.includes('至少'));
    f.c.filterSaving = true;
    await f.c.setAutoSelectScoreWeights(latencyOnly());
    assert.equal(f.runtime.length, 0);
  });
  await test('production config loading restores weights and normalizes corrupt records', () => {
    const c = new Coordinator();
    const { defaultFilterConfig } = require(path.join(root, 'proxy/filter/FilterEngine.ets'));
    const config = defaultFilterConfig();
    config.autoSelectWeights = latencyOnly();
    assert.deepEqual(c.mergeFilterConfig(config, defaultFilterConfig()).autoSelectWeights, latencyOnly());
    config.autoSelectWeights = zero();
    assert.deepEqual(c.mergeFilterConfig(config, defaultFilterConfig()).autoSelectWeights, defaults());
  });
  await test('manager updates weights without replacing history, active route or lifecycle', () => {
    const manager = new ProxyManagerImpl(log);
    const f = health();
    manager.stickyHealth = f.c;
    f.c.recordProbe('fast', 100);
    f.c.observeActive('fast', PoolTier.NEAR);
    const generation = manager.lifecycleGeneration;
    manager.setAutoSelectScoreWeights(latencyOnly());
    assert.equal(manager.stickyHealth, f.c);
    assert.equal(f.c.getActiveNode(), 'fast');
    assert.equal(f.c.computeStats('fast').samples, 1);
    assert.ok(Math.abs(f.c.computeStats('fast').score - 10000 / 350) < 1e-8);
    assert.equal(manager.lifecycleGeneration, generation);
  });
  await test('background prop refreshes preserve unsaved weight edits', () => {
    const cardFile = path.join(root, 'ui/advanced/AutoSelectScoreCard.ets');
    const cardSource = fs.readFileSync(cardFile, 'utf8').replace('export struct ', 'export class ');
    const cardAst = ts.createSourceFile(cardFile, cardSource, ts.ScriptTarget.Latest, true);
    const cardDecl = cardAst.statements.find(ts.isClassDeclaration);
    const sync = cardDecl.members.find(n => n.name?.getText(cardAst) === 'syncWeights');
    assert.ok(sync);
    const context = { ...policy, module: { exports: {} } };
    vm.runInNewContext(ts.transpileModule('class Card {' + sync.getText(cardAst) +
      '} module.exports = Card;', {
      compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
    }).outputText, context);
    const card = new context.module.exports();
    card.weights = defaults();
    card.adoptedWeights = defaults();
    card.draft = latencyOnly();
    card.syncWeights();
    assert.deepEqual(card.draft, latencyOnly(), 'Equal-valued new prop must not erase edits');
    card.weights = policy.latencyPreferredAutoSelectScoreWeights();
    card.syncWeights();
    assert.deepEqual(card.draft, card.weights, 'A changed saved value must still refresh');
  });
  await test('editing filter preferences preserves an independent copy of route weights', () => {
    const panelFile = path.join(root, 'ui/advanced/SmartFilterPanel.ets');
    const panelSource = fs.readFileSync(panelFile, 'utf8');
    const panelAst = ts.createSourceFile(panelFile, panelSource, ts.ScriptTarget.Latest, true);
    const names = ['cloneStringArray', 'cloneScoreWeights', 'cloneFilterConfig'];
    const functions = names.map(name => {
      const fn = panelAst.statements.find(n => ts.isFunctionDeclaration(n) && n.name?.text === name);
      assert.ok(fn, name);
      return fn.getText(panelAst);
    });
    const context = { ...policy, module: { exports: {} }, exports: {} };
    vm.runInNewContext(ts.transpileModule(functions.join('\n') +
      '\nmodule.exports = cloneFilterConfig;', {
      compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
    }).outputText, context);
    const { defaultFilterConfig } = require(path.join(root, 'proxy/filter/FilterEngine.ets'));
    const input = defaultFilterConfig();
    input.autoSelectWeights = latencyOnly();
    const result = context.module.exports(input);
    assert.deepEqual(result.autoSelectWeights, latencyOnly());
    assert.notEqual(result.autoSelectWeights, input.autoSelectWeights);
  });
  console.log('RESULT passed=' + count);
})().catch(error => { console.error(error); process.exitCode = 1; });
