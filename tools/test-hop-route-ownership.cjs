'use strict';

// Run the coordinator, route guard, delay parser and attribution code. Only
// the platform and final loopback HTTP response are replaced.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = module.paths;
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { root, ts, managerFixture, ticks, NetworkWatcher, environment };', file);
const { root, ts, managerFixture, ticks, NetworkWatcher, environment } = harness.exports;
const contracts = require(path.join(root, 'contracts/ProxyContracts.ets'));
const { ProxyMode: Mode, ProxyRuntimeState: State, HopAttributionStatus: Status } = contracts;
const hops = require(path.join(root, 'proxy/chain/HopAttribution.ets'));
const source = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8').replace(/\r/g, '');
const method = source.match(/^  async runHopAttributionProbe\(\)[\s\S]+?^  }/m)[0];
const js = ts.transpileModule('class Coordinator {\n' + method + '\n}',
  { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText;
const bindings = { ...contracts, ...hops };
const Coordinator = new Function(...Object.keys(bindings), js + '\nreturn Coordinator;')(...Object.values(bindings));
const chain = '落地出口 | Test | HK | 03';
const transit = '前置 | Test | HK | 03';
const ok = delay => ({ ok: true, body: JSON.stringify({ delay }) });
function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { resolve, promise };
}
async function fixture(name = chain, mode = Mode.CHAINED) {
  NetworkWatcher.stop();
  Object.assign(environment, { netId: 1, bearer: 1, ssid: 'fixture' });
  const m = await managerFixture();
  m.mode = m.snapshot.mode = mode;
  m.updateActiveSnapshot(name, 42);
  m.snapshot.attribution.activeFrontName = 'stale-ui-front';
  const ui = { notices: [], publishes: 0 };
  const c = Object.assign(new Coordinator(), {
    proxyManager: m, proxySnapshot: m.getSnapshot(), disposed: false, withActiveSubscription: value => value,
    settings: { getCached: () => ({ chainAdvanced: { pinnedTransitNode: 'unsaved-draft' } }) },
    toast: text => ui.notices.push(text), publish: () => ui.publishes++
  });
  return { c, m, ui };
}
let finished = false;
process.on('beforeExit', () => {
  if (!finished && !process.exitCode) throw Error('a hop measurement never settled');
});
(async () => {
  {
    const { m, c, ui } = await fixture();
    const paths = [];
    m.control = async url => {
      paths.push(decodeURIComponent(url));
      return ok(paths.length === 1 ? 71 : 23);
    };
    await c.runHopAttributionProbe();
    assert.equal(paths.length, 2);
    assert.ok(paths[0].startsWith('/proxies/' + chain + '/delay?'));
    assert.ok(paths[1].startsWith('/proxies/' + transit + '/delay?'));
    const firstQuery = new URLSearchParams(paths[0].split('?')[1]);
    const secondQuery = new URLSearchParams(paths[1].split('?')[1]);
    assert.equal(firstQuery.get('url'), secondQuery.get('url'));
    assert.ok(Number(firstQuery.get('timeout')) > 0 && Number(firstQuery.get('timeout')) <= 1800);
    assert.ok(Number(secondQuery.get('timeout')) > 0 && Number(secondQuery.get('timeout')) <= 1800);
    assert.equal(ui.publishes, 1);
    const a = m.getSnapshot().attribution;
    assert.deepEqual([a.activeChainName, a.activeFrontName, a.chainDelayMs, a.frontDelayMs, a.overheadMs],
      [chain, transit, 71, 23, 48]);
    assert.equal(a.status, Status.OK);
    assert.equal(m.measuredDelays.size, 0, 'diagnostics must not change ranking');
    console.log('PASS installed chain and its actual front are sampled on the same endpoint');
  }
  for (const change of ['network', 'networkId', 'tap', 'selection', 'route', 'restart', 'stop', 'dispose', 'topology']) {
    const { m, c, ui } = await fixture();
    let calls = 0;
    const gate = deferred();
    m.control = async () => { calls++; return gate.promise; };
    const before = structuredClone(m.snapshot.attribution);
    const task = c.runHopAttributionProbe();
    assert.equal(calls, 1);
    if (change === 'network') m.networkHandoffEpoch++;
    if (change === 'networkId') environment.netId++;
    if (change === 'tap') m.manualSelectionRevision++;
    if (change === 'selection') m.selectionRevision++;
    if (change === 'route') m.routeWriting = true;
    if (change === 'restart') m.lifecycleGeneration++;
    if (change === 'stop') m.state = State.IDLE;
    if (change === 'dispose') c.disposed = true;
    if (change === 'topology') m.poolRestoreContext += 'changed';
    gate.resolve(ok(91));
    await task;
    assert.equal(calls, 1, change);
    assert.equal(ui.publishes, 0, change);
    assert.deepEqual(m.snapshot.attribution, before, change);
    assert.equal(m.measuredDelays.size, 0);
  }
  console.log('PASS stale network, route, selection, lifecycle, topology and disposal results are discarded');
  {
    const { m, c, ui } = await fixture();
    const gate = deferred();
    const samples = [ok(80), gate.promise, ok(34), ok(12)];
    m.control = async () => samples.shift();
    const pending = c.runHopAttributionProbe();
    await ticks();
    assert.equal(samples.length, 2);
    await c.runHopAttributionProbe();
    gate.resolve(ok(7));
    await pending;
    assert.equal(ui.publishes, 1);
    const a = m.snapshot.attribution;
    assert.deepEqual([a.chainDelayMs, a.frontDelayMs, a.overheadMs], [34, 12, 22]);
    const probe = m.beginHopAttributionProbe();
    m.applyExternalAttribution({ ...a, activeFrontName: 'not-the-route', chainDelayMs: 500 }, probe);
    assert.equal(a.chainDelayMs, 34);
    console.log('PASS latest probe wins and the manager rejects an unrelated front');
  }
  {
    const { m, c, ui } = await fixture('single', Mode.STANDARD);
    let calls = 0;
    m.control = async () => { calls++; return ok(24); };
    await c.runHopAttributionProbe();
    assert.equal(calls, 1, 'a standard route has only one probeable hop');
    assert.equal(m.snapshot.attribution.chainDelayMs, 24);
    assert.equal(m.snapshot.attribution.frontDelayMs, 0);
    m.snapshot.verifiedExitReady = false;
    await c.runHopAttributionProbe();
    assert.equal(ui.notices.length, 1);
    assert.equal(calls, 1);
    console.log('PASS single-hop measurement and unverified-exit feedback');
  }
  {
    const { c, m, ui } = await fixture('unresolved', Mode.CHAINED);
    let calls = 0;
    m.control = async () => { calls++; return ok(55); };
    await c.runHopAttributionProbe();
    assert.equal(calls, 0);
    assert.equal(ui.notices.length, 1);
    assert.equal(ui.publishes, 0);
    console.log('PASS missing installed chain never falls back to a plain node');
  }
  NetworkWatcher.stop();
  finished = true;
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
