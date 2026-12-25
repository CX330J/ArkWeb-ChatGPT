'use strict';

// Production UI commands -> durable settings -> lifecycle queue -> policy ->
// manager -> WebEgressGate. Substitute only disk and the kernel/network boundary.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = module.paths;
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { root, ts, log, environment, native, NetworkWatcher, WebEgressGate, ProxyManagerImpl, ticks };', file);
const { root, ts, log, environment, native, NetworkWatcher, WebEgressGate, ProxyManagerImpl, ticks } = harness.exports;
const load = name => require(path.join(root, name + '.ets'));
const contracts = load('contracts/ProxyContracts');
const { ProxyMode: Mode, ProxyRuntimeState: State } = contracts;
const automation = load('contracts/NetworkAutomationContracts');
const engine = load('proxy/core/NetworkAutoRuleEngine');
const { computeProxyGateView } = load('proxy/core/ProxyRecoveryPolicy');
const { ProxySettingsStore, KEY_NETWORK_AUTOMATION } = load('proxy/core/ProxySettings');
const mapper = load('app/ProxyAutomationMapper');
const queue = load('app/ProxyLifecycleQueue');
const exit = load('app/LastExitMemory');
const source = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8').replace(/\r/g, '');
const methods = ['saveNetworkAutomation', 'applySavedAutomation', 'setAutomationEnabled', 'setAutomationBaseAction',
  'setManualOverride', 'parseUiAction', 'upsertSsidRule', 'toggleSsidRule', 'deleteSsidRule', 'cloneAutomationState',
  'evaluateProxyRequirement', 'applyLastExitMode', 'syncProxyRequirementFromRuntime'].map(name => {
  const method = source.match(new RegExp('^  (?:private )?(?:async )?' + name + '\\([\\s\\S]*?^  }', 'm'));
  assert.ok(method, name);
  return method[0];
});
const js = ts.transpileModule('class Coordinator {\n' + methods.join('\n') + '\n}',
  { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText;
const bindings = { ...contracts, ...automation, ...engine, ...exit, ...mapper, ...queue, ...load('app/CoordinatorHelpers') };
const Coordinator = new Function(...Object.keys(bindings), js + '\nreturn Coordinator;')(...Object.values(bindings));
const turn = () => new Promise(resolve => setImmediate(resolve));
function deferred() {
  let resolve, reject;
  const promise = new Promise((ok, fail) => { resolve = ok; reject = fail; });
  return { promise, resolve, reject };
}
const rule = { id: 'rule-1', pattern: 'fixture', enabled: true, action: 'disable_proxy', matchMode: 'exact', note: '' };
const trace = [];
const route = native.webEgressRoute, block = native.webEgressBlock;
native.webEgressRoute = (port, id) => { trace.push(port === 0 ? 'direct' : 'proxy'); return route(port, id); };
native.webEgressBlock = pause => { trace.push('block'); return block(pause); };
function setup(running, hasRule) {
  NetworkWatcher.stop();
  Object.assign(environment, { netId: 1, bearer: 1, ssid: 'fixture' });
  const config = { ...engine.createDefaultAutomationConfig(), enabled: true, defaultWifiAction: 'enable_standard',
    ssidRules: hasRule ? [{ ...rule }] : [] };
  const prefs = { async putStringDurable(key, value) {
    assert.equal(key, KEY_NETWORK_AUTOMATION);
    this.saved = JSON.parse(value);
    trace.push('durable');
  }};
  const settings = new ProxySettingsStore(prefs, log);
  settings.getCached().automation = config;
  settings.loadAll = async () => settings.getCached();
  const m = new ProxyManagerImpl(log);
  m.settings = settings;
  m.state = m.snapshot.state = running ? State.RUNNING : State.IDLE;
  m.mode = m.snapshot.mode = running ? Mode.STANDARD : Mode.DIRECT;
  const env = m.getCurrentNetwork();
  m.approvedNetworkKey = env.networkKey;
  m.snapshot.approvedDirectNetworkId = 1;
  m.snapshot.verifiedExitReady = running;
  m.snapshot.mixedPort = 7891;
  m.networkObservationSettled = true;
  m.verifiedNetworkEpoch = m.networkHandoffEpoch;
  m.lastDecision = engine.evaluateNetworkPolicy(config, env, '');
  m.lastDecisionNetworkId = 1;
  m.applyAutoScheduleValues = () => {};
  const ui = Object.assign(new Coordinator(), {
    initialized: true, disposed: false, proxyManager: m, settings, automationSaveRevision: 0, automationDraft: null,
    proxySnapshot: m.snapshot, networkEnv: mapper.mapNetworkEnvironment(env), automationConfig: config,
    automationState: mapper.mapAutomationConfig(config, m.lastDecision), notices: [],
    manualDirectIntent: false, manualDirectNetworkKey: '', lastExitMode: exit.parseLastProxyMode(''),
    lastExitNetworkKey: '', proxyRequired: running, targetMode: m.mode, lifecycleQueue: new queue.ProxyLifecycleQueue(),
    toast(text) { this.notices.push(text); }, publish() {},
    refreshProxyData() { this.proxySnapshot = m.getSnapshot(); },
    refreshGateView() {
      const view = computeProxyGateView(true, this.proxyRequired, m.snapshot, this.targetMode,
        WebEgressGate.currentDirectGrant());
      if (view.ready) WebEgressGate.open(this.proxyRequired, m.snapshot.mixedPort, m.snapshot.approvedDirectNetworkId || 0,
        m.protectedRouteKey(), undefined, m.snapshot.directGrant);
      else WebEgressGate.block();
    },
    async enableKernelWithRecovery() { throw Error('unexpected duplicate enable'); }
  });
  m.subscribe(snap => {
    ui.proxySnapshot = snap;
    ui.syncProxyRequirementFromRuntime();
    ui.refreshGateView();
  });
  m.disableInternal = async manual => {
    assert.equal(manual, false);
    trace.push('stop');
    m.mode = m.snapshot.mode = Mode.DIRECT;
    m.snapshot.approvedDirectNetworkId = undefined;
    m.snapshot.verifiedExitReady = false;
    m.publish(State.IDLE);
  };
  m.setModeInternal = async (mode, manual) => {
    assert.equal(manual, false);
    trace.push('mode:' + mode);
    m.mode = m.snapshot.mode = mode;
  };
  m.enableInternal = async manual => {
    assert.equal(manual, false);
    trace.push('start');
    m.snapshot.verifiedExitReady = true;
    m.verifiedNetworkEpoch = m.networkHandoffEpoch;
    m.publish(State.RUNNING);
    return true;
  };
  trace.length = 0;
  return { ui, m, prefs, settings };
}
let complete = false;
process.on('beforeExit', () => { if (!complete && !process.exitCode) throw Error('unsettled automation request'); });
(async () => {
  await WebEgressGate.initialize();
  {
    const { ui, m, prefs } = setup(true, false);
    await ui.upsertSsidRule(rule);
    assert.deepEqual(ui.notices, []);
    assert.equal(prefs.saved.ssidRules.length, 1);
    assert.equal(m.state, State.IDLE);
    assert.ok(trace.indexOf('stop') > trace.indexOf('durable'));
    assert.ok(trace.indexOf('direct') > trace.indexOf('stop'));
    assert.equal(trace.filter(x => x === 'stop').length, 1);
    trace.length = 0;
    await ui.toggleSsidRule(rule.id, false);
    assert.equal(m.state, State.RUNNING);
    assert.equal(trace.filter(x => x === 'start').length, 1);
    assert.ok(!trace.includes('direct'));
    await ui.toggleSsidRule(rule.id, true);
    assert.equal(m.state, State.IDLE);
    console.log('PASS adding and toggling the current SSID changes the running kernel exactly once');
  }
  {
    const { ui, m, prefs, settings } = setup(false, true);
    const gate = deferred();
    const write = prefs.putStringDurable.bind(prefs);
    prefs.putStringDurable = async (...args) => { await gate.promise; await write(...args); };
    const task = ui.deleteSsidRule(rule.id);
    assert.equal(trace[0], 'block', 'revoke first, before the asynchronous flush');
    assert.equal(m.snapshot.approvedDirectNetworkId, undefined);
    assert.equal(settings.getCached().automation.ssidRules.length, 1);
    assert.equal(ui.automationDraft.ssidRules.length, 0);
    await m.applyAutomationNow(false);
    assert.ok(!trace.includes('direct'));
    gate.resolve();
    await task;
    assert.deepEqual(ui.notices, []);
    assert.equal(m.state, State.RUNNING);
    assert.equal(m.lastDecision.action, 'enable_standard');
    assert.equal(trace.filter(x => x === 'start').length, 1);
    assert.ok(!trace.includes('direct'));
    console.log('PASS delete revokes immediately, supersedes the previous decision and starts a protected route');
  }
  {
    const { ui, m, prefs, settings } = setup(true, false);
    prefs.putStringDurable = async () => { throw Error('fixture-secret'); };
    await ui.upsertSsidRule(rule);
    assert.equal(settings.getCached().automation.ssidRules.length, 0);
    assert.equal(ui.automationState.ssidRules.length, 0);
    assert.equal(ui.automationDraft, null);
    assert.equal(m.state, State.RUNNING);
    assert.match(ui.notices.join(''), /保存失败/);
    assert.doesNotMatch(ui.notices.join(''), /fixture-secret/);
    assert.equal(trace.includes('stop') || trace.includes('direct'), false);
    console.log('PASS storage failure keeps the last committed policy and cannot report success');
  }
  {
    const { ui, prefs, m } = setup(true, false);
    const gate = deferred();
    let writes = 0;
    const save = prefs.putStringDurable.bind(prefs);
    prefs.putStringDurable = async (...args) => { if (++writes === 1) await gate.promise; await save(...args); };
    const first = ui.upsertSsidRule(rule);
    await turn();
    const second = ui.setManualOverride(false);
    const last = ui.deleteSsidRule(rule.id);
    gate.resolve();
    await Promise.all([first, second, last]);
    assert.equal(prefs.saved.respectManualOverrideUntilNetworkChanges, false);
    assert.deepEqual(prefs.saved.ssidRules, []);
    assert.equal(ui.automationState.respectManualOverrideUntilNetworkChanges, false);
    assert.deepEqual(ui.automationState.ssidRules, []);
    assert.equal(m.state, State.RUNNING);
    assert.ok(!trace.includes('stop') && !trace.includes('direct'));
    assert.equal(writes, 2);
    console.log('PASS rapid mixed edits compose and only the newest policy executes');
  }
  {
    const { m, settings, ui } = setup(true, true);
    const old = settings.getCached().automation;
    const gate = deferred(), reached = deferred();
    let reads = 0;
    settings.loadAll = async () => {
      if (++reads === 2) { reached.resolve(); await gate.promise; }
      return settings.getCached();
    };
    const previous = m.applyAutomationNow(false);
    await reached.promise;
    const next = ui.deleteSsidRule(rule.id);
    await turn();
    gate.resolve();
    await Promise.all([previous, next]);
    assert.equal(old.ssidRules.length, 1);
    assert.equal(m.state, State.RUNNING);
    assert.ok(!trace.includes('stop') && !trace.includes('direct'));
    assert.equal(m.lastDecision.action, 'enable_standard');
    console.log('PASS an older evaluation paused at the settings read cannot disable the new exit');
  }
  {
    const { m, ui, prefs } = setup(false, true);
    environment.bearer = 2;
    environment.netId = 9;
    await ui.setAutomationBaseAction('cellular', 'enable_chained');
    assert.equal(prefs.saved.cellularAction, 'enable_chained');
    assert.equal(m.mode, Mode.CHAINED);
    assert.equal(trace.filter(x => x === 'start').length, 1);
    assert.ok(!trace.includes('direct'));
    await ui.setAutomationEnabled(false);
    assert.equal(prefs.saved.enabled, false);
    assert.equal(ui.automationState.enabled, false);
    console.log('PASS cellular chain preference and master switch reach the live policy');
  }
  complete = true;
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
