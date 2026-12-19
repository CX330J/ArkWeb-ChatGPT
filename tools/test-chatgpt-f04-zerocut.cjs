'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const callbacks = {};
const log = { info() {}, debug() {}, warn() {}, error() {}, fatal() {} };
const connection = {
  NetBearType: { BEARER_WIFI: 1, BEARER_CELLULAR: 2, BEARER_ETHERNET: 3 },
  getDefaultNetSync: () => ({ netId: 1 }),
  getNetCapabilitiesSync: () => ({ bearerTypes: [1] }),
  createNetConnection: () => ({
    on(name, callback) { callbacks[name] = callback; },
    register(callback) { callback(null); },
    unregister(callback) { callback(null); }
  })
};
const kit = {
  '@kit.ArkUI': {}, '@kit.ArkGraphics2D': {},
  '@kit.ArkWeb': { webview: { ProxyConfig: class {}, ProxyController: {} } },
  '@kit.NetworkKit': { connection, http: {
    RequestMethod: { GET: 'GET', PUT: 'PUT' }, HttpDataType: { STRING: 'STRING' }, createHttp: () => ({})
  } },
  '@kit.ConnectivityKit': { wifiManager: { getLinkedInfoSync: () => ({ ssid: 'fixture' }) } },
  '@kit.BasicServicesKit': { systemDateTime: { TimeType: { STARTUP: 0 }, getUptime: () => Date.now() } },
  '@kit.PerformanceAnalysisKit': { hilog: log },
  '@kit.CoreFileKit': { fileIo: {
    OpenMode: {}, unlinkSync() {}, accessSync() { return false; }
  } },
  '@kit.ArkTS': { util: { generateRandomUUID: () => 'fixture-random', TextEncoder, TextDecoder } },
  'libmihomo.so': { default: {} }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.hasOwn(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const { WebEgressGate } = require(path.join(root, 'proxy/core/WebEgressGate.ets'));
const { ProxyManagerImpl } = require(path.join(root, 'proxy/core/ProxyManager.ets'));
const { ProxyDiagnostics } = require(path.join(root, 'proxy/core/ProxyDiagnostics.ets'));
const { ProxyMode, ProxyRuntimeState } = require(path.join(root, 'contracts/ProxyContracts.ets'));
let assertions = 0;
function check(value, message) { assert.ok(value, message); assertions++; }
function equal(actual, expected, message) { assert.equal(actual, expected, message); assertions++; }
function fixture() {
  const manager = new ProxyManagerImpl(log);
  manager.lifecycleGeneration = 7;
  manager.state = ProxyRuntimeState.RUNNING;
  manager.mode = ProxyMode.CHAINED;
  manager.snapshot.state = ProxyRuntimeState.RUNNING;
  manager.snapshot.mode = ProxyMode.CHAINED;
  manager.snapshot.verifiedExitReady = true;
  manager.snapshot.activeGroup = 'G';
  manager.snapshot.activeNode = 'A';
  manager.snapshot.controllerPort = 22;
  manager.snapshot.mixedPort = 33;
  manager.filesDir = '/fixture/';
  manager.verifiedNetworkEpoch = 0;
  manager.routeCurrent = () => true;
  manager.writeYamlAtomically = async () => {};
  manager.renameYamlCandidate = async () => {};
  manager.applyKernelConfig = async () => true;
  manager.fetchGroupMembersDetailed = async () => ({ ok: true, members: ['A'] });
  manager.writeRoute = async () => 55;
  manager.applyChainPolicy = () => {};
  manager.applyAutoScheduleValues = () => {};
  manager.restoreValidatedPool = () => {};
  manager.recordAppliedPool = () => {};
  manager.updateActiveSnapshot = () => {};
  manager.clearSelectionErrors = () => {};
  manager.publish = () => {};
  manager.reconcileNetwork = () => {};
  manager.schedulePendingLifecycleDrain = () => {};
  manager.stickyHealth.observeActive = () => {};
  const cfg = () => ({
    candidateSettings: { chainAdvanced: {} }, candidateNodes: [], candidateYaml: 'fixture',
    candidateRevision: manager.selectionRevision, controllerPort: 22, mixedPort: 33,
    exitGroup: 'G', signature: 'candidate'
  });
  return { manager, cfg };
}

(async () => {
  const oldBegin = WebEgressGate.beginHandoff;
  const oldRecord = ProxyDiagnostics.record;
  let handoffs = 0;
  const events = [];
  WebEgressGate.beginHandoff = () => { handoffs++; };
  ProxyDiagnostics.record = (event) => { events.push(event); };
  try {
    for (const statusCode of [405, 501]) {
      events.length = 0;
      const { manager, cfg } = fixture();
      let requests = 0;
      manager.control = async (requestPath, method, body) => {
        requests++;
        equal(requestPath, '/configs?force=false', 'probe uses configs route');
        equal(method, 'PUT', 'probe checks PUT capability');
        equal(JSON.parse(body).path, 'codex-hot-reload-capability-probe', 'probe uses the safe relative sentinel');
        return { ok: false, statusCode, body: '' };
      };
      equal(await manager.hotReloadConfig(cfg(), true), false, statusCode + ' returns without reload');
      equal(handoffs, 0, statusCode + ' causes zero route cuts');
      equal(manager.hotReloadSupported, false, statusCode + ' is cached unsupported');
      equal(manager.lastHotReloadRejectReason, 'unsupported' + statusCode, 'unsupported reason stays sticky');
      equal(events.filter((event) => event === 'hot_reload_unsupported').length, 1,
        statusCode + ' rejection is recorded once');
      equal(await manager.hotReloadConfig(cfg(), true), false, 'subsequent refill is skipped');
      equal(requests, 1, 'subsequent refill makes no controller request');
      equal(handoffs, 0, 'subsequent refill still causes zero route cuts');
      equal(events.filter((event) => event === 'hot_reload_unsupported').length, 1,
        'subsequent refill does not duplicate rejection diagnostics');
    }

    const { manager, cfg } = fixture();
    const requests = [];
    manager.control = async (requestPath, method, body) => {
      requests.push({ requestPath, method, body });
      return { ok: false, statusCode: 400, body: 'path is not a absolute path' };
    };
    manager.applyKernelConfig = async () => true;
    manager.fetchGroupMembersDetailed = async () => ({ ok: true, members: ['A'] });
    manager.writeRoute = async () => 55;
    equal(await manager.hotReloadConfig(cfg(), true), true, 'supported route completes a verified reload');
    equal(requests.length, 1, 'capability probe is issued once');
    equal(handoffs, 1, 'supported route still gates for the actual reload');
    equal(manager.hotReloadSupported, true, 'supported route remains enabled');
    equal(manager.hotReloadCapabilityChecked, true, 'supported capability is cached for this generation');
    equal(await manager.hotReloadConfig(cfg(), true), true, 'a later reload still succeeds');
    equal(requests.length, 1, 'cached capability avoids a second probe');
    equal(handoffs, 2, 'each real reload still uses the handoff gate');
    console.log('ChatGPT F-04 zero-cut: ' + assertions + ' assertions passed.');
  } finally {
    WebEgressGate.beginHandoff = oldBegin;
    ProxyDiagnostics.record = oldRecord;
    Module._load = originalLoad;
  }
})().catch((error) => { console.error(error); process.exitCode = 1; });
