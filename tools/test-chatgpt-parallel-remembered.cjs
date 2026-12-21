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

let environment = { netId: 17, bearer: 2, ssid: '' };
const log = { info() {}, debug() {}, warn() {}, error() {}, fatal() {} };
const connection = {
  NetBearType: { BEARER_WIFI: 1, BEARER_CELLULAR: 2, BEARER_ETHERNET: 3 },
  getDefaultNetSync: () => ({ netId: environment.netId }),
  getNetCapabilitiesSync: () => ({ bearerTypes: [environment.bearer] }),
  createNetConnection: () => ({ on() {}, register(callback) { callback(null); }, unregister(callback) { callback(null); } })
};
const kit = {
  '@kit.ArkUI': {},
  '@kit.ArkGraphics2D': {},
  '@kit.ArkWeb': { webview: { ProxyConfig: class {}, ProxyController: {} } },
  '@kit.NetworkKit': { connection, http: {
    RequestMethod: { GET: 'GET', HEAD: 'HEAD', PUT: 'PUT' },
    HttpDataType: { STRING: 'STRING' }, createHttp: () => ({})
  } },
  '@kit.ConnectivityKit': { wifiManager: { getLinkedInfoSync: () => ({ ssid: environment.ssid }) } },
  '@kit.BasicServicesKit': { systemDateTime: { TimeType: { STARTUP: 0 }, getUptime: () => Date.now() } },
  '@kit.PerformanceAnalysisKit': { hilog: log },
  '@kit.CoreFileKit': { fileIo: { OpenMode: {}, unlinkSync() {}, accessSync() { return false; } } },
  '@kit.ArkTS': { util: { generateRandomUUID: () => 'parallel-remembered-test', TextEncoder, TextDecoder } },
  'libmihomo.so': { default: {} }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.hasOwn(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const proxyManagerSource = fs.readFileSync(path.join(root, 'proxy/core/ProxyManager.ets'), 'utf8');
const { ProxyManagerImpl, STARTUP_TOTAL_BUDGET_MS, COLD_BOOT_VERIFY_RETRY_BUDGET_MS } =
  require(path.join(root, 'proxy/core/ProxyManager.ets'));
const { ProxyRuntimeState, ProxyMode } = require(path.join(root, 'contracts/ProxyContracts.ets'));
let checks = 0;

function check(value, message) {
  assert.ok(value, message);
  checks++;
}

function equal(actual, expected, message) {
  assert.equal(actual, expected, message);
  checks++;
}

function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}

function fixture(options = {}) {
  environment = { netId: 17, bearer: 2, ssid: '' };
  const manager = new ProxyManagerImpl(log);
  manager.state = ProxyRuntimeState.RUNNING;
  manager.lifecycleGeneration = 7;
  manager.networkHandoffEpoch = 4;
  manager.networkObservationSettled = true;
  manager.poolTasksStopped = false;
  manager.mode = ProxyMode.STANDARD;
  manager.autoSwitchEnabled = true;
  manager.snapshot.state = ProxyRuntimeState.RUNNING;
  manager.snapshot.mode = ProxyMode.STANDARD;
  manager.snapshot.activeGroup = 'EXIT';
  manager.snapshot.activeNode = '';
  manager.snapshot.networkTransitionPending = true;
  manager.snapshot.verifiedExitReady = false;
  manager.lastVerifiedRememberedNetworkKey = options.previousKey || '';
  manager.bootPlanCache = { targetGroup: 'EXIT', candidates: ['remembered', 'warm-a', 'warm-b'] };
  manager.stickyHealth.getLastGoodNode = () => 'remembered';
  manager.stickyHealth.eligible = () => true;
  manager.stickyHealth.recordChainProbe = () => {};
  manager.stickyHealth.observeActive = () => {};
  manager.stickyHealth.recordProbe = () => {};
  manager.routeCurrent = (generation, epoch, id) => generation === manager.lifecycleGeneration &&
    epoch === manager.networkHandoffEpoch && id === environment.netId && !manager.poolTasksStopped;
  manager.applyStickyTopologyIfChanged = () => {};
  manager.observeRememberedRoute = () => {};
  manager.preferredBootChainName = manager.preferredBootPlainNode = () => '';
  manager.raceOrder = candidates => candidates.slice();
  manager.bestLiveSample = rows => {
    const valid = rows.filter(row => row.delay > 0).sort((left, right) => left.delay - right.delay);
    return valid.length > 0 ? valid[0] : null;
  };
  manager.tierForName = () => 0;
  manager.recordMeasuredDelay = () => {};
  manager.updateActiveSnapshot = name => { manager.snapshot.activeNode = name; };
  manager.clearSelectionErrors = () => {};
  manager.publish = (_state, verified) => {
    if (verified === true) { manager.snapshot.verifiedExitReady = true; }
  };
  manager.persistStickyState = () => {};
  manager.schedulePostBootPoolReplenish = () => {};
  manager.schedulePostBootSilentWarmup = () => {};
  manager.schedulePendingLifecycleDrain = () => {};
  manager.logInfo = () => {};
  manager.logWarn = () => {};
  manager.selectVerifiedRoute = async (_group, name, generation, epoch, id) => {
    if (!manager.routeCurrent(generation, epoch, id)) { return -1; }
    manager.verifiedRoute = name;
    return options.proof === undefined || options.proof(name) ? 180 : -1;
  };
  return manager;
}

async function run() {
  {
    const manager = fixture({ previousKey: 'wifi:previous' });
    manager.tryHandoffPlan = async () => false;
    let coldBootRaces = 0;
    manager.runAutoSelectInternal = async (initial, generation, concurrency, probeTimeoutMs,
      targetSuccesses, graceAfterFirstMs, firstWaveSize, totalBudgetMs) => {
      assert.equal(initial, true);
      assert.equal(generation, manager.lifecycleGeneration);
      assert.equal(totalBudgetMs, undefined,
        'verification leaves the startup budget to runAutoSelectInternal default');
      coldBootRaces++;
      return true;
    };
    equal(STARTUP_TOTAL_BUDGET_MS, 10000,
      'the full cold-boot race retains a ten-second shared budget for cellular 2-hop probes');
    equal(COLD_BOOT_VERIFY_RETRY_BUDGET_MS, 5500,
      'the single cold-boot retry stays within its 5.5-second proof budget');
    check(/totalBudgetMs: number = initial \? STARTUP_TOTAL_BUDGET_MS : MANUAL_TOTAL_BUDGET_MS/.test(proxyManagerSource),
      'cold boot uses ten seconds while manual auto-select keeps its seven-and-a-half-second budget');
    equal(await manager.tryPipelinedRememberedBoot(7), false,
      'a failed fast handoff remains unverified and returns control to startup orchestration');
    equal(await manager.verifyAndSelectInitialExit(7), true,
      'startup orchestration then falls through to cold-boot selection');
    equal(coldBootRaces, 1,
      'failed handoff reaches the verified cold-boot race and its bounded retry policy');
    console.log('PASS failed cross-bearer handoff falls through to the ten-second cold-boot race');
  }

  {
    const manager = fixture();
    manager.bootPlanCache.candidates = ['remembered', 'warm-a', 'warm-b', 'warm-c', 'warm-d'];
    const pendingPrimary = deferred();
    const started = [];
    manager.probeDelay = name => {
      started.push(name);
      return Promise.resolve(name === 'warm-a' ? 80 : 120);
    };
    manager.selectVerifiedRoute = async (_group, name) => {
      const result = await pendingPrimary.promise;
      manager.verifiedRoute = name;
      return result;
    };
    const result = manager.tryPipelinedRememberedBoot(7);
    equal(started.length, 0, 'cross-bearer handoff gives the primary proof a head start');
    await new Promise(resolve => setTimeout(resolve, 320));
    equal(started.length, 3, 'cross-bearer reserve probes are capped at three');
    equal(started[0], 'warm-a', 'first reserve delay starts in the initial handoff wave');
    equal(manager.snapshot.verifiedExitReady, false, 'controller samples alone never open the egress gate');
    pendingPrimary.resolve(180);
    const verified = await Promise.race([result, new Promise(resolve => setTimeout(() => resolve(false), 1500))]);
    equal(verified, true, 'the fresh primary proof wins without waiting for reserve delays');
    equal(manager.verifiedRoute, 'remembered', 'the primary route receives the end-to-end proof');
    equal(manager.snapshot.verifiedExitReady, false,
      'handoff selection returns to startCore before the gate can be committed');
    console.log('PASS cross-bearer handoff delays and caps reserves behind the primary proof');
  }

  {
    const manager = fixture();
    manager.bootPlanCache.candidates = ['remembered', 'warm-a', 'warm-b', 'warm-c', 'warm-d', 'warm-e'];
    const started = [];
    let proofCalls = 0;
    let cancelledAt = 0;
    let retryAt = 0;
    manager.probeDelay = async name => { started.push(name); return -1; };
    manager.selectVerifiedRoute = async (_group, name, _generation, _epoch, _netId, _timeoutMs, deadline) => {
      proofCalls++;
      if (proofCalls === 1) {
        return new Promise(resolve => deadline.attach(() => { cancelledAt = Date.now(); resolve(-1); }));
      }
      retryAt = Date.now();
      manager.verifiedRoute = name;
      return 180;
    };
    const result = manager.tryPipelinedRememberedBoot(7);
    equal(started.length, 0, 'reserve delays do not launch in the primary start tick');
    const verified = await Promise.race([result, new Promise(resolve => setTimeout(() => resolve(false), 2000))]);
    equal(verified, true, 'fast failed reserves cancel and recover the primary after bearer settling');
    equal(started.length, 3, 'only three failed reserves run during the handoff');
    equal(proofCalls, 2, 'the remembered primary receives exactly one settled retry');
    check(retryAt - cancelledAt >= 500, 'retry waits the 500ms handoff settle interval');
    console.log('PASS fast reserve failures cancel the stalled HEAD and retry once after settling');
  }

  {
    const manager = fixture();
    const realNow = Date.now;
    let elapsed = 0;
    let proofBudget = 0;
    Date.now = () => realNow() + elapsed;
    manager.probeDelay = async () => -1;
    manager.selectVerifiedRoute = async (_group, name, _generation, _epoch, _netId, timeoutMs) => {
      proofBudget = timeoutMs;
      elapsed = 3400;
      manager.verifiedRoute = name;
      return 180;
    };
    try {
      equal(await manager.tryPipelinedRememberedBoot(7), true,
        'a freshly proved remembered cellular route may exceed the same-bearer fast cap');
      equal(proofBudget, 8500, 'cellular remembered-route proof uses the bounded cross-bearer window');
      equal(manager.snapshot.verifiedExitReady, false,
        'the successful proof still leaves final gate approval to startup orchestration');
    } finally {
      Date.now = realNow;
    }
    console.log('PASS cellular remembered-route proof survives the 3.2-second same-bearer cap');
  }

  {
    const manager = fixture({ previousKey: 'cellular' });
    const realNow = Date.now;
    let elapsed = 0;
    let proofBudget = 0;
    Date.now = () => realNow() + elapsed;
    manager.probeDelay = async () => -1;
    manager.selectVerifiedRoute = async (_group, _name, _generation, _epoch, _netId, timeoutMs) => {
      proofBudget = timeoutMs;
      elapsed = 3400;
      return 180;
    };
    try {
      equal(await manager.tryPipelinedRememberedBoot(7), false,
        'same-bearer proof still rejects a route beyond its health cap');
      equal(proofBudget, 3200, 'same-bearer handoff retains its 3.2-second total wall limit');
    } finally {
      Date.now = realNow;
    }
    console.log('PASS same-bearer proof retains its strict wall limit');
  }

  {
    const manager = fixture({ previousKey: 'cellular' });
    manager.mode = manager.snapshot.mode = ProxyMode.CHAINED;
    manager.snapshot.networkTransitionPending = false;
    const rememberedChain = '落地出口 | fixture | route-a';
    manager.bootPlanCache = { targetGroup: 'EXIT', candidates: [rememberedChain] };
    manager.stickyHealth.getLastGoodNode = () => rememberedChain;
    let comparisons = 0;
    let proofBudget = 0;
    manager.probeDelay = async () => { comparisons++; return 100; };
    manager.selectVerifiedRoute = async (_group, _name, _generation, _epoch, _netId, timeoutMs) => {
      proofBudget = timeoutMs;
      await new Promise(resolve => setTimeout(resolve, 1));
      return 180;
    };
    equal(await manager.tryPipelinedRememberedBoot(7), true,
      'a fresh remembered CHAINED proof completes on cellular cold start');
    equal(comparisons, 0, 'CHAINED remembered proof owns the bearer without comparison probes');
    equal(proofBudget, 3500, 'cold-start remembered HEAD gets the 3.5-second proof budget');
    console.log('PASS CHAINED remembered boot skips parallel delay comparisons');
  }

  {
    const manager = fixture({ previousKey: 'cellular' });
    let handoffCalls = 0;
    let raced = false;
    manager.tryHandoffPlan = async () => { handoffCalls++; return true; };
    manager.runAutoSelectInternal = async () => { raced = true; return true; };
    equal(await manager.tryPipelinedRememberedBoot(7), true, 'same-bearer handoff retains slot-0 path');
    equal(handoffCalls, 1, 'same-bearer calls the existing remembered proof path');
    equal(raced, false, 'same-bearer does not enter the parallel fallback race');
    console.log('PASS same-bearer boot preserves the existing remembered slot-0 proof');
  }

  {
    const manager = fixture({ proof: () => false });
    manager.probeDelay = async () => -1;
    equal(await manager.tryPipelinedRememberedBoot(7), false, 'all failed candidates report no verified route');
    equal(manager.snapshot.verifiedExitReady, false, 'all failed candidates keep the gate closed');
    console.log('PASS all-failing candidates remain fail-closed');
  }

  {
    const manager = fixture();
    manager.snapshot.networkTransitionPending = false;
    const delayed = deferred();
    manager.probeDelay = () => delayed.promise;
    manager.selectVerifiedRoute = async (_group, name) => {
      await new Promise(resolve => setTimeout(resolve, 2));
      manager.verifiedRoute = name;
      return 180;
    };
    const result = await Promise.race([manager.tryPipelinedRememberedBoot(7),
      new Promise(resolve => setTimeout(() => resolve(false), 100))]);
    equal(result, true, 'fresh remembered proof opens without waiting for the delay comparison');
    equal(manager.verifiedRoute, 'remembered', 'the remembered slot still receives fresh verification');
    delayed.resolve(200);
    await new Promise(resolve => setImmediate(resolve));
    console.log('PASS remembered boot opens immediately while comparison remains in background');
  }

  {
    const manager = fixture({ previousKey: 'wifi:fixture' });
    const delayed = deferred();
    const proved = [];
    manager.probeDelay = name => name === 'remembered' ? delayed.promise : Promise.resolve(100);
    manager.selectVerifiedRoute = async (_group, name) => { proved.push(name); return 200; };
    const result = manager.tryPipelinedRememberedBoot(7);
    equal(manager.lifecycleGeneration, 7, 'race starts under the current lifecycle generation');
    manager.networkHandoffEpoch++;
    environment = { netId: 18, bearer: 2, ssid: '' };
    delayed.resolve(50);
    equal(await result, false, 'stale bearer epoch/netId cannot complete the cross-bearer race');
    equal(proved.length <= 1 && proved.every(name => name === 'remembered'), true, 'stale reserve samples never reach route verification');
    equal(manager.snapshot.verifiedExitReady, false, 'stale bearer transition cannot reopen the gate');
    console.log('PASS stale bearer epoch/netId cannot reopen a newer route');
  }

  {
    const manager = fixture();
    const delayed = deferred();
    const proved = [];
    manager.probeDelay = name => name === 'remembered' ? delayed.promise : Promise.resolve(100);
    manager.selectVerifiedRoute = async (_group, name) => { proved.push(name); return 200; };
    const result = manager.tryPipelinedRememberedBoot(7);
    manager.lifecycleGeneration++;
    delayed.resolve(50);
    equal(await result, false, 'stale lifecycle generation cannot complete the race');
    equal(proved.length <= 1 && proved.every(name => name === 'remembered'), true, 'stale lifecycle samples never reach route verification');
    equal(manager.snapshot.verifiedExitReady, false, 'stale lifecycle cannot reopen the gate');
    console.log('PASS stale lifecycle generation remains fail-closed');
  }

  for (const retryResult of [180, -1]) {
    const manager = fixture();
    let proofs = 0;
    manager.probeDelay = async () => -1;
    manager.selectVerifiedRoute = async (_group, _name, _generation, _epoch, _netId, timeoutMs) => {
      proofs++;
      if (proofs === 1) { return -1; }
      equal(timeoutMs, 3500, 'settled retry has the bounded remembered proof budget');
      return retryResult;
    };
    equal(await manager.tryPipelinedRememberedBoot(7), retryResult > 0,
      'an early primary failure waits for the reserve outcome before one settled retry');
    equal(proofs, 2, 'even a failed settled retry is attempted only once');
    equal(manager.snapshot.verifiedExitReady, false, 'a retry never independently opens the gate');
  }

  {
    const manager = fixture();
    let proofs = 0;
    manager.probeDelay = async () => -1;
    manager.selectVerifiedRoute = async () => {
      proofs++;
      if (proofs === 1) { return -1; }
      manager.networkHandoffEpoch++;
      return 180;
    };
    equal(await manager.tryPipelinedRememberedBoot(7), false,
      'a newer epoch during the settled retry rejects even a successful proof');
    equal(manager.snapshot.activeNode, '', 'stale retry cannot publish a route');
  }

  {
    const manager = fixture();
    let proofs = 0;
    manager.probeDelay = async () => -2;
    manager.selectVerifiedRoute = async () => { proofs++; return -1; };
    equal(await manager.tryPipelinedRememberedBoot(7), false, 'cancelled reserves stay fail-closed');
    equal(proofs, 1, 'cancellation is not a fast dial failure and does not trigger a retry');
  }

  console.log('PASS ' + checks + ' assertions');
}

run().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
