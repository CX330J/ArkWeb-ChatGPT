'use strict';
// Offline end-to-end checks. The real chain builder, YAML emitter, manager,
// bounded scan and UI coordinator run against a synthetic kernel controller.
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const assert = require('node:assert/strict');
const filename = path.resolve(__dirname, 'test-manual-probe-coverage.cjs');
const src = fs.readFileSync(filename, 'utf8');
const h = new Module(filename, module);
h.filename = filename;
h.paths = Module._nodeModulePaths(__dirname);
const start = src.indexOf('(async()=>{');
assert.ok(start > 0);
h._compile(src.slice(0, start) +
  '\nmodule.exports={fixture,root,managerFixture,list,fast,delay,ProxyMode,PROBE_OFFLINE};', filename);
const { fixture, root, managerFixture, list, fast, delay, ProxyMode, PROBE_OFFLINE } = h.exports;
const load = name => require(path.join(root, 'proxy', name + '.ets'));
const { GROUP_PRIMARY, GROUP_FALLBACK, GROUP_NEAR, GROUP_REMOTE, GROUP_PROBE_ONLY,
  buildChainedPool, resolveTransitNameForChain } = load('chain/ChainBuilder');
const { yamlScalar } = load('chain/ChainValidator');
const { ConfigBuilder } = load('config/ConfigBuilder');
const { ProxySettingsStore } = load('core/ProxySettings');
const { TransitSelectionMode } = require(path.join(root, 'contracts/ProxyContracts.ets'));
const log = { debug() {}, info() {}, warn() {}, error() {} };
const config = new ProxySettingsStore({}, log).getCached().chainAdvanced;
Object.assign(config, { enabled: true, fallbackPoolSize: 60, strictProtocolGate: true,
  transitMode: TransitSelectionMode.AUTO_FALLBACK_POOL, bypassAirportDomains: true });
Object.assign(config.landing, { enabled: true, protocol: 'http', server: 'landing.example.test', port: 443 });
const nodes = list.map((n, i) => ({ ...n, type: 'trojan', lines: [
  '- name: "' + n.name + '"', '  type: trojan', '  server: ' + n.server,
  '  port: ' + n.port, '  password: fixture-only'
] }));
const build = (measured = new Map(), chain = config, rows = nodes) =>
  buildChainedPool(rows, chain, '', measured, new Set(), '');
