'use strict';
// Run the production gate, policy and coordinator projection with controllable ArkWeb acknowledgements.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.ARKWEB_TYPESCRIPT || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = id => fs.readFileSync(path.join(root, id + '.ets'), 'utf8');
const compile = source => ts.transpileModule(source, { compilerOptions: {
  target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
} }).outputText;
const noop = () => {};
const callbacks = [], events = [], timers = new Map();
let seq = 0, port = 31001, failRead = false, failRoute = false, failBlock = false;
const native = {
  webEgressPort() { if (failRead) throw Error('unavailable'); return port; },
  webEgressBlock(wait) { if (failBlock) throw Error('blocked IPC'); events.push(wait ? 'pause' : 'block'); },
  webEgressRoute(p, id) { if (failRoute) throw Error('unavailable'); events.push(p ? 'proxy:' + p : 'direct:' + id); return true; },
  webEgressRouteVerified(p) { return this.webEgressRoute(p, 0); }
};
let uptime = 100000;
const mocks = {
  'core/performance/Wave3Telemetry': { monotonicNowMs: () => uptime },
  'libmihomo.so': { default: native },
  '@kit.ArkWeb': { webview: {
    ProxyConfig: class { clearImplicitRules() { this.cleared = true; } insertProxyRule(rule) { this.rule = rule; } },
    ProxyController: { applyProxyOverride(config, cb) {
      assert.equal(config.cleared, true);
      assert.equal(config.rule, 'http://127.0.0.1:' + port);
      callbacks.push(cb);
    } }
  } },
  'core/logging/SafeLogger': { appLogger: { info: noop, warn: noop, error: noop } }
};
function load(id) {
  if (mocks[id]) return mocks[id];
  const api = {};
  mocks[id] = api;
  const local = dep => load(dep.startsWith('.') ? path.posix.join(path.posix.dirname(id), dep) : dep);
  Function('exports', 'require', 'setTimeout', 'clearTimeout', 'AppStorage', compile(read(id)))(api, local,
    fn => { timers.set(++seq, fn); return seq; }, id => timers.delete(id), { get: () => true });
  return api;
}
const { WebEgressGate: gate } = load('proxy/core/WebEgressGate');
const { ProxyRuntimeState: state, ProxyMode } = load('contracts/ProxyContracts');
const policy = load('proxy/core/ProxyRecoveryPolicy');
const source = ts.createSourceFile('coordinator.ts', read('app/AppCoordinator'), ts.ScriptTarget.Latest, true);
const method = source.statements.find(n => n.name?.text === 'AppCoordinator').members
  .find(m => m.name?.text === 'refreshGateView').getText(source);
const deps = { ...policy, ProxyMode, ProxyRuntimeState: state, WebEgressGate: gate,
  StartupPhase: {}, redactSensitiveText: text => text, Wave3Telemetry: { gateOpened: noop } };
