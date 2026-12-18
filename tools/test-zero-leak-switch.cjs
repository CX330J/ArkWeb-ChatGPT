'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const source = fs.readFileSync(harnessFile, 'utf8');
const entry = source.indexOf('(async () => {');
assert.ok(entry > 0);
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(source.slice(0, entry) +
  '\nmodule.exports = { root, kit, WebEgressGate, ProxyMode, ProxyRuntimeState, NetworkWatcher, managerFixture,' +
  ' stats: () => ({ nativeBlocks, lastNativeRoute, lastPauseFlag }) };',
  harnessFile);
const { root, kit, WebEgressGate, ProxyMode, ProxyRuntimeState, NetworkWatcher, managerFixture, stats } = harness.exports;
kit['@kit.NetworkKit'].http.RequestMethod.DELETE = 'DELETE';
const managerSource = fs.readFileSync(path.join(root, 'proxy/core/ProxyManager.ets'), 'utf8');
const nativeTestSource = fs.readFileSync(path.join(__dirname, 'test-web-egress-native.cpp'), 'utf8');

let passed = 0;
async function check(name, body) {
  await body();
  passed++;
  console.log('PASS ' + name);
}

(async () => {
  await WebEgressGate.initialize();

  await check('proxy-required ingress stays blocked when ArkWeb hardening fails', async () => {
    WebEgressGate.setAdvancedSecurityReady(false);
    assert.equal(WebEgressGate.open(true, 17892, 0, 'stable-ingress'), false);
    assert.equal(WebEgressGate.isOpen(), false);
    assert.equal(stats().lastNativeRoute, -1);
    WebEgressGate.setAdvancedSecurityReady(true);
  });

  await check('verified leaf changes keep one stable proxy ingress identity', async () => {
    const manager = await managerFixture();
    manager.snapshot.activeGroup = 'selector';
    manager.snapshot.activeNode = 'leaf-a';
    manager.snapshot.verifiedExitReady = true;
    manager.snapshot.mixedPort = 17892;
    manager.approvedNetworkKey = 'wifi-a';
    const oldKey = manager.protectedRouteKey();
    assert.ok(oldKey.length > 0);
    assert.equal(WebEgressGate.open(true, manager.snapshot.mixedPort, 0, oldKey), true);
    const before = stats().nativeBlocks;
    WebEgressGate.beginHandoff();
    manager.snapshot.verifiedExitReady = false;
    manager.snapshot.activeNode = 'leaf-b';
    manager.snapshot.verifiedExitReady = true;
    const newKey = manager.protectedRouteKey();
    assert.equal(newKey, oldKey);
    assert.equal(WebEgressGate.open(true, manager.snapshot.mixedPort, 0, newKey), true);
    assert.equal(stats().nativeBlocks, before + 1, 'pause is the only native gate operation');
    assert.equal(stats().lastPauseFlag, true);
    manager.stopNetworkWatcher();
  });

  await check('proxy ingress refuses to open without a verified identity', () => {
    assert.equal(WebEgressGate.open(true, 17892, 0, ''), false);
    assert.equal(WebEgressGate.isOpen(), false);
    assert.equal(stats().lastNativeRoute, -1);
  });

  await check('failed candidate and incumbent proof leave the proxy gate fail-closed', async () => {
    const manager = await managerFixture();
    manager.mode = ProxyMode.STANDARD;
    manager.snapshot.mode = ProxyMode.STANDARD;
    manager.snapshot.activeGroup = 'selector';
    manager.snapshot.activeNode = 'incumbent';
    manager.snapshot.verifiedExitReady = true;
    manager.snapshot.mixedPort = 17892;
    manager.approvedNetworkKey = 'wifi-a';
    assert.equal(WebEgressGate.open(true, 17892, 0, manager.protectedRouteKey()), true);
    manager.writeRoute = async () => -1;
    const switched = await manager.selectVerifiedRoute('selector', 'candidate',
      manager.lifecycleGeneration, manager.networkHandoffEpoch, NetworkWatcher.currentNetId());
    assert.equal(switched, -1);
    assert.equal(manager.snapshot.verifiedExitReady, false);
    assert.equal(manager.state, ProxyRuntimeState.ERROR);
    assert.equal(WebEgressGate.isOpen(), false);
    assert.equal(stats().lastNativeRoute, -1);
    manager.stopNetworkWatcher();
  });

  const manager = await managerFixture();
  const requests = [];
  manager.control = async (route, method) => {
    requests.push([route, method]);
    if (route === '/connections' && method === 'GET') {
      return { ok: false, body: '', error: 'controller unavailable' };
    }
    return { ok: true, body: '' };
  };

  await manager.closeConnectionsForDeadProxy('');
  assert.deepEqual(requests, [], 'missing identity cannot flush unrelated sessions');
  await manager.closeConnectionsForDeadProxy('dead-leaf');
  await check('failed GET /connections never triggers a global DELETE', () => {
    assert.deepEqual(requests, [['/connections', 'GET']]);
  });

  requests.length = 0;
  manager.control = async (route, method) => {
    requests.push([route, method]);
    if (route === '/connections' && method === 'GET') {
      return { ok: true, body: JSON.stringify({ connections: [
        { id: 'dead-id', chains: ['front', 'dead-leaf'] },
        { id: 'live-id', chains: ['other-leaf'] }
      ] }) };
    }
    return { ok: true, body: '' };
  };
  await manager.closeConnectionsForDeadProxy('dead-leaf');
  await check('emergency cleanup deletes only connection IDs proven to use the dead leaf', () => {
    assert.deepEqual(requests, [
      ['/connections', 'GET'],
      ['/connections/dead-id', 'DELETE']
    ]);
  });

  await check('production source has no global connections DELETE fallback', () => {
    assert.doesNotMatch(managerSource,
      /control\(\s*['"]\/connections['"]\s*,\s*http\.RequestMethod\.DELETE/);
    assert.match(managerSource, /control\(['"]\/connections\/['"]\s*\+/);
  });

  await check('selector membership sanitation excludes DIRECT fallback', () => {
    const configSource = fs.readFileSync(path.join(root, 'proxy/config/ConfigBuilder.ets'), 'utf8');
    assert.match(configSource, /function isBuiltinTarget[\s\S]*?return upper === 'REJECT' \|\| upper === 'REJECT-DROP';/);
    assert.match(configSource, /function rewriteChainGroupBlock[\s\S]*?m\.trim\(\)\.toUpperCase\(\) === 'DIRECT'/);
  });

  await check('native loopback test covers SSE and WebSocket continuity on leaf change', () => {
    assert.match(nativeTestSource, /establish live SSE and WebSocket-like proxy streams/);
    assert.match(nativeTestSource, /leaf switch preserves SSE and WebSocket streams without redial/);
  });

  manager.stopNetworkWatcher();
  console.log('RESULT passed=' + passed);
})().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
});