const parsed = { proxies: nodes, groups: ['url-test','fallback','load-balance'].map(type=>({
  type,name:'declared-'+type,members:nodes.map(n=>n.name),now:''
})), rules: [], ruleProviders: [] };
function render(pool) {
  return ConfigBuilder.buildMihomoConfig({ mixedPort: 18101, controllerPort: 19101,
    controllerSecret: 'fixture-only', filesDir: '/fixture', mode: ProxyMode.CHAINED, parsed,
    groupSelections: new Map(), chainInjection: { ...pool, enabled: true, rejectOverseasQuic: true } });
}
function blocks(text) {
  const out = new Map();
  const groups = text.split(/\n(?=  - name: )/);
  for (const group of groups) {
    if (!group.startsWith('  - name: ')) continue;
    const lines = group.split('\n').map(x => x.trim());
    const key = yamlScalar(lines, 'name');
    assert.ok(key && !out.has(key), 'every proxy or selector has one unique name');
    out.set(key, lines);
  }
  return out;
}
function readConfig(pool) {
  const yaml = render(pool);
  const proxies = blocks(yaml.split('\nproxies:\n')[1].split('\nproxy-groups:\n')[0]);
  const groups = blocks(yaml.split('\nproxy-groups:\n')[1].split('\nrules:\n')[0]);
  const members = name => JSON.parse(yamlScalar(groups.get(name) || [], 'proxies') || '[]');
  return { yaml, groups, proxies, members };
}
const initial = build();
const emitted = readConfig(initial);
const fallback = emitted.members(GROUP_FALLBACK);
const catalogue = emitted.members(GROUP_PROBE_ONLY);
const all = [...fallback, ...catalogue];
const byLabel = label => all.find(name => name.endsWith(' | ' + label));
assert.doesNotMatch(emitted.yaml, /type: (?:url-test|fallback|load-balance)\s/);
for (const group of parsed.groups) assert.equal(yamlScalar(emitted.groups.get(group.name),'type'),'select');
assert.equal(initial.pairs.length, 60);
assert.equal(fallback.length, 60);
assert.equal(catalogue.length, 160);
assert.equal(new Set(all).size, 220);
assert.ok(catalogue.includes(byLabel(fast)));
assert.equal(yamlScalar(emitted.groups.get(GROUP_PROBE_ONLY), 'type'), 'select');
assert.deepEqual(new Set(emitted.members(GROUP_PRIMARY)), new Set([GROUP_FALLBACK, GROUP_NEAR, GROUP_REMOTE]));
assert.equal(initial.airportBypassDomains.length, 60, 'passive paths cannot add bypass domains');
assert.ok(!initial.airportBypassDomains.includes(nodes[179].server));
assert.equal(emitted.yaml.split('\nrules:\n')[1].includes(GROUP_PROBE_ONLY), false);
for (const name of all) {
  const parent = yamlScalar(emitted.proxies.get(name), 'dialer-proxy');
  assert.equal(parent, resolveTransitNameForChain(name));
  assert.equal(yamlScalar(emitted.proxies.get(parent), 'type'), 'trojan');
  assert.equal(yamlScalar(emitted.proxies.get(parent), 'dialer-proxy'), '');
  assert.equal(yamlScalar(emitted.proxies.get(name), 'server'), 'landing.example.test');
}
const fixed = { ...config, transitMode: TransitSelectionMode.SINGLE_NODE, pinnedTransitNode: fast };
const fixedBuilt = build(new Map(), fixed);
assert.equal(fixedBuilt.pairs.length, 1);
assert.ok(!readConfig(fixedBuilt).groups.has(GROUP_PROBE_ONLY));
const incompatible = nodes.map((n, i) => i === 179 ? {
  ...n, type: 'ss', lines: n.lines.map(x => x.replace('type: trojan', 'type: ss'))
} : n);
const strict = readConfig(build(new Map(), config, incompatible));
assert.ok(!strict.members(GROUP_PROBE_ONLY).includes(byLabel(fast)));
assert.ok(!strict.members(GROUP_FALLBACK).includes(byLabel(fast)));
console.log('PASS emitted 60 active and 160 passive valid two-hop paths, no additional routing or bypass targets');
function controller(m, groups, calls) {
  m.getLoadedNodes = () => nodes;
  m.mode = m.snapshot.mode = ProxyMode.CHAINED;
  m.settings = { getCached: () => ({ chainAdvanced: config }) };
  m.isNetworkOffline = () => false;
  m.persistStickyState = m.scheduleValidatedPoolSave = () => {};
  m.control = async (url, method) => {
    assert.match(url, /^\/proxies\//);
    const endpoint = decodeURIComponent(url.slice(9).split('/delay?')[0]);
    if (url.includes('/delay?')) {
      assert.ok(all.includes(endpoint), 'never probe a plain, transit, group or builtin in chained mode');
      calls.push(endpoint);
      const label = endpoint.split(' | ').at(-1);
      return { ok: true, body: JSON.stringify({ delay: delay(label) }) };
    }
    if (!groups.has(endpoint)) return { ok: false, body: '', error: '(404)' };
    return { ok: true, body: JSON.stringify({ all: groups.get(endpoint) }) };
  };
  m.buildActiveConfig = m.hotReloadConfig = m.putSelection = async () => {
    throw Error('measuring a row may not write a route or rebuild the kernel');
  };
}
(async () => {
  const {m, ui, events} = await fixture(true);
  const groups = new Map([[GROUP_FALLBACK, fallback], [GROUP_PROBE_ONLY, catalogue]]);
  const calls = [];
  controller(m, groups, calls);
  const active = await m.getProbeTargets();
  const full = await m.getProbeTargets(true);
  assert.deepEqual(active, fallback);
  assert.equal(new Set(full).size, 220);
  assert.equal(full.length, 220);
  assert.ok(full.slice(0, 120).every(n => !n.includes(' | US ')));
  assert.deepEqual(new Set(full.slice(0, 3).map(n => n.split(' | ').at(-1).slice(0, 2))), new Set(['HK','JP','SG']));
  assert.equal(m.getLiveChainedPlainNames().length, 60);
  await ui.batchPingVisibleNodes();
  assert.equal(calls.length, 220);
  assert.equal(new Set(calls).size, 220);
  assert.equal(events.writes.length, 220);
  assert.equal(events.indexes.size, 1);
  assert.equal(m.getMeasuredDelays().get(fast), 12);
  assert.equal(m.getLiveChainedPlainNames().length, 60);
  assert.ok(build(m.getMeasuredDelays()).fallbackMembers.includes(byLabel(fast)),
    'a measured reserve can qualify for the next active pool');
  console.log('PASS UI -> bounded full scan -> controller -> 220 unique chain measurements, 12 ms reserve admitted on rebuild');


  // A successful passive route from the previous radio must be useful
  // immediately, without pretending its old delay is a current proof.
  const prior=await fixture(true);const h=prior.m;
  controller(h,groups,[]);
  const oldFast=byLabel(fast), slow=byLabel('US 003'), fresh=byLabel('JP 110');
  const unknown=byLabel('HK 183');
  const stamp=Date.now();const topology=h.poolTopologyFingerprint();
  for(const [name,rtt] of [[fast,12],['US 003',300]]) {
    const n=nodes.find(x=>x.name===name);
    h.validatedPool.record(n,byLabel(name),rtt,'wifi:old',ProxyMode.CHAINED,topology,stamp);
  }
  const steps=[unknown,slow,oldFast];
  const originalLive=h.getMeasuredDelays();
  console.log('MEASURE old-radio fast route position='+h.probeOrder(steps).indexOf(oldFast));
  assert.equal(h.probeOrder(steps)[0],oldFast,'use history to order fresh probes');
  const costs=h.historicalProbeCosts(ProxyMode.CHAINED);
  assert.ok(costs.get(oldFast)<costs.get(slow));
  const historicalPool=buildChainedPool(nodes,config,'',new Map(),new Set(),'', '',undefined,costs);
  assert.ok(historicalPool.fallbackMembers.includes(oldFast),'recent successful reserve should be tested in the active pool');
  assert.equal(originalLive.size,0);
  assert.equal(h.getMeasuredDelays().size,0,'history must not count as newly tested');
  assert.equal(h.getLiveAliveNodeCount(),0,'historical success never inflates live pool');
  assert.equal(h.bestLiveSample([{name:oldFast,delay:-1,score:0}],''),null,'history alone may not open a route');
  h.measuredDelays.set(fresh,600);
  assert.equal(h.probeOrder([...steps,fresh])[0],fresh,'on-network success has priority');
  h.measuredDelays.set(oldFast,0);
  assert.equal(h.probeOrder(steps)[0],slow,'an on-network timeout overrides earlier success');
  const afterTimeout=buildChainedPool(nodes,config,'',h.measuredDelays,new Set(),'', '',undefined,costs);
  assert.ok(!afterTimeout.fallbackMembers.includes(oldFast),'never promote over a current failure');
  const restored=h.validatedPool.orderingSamples(nodes,ProxyMode.CHAINED,topology,stamp);
  assert.equal(restored.get(oldFast),12);
  assert.equal(h.validatedPool.orderingSamples(nodes,ProxyMode.STANDARD,topology,stamp).size,0);
  assert.equal(h.validatedPool.orderingSamples(nodes,ProxyMode.CHAINED,topology+'-rotated',stamp).size,0);
  assert.equal(h.validatedPool.orderingSamples(nodes,ProxyMode.CHAINED,topology,stamp-1).size,0);
  assert.equal(h.validatedPool.orderingSamples(nodes,ProxyMode.CHAINED,topology,stamp+86400000).size,0);
  const rotated=nodes.map(n=>n.name===fast?{...n,port:n.port+1}:n);
  assert.ok(!h.validatedPool.orderingSamples(rotated,ProxyMode.CHAINED,topology,stamp).has(oldFast));
  const standard=await fixture();
  const candidate=standard.m.getLoadedNodes().find(n=>n.name===fast);
  standard.m.validatedPool.record(candidate,fast,13,'cellular',ProxyMode.STANDARD,standard.m.poolTopologyFingerprint(),stamp);
  assert.equal((await standard.m.getProbeTargets())[0],fast);
  assert.equal(standard.m.getMeasuredDelays().size,0);
  console.log('PASS previous radio ranks verified identities, preserves current failures, excludes rotated and expired samples');

  // Execute the actual post-scan coordinator with the current pool manager.
  // The only substituted boundary is applying a built candidate to the core.
  const ts = require(process.env.ARKWEB_TYPESCRIPT || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
  const coordinatorPath = ['GeminiCoordinator','AppCoordinator'].map(n=>path.join(root,'app',n+'.ets')).find(fs.existsSync);
  const source = fs.readFileSync(coordinatorPath, 'utf8');
  const ast = ts.createSourceFile(coordinatorPath, source, ts.ScriptTarget.Latest, true);
  const member = ast.statements.filter(ts.isClassDeclaration).flatMap(x=>[...x.members])
    .find(x=>x.name?.getText(ast)==='replenishChainedPoolAfterBatchPass');
  const js = ts.transpileModule('class Coordinator {\n'+member.getText(ast)+'\n}', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  const contracts = require(path.join(root, 'contracts/ProxyContracts.ets'));
  const helpers = require(path.join(root, 'app/CoordinatorHelpers.ets'));
  const Post = new Function('ProxyMode','ProxyRuntimeState','runBoundedBatch','BATCH_PING_CONCURRENCY',
    js+'\nreturn Coordinator;')(ProxyMode, contracts.ProxyRuntimeState,helpers.runBoundedBatch,4);
  const post = Object.assign(new Post(), { proxyManager: m, disposed: false, pageVisible: true,
    batchStopRequested:false, proxySnapshot:m.snapshot, chainedEligibleNames: m.getLiveChainedPlainNames(),
    refreshProxyData(){}, publish(){}, toast(){} });
  const previous = fallback[0];
  m.snapshot.activeNode=previous;
  m.lastPoolReplenishAt=-1e9;
  let committed=0, builds=0;
  m.buildActiveConfig = async () => {
    builds++;
    const next = buildChainedPool(nodes, config, '', m.getMeasuredDelays(), new Set(),previous);
    return {ok:true,preseededFallbackChains:next.fallbackMembers};
  };
  m.hotReloadConfig = async cfg => {
    assert.ok(cfg.preseededFallbackChains.includes(previous));
    assert.ok(cfg.preseededFallbackChains.includes(byLabel(fast)));
    groups.set(GROUP_FALLBACK,cfg.preseededFallbackChains);
    committed++;
    return true;
  };
  m.pingNode=async()=>{throw Error('repeating a completed measurement');};
  assert.equal(await post.replenishChainedPoolAfterBatchPass(full),true);
  assert.equal(builds,1);
  assert.equal(committed,1);
  assert.equal(calls.length,220);
  assert.equal(m.getLiveChainedPlainNames().length,60);
  assert.ok(m.getLiveChainedPlainNames().includes(fast));
  assert.equal(m.snapshot.activeNode,previous);
  post.batchStopRequested=true;
  assert.equal(await post.replenishChainedPoolAfterBatchPass(full),false);
  assert.equal(builds,1);
  assert.equal(committed,1);
  groups.set(GROUP_FALLBACK,fallback);
  console.log('PASS measured refill uses one bounded update, preserves a healthy incumbent and never repeats the batch');

  const single = await managerFixture();
  const taps = [];
  controller(single, groups, taps);
  assert.equal(await single.pingNode(fast), 12);
  assert.deepEqual(taps, [byLabel(fast)]);
  assert.equal(single.getMeasuredDelays().get(fast), 12);
  assert.equal(single.getLiveChainedPlainNames().length, 60);
  groups.set(GROUP_PROBE_ONLY, ['DIRECT', 'REJECT', fast, resolveTransitNameForChain(byLabel(fast))]);
  assert.equal(await single.pingNode(fast), PROBE_OFFLINE);
  assert.equal(taps.length, 1, 'malformed reserve must not trigger a plain probe');
  groups.delete(GROUP_PROBE_ONLY);
  assert.equal(await single.pingNode(fast), PROBE_OFFLINE);
  await assert.rejects(single.getProbeTargets(true), /完整测速链路/);
  groups.delete(GROUP_FALLBACK);
  assert.equal(await single.pingNode(fast), PROBE_OFFLINE);
  assert.equal(taps.length, 1);
  groups.set(GROUP_FALLBACK, [byLabel(fast)]);
  groups.set(GROUP_PROBE_ONLY, catalogue);
  single.settings = { getCached: () => ({ chainAdvanced: fixed }) };
  assert.deepEqual(await single.getProbeTargets(true), [byLabel(fast)]);
  assert.equal(await single.pingNode('US 000'), PROBE_OFFLINE);
  assert.equal(await single.pingNode(fast), 12);
  assert.deepEqual(taps, [byLabel(fast), byLabel(fast)]);
  console.log('PASS single-row two-hop measurement, no one-hop fallback, unavailable controller and locked transit');
})().catch(err => { console.error(err); process.exitCode = 1; });
