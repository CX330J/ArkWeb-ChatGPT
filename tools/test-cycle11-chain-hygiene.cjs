// Cycle 11: proxy-chain stability, failover latency, bounded memory and
// code-cleanliness regression suite. Exercises the real ArkTS modules through
// the project's TypeScript transpile harness with pure in-memory fixtures.
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (mod, filename) => {
  mod._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const log = { info() {}, debug() {}, warn() {}, error() {}, fatal() {} };
const nativeStub = new Proxy({}, { get: () => () => ({ ok: true }) });
const kit = {
  '@kit.NetworkKit': {
    http: { RequestMethod: { GET: 'GET', POST: 'POST' } },
    connection: {
      NetBearType: { BEARER_WIFI: 1, BEARER_CELLULAR: 2, BEARER_ETHERNET: 3 },
      getDefaultNetSync: () => ({ netId: 1 }),
      getNetCapabilitiesSync: () => ({ bearerTypes: [1] }),
      createNetConnection: () => ({ on() {}, register() {}, unregister() {} })
    }
  },
  '@kit.PerformanceAnalysisKit': { hilog: log },
  '@kit.CoreFileKit': { fileIo: { OpenMode: {} } },
  '@kit.ArkTS': { util: { generateRandomUUID: () => 'cycle11-test' } },
  'libmihomo.so': { default: nativeStub }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.hasOwn(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const {
  StickyHealthController,
  PoolTier,
  DEFAULT_MOBILE_STICKY_POLICY,
  resolveLastGoodInPool
} = require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
const {
  buildChainedPool,
  sanitizeTransitLinesForMobile,
  buildLandingProxyLines,
  isValidBypassHost
} = require(path.join(root, 'proxy/chain/ChainBuilder.ets'));
const {
  composeFallbackOrder,
  scoreTransitForPool,
  POOL_SCORE_DEAD,
  POOL_SCORE_UNPROBED
} = require(path.join(root, 'proxy/chain/FallbackComposer.ets'));
const {
  validateChainPool,
  yamlScalar,
  ISSUE_LANDING_INVALID,
  ISSUE_DANGLING_DIALER_PROXY,
  ISSUE_DEPTH_3,
  ISSUE_PROTOCOL_GATE,
  ISSUE_DUPLICATE_NAME
} = require(path.join(root, 'proxy/chain/ChainValidator.ets'));
const {
  shouldUseFastBurst,
  computeNextHeartbeatDelayMs,
  isFastBurstConfirmed,
  computeFastConfirmWindowMs,
  formatCompactAutoPolicySummary,
  clampFastRetrySec,
  clampFastConfirmRounds,
  clampNormalIntervalSec,
  resolveFastFailoverConfig,
  FAST_RETRY_DEFAULT_SEC,
  FAST_CONFIRM_DEFAULT_ROUNDS,
  NORMAL_INTERVAL_DEFAULT_SEC,
  SWITCH_COOLDOWN_DEFAULT_SEC
} = require(path.join(root, 'proxy/chain/FastFailoverPolicy.ets'));
const { LandingProtocol, TransitSelectionMode } = require(path.join(root, 'contracts/ProxyContracts.ets'));

let passed = 0;
const tests = [];
function test(name, body) {
  tests.push([name, body]);
}

function meta(name, host, provider, tier) {
  return {
    name: name,
    frontName: 'front-' + name,
    frontHost: host,
    provider: provider || 'provider',
    tier: tier || PoolTier.NEAR
  };
}

function makeNode(name, opts) {
  const o = opts || {};
  const type = o.type || 'trojan';
  const server = o.server || 'transit.example.com';
  const port = o.port || 443;
  const lines = o.lines || [
    '- name: ' + name,
    '  type: ' + type,
    '  server: ' + server,
    '  port: ' + port,
    '  password: fixture-secret'
  ];
  return {
    name: name,
    type: type,
    server: server,
    port: port,
    lines: lines,
    airport: o.airport !== undefined ? o.airport : 'AirA',
    regionCode: o.regionCode || 'HK',
    regionLabel: o.regionLabel || 'HK',
    regionTier: 0,
    isNativeTag: false,
    delayMs: 0,
    alive: true
  };
}

function makeChainConfig(overrides) {
  const o = overrides || {};
  const landing = o.landing || {
    enabled: true,
    name: 'TestLanding',
    protocol: LandingProtocol.HTTP,
    server: '203.0.113.7',
    port: 443,
    username: 'user',
    passwordEncrypted: '',
    uuidOrSecretEncrypted: '',
    sni: '',
    skipCertVerify: false
  };
  return {
    enabled: true,
    transitMode: o.transitMode || TransitSelectionMode.AUTO_FALLBACK_POOL,
    pinnedTransitNode: o.pinnedTransitNode || '',
    landing: landing,
    probeTransitSeparately: false,
    consecutiveFailThreshold: 3,
    switchCooldownSeconds: 120,
    fallbackPoolSize: o.fallbackPoolSize !== undefined ? o.fallbackPoolSize : 60,
    maxSlotsPerSharedHost: o.maxSlotsPerSharedHost !== undefined ? o.maxSlotsPerSharedHost : 4,
    strictProtocolGate: o.strictProtocolGate === true,
    rejectOverseasQuic: true,
    bypassAirportDomains: o.bypassAirportDomains !== false
  };
}

function makeRow(name, opts) {
  const o = opts || {};
  return {
    name: name,
    server: o.server || ('srv-' + name),
    port: o.port !== undefined ? o.port : 443,
    country: o.country || 'C',
    isNear: o.isNear !== false,
    isTrojan: o.isTrojan === true,
    healthScore: o.healthScore !== undefined ? o.healthScore : 100,
    degraded: o.degraded === true,
    airport: o.airport || 'A'
  };
}

function makePair(transitName, chainName, transitLines, landingLines) {
  return {
    transitName: transitName,
    chainName: chainName,
    transitServer: 'transit.example.com',
    transitPort: 443,
    regionCode: 'HK',
    airport: 'A',
    isNear: true,
    transitYamlLines: transitLines,
    landingYamlLines: landingLines
  };
}

// ---------------------------------------------------------------------------
// StickyHealthController: bounded memory & state hygiene
// ---------------------------------------------------------------------------

test('Sticky setTopology prunes removed host reputation, stale history and expired timestamps', () => {
  let now = 1000;
  const sticky = new StickyHealthController(() => now, { ...DEFAULT_MOBILE_STICKY_POLICY });
  sticky.setTopology([meta('n1', 'host-a', 'A')], []);
  sticky.recordProbe('n1', 80);
  sticky.recordProbe('n1', -1);
  assert.equal(sticky.hostState.has('host-a'), true);
  sticky.abandoned.set('n1', now - 5000);
  sticky.quarantine.set('n1', now + 100);
  sticky.backoffUntil.set('n1', now - 1);
  sticky.setTopology([meta('n2', 'host-b', 'B')], []);
  assert.equal(sticky.hostState.has('host-a'), false);
  assert.equal(sticky.history.has('n1'), false);
  assert.equal(sticky.nodeState.has('n1'), false);
  assert.equal(sticky.abandoned.has('n1'), false);
  assert.equal(sticky.quarantine.has('n1'), false);
  assert.equal(sticky.backoffUntil.has('n1'), false);

  // Valid timestamps for live nodes survive; changing a node's front host
  // drops the old host reputation.
  sticky.setTopology([meta('n2', 'host-b', 'B')], []);
  sticky.recordProbe('n2', 90);
  assert.equal(sticky.hostState.has('host-b'), true);
  sticky.quarantine.set('n2', now - 10);
  sticky.abandoned.set('n2', now - 10);
  sticky.backoffUntil.set('n2', now + 100);
  sticky.setTopology([meta('n2', 'host-c', 'B')], []);
  assert.equal(sticky.hostState.has('host-b'), false);
  assert.equal(sticky.quarantine.has('n2'), true);
  assert.equal(sticky.abandoned.has('n2'), true);
  assert.equal(sticky.backoffUntil.has('n2'), true);
});

test('Sticky per-node maps stay strictly bounded while protecting the active route', () => {
  const now = 1000;
  const sticky = new StickyHealthController(() => now, { ...DEFAULT_MOBILE_STICKY_POLICY });
  const near = [];
  for (let i = 0; i < 600; i++) {
    near.push(meta('node-' + i, 'host-' + i, 'P' + i));
  }
  sticky.setTopology(near, []);
  sticky.observeActive('node-0', PoolTier.NEAR);
  for (let i = 0; i < 600; i++) {
    sticky.recordProbe('node-' + i, -1);
  }
  assert.ok(sticky.history.size <= 512);
  assert.ok(sticky.nodeState.size <= 512);
  assert.ok(sticky.backoffUntil.size <= 512);
  assert.ok(sticky.hostState.size <= 512);
  assert.equal(sticky.history.has('node-0'), true);
  assert.equal(sticky.nodeState.has('node-0'), true);
});

test('Sticky trimProbeHistory deterministically clears transient probe/cooldown state', () => {
  let now = 2000;
  const sticky = new StickyHealthController(() => now, { ...DEFAULT_MOBILE_STICKY_POLICY });
  sticky.setTopology([meta('n1', 'h1', 'A'), meta('n2', 'h2', 'B')], []);
  sticky.observeActive('n1', PoolTier.NEAR);
  sticky.recordProbe('n1', 80);
  sticky.recordProbe('n2', -1);
  sticky.activeFailRounds = 2;
  sticky.probePhase = 1;
  sticky.warmReserveCursor = 5;
  sticky.warmExplorerCursor = 4;
  sticky.warmSlotCount = 3;
  sticky.stage = 'reserve-probing';
  sticky.nearRecoveredAt = 1234;
  sticky.abandoned.set('n2', now);
  sticky.quarantine.set('n2', now);
  sticky.backoffUntil.set('n2', now + 100);
  const revisionBefore = sticky.getDelayRevision();
  now = 2100;
  sticky.trimProbeHistory();
  assert.deepEqual([...sticky.history.keys()], ['n1']);
  assert.equal(sticky.nodeState.size, 0);
  assert.equal(sticky.hostState.size, 0);
  assert.equal(sticky.abandoned.size, 0);
  assert.equal(sticky.quarantine.size, 0);
  assert.equal(sticky.backoffUntil.size, 0);
  assert.deepEqual(sticky.getLastGoodNodes(), ['n1']);
  assert.equal(sticky.getLastGoodNode(), 'n1');
  assert.equal(sticky.activeFailRounds, 0);
  assert.equal(sticky.probePhase, 0);
  assert.equal(sticky.warmReserveCursor, 0);
  assert.equal(sticky.warmExplorerCursor, 0);
  assert.equal(sticky.warmSlotCount, 0);
  assert.equal(sticky.getStage(), 'near-only');
  assert.equal(sticky.nearRecoveredAt, 0);
  assert.equal(sticky.lastSwitchAt, now);
  assert.ok(sticky.getDelayRevision() > revisionBefore);
});

test('Sticky reset() drops topology, route, maps and transient state deterministically', () => {
  let now = 3000;
  const sticky = new StickyHealthController(() => now, { ...DEFAULT_MOBILE_STICKY_POLICY });
  sticky.setTopology([meta('n1', 'h1', 'A')], [meta('f1', 'h2', 'B', PoolTier.FAR)]);
  sticky.observeActive('n1', PoolTier.NEAR);
  sticky.recordProbe('n1', 80);
  sticky.recordProbe('n1', -1);
  sticky.onNetworkChanged(false);
  sticky.activeFailRounds = 2;
  sticky.probePhase = 1;
  sticky.warmReserveCursor = 2;
  sticky.warmExplorerCursor = 2;
  sticky.warmSlotCount = 2;
  sticky.stage = 'reserve-probing';
  sticky.nearRecoveredAt = 55;
  sticky.abandoned.set('n1', now);
  sticky.quarantine.set('n1', now);
  sticky.backoffUntil.set('n1', now + 100);
  const revisionBefore = sticky.getDelayRevision();
  now = 3100;
  sticky.reset();
  assert.equal(sticky.topology.size, 0);
  assert.equal(sticky.nearPool.length, 0);
  assert.equal(sticky.farPool.length, 0);
  assert.equal(sticky.history.size, 0);
  assert.equal(sticky.nodeState.size, 0);
  assert.equal(sticky.hostState.size, 0);
  assert.equal(sticky.abandoned.size, 0);
  assert.equal(sticky.quarantine.size, 0);
  assert.equal(sticky.backoffUntil.size, 0);
  assert.equal(sticky.getActiveNode(), '');
  assert.equal(sticky.getActiveTier(), null);
  assert.deepEqual(sticky.getLastGoodNodes(), []);
  assert.equal(sticky.getLastGoodNode(), '');
  assert.equal(sticky.isNetworkOffline(), false);
  assert.equal(sticky.getStage(), 'near-only');
  assert.equal(sticky.activeFailRounds, 0);
  assert.equal(sticky.probePhase, 0);
  assert.equal(sticky.warmReserveCursor, 0);
  assert.equal(sticky.warmExplorerCursor, 0);
  assert.equal(sticky.warmSlotCount, 0);
  assert.equal(sticky.nearRecoveredAt, 0);
  assert.equal(sticky.lastSwitchAt, now);
  assert.ok(sticky.getDelayRevision() > revisionBefore);
});

test('Sticky importStateJson caps maps, rejects oversized keys and stale/future timestamps', () => {
  const now = 1000;
  const sticky = new StickyHealthController(() => now, { ...DEFAULT_MOBILE_STICKY_POLICY });
  sticky.setTopology([meta('n1', 'h1', 'A')], []);
  sticky.recordProbe('n1', -1);
  assert.ok(sticky.backoffUntil.size > 0);
  const nodes = [];
  for (let i = 0; i < 700; i++) {
    nodes.push({ name: 'node-' + i, ewmaFail: 0.5, failStreak: 2, lastFailureAt: now - 10 });
  }
  nodes.push({ name: 'x'.repeat(600), ewmaFail: 1, failStreak: 9, lastFailureAt: now - 1 });
  const hosts = [];
  for (let i = 0; i < 700; i++) {
    hosts.push({ host: 'host-' + i, ewmaFail: 0.4, failStreak: 1,
      lastFailureAt: now - 10, lastProbeAt: now - 5, lastOkAt: now - 20 });
  }
  hosts.push({ host: 'y'.repeat(600), ewmaFail: 0.5, failStreak: 1 });
  const abandoned = [];
  for (let i = 0; i < 600; i++) {
    abandoned.push({ name: 'ab-' + i, at: now - 5 });
  }
  abandoned.push(
    { name: 'valid-a', at: now - 10 },
    { name: 'expired-a', at: now - 300 },
    { name: 'future-a', at: now + 1 },
    { name: 'zero-a', at: 0 },
    { name: 'bad-a', at: '100' },
    { name: 'z'.repeat(600), at: now - 10 }
  );
  const quarantine = [];
  for (let i = 0; i < 600; i++) {
    quarantine.push({ name: 'qu-' + i, at: now - 5 });
  }
  quarantine.push(
    { name: 'valid-q', at: now - 10 },
    { name: 'expired-q', at: now - 900 }
  );
  const payload = {
    version: 1,
    savedAt: now,
    lastSwitchAt: now - 50,
    lastGoodNode: 'w'.repeat(600),
    lastGoodNodes: ['valid-lg', 'w'.repeat(600), 'valid-lg', 42, '  padded  '],
    nodeState: nodes,
    hostState: hosts,
    abandoned: abandoned,
    quarantine: quarantine
  };
  sticky.importStateJson(JSON.stringify(payload));
  assert.equal(sticky.backoffUntil.size, 0);
  assert.ok(sticky.nodeState.size <= 512);
  assert.equal(sticky.nodeState.size, 512);
  assert.ok(sticky.hostState.size <= 512);
  assert.equal(sticky.hostState.size, 512);
  assert.equal(sticky.nodeState.has('x'.repeat(600)), false);
  assert.equal(sticky.hostState.has('y'.repeat(600)), false);
  assert.ok(sticky.abandoned.size <= 512);
  assert.equal(sticky.abandoned.has('valid-a'), true);
  assert.equal(sticky.abandoned.has('expired-a'), false);
  assert.equal(sticky.abandoned.has('future-a'), false);
  assert.equal(sticky.abandoned.has('zero-a'), false);
  assert.equal(sticky.abandoned.has('bad-a'), false);
  assert.equal(sticky.abandoned.has('z'.repeat(600)), false);
  assert.ok(sticky.quarantine.size <= 512);
  assert.equal(sticky.quarantine.has('valid-q'), true);
  assert.equal(sticky.quarantine.has('expired-q'), false);
  assert.deepEqual(sticky.getLastGoodNodes(), ['valid-lg', 'padded']);
  assert.equal(sticky.lastSwitchAt, now - 50);
  // Malformed blobs are ignored, never thrown.
  sticky.importStateJson('{bad');
  sticky.importStateJson('null');
  sticky.importStateJson('123');
});

test('Sticky ranking/ordering/updateStage compute stats once per node (O(N), not O(N log N))', () => {
  let now = 5000;
  const sticky = new StickyHealthController(() => now, { ...DEFAULT_MOBILE_STICKY_POLICY });
  const near = [];
  for (let i = 0; i < 30; i++) {
    near.push(meta('node-' + i, 'host-' + i, 'P' + i));
  }
  sticky.setTopology(near, []);
  for (let i = 0; i < 30; i++) {
    sticky.recordProbe('node-' + i, 50 + i * 10);
    now += 1;
    sticky.recordProbe('node-' + i, 50 + i * 10);
    now += 1;
  }
  const proto = Object.getPrototypeOf(sticky);
  const originalCompute = proto.computeStats;
  let calls = 0;
  sticky.computeStats = function (name) {
    calls++;
    return originalCompute.call(this, name);
  };

  calls = 0;
  const ordered = sticky.orderedCandidates(PoolTier.NEAR, 'node-0');
  assert.equal(ordered.length, 29);
  assert.ok(calls <= 29, 'orderedCandidates computeStats calls: ' + calls);
  assert.equal(ordered[0], 'node-1');

  calls = 0;
  const ranked = sticky.ranked(PoolTier.NEAR, 2);
  assert.ok(calls <= 30, 'ranked computeStats calls: ' + calls);
  assert.equal(ranked[0], 'node-0');

  calls = 0;
  sticky.updateStage();
  assert.ok(calls <= 30, 'updateStage computeStats calls: ' + calls);

  // fastBootFrontLoadForTier reuses the stats map for its second fill loop.
  let now2 = 5000;
  const sticky2 = new StickyHealthController(() => now2, { ...DEFAULT_MOBILE_STICKY_POLICY });
  sticky2.setTopology(near, []);
  sticky2.recordProbe('node-0', 40);
  now2 += 1;
  sticky2.recordProbe('node-0', 40);
  for (let i = 1; i < 30; i++) {
    sticky2.recordProbe('node-' + i, 100 + i);
  }
  let calls2 = 0;
  sticky2.computeStats = function (name) {
    calls2++;
    return originalCompute.call(this, name);
  };
  const taken = new Set();
  const front = sticky2.fastBootFrontLoadForTier(PoolTier.NEAR, taken);
  assert.ok(front.length >= 1 && front.length <= 3);
  assert.equal(front[0], 'node-0');
  assert.ok(calls2 <= 30, 'fastBootFrontLoadForTier computeStats calls: ' + calls2);
});

test('Sticky provider lookup, recent-sample check, standby pick and last-good suffix resolution', () => {
  let now = 1000;
  const sticky = new StickyHealthController(() => now, {
    ...DEFAULT_MOBILE_STICKY_POLICY,
    hostReserveMax: 1
  });
  assert.equal(sticky.providerFor('前置 | AirportA | Node'), 'AirportA');
  assert.equal(sticky.providerFor('落地 | X | Y | Z'), 'X');
  assert.equal(sticky.providerFor('plain'), 'unknown');
  assert.equal(sticky.providerFor('a | '), 'unknown');
  sticky.setTopology([meta('n1', 'h1', 'TopoProv'), meta('n2', 'h1', 'P2'), meta('n3', 'h2', 'P3')], []);
  assert.equal(sticky.providerFor('n1'), 'TopoProv');
  assert.equal(sticky.providerFor('前置 | Other | n1'), 'Other');
  assert.equal(sticky.hasRecentSample('n1'), false);
  sticky.recordProbe('n1', 80);
  assert.equal(sticky.hasRecentSample('n1'), true);
  const pick = sticky.pickStandbyCandidate(new Set());
  assert.equal(pick.name, 'n3');
  assert.equal(pick.tier, PoolTier.NEAR);
  const none = sticky.pickStandbyCandidate(new Set(['n1', 'n2', 'n3']));
  assert.equal(none.name, '');
  assert.equal(none.tier, null);
  now = 2801;
  assert.equal(sticky.hasRecentSample('n1'), false);

  assert.equal(resolveLastGoodInPool('  old | A | HK 1  ', ['old | A | HK 1']), 'old | A | HK 1');
  assert.equal(resolveLastGoodInPool('legacy | A | HK | extra', ['new | A | HK | extra']),
    'new | A | HK | extra');
  assert.equal(resolveLastGoodInPool('no-delim', ['no-delim']), 'no-delim');
  assert.equal(resolveLastGoodInPool('no-delim', ['other']), '');
  assert.equal(resolveLastGoodInPool('', ['x']), '');
  assert.equal(resolveLastGoodInPool('a | b', []), '');
});

// ---------------------------------------------------------------------------
// ChainBuilder: duplicate names, fail-closed, sanitisation, measured delays
// ---------------------------------------------------------------------------

test('ChainBuilder disambiguates rendered names for escaped emoji and prefixed siblings', () => {
  const candidates = [
    makeNode('🇭🇰 HK 01', { airport: 'A', server: 'a1.example.com' }),
    makeNode('\\U0001F1ED\\U0001F1F0 HK 01', { airport: 'A', server: 'a2.example.com' }),
    makeNode('前置 | A | 台湾 01', { airport: 'A', server: 'a3.example.com' }),
    makeNode('台湾 01', { airport: 'A', server: 'a4.example.com' })
  ];
  const out = buildChainedPool(candidates, makeChainConfig(), 'secret', new Map(), new Set(), '');
  assert.equal(out.pairs.length, 4);
  const names = [];
  for (const pair of out.pairs) {
    names.push(pair.transitName);
    names.push(pair.chainName);
  }
  assert.equal(new Set(names).size, names.length);
  assert.equal(new Set(out.fallbackMembers).size, out.fallbackMembers.length);
  assert.ok(out.fallbackMembers.some(name => name.includes(' #2')));
  assert.ok(!out.validationIssues.some(issue => issue.code === ISSUE_DUPLICATE_NAME));
});

test('ChainBuilder fails closed on empty candidates and missing pinned transit (never DIRECT)', () => {
  const empty = buildChainedPool([], makeChainConfig(), 'secret', new Map(), new Set(), '');
  assert.equal(empty.pairs.length, 0);
  assert.equal(empty.fallbackMembers.length, 0);
  const groupsText = empty.extraGroupsYaml.join('\n');
  assert.match(groupsText, /REJECT/);
  assert.doesNotMatch(groupsText, /DIRECT/);

  const pinned = buildChainedPool([makeNode('HK 01')],
    makeChainConfig({ transitMode: TransitSelectionMode.SINGLE_NODE, pinnedTransitNode: 'missing' }),
    'secret', new Map(), new Set(), '');
  assert.equal(pinned.pairs.length, 0);
  assert.ok(pinned.validationIssues.some(issue => issue.code === 'pinned_transit_missing'));
  assert.equal(pinned.extraGroupsYaml.length, 0);
});

test('sanitizeTransitLinesForMobile strips anchors/ech/VLESS extras/nil and block-scalar tails', () => {
  const lines = [
    '- name: old',
    '  type: vless',
    '  server: example.com',
    '  port: 443',
    '  alterId: 0',
    '  cipher: auto',
    '  flow: ""',
    '  flow: xtls-rprx-vision',
    '  ech-opts:',
    '    enable: true',
    '  reality-opts:',
    '    public-key: abc',
    '    support-x25519mlkem768: true',
    '  sni: null',
    '  keep-nil: ~',
    '  keep-null: Null',
    '  uuid: 1234',
    '  x-anchor: &a foo',
    '- &b bar',
    '*c alias',
    '  password: ~value',
    '  normal: value'
  ];
  const out = sanitizeTransitLinesForMobile(lines, 'New "Name"');
  assert.equal(out[0], '- name: "New \\"Name\\""');
  assert.ok(!out.some(line => line.includes('alterId')));
  assert.ok(!out.some(line => line.includes('cipher')));
  assert.ok(!out.some(line => line.trim() === 'flow: ""'));
  assert.ok(out.includes('  flow: xtls-rprx-vision'));
  assert.ok(!out.some(line => line.includes('ech-opts')));
  assert.ok(!out.some(line => line.includes('enable: true')));
  assert.ok(!out.some(line => line.includes('support-x25519mlkem768')));
  assert.ok(!out.some(line => line.includes('sni: null')));
  assert.ok(!out.some(line => line.includes('keep-nil')));
  assert.ok(!out.some(line => line.includes('keep-null')));
  assert.ok(!out.some(line => line.includes('&a')));
  assert.ok(!out.some(line => line.includes('- &b')));
  assert.ok(!out.some(line => line.startsWith('*c')));
  assert.ok(out.includes('  password: ~value'));
  assert.ok(out.includes('  uuid: 1234'));
  assert.ok(out.includes('  normal: value'));

  const block = sanitizeTransitLinesForMobile([
    'name: |-',
    '  first line',
    '  second line',
    'type: trojan',
    '  server: x'
  ], 'Renamed');
  assert.deepEqual(block, ['  name: "Renamed"', 'type: trojan', '  server: x']);
});

test('ChainBuilder measured delay precedence, active pin, dead-champion demotion and config sanitisation', () => {
  const nodeA = makeNode('HK 01', { airport: 'A', server: 'a.example.com', regionCode: 'HK' });
  const nodeB = makeNode('HK 02', { airport: 'A', server: 'b.example.com', regionCode: 'HK' });
  const chainA = 'TestLanding | A | HK 01';
  const chainB = 'TestLanding | A | HK 02';
  const transitA = '前置 | A | HK 01';

  // Chain delay wins over a dead transit/plain alias.
  const delays = new Map([[chainA, 40], [transitA, 0], ['HK 01', 0], ['HK 02', 90]]);
  const out = buildChainedPool([nodeA, nodeB], makeChainConfig({ fallbackPoolSize: 1 }),
    'secret', new Map(), new Set(), '', '', delays);
  assert.equal(out.pairs.length, 1);
  assert.equal(out.fallbackMembers[0], chainA);

  // Healthy active chain is pinned ahead of a faster candidate.
  const pinned = buildChainedPool([nodeA, nodeB], makeChainConfig({ fallbackPoolSize: 2 }),
    'secret', new Map(), new Set(), chainA, '',
    new Map([[chainA, 40], ['HK 02', 10]]));
  assert.equal(pinned.fallbackMembers[0], chainA);

  // A dead champion is not pinned and is replaced by the live candidate.
  const dead = buildChainedPool([nodeA, nodeB], makeChainConfig({ fallbackPoolSize: 1 }),
    'secret', new Map(), new Set(), chainA, '',
    new Map([[chainA, 0], ['HK 02', 90]]));
  assert.equal(dead.fallbackMembers[0], chainB);

  // Invalid pool sizes fall back to the default instead of emitting 0 pairs.
  for (const badSize of [NaN, 0, -5, Infinity]) {
    const fallback = buildChainedPool([nodeA, nodeB],
      makeChainConfig({ fallbackPoolSize: badSize }), 'secret', new Map(), new Set(), '');
    assert.equal(fallback.pairs.length, 2, 'poolSize=' + String(badSize));
  }

  // Invalid shared-host caps fall back to 4; a valid cap 2 is honoured.
  const shared = [];
  for (let i = 0; i < 6; i++) {
    shared.push(makeNode('HK ' + i, {
      airport: 'A',
      server: 'shared.example.com',
      port: 2000 + i,
      regionCode: 'R' + i
    }));
  }
  for (const badCap of [NaN, 0, -1, Infinity]) {
    const capped = buildChainedPool(shared, makeChainConfig({ maxSlotsPerSharedHost: badCap }),
      'secret', new Map(), new Set(), '');
    assert.equal(capped.pairs.length, 3, 'maxSlots=' + String(badCap));
  }
  const cappedTwo = buildChainedPool(shared, makeChainConfig({ maxSlotsPerSharedHost: 2 }),
    'secret', new Map(), new Set(), '');
  assert.equal(cappedTwo.pairs.length, 2);
});

test('ChainBuilder preserves landing shapes, UDP kill and airport bypass safety', () => {
  const landing = {
    enabled: true,
    name: 'L',
    protocol: LandingProtocol.HTTP,
    server: '203.0.113.7',
    port: 443,
    username: 'u',
    passwordEncrypted: '',
    uuidOrSecretEncrypted: '',
    sni: 'sni.example.com',
    skipCertVerify: false
  };
  const httpLines = buildLandingProxyLines('C', 'T', landing, 'secret');
  assert.equal(httpLines.length, 7);
  assert.equal(httpLines[1], '  type: http');
  assert.ok(httpLines.includes('  dialer-proxy: "T"'));
  assert.ok(!httpLines.some(line => line.includes('udp:')));

  for (const protocol of [LandingProtocol.SOCKS5, LandingProtocol.VLESS, LandingProtocol.TROJAN]) {
    const lines = buildLandingProxyLines('C', 'T', { ...landing, protocol: protocol }, 'secret');
    assert.ok(lines.includes('  udp: false'), 'udp:false for ' + protocol);
    assert.ok(lines.includes('  dialer-proxy: "T"'));
  }

  const candidates = [
    makeNode('HK good', { airport: 'A', server: 'good.example.com' }),
    makeNode('HK local', { airport: 'A', server: 'localhost' }),
    makeNode('HK protected', { airport: 'A', server: 'chatgpt.com' }),
    makeNode('HK ip', { airport: 'A', server: '203.0.113.5' })
  ];
  const out = buildChainedPool(candidates, makeChainConfig(), 'secret', new Map(), new Set(), '');
  assert.deepEqual(out.airportBypassDomains, ['good.example.com', '203.0.113.5']);
  assert.doesNotMatch(out.extraGroupsYaml.join('\n'), /DIRECT/);
  const noBypass = buildChainedPool(candidates, makeChainConfig({ bypassAirportDomains: false }),
    'secret', new Map(), new Set(), '');
  assert.deepEqual(noBypass.airportBypassDomains, []);
  assert.equal(isValidBypassHost('com'), false);
  assert.equal(isValidBypassHost('sub.good.example.com'), true);
});

// ---------------------------------------------------------------------------
// FallbackComposer: determinism, pool caps, NaN and invalid inputs
// ---------------------------------------------------------------------------

test('FallbackComposer enforces the pool limit inside shared-host passes', () => {
  const rows = [];
  for (let i = 0; i < 4; i++) {
    rows.push(makeRow('near-' + i, {
      server: 'shared.example.com',
      port: 2000 + i,
      country: 'C' + i,
      healthScore: 100 + i
    }));
  }
  rows.push(makeRow('remote-0', {
    server: 'shared.example.com',
    port: 3000,
    country: 'R',
    isNear: false,
    healthScore: 120
  }));
  const limited = composeFallbackOrder(rows, 2, 4);
  assert.equal(limited.length, 2);
  assert.ok(limited.every(r => r.server === 'shared.example.com'));

  const diverse = composeFallbackOrder(rows, 10, 4);
  assert.equal(diverse.length, 4);
  assert.equal(diverse.filter(r => r.isNear).length, 3);
  assert.equal(diverse.filter(r => !r.isNear).length, 1);
});

test('FallbackComposer Pass 1 alternates airports, skips duplicate names and is deterministic', () => {
  const rows = [
    makeRow('A-100', { airport: 'A', server: 'a1', healthScore: 100 }),
    makeRow('A-300', { airport: 'A', server: 'a2', healthScore: 300 }),
    makeRow('B-200', { airport: 'B', server: 'b1', healthScore: 200 }),
    makeRow('B-400', { airport: 'B', server: 'b2', healthScore: 400 })
  ];
  const first = composeFallbackOrder(rows, 10, 4).map(r => r.name);
  assert.equal(first[0], 'A-100');
  assert.equal(first[1], 'B-200');
  const again = composeFallbackOrder(rows.slice().reverse(), 10, 4).map(r => r.name);
  assert.deepEqual(again, first);

  const dupRows = [
    makeRow('dup', { airport: 'A', server: 'a1', healthScore: 10 }),
    makeRow('A2', { airport: 'A', server: 'a2', healthScore: 20 }),
    makeRow('dup', { airport: 'B', server: 'b1', healthScore: 30 }),
    makeRow('B2', { airport: 'B', server: 'b2', healthScore: 40 })
  ];
  const chosen = composeFallbackOrder(dupRows, 10, 4).map(r => r.name);
  assert.deepEqual(chosen.slice().sort(), ['A2', 'B2', 'dup']);
});

test('FallbackComposer demotes NaN/dead rows deterministically and validates scores', () => {
  assert.equal(scoreTransitForPool(undefined), POOL_SCORE_UNPROBED);
  assert.equal(scoreTransitForPool(NaN), POOL_SCORE_UNPROBED);
  assert.equal(scoreTransitForPool(Infinity), POOL_SCORE_UNPROBED);
  assert.equal(scoreTransitForPool(-5), POOL_SCORE_UNPROBED);
  assert.equal(scoreTransitForPool(0), POOL_SCORE_DEAD);
  assert.equal(scoreTransitForPool(75), 75);

  const nanRows = [
    makeRow('z-nan', { healthScore: NaN, isNear: true }),
    makeRow('a-far', { healthScore: 500, isNear: false, server: 'far.example.com' }),
    makeRow('a-nan', { healthScore: NaN, isNear: true })
  ];
  const chosen = composeFallbackOrder(nanRows, 2, 4).map(r => r.name);
  assert.deepEqual(chosen, ['a-far', 'a-nan']);
  const reversed = composeFallbackOrder(nanRows.slice().reverse(), 2, 4).map(r => r.name);
  assert.deepEqual(reversed, ['a-far', 'a-nan']);

  const tieRows = [
    makeRow('b', { airport: 'A', server: 's-b', healthScore: 100 }),
    makeRow('a', { airport: 'A', server: 's-a', healthScore: 100 })
  ];
  assert.deepEqual(composeFallbackOrder(tieRows, 10, 4).map(r => r.name), ['a', 'b']);

  const deadNear = makeRow('dead-near', { healthScore: POOL_SCORE_DEAD, isNear: true });
  const aliveFar = makeRow('alive-far', { healthScore: 300, isNear: false, server: 'far.example.com' });
  assert.equal(composeFallbackOrder([deadNear, aliveFar], 1, 4)[0].name, 'alive-far');

  const rows3 = [
    makeRow('r1'),
    makeRow('r2', { server: 'srv-r2' }),
    makeRow('r3', { server: 'srv-r3' })
  ];
  for (const badSize of [NaN, 0, -2, Infinity]) {
    assert.equal(composeFallbackOrder(rows3, badSize, 4).length, 3, 'poolSize=' + String(badSize));
  }
  assert.equal(composeFallbackOrder(rows3, 2.9, 4).length, 2);
  assert.equal(composeFallbackOrder(rows3, 0.2, 4).length, 1);

  const champRows = [
    makeRow('near-champ', { healthScore: 200, isNear: true }),
    makeRow('near-fast', { healthScore: 50, isNear: true, server: 'srv2' }),
    makeRow('far-champ', { healthScore: 10, isNear: false, server: 'srv3' })
  ];
  assert.equal(composeFallbackOrder(champRows, 3, 4, 'near-champ')[0].name, 'near-champ');
  assert.notEqual(composeFallbackOrder(champRows, 3, 4, 'far-champ')[0].name, 'far-champ');
  const deadChamp = makeRow('dead-champ', { healthScore: POOL_SCORE_DEAD, isNear: true, server: 'srv4' });
  const alive = makeRow('ok', { healthScore: 100, server: 'srv5' });
  assert.notEqual(composeFallbackOrder([deadChamp, alive], 1, 4, 'dead-champ')[0].name, 'dead-champ');
});

// ---------------------------------------------------------------------------
// ChainValidator: stricter landing checks and reference invariants
// ---------------------------------------------------------------------------

test('ChainValidator rejects whitespace servers and non-finite/fractional ports', () => {
  const transit = ['- name: "T"', '  type: trojan', '  server: transit.example.com', '  port: 443'];
  const landing = ['- name: "C"', '  type: http', '  server: 203.0.113.7', '  port: 443',
    '  dialer-proxy: "T"'];
  const pair = makePair('T', 'C', transit, landing);
  const base = {
    pairs: [pair],
    landingProtocol: LandingProtocol.HTTP,
    landingServer: '203.0.113.7',
    landingPort: 443,
    strictProtocolGate: true,
    emittedProxyNames: ['T', 'C']
  };
  assert.deepEqual(validateChainPool(base), []);
  for (const badServer of ['', '   ', '\t']) {
    const issues = validateChainPool({ ...base, landingServer: badServer });
    assert.ok(issues.some(i => i.code === ISSUE_LANDING_INVALID && i.subject === 'landing'));
  }
  for (const badPort of [NaN, Infinity, -1, 0, 65536, 443.5]) {
    const issues = validateChainPool({ ...base, landingPort: badPort });
    assert.ok(issues.some(i => i.code === ISSUE_LANDING_INVALID && i.subject === 'landing'),
      'port=' + String(badPort));
  }
  for (const okPort of [1, 65535]) {
    assert.deepEqual(validateChainPool({ ...base, landingPort: okPort }), []);
  }
});

test('ChainValidator keeps duplicate/dangling/depth/protocol invariants and YAML unescaping', () => {
  const transit = ['- name: "T"', '  type: trojan', '  server: transit.example.com', '  port: 443'];
  const landing = ['- name: "C"', '  type: http', '  server: 203.0.113.7', '  port: 443',
    '  dialer-proxy: "T"'];
  const pair = makePair('T', 'C', transit, landing);
  const base = {
    pairs: [pair],
    landingProtocol: LandingProtocol.HTTP,
    landingServer: '203.0.113.7',
    landingPort: 443,
    strictProtocolGate: true,
    emittedProxyNames: ['T', 'C']
  };
  const dupIssues = validateChainPool({ ...base, emittedProxyNames: ['T', 'C', 'T'] });
  assert.ok(dupIssues.some(i => i.code === ISSUE_DUPLICATE_NAME && i.subject === 'T'));

  const missingDialer = validateChainPool({
    ...base,
    pairs: [makePair('T', 'C', transit,
      ['- name: "C"', '  type: http', '  server: 203.0.113.7', '  port: 443'])]
  });
  assert.ok(missingDialer.some(i => i.code === ISSUE_DANGLING_DIALER_PROXY));

  const dangling = validateChainPool({
    ...base,
    pairs: [makePair('T', 'C', transit,
      ['- name: "C"', '  type: http', '  server: 203.0.113.7', '  port: 443',
        '  dialer-proxy: "Missing"'])]
  });
  assert.ok(dangling.some(i => i.code === ISSUE_DANGLING_DIALER_PROXY));

  const depth = validateChainPool({
    ...base,
    pairs: [makePair('T', 'C',
      ['- name: "T"', '  type: trojan', '  server: transit.example.com', '  port: 443',
        '  dialer-proxy: "X"'], landing)]
  });
  assert.ok(depth.some(i => i.code === ISSUE_DEPTH_3 && i.subject === 'T'));

  const protocolCases = [
    [['- name: "T"', '  type: vless', '  server: t.example.com', '  port: 443'], false],
    [['- name: "T"', '  type: vless', '  server: t.example.com', '  port: 443', '  tls: true',
      '  network: ws'], true],
    [['- name: "T"', '  type: vless', '  server: t.example.com', '  port: 443',
      '  reality-opts:', '    public-key: abc'], true],
    [['- name: "T"', '  type: vmess', '  server: t.example.com', '  port: 443',
      '  network: ws'], true],
    [['- name: "T"', '  type: vmess', '  server: t.example.com', '  port: 443',
      '  network: tcp'], false],
    [['- name: "T"', '  type: ss', '  server: t.example.com', '  port: 443'], false]
  ];
  for (const [transitLines, shouldPass] of protocolCases) {
    const issues = validateChainPool({
      ...base,
      pairs: [makePair('T', 'C', transitLines, landing)]
    });
    const hasProtocolIssue = issues.some(i => i.code === ISSUE_PROTOCOL_GATE);
    assert.equal(hasProtocolIssue, !shouldPass, 'protocol lines: ' + transitLines.join(' / '));
  }

  assert.equal(yamlScalar(['- name: "前置 | A | \\U0001F1ED\\U0001F1F0 HK"'], 'name'),
    '前置 | A | 🇭🇰 HK');
  assert.equal(yamlScalar(['  name: "a \\"b\\" \\\\ c \\x41 \\n"'], 'name'), 'a "b" \\ c A \n');
  assert.equal(yamlScalar(["  name: 'it''s'"], 'name'), "it's");
  assert.equal(yamlScalar(['  name: "quoted # not comment" # comment'], 'name'),
    'quoted # not comment');
  assert.equal(yamlScalar(['  name: plain # comment'], 'name'), 'plain');

  const emojiTransit = '前置 | A | 🇭🇰 HK';
  const emojiPair = makePair(emojiTransit, 'L | A | 🇭🇰 HK',
    ['- name: "前置 | A | 🇭🇰 HK"', '  type: trojan', '  server: t.example.com', '  port: 443'],
    ['- name: "L | A | 🇭🇰 HK"', '  type: http', '  server: 203.0.113.7', '  port: 443',
      '  dialer-proxy: "前置 | A | \\U0001F1ED\\U0001F1F0 HK"']);
  assert.deepEqual(validateChainPool({
    ...base,
    pairs: [emojiPair],
    emittedProxyNames: [emojiTransit, 'L | A | 🇭🇰 HK']
  }), []);
});

// ---------------------------------------------------------------------------
// FastFailoverPolicy: Infinity/NaN/negative edge cases
// ---------------------------------------------------------------------------

test('FastFailoverPolicy handles Infinity/NaN/negative fail streaks deterministically', () => {
  assert.equal(shouldUseFastBurst(Infinity, true), true);
  assert.equal(computeNextHeartbeatDelayMs(60, Infinity), FAST_RETRY_DEFAULT_SEC * 1000);
  assert.equal(isFastBurstConfirmed(Infinity), true);
  assert.equal(computeNextHeartbeatDelayMs(60, Infinity,
    { fastRetryIntervalSec: 5, fastConfirmRounds: 5 }), 5000);
  assert.equal(isFastBurstConfirmed(Infinity,
    { fastRetryIntervalSec: 5, fastConfirmRounds: 5 }), true);

  for (const healthy of [NaN, -Infinity, -3, 0]) {
    assert.equal(shouldUseFastBurst(healthy, true), false, 'burst=' + String(healthy));
    assert.equal(computeNextHeartbeatDelayMs(60, healthy), 60000);
    assert.equal(isFastBurstConfirmed(healthy), false);
  }
  assert.equal(shouldUseFastBurst(Infinity, false), false);
});

test('FastFailoverPolicy clamps and formats summaries with finite fallbacks', () => {
  assert.equal(clampFastRetrySec(1), 5);
  assert.equal(clampFastRetrySec(100), 30);
  assert.equal(clampFastRetrySec(NaN), 10);
  assert.equal(clampFastConfirmRounds(0), 2);
  assert.equal(clampFastConfirmRounds(9), 5);
  assert.equal(clampFastConfirmRounds(Infinity), 3);
  assert.equal(clampNormalIntervalSec(0), 5);
  assert.equal(clampNormalIntervalSec(99999), 3600);
  assert.equal(clampNormalIntervalSec(NaN), 60);
  assert.deepEqual(resolveFastFailoverConfig(undefined),
    { fastRetryIntervalSec: FAST_RETRY_DEFAULT_SEC, fastConfirmRounds: FAST_CONFIRM_DEFAULT_ROUNDS });
  assert.deepEqual(resolveFastFailoverConfig({ fastRetryIntervalSec: NaN, fastConfirmRounds: 2 }),
    { fastRetryIntervalSec: FAST_RETRY_DEFAULT_SEC, fastConfirmRounds: 2 });
  assert.equal(computeFastConfirmWindowMs(), 20000);
  assert.equal(computeFastConfirmWindowMs({ fastRetryIntervalSec: 5, fastConfirmRounds: 5 }), 20000);

  const negative = formatCompactAutoPolicySummary(60, -10, true, true, 'Wi-Fi', '链式');
  assert.match(negative, /冷却 120s/);
  assert.match(negative, /急检 10s×3/);
  assert.match(negative, /Wi-Fi → 链式/);
  const nanCooldown = formatCompactAutoPolicySummary(NaN, NaN, false, false, '', '');
  assert.match(nanCooldown, /探活 60s/);
  assert.match(nanCooldown, /冷却 120s/);
  assert.doesNotMatch(nanCooldown, /急检/);
  assert.match(nanCooldown, /网络自动化关/);
  assert.equal(SWITCH_COOLDOWN_DEFAULT_SEC, 120);
  assert.equal(NORMAL_INTERVAL_DEFAULT_SEC, 60);
  const zeroCooldown = formatCompactAutoPolicySummary(60, 0, false, true, '  ', '  ');
  assert.match(zeroCooldown, /冷却 0s/);
  assert.match(zeroCooldown, /当前网络 → 保持/);
});

try {
  for (const [name, body] of tests) {
    body();
    passed++;
    console.log('PASS ' + name);
  }
  console.log('Cycle 11 chain hygiene: ' + passed + ' tests passed.');
} finally {
  Module._load = originalLoad;
}