const Coordinator = Function(...Object.keys(deps), compile('class Harness {\n' + method + '\n}') + '\nreturn Harness;')(...Object.values(deps));
const c = Object.assign(new Coordinator(), {
  initialized: true, disposed: false, proxyGateReady: false, proxyRequired: true, targetMode: ProxyMode.STANDARD,
  proxyManager: { protectedRouteKey: () => 'key-' + c.proxySnapshot.mixedPort },
  proxySnapshot: { mixedPort: 7890, activeNode: 'A', state: state.RUNNING, verifiedExitReady: true },
  startupTimeline: { hasPhase: () => true }, flushPendingNotificationUrl: noop, publications: 0,
  publish() { this.publications++; }
});
const flush = () => new Promise(resolve => setImmediate(resolve));
const routes = () => events.filter(event => event !== 'block' && event !== 'pause');
let observation = 0;
function approveDirect(networkId) {
  const grant = { networkId, networkKey: 'wifi:fixture', observation: ++observation,
    handoffEpoch: gate.generation(), validated: true };
  c.proxySnapshot.approvedDirectNetworkId = networkId;
  c.proxySnapshot.directGrant = grant;
  gate.setDirectAuthority(() => grant);
}
async function initialize() {
  const ready = gate.initialize();
  assert.equal(gate.initialize(), ready);
  callbacks.at(-1)();
  await ready;
}
let complete = false;
process.on('beforeExit', () => { if (!complete && !process.exitCode) throw Error('pending gate operation'); });
(async () => {
  gate.setAdvancedSecurityReady?.(true);
  await initialize();
  for (const proxy of [true, false]) {
    c.proxyRequired = proxy;
    Object.assign(c.proxySnapshot, { state: proxy ? state.RUNNING : state.IDLE,
      approvedDirectNetworkId: undefined, verifiedExitReady: proxy });
    if (!proxy) approveDirect(11);
    c.refreshGateView();
    assert.ok(c.proxyGateReady && gate.isOpen());
    const before = callbacks.length, publications = c.publications;
    port++; events.length = 0;
    for (let i = 0; i < 8; i++) c.refreshGateView();
    assert.equal(c.proxyGateReady, false, 'a stale override must never report ready');
    assert.ok(!gate.isProtected() && !gate.isOpen());
    assert.deepEqual(routes(), []);
    assert.equal(callbacks.length, before + 1, 'coalesce repeated projections');
    if (proxy) c.proxySnapshot.mixedPort++;
    else approveDirect(12);
    callbacks.at(-1)(); await flush();
    assert.deepEqual(routes(), [proxy ? 'proxy:7891' : 'direct:12'], 'read the current policy after acknowledgement');
    assert.ok(c.proxyGateReady && gate.isOpen());
    assert.equal(c.publications, publications + 1);
    console.log('PASS changed ingress and one fresh coordinator projection for ' + (proxy ? 'proxy' : 'DIRECT'));
  }
  events.length = 0;
  c.proxySnapshot.networkTransitionPending = true;
  c.refreshGateView();
  assert.ok(gate.isWaitingForRoute() && !c.proxyGateReady);
  uptime += 12000;
  for (let refresh = 0; refresh < 8; refresh++) c.refreshGateView();
  assert.deepEqual(events, ['pause', 'block'], 'pending HOLD projections cannot restart an expired pause');
  assert.ok(!gate.isWaitingForRoute() && !c.proxyGateReady && !gate.isOpen());
  c.proxySnapshot.networkTransitionPending = false;
  for (let refresh = 0; refresh < 8; refresh++) c.refreshGateView();
  assert.deepEqual(routes(), [], 'clearing pending cannot revive the pre-cut DIRECT grant');
  assert.ok(!gate.isOpen() && !c.proxyGateReady && !gate.isWaitingForRoute());
  const stale = c.proxySnapshot.directGrant;
  approveDirect(12);
  assert.equal(gate.open(false, 0, 12, '', undefined, stale), false, 'same netId does not revive the old grant');
  c.refreshGateView();
  assert.deepEqual(routes(), ['direct:12']);
  assert.ok(gate.isOpen() && c.proxyGateReady);
  console.log('PASS expired HOLD rejects the old DIRECT projection until a new approval');
  for (const action of ['disposed', 'handoff', 'block', 'reset', 'unapproved', 'timeout', 'error']) {
    if (!gate.isProtected()) await initialize();
    c.disposed = false; approveDirect(12);
    c.refreshGateView(); assert.ok(gate.isOpen());
    events.length = 0; port++; c.refreshGateView();
    const ack = callbacks.at(-1);
    if (action === 'disposed') c.disposed = true;
    if (action === 'handoff') gate.beginHandoff();
    if (action === 'block') gate.block();
    if (action === 'reset') gate.block(true);
    if (action === 'unapproved') c.proxySnapshot.approvedDirectNetworkId = 0;
    if (action === 'timeout') [...timers.values()][0]();
    if (action === 'error') ack({ code: 401 });
    ack(); await flush();
    assert.equal(gate.isOpen(), false, action);
    assert.deepEqual(routes(), [], action);
    gate.block(true);
    assert.equal(timers.size, 0);
  }
  console.log('PASS disposal, handoff, block, reset, revoked DIRECT, timeout and rejection suppress stale opens');
  failBlock = true;
  await assert.rejects(gate.initialize());
  assert.ok(!gate.isProtected() && !gate.isOpen());
  failBlock = false;
  await initialize();
  approveDirect(12);
  port++; c.refreshGateView();
  port++; callbacks.at(-1)(); await flush();
  assert.ok(!gate.isProtected() && !gate.isOpen(), 'a second port change invalidates the first acknowledgement');
  c.refreshGateView(); callbacks.at(-1)(); await flush();
  assert.ok(gate.isOpen() && c.proxyGateReady, 'a fresh projection retries the newly live port');
  gate.block(true);
  const staleIngress = gate.initialize(), late = callbacks.at(-1);
  const fresh = gate.reapplyProxyOverride();
  await assert.rejects(staleIngress); late();
  assert.equal(gate.initialize(), fresh);
  assert.equal(gate.isProtected(), false);
  callbacks.at(-1)(); await fresh;
  gate.block(); const before = callbacks.length; await gate.initialize();
  assert.equal(callbacks.length, before, 'an ordinary route cut retains a valid override');
  port++; await initialize();
  assert.equal(callbacks.length, before + 1, 'initialization checks the acknowledged port');
  assert.equal(gate.open(true, 7890, 0, ''), false);
  assert.ok(gate.open(true, 7890, 0, 'A'));
  events.length = 0; assert.ok(gate.open(true, 7890, 0, 'A'));
  assert.deepEqual(events, ['proxy:7890']);
  events.length = 0; assert.ok(gate.open(true, 7890, 0, 'B'));
  assert.deepEqual(events, ['block', 'proxy:7890']);
  failRoute = true; assert.equal(gate.open(true, 7890, 0, 'B'), false); failRoute = false;
  assert.equal(gate.isOpen(), false);
  for (const bad of [0, -1, NaN, 65536, 2.5, 'throw']) {
    port = 31002;
    if (!gate.isProtected()) await initialize();
    failRead = bad === 'throw'; port = bad;
    events.length = 0;
    assert.equal(gate.open(false, 0, 12), false);
    assert.deepEqual(routes(), []); assert.equal(gate.isOpen(), false);
    failRead = false;
  }
  assert.equal(timers.size, 0);
  console.log('PASS stale IPC, initialization drift, active identity change and native failures');
  complete = true;
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
