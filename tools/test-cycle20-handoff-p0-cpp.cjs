// Execute the real watcher, queue, hot reload and gate against the existing
// loopback/native mocks. The C++ socket tests run separately under WSL.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const source = fs.readFileSync(file, 'utf8');
const end = source.indexOf('(async () => {');
assert.ok(end > 0);
const harness = new Module(file, module);
harness.filename = file;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(source.slice(0, end) + `
  module.exports = { NetworkWatcher, WebEgressGate, ProxyMode, ProxyRuntimeState, ProxyManagerImpl, log, native, ts,
    managerFixture, test, timers, callbacks, flush, ticks, cellular, kit, root,
    setNet: next => { environment = next; },
    stats: () => ({ nativeBlocks, lastNativeRoute, lastPauseFlag }) };
`, file);
const { NetworkWatcher: watcher, WebEgressGate: gate, ProxyMode: mode, ProxyRuntimeState: state,
  managerFixture, test, timers, callbacks, flush, ticks, cellular, kit, root, setNet, stats } = harness.exports;
const { MihomoCore } = require(path.join(root, 'proxy/core/MihomoCore.ets'));
const { ProxyManagerImpl, log, native, ts } = harness.exports;
const policy = require(path.join(root, 'proxy/core/ProxyRecoveryPolicy.ets'));
const { createDefaultAutomationConfig } = require(path.join(root, 'proxy/core/NetworkAutoRuleEngine.ets'));
const { NetworkAutoAction } = require(path.join(root, 'contracts/NetworkAutomationContracts.ets'));
const { UNKNOWN_WIFI_HOLD_LABEL } = require(path.join(root, 'proxy/core/NetworkAutoRuleEngine.ets'));
const { connection } = kit['@kit.NetworkKit'];
const coordinatorSource = ts.createSourceFile('coordinator.ts',
  fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8'), ts.ScriptTarget.Latest, true);
const extract = (nodes, name) => nodes.find(node => node.name?.text === name).getText(coordinatorSource);
const copyMethods = ['stabilizeTraffic', 'stabilizeAttribution', 'copyProxySnapshot']
  .map(name => extract(coordinatorSource.statements, name)).join('\n');
const members = coordinatorSource.statements.find(node => node.name?.text === 'AppCoordinator').members;
const deps = { ...policy, ProxyMode: mode, ProxyRuntimeState: state, WebEgressGate: gate,
  StartupPhase: {}, redactSensitiveText: text => text, Wave3Telemetry: { gateOpened() {} } };
const coordinatorCode = ts.transpileModule(copyMethods + '\nclass Projection {\n' +
  extract(members, 'refreshGateView') + '\n}', { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText;
const { Projection, copyProxySnapshot } = Function(...Object.keys(deps), coordinatorCode +
  '\nreturn { Projection, copyProxySnapshot };')(...Object.values(deps));
const directCalls = [];
const route = native.webEgressRoute;
native.webEgressRoute = (port, id) => {
  if (port === 0) directCalls.push(id);
  return route(port, id);
};
function directProjection(manager) {
  const ui = Object.assign(new Projection(), { initialized: true, disposed: false, proxyRequired: false,
    proxySnapshot: { ...manager.snapshot }, proxyManager: manager, targetMode: mode.DIRECT,
    startupTimeline: { hasPhase: () => true }, flushPendingNotificationUrl() {}, publish() {} });
  manager.subscribe(snapshot => {
    ui.proxySnapshot = copyProxySnapshot(ui.proxySnapshot, snapshot, '');
    ui.refreshGateView();
  });
  ui.refreshGateView();
  directCalls.length = 0;
  return ui;
}
async function idleDirect() {
  await gate.initialize();
  const manager = new ProxyManagerImpl(log);
  manager.getAutomationConfig = async () => createDefaultAutomationConfig();
  const ui = directProjection(manager);
  manager.startNetworkWatcher();
  await manager.networkEvaluationTail;
  return { manager, ui };
}
function assertNoDirect(manager, ui) {
  ui.refreshGateView();
  assert.equal(ui.proxyGateReady, false);
  assert.equal(gate.isOpen(), false);
  assert.deepEqual(directCalls, [], 'not even a transient native DIRECT call is allowed');
  assert.equal(stats().lastNativeRoute, -1);
  assert.equal(manager.state, state.IDLE);
}
connection.NetCap.NET_CAPABILITY_CHECKING_CONNECTIVITY = 31;
const readCapabilities = connection.getNetCapabilitiesSync;
function checkingCapabilities() {
  const capabilities = readCapabilities();
  capabilities.networkCap.push(connection.NetCap.NET_CAPABILITY_CHECKING_CONNECTIVITY);
  return capabilities;
}
const webGateSource = fs.readFileSync(path.join(root, 'proxy/core/WebEgressGate.ets'), 'utf8');
const blockStart = webGateSource.indexOf('static block(browserReset: boolean = false): void {');
const handoffStart = webGateSource.indexOf('static beginHandoff(): void {', blockStart);
assert.ok(blockStart >= 0 && handoffStart > blockStart);
const blockBody = webGateSource.slice(blockStart, handoffStart);
assert.match(blockBody, /mihomoNative\.webEgressBlock\(\)/);
assert.doesNotMatch(blockBody, /if\s*\(WebEgressGate\.port\s*>\s*0\)/,
  'native gate block must run even before a positive ingress port is recorded');
const wifi = (netId, ssid) => setNet({ netId, bearer: 1, ssid });
const offline = () => setNet({ netId: 0, bearer: 0, ssid: '' });
const settle = async m => {
  flush();
  await m.networkEvaluationTail;
  await ticks();
};
function blocked(m) {
  assert.equal(m.snapshot.verifiedExitReady, false);
  assert.ok(!m.snapshot.approvedDirectNetworkId);
  assert.equal(gate.isOpen(), false);
  assert.equal(stats().lastNativeRoute, -1);
}
function terminal(m) {
  blocked(m);
  assert.equal(m.snapshot.networkTransitionPending, false);
  assert.equal(m.pendingAutomationEval, false);
  assert.equal(m.networkRetryTimer, -1);
  assert.equal(gate.isWaitingForRoute(), false);
}
async function live() {
  // A previous fixture may have destroyed the ability and retired its browser acknowledgement.
  await gate.initialize();
  const m = await managerFixture();
  m.snapshot.activeGroup = 'G';
  m.snapshot.activeNode = 'A';
  assert.ok(gate.open(true, m.snapshot.mixedPort, 0, m.protectedRouteKey()));
  return m;
}

(async () => {
  await gate.initialize();
  await test('checking and stale VALIDATED never cross manager, policy, coordinator or native DIRECT', async () => {
    connection.getNetCapabilitiesSync = checkingCapabilities;
    try {
      const { manager, ui } = await idleDirect();
      assert.equal(manager.snapshot.networkTransitionPending, false);
      assert.equal(manager.snapshot.approvedDirectNetworkId, undefined);
      assert.equal(manager.snapshot.directGrant, undefined);
      assert.equal(policy.computeProxyGateView(true, false, ui.proxySnapshot, mode.DIRECT).ready, false);
      assertNoDirect(manager, ui);
      connection.getNetCapabilitiesSync = readCapabilities;
      callbacks.netCapabilitiesChange({ netHandle: { netId: 1 } });
      await settle(manager);
      assert.deepEqual(directCalls, [1]);
      assert.ok(ui.proxyGateReady && gate.isOpen());
      directCalls.length = 0;
      connection.getNetCapabilitiesSync = checkingCapabilities;
      callbacks.netCapabilitiesChange({ netHandle: { netId: 1 } });
      assert.equal(gate.isOpen(), false, 'same-handle validation loss must cut before debounce');
      assert.equal(manager.snapshot.directGrant, undefined);
      await settle(manager);
      assertNoDirect(manager, ui);
      connection.getNetCapabilitiesSync = readCapabilities;
      callbacks.netCapabilitiesChange({ netHandle: { netId: 1 } });
      await settle(manager);
      assert.deepEqual(directCalls, [1]);
      manager.stopNetworkWatcher();
      assert.equal(gate.isOpen(), false);
    } finally { connection.getNetCapabilitiesSync = readCapabilities; }
  });
  for (const fault of ['checking', 'validation lost', 'missing caps', 'read throws', 'netId', 'key',
    'observation bounce', 'handoff epoch', 'unsettled', 'pending', 'revoked']) {
    await test('live DIRECT revalidation rejects ' + fault + ' after policy projection', async () => {
      const { manager, ui } = await idleDirect();
      const grant = ui.proxySnapshot.directGrant;
      assert.ok(grant && ui.proxyGateReady && gate.isOpen());
      assert.deepEqual(directCalls, [1]);
      directCalls.length = 0;
      try {
        if (fault === 'checking') connection.getNetCapabilitiesSync = checkingCapabilities;
        if (fault === 'validation lost') setNet({ netId: 1, bearer: 1, ssid: 'fixture-wifi', validated: false });
        if (fault === 'missing caps') connection.getNetCapabilitiesSync = () => ({ bearerTypes: [1] });
        if (fault === 'read throws') connection.getNetCapabilitiesSync = () => { throw Error('not available'); };
        if (fault === 'netId') wifi(2, 'fixture-wifi');
        if (fault === 'key') wifi(1, 'replacement');
        if (fault === 'observation bounce') {
          watcher.observeIdentity(2, 'cellular');
          watcher.observeIdentity(1, grant.networkKey);
        }
        if (fault === 'handoff epoch') manager.networkHandoffEpoch++;
        if (fault === 'unsettled') manager.networkObservationSettled = false;
        if (fault === 'pending') manager.snapshot.networkTransitionPending = true;
        if (fault === 'revoked') manager.clearNetworkApproval();
        assert.equal(gate.open(false, 0, 1, '', undefined, grant), false);
        assertNoDirect(manager, ui);
        connection.getNetCapabilitiesSync = readCapabilities;
        wifi(1, 'fixture-wifi');
        manager.snapshot.networkTransitionPending = false;
        manager.networkObservationSettled = true;
        assertNoDirect(manager, ui);
      } finally {
        connection.getNetCapabilitiesSync = readCapabilities;
        manager.stopNetworkWatcher();
      }
    });
  }
  await test('a stale observation cannot commit across the asynchronous policy read', async () => {
    const { manager, ui } = await idleDirect();
    directCalls.length = 0;
    manager.getAutomationConfig = async () => {
      watcher.observeIdentity(2, 'cellular');
      watcher.observeIdentity(1, 'wifi:fixture-wifi');
      return createDefaultAutomationConfig();
    };
    await manager.applyAutomationNow(false);
    assert.equal(manager.snapshot.directGrant, undefined);
    assertNoDirect(manager, ui);
    manager.stopNetworkWatcher();
  });
  await test('an expired DIRECT cut cannot be replayed before or after fresh same-network approval', async () => {
    const { manager, ui } = await idleDirect();
    const stale = ui.proxySnapshot;
    directCalls.length = 0;
    gate.beginHandoff();
    gate.handoffStartedAt -= 12000;
    assertNoDirect(manager, ui);
    assert.equal(gate.handoffExpired, true);
    assertNoDirect(manager, ui);
    await manager.applyAutomationNow(false);
    const fresh = ui.proxySnapshot;
    assert.notEqual(fresh.directGrant, stale.directGrant);
    assert.deepEqual(directCalls, [1]);
    directCalls.length = 0;
    ui.proxySnapshot = stale;
    assertNoDirect(manager, ui);
    ui.proxySnapshot = fresh;
    ui.refreshGateView();
    assert.deepEqual(directCalls, [1]);
    manager.stopNetworkWatcher();
  });
  await test('a successful manual stop while checking still cannot authorize DIRECT', async () => {
    const manager = await live();
    const ui = directProjection(manager);
    const stop = MihomoCore.stop;
    try {
      MihomoCore.stop = () => ({ ok: true });
      connection.getNetCapabilitiesSync = checkingCapabilities;
      await manager.disable();
      assert.equal(manager.snapshot.directGrant, undefined);
      assert.equal(manager.snapshot.approvedDirectNetworkId, undefined);
      assertNoDirect(manager, ui);
    } finally {
      connection.getNetCapabilitiesSync = readCapabilities;
      MihomoCore.stop = stop;
      manager.stopNetworkWatcher();
    }
  });
  await test('checking overrides stale validation until a fresh cellular confirmation', () => {
    const events = [];
    watcher.start(() => events.push('ready'), () => events.push('cut'));
    try {
      connection.getNetCapabilitiesSync = checkingCapabilities;
      cellular();
      assert.equal(watcher.isCurrentDefaultValidated(), false);
      flush();
      assert.deepEqual(events, ['cut']);
      assert.equal(timers.get(watcher.pendingTimer).delay, 500);
      connection.getNetCapabilitiesSync = readCapabilities;
      callbacks.netCapabilitiesChange({ netHandle: { netId: 2 } });
      assert.equal(timers.get(watcher.pendingTimer).delay, 80);
      flush();
      assert.deepEqual(events, ['cut', 'ready']);
      connection.getNetCapabilitiesSync = () => {
        const sample = readCapabilities();
        wifi(3, 'replacement');
        return sample;
      };
      assert.equal(watcher.isCurrentDefaultValidated(), false, 'a replaced handle invalidates the sample');
    } finally {
      connection.getNetCapabilitiesSync = readCapabilities;
      watcher.stop();
    }
  });
  await test('offline gap and duplicate raw cuts share a single pause and proof', async () => {
    const m = await live();
    const before = stats().nativeBlocks;
    let proofs = 0;
    m.verifyAndSelectInitialExit = async () => { proofs++; return true; };
    offline();
    callbacks.netLost({ netId: 1 });
    const epoch = m.networkHandoffEpoch;
    cellular();
    m.beginNetworkChange(false);
    callbacks.netCapabilitiesChange({});
    assert.equal(stats().nativeBlocks, before + 1);
    assert.equal(stats().lastPauseFlag, true);
    assert.equal(m.networkHandoffEpoch, epoch);
    assert.equal(m.networkObservationSettled, false);
    blocked(m);
    await settle(m);
    assert.equal(proofs, 1);
    assert.equal(m.snapshot.networkTransitionPending, false);
    assert.equal(m.snapshot.approvedDirectNetworkId, 2);
    m.stopNetworkWatcher();
  });
  await test('real hot reload preserves leaf streams and cuts changed ingress identity', async () => {
    const m = await live();
    const io = kit['@kit.CoreFileKit'].fileIo;
    Object.assign(io, { openSync: () => ({ fd: 1 }), closeSync() {}, writeSync() {}, renameSync() {},
    open: async () => ({ fd: 1 }), close: async () => {}, write: async () => {}, rename: async () => {} });
    m.fetchGroupMembersDetailed = async () => ({ ok: true, members: ['A'] });
    m.applyKernelConfig = async () => gate.isWaitingForRoute() && !m.snapshot.verifiedExitReady;
    m.writeRoute = async () => 32;
    m.applyChainPolicy = m.applyAutoScheduleValues = m.restoreValidatedPool = () => {};
    const key = m.protectedRouteKey();
    const before = stats().nativeBlocks;
    assert.ok(await m.hotReloadConfig({ candidateSettings: { chainAdvanced: {} }, candidateNodes: [],
      candidateYaml: 'fixture', candidateRevision: m.selectionRevision, exitGroup: 'G',
      mixedPort: m.snapshot.mixedPort, controllerPort: m.snapshot.controllerPort, signature: 'updated' }));
    assert.equal(m.configRevision, 1);
    assert.equal(m.protectedRouteKey(), key);
    assert.ok(gate.open(true, m.snapshot.mixedPort, 0, m.protectedRouteKey()));
    assert.equal(stats().nativeBlocks, before + 1, 'no hard block on same-route reopen');
    for (const [object, field, value] of [[m, 'mode', mode.STANDARD], [m.snapshot, 'mixedPort', 1234],
      [m, 'approvedNetworkKey', 'cellular'], [m.snapshot, 'activeGroup', 'H']]) {
      const old = object[field];
      object[field] = value;
      assert.notEqual(m.protectedRouteKey(), key, field);
      object[field] = old;
    }
    gate.beginHandoff();
    m.snapshot.activeNode = 'B';
    assert.ok(gate.open(true, m.snapshot.mixedPort, 0, m.protectedRouteKey()));
    assert.equal(m.protectedRouteKey(), key);
    assert.equal(stats().lastPauseFlag, true);
    assert.equal(stats().nativeBlocks, before + 2, 'leaf selection does not hard-block existing streams');
    m.stopNetworkWatcher();
  });
  await test('unreadable SSID settles after one retry even under a callback storm', async () => {
    const m = await live();
    m.mode = mode.DIRECT;
    m.publish(state.IDLE);
    m.evaluateAndApply = async () => ({ action: 'keep', ruleLabel: UNKNOWN_WIFI_HOLD_LABEL });
    wifi(3, '<unknown ssid>');
    callbacks.netAvailable({});
    flush();
    const retry = watcher.pendingTimer;
    assert.equal(timers.get(retry).delay, 80);
    for (let i = 0; i < 20; i++) callbacks.netCapabilitiesChange({});
    assert.equal(watcher.pendingTimer, retry);
    for (let i = 0; i < 5; i++) flush();
    await settle(m);
    assert.equal(watcher.transitionPending, false);
    assert.equal(m.networkObservationSettled, true);
    assert.equal(watcher.pendingTimer, -1);
    terminal(m);
    m.stopNetworkWatcher();
  });
  await test('replacement Wi-Fi rechecks the previous SSID before policy approval', async () => {
    wifi(1, 'previous');
    const m = await live();
    const keys = [];
    m.evaluateAndApply = async env => { keys.push(env.networkKey); return { action: 'keep' }; };
    wifi(3, 'previous');
    callbacks.netAvailable({});
    assert.deepEqual(keys, []);
    assert.equal(timers.get(watcher.pendingTimer).delay, 80);
    wifi(3, 'new');
    flush();
    flush();
    await settle(m);
    assert.deepEqual(keys, ['wifi:new']);
    assert.equal(m.snapshot.networkTransitionPending, false);
    assert.equal(m.approvedNetworkKey, 'wifi:new');
    m.stopNetworkWatcher();
  });
  await test('same-handle Wi-Fi signal settles even when the stale name becomes unknown', async () => {
    wifi(1, 'old');
    const m = await live();
    callbacks.wifiConnectionChange(1);
    blocked(m);
    flush();
    wifi(1, '<unknown ssid>');
    for (let i = 0; i < 5; i++) flush();
    await settle(m);
    assert.equal(m.approvedNetworkKey, 'wifi:<unknown>');
    assert.equal(m.snapshot.networkTransitionPending, false);
    assert.equal(m.snapshot.verifiedExitReady, true);
    assert.ok(timers.size <= 1);
    m.stopNetworkWatcher();
  });
  await test('foreground recovery after settled offline requires a fresh exit proof', async () => {
    const m = await live();
    offline();
    callbacks.netUnavailable();
    await settle(m);
    terminal(m);
    let proofs = 0;
    m.verifyAndSelectInitialExit = async () => { proofs++; return true; };
    setNet({ netId: 4, bearer: 2, ssid: '' });
    m.reconcileNetwork();
    await ticks();
    await m.networkEvaluationTail;
    assert.equal(proofs, 1);
    assert.equal(m.snapshot.approvedDirectNetworkId, 4);
    assert.equal(m.snapshot.networkTransitionPending, false);
    m.stopNetworkWatcher();
  });
  for (const succeeds of [false, true]) {
    await test('a single scheduled exit retry ' + (succeeds ? 'recovers' : 'fails closed and releases UI'), async () => {
      const m = await live();
      let proofs = 0;
      m.verifyAndSelectInitialExit = async () => ++proofs === 2 && succeeds;
      cellular();
      await settle(m);
      blocked(m);
      assert.equal(m.snapshot.networkTransitionPending, true);
      assert.equal(timers.get(m.networkRetryTimer).delay, 600);
      await settle(m);
      assert.equal(proofs, 2);
      assert.equal(m.snapshot.networkTransitionPending, false);
      if (succeeds) {
        assert.equal(m.snapshot.verifiedExitReady, true);
        assert.equal(m.snapshot.approvedDirectNetworkId, 2);
        assert.equal(m.state, state.RUNNING);
      } else {
        terminal(m);
        assert.equal(m.state, state.ERROR);
        assert.equal(timers.size, 0);
      }
      m.stopNetworkWatcher();
    });
  }
  for (const reason of ['offline', 'error', 'policy rejection', 'proof rejection', 'stop', 'shutdown', 'disable']) {
    await test(reason + ' releases the transition without retaining direct approval', async () => {
      const m = await live();
      if (reason === 'offline') {
        offline();
        callbacks.netLost({ netId: 1 });
      } else {
        cellular();
      }
      if (reason === 'error') m.evaluateAndApply = async () => { m.fail('test'); return { action: 'keep' }; };
      if (reason === 'policy rejection') m.evaluateAndApply = async () => { throw Error('test'); };
      if (reason === 'proof rejection') m.verifyAndSelectInitialExit = async () => { throw Error('test'); };
      const stop = MihomoCore.stop;
      try {
        MihomoCore.stop = () => ({ ok: true });
        if (reason === 'stop') m.stopNetworkWatcher();
        else if (reason === 'shutdown') m.shutdown();
        else if (reason === 'disable') await m.disable();
        else await settle(m);
        terminal(m);
      } finally {
        MihomoCore.stop = stop;
        m.stopNetworkWatcher();
      }
    });
  }
  for (const outcome of ['throw', 'reject', 'fail during proof', 'late rejection', 'lost validation', 'success']) {
    await test('fail() recovery settles without self-queueing: ' + outcome, async () => {
      const manager = await live();
      let evaluations = 0, proofs = 0;
      manager.evaluateAndApply = async () => {
        if (++evaluations > 1) return { action: NetworkAutoAction.KEEP };
        manager.fail('代理出口验证失败');
        return { action: NetworkAutoAction.ENABLE_CHAINED };
      };
      manager.control = async () => ({ ok: true });
      manager.verifyAndSelectInitialExit = async () => {
        proofs++;
        if (outcome === 'throw') throw Error('proof rejected');
        if (outcome === 'fail during proof') manager.fail('terminal failure');
        if (outcome === 'late rejection') {
          manager.fail('newer failure');
          throw Error('stale proof rejected');
        }
        if (outcome === 'lost validation') setNet({ netId: 1, bearer: 1, ssid: 'fixture-wifi', validated: false });
        return outcome !== 'reject';
      };
      await manager.applyAutomationNow(false);
      await ticks();
      await manager.networkEvaluationTail;
      assert.equal(evaluations, 1, 'the recovery drain must not re-enter the same failed evaluation');
      assert.equal(proofs, 1);
      assert.equal(manager.busy, false);
      assert.equal(manager.pendingNetworkEvaluation, null);
      assert.equal(manager.pendingAutomationEval, false);
      if (outcome === 'success') {
        assert.equal(manager.state, state.RUNNING);
        assert.equal(manager.snapshot.verifiedExitReady, true);
        assert.equal(manager.snapshot.approvedDirectNetworkId, 1);
      } else {
        assert.equal(manager.state, state.ERROR);
        terminal(manager);
        if (outcome === 'late rejection') assert.equal(manager.snapshot.lastError, 'newer failure');
      }
      manager.stopNetworkWatcher();
    });
  }
  for (const cause of ['new error', 'same error', 'validation revoked', 'watcher stopped']) {
    await test('controller acknowledgement is not egress approval: ' + cause, async () => {
      const manager = await live();
      manager.fail('当前网络需要代理');
      manager.evaluateAndApply = async () => ({ action: NetworkAutoAction.ENABLE_STANDARD });
      manager.control = async () => {
        if (cause === 'new error') manager.fail('terminal failure');
        if (cause === 'same error') manager.fail('当前网络需要代理');
        if (cause === 'validation revoked') setNet({ netId: 1, bearer: 1, ssid: 'fixture-wifi', validated: false });
        if (cause === 'watcher stopped') manager.stopNetworkWatcher();
        return { ok: true };
      };
      let proofs = 0;
      manager.verifyAndSelectInitialExit = async () => { proofs++; return true; };
      await manager.applyAutomationNow(false);
      assert.equal(proofs, 0);
      terminal(manager);
      if (cause === 'new error') assert.equal(manager.snapshot.lastError, 'terminal failure');
      manager.stopNetworkWatcher();
    });
  }
  for (const stage of ['controller', 'proof']) {
    await test('connectivity recheck during ' + stage + ' cannot authorize recovery', async () => {
      const manager = await live();
      let proofs = 0;
      try {
        manager.fail('当前网络需要代理');
        manager.evaluateAndApply = async () => ({ action: NetworkAutoAction.ENABLE_STANDARD });
        manager.control = async () => {
          if (stage === 'controller') connection.getNetCapabilitiesSync = checkingCapabilities;
          return { ok: true };
        };
        manager.verifyAndSelectInitialExit = async () => {
          proofs++;
          connection.getNetCapabilitiesSync = checkingCapabilities;
          return true;
        };
        await manager.applyAutomationNow(false);
        assert.equal(proofs, stage === 'controller' ? 0 : 1);
        terminal(manager);
      } finally {
        connection.getNetCapabilitiesSync = readCapabilities;
        manager.stopNetworkWatcher();
      }
    });
    await test('superseded ' + stage + ' recovery cannot consume the new network observation', async () => {
      const manager = await live();
      manager.fail('当前网络需要代理');
      manager.evaluateAndApply = async () => ({ action: NetworkAutoAction.ENABLE_CHAINED });
      manager.control = async () => {
        if (stage === 'controller') manager.beginNetworkChange(false);
        return { ok: true };
      };
      let proofs = 0;
      manager.verifyAndSelectInitialExit = async () => {
        proofs++;
        manager.beginNetworkChange(false);
        return true;
      };
      await manager.applyAutomationNow(false);
      await ticks();
      assert.equal(proofs, stage === 'controller' ? 0 : 1);
      assert.equal(manager.networkObservationSettled, false);
      assert.equal(manager.pendingAutomationEval, true);
      assert.equal(manager.snapshot.networkTransitionPending, true);
      blocked(manager);
      manager.control = async () => ({ ok: true });
      manager.verifyAndSelectInitialExit = async () => true;
      await manager.handleNetworkChange(watcher.queryCurrentEnvironment());
      assert.equal(manager.snapshot.verifiedExitReady, true);
      assert.equal(manager.snapshot.networkTransitionPending, false);
      manager.stopNetworkWatcher();
    });
  }
  await test('a manual selection preempts a scheduled retry and ignores its late callback', async () => {
    const m = await live();
    m.verifyAndSelectInitialExit = async () => false;
    cellular();
    await settle(m);
    const stale = timers.get(m.networkRetryTimer);
    let recoveries = 0;
    m.mode = mode.STANDARD;
    m.recoverFromErrorForSelection = async () => { recoveries++; return false; };
    assert.equal(await m.selectNode('G', 'B'), false);
    assert.equal(recoveries, 1);
    assert.equal(timers.size, 0);
    stale.callback();
    await ticks();
    terminal(m);
    m.stopNetworkWatcher();
  });
  await test('orphaned STARTING is bounded, STOPPING releases the transition immediately', async () => {
    for (const next of [state.STARTING, state.STOPPING]) {
      wifi(1, 'start');
      const m = await live();
      m.evaluateAndApply = async () => { m.state = m.snapshot.state = next; return { action: 'keep' }; };
      cellular();
      await settle(m);
      if (next === state.STARTING) {
        assert.ok(timers.has(m.networkRetryTimer));
        await settle(m);
      }
      terminal(m);
      m.stopNetworkWatcher();
    }
  });
  await test('only a confirmed manual stop can authorize the settled direct network', async () => {
    const stop = MihomoCore.stop;
    try {
      for (const ok of [false, true]) {
        const m = await live();
        MihomoCore.stop = () => ({ ok });
        await m.disable();
        assert.equal(m.snapshot.networkTransitionPending, false);
        assert.equal(m.snapshot.verifiedExitReady, false);
        if (ok) {
          assert.equal(m.snapshot.state, state.IDLE);
          assert.equal(m.snapshot.approvedDirectNetworkId, watcher.currentNetId());
        } else {
          assert.equal(m.snapshot.state, state.ERROR);
          terminal(m);
        }
        m.stopNetworkWatcher();
      }
    } finally { MihomoCore.stop = stop; }
  });
  await test('new raw event invalidates old proof even on a same-key bounce', async () => {
    const m = await live();
    let rejectProof;
    m.verifyAndSelectInitialExit = () => new Promise((resolve, reject) => { rejectProof = reject; });
    cellular();
    flush();
    await ticks();
    const epoch = m.networkHandoffEpoch;
    callbacks.netLost({ netId: 2 });
    assert.ok(m.networkHandoffEpoch > epoch);
    rejectProof(Error('obsolete proof'));
    await m.networkEvaluationTail;
    assert.equal(m.networkObservationSettled, false);
    assert.equal(m.snapshot.networkTransitionPending, true);
    assert.equal(m.state, state.RUNNING);
    blocked(m);
    m.verifyAndSelectInitialExit = async () => true;
    await settle(m);
    assert.equal(m.snapshot.networkTransitionPending, false);
    assert.equal(m.snapshot.verifiedExitReady, true);
    m.stopNetworkWatcher();
  });
  await test('a stopped watcher cannot commit queued work or a late proof', async () => {
    const m = await live();
    let finish;
    m.verifyAndSelectInitialExit = () => new Promise(resolve => { finish = resolve; });
    cellular();
    flush();
    await ticks();
    watcher.refreshNow();
    m.stopNetworkWatcher();
    finish(true);
    await m.networkEvaluationTail;
    terminal(m);
  });
  console.log('Cycle 20 handoff tests passed.');
})().catch(error => { console.error(error); process.exitCode = 1; });
