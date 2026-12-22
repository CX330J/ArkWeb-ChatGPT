'use strict';

// Real manager, policy and screening pipeline. Only the OS, controller and clock are simulated.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = module.paths;
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { root, kit, timers, ticks, managerFixture, test, ProxyMode, NetworkWatcher };', file);
const { root, kit, timers, ticks, managerFixture, test, ProxyMode, NetworkWatcher } = harness.exports;
const load = name => require(path.join(root, 'proxy', name + '.ets'));
const { SELECTION_BUSY_ERROR, filterLandingChainCandidates, pickFastestProbe } = load('core/ProxyManager');
const { compareProbeWindow, compareRoutes, upgradeAllowed } = load('core/ProxyRankingPolicy');
const { PRIMARY_PROBE_URL, FALLBACK_PROBE_URL } = load('core/ProxyConstants');
const { formatLandingChainName, formatTransitName } = load('chain/ChainModel');
const { GROUP_FALLBACK } = load('chain/ChainBuilder');
const { ScreeningPipeline } = load('filter/ScreeningPipeline');
const { defaultFilterConfig } = load('filter/FilterEngine');
const chain = label => formatLandingChainName('fixture', label);
const front = label => formatTransitName('fixture', label);
const node = name => ({ name, airport: 'fixture', type: 'ss', server: name + '.reserved.test',
  port: 443, lines: ['- name: ' + name, '  type: ss'], delayMs: -1, alive: false });
const clock = Date.now;
let now = 10_000_000;
Date.now = () => now;
let finished = false;
process.on('beforeExit', () => {
  if (!finished && !process.exitCode) throw Error('An offline fixture never settled');
});
function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}

async function fixture(delays, active, chained = false) {
  const m = await managerFixture();
  const labels = Object.keys(delays);
  const names = labels.map(label => chained ? chain(label) : label);
  const actual = label => chained ? chain(label) : label;
  const chosen = active ? actual(active) : '';
  const group = chained ? GROUP_FALLBACK : 'fixture-group';
  const nodes = labels.map(node);
  m.mode = m.snapshot.mode = chained ? ProxyMode.CHAINED : ProxyMode.STANDARD;
  m.snapshot.activeGroup = group;
  m.snapshot.activeNode = chosen;
  m.snapshot.verifiedExitReady = !!chosen;
  m.snapshot.activeDelayMs = 999;
  m.stickyTargetGroup = group;
  m.getLoadedNodes = () => nodes;
  m.fetchGroupMembersDetailed = async () => ({ ok: true, members: names });
  m.fetchGroupMembers = async () => names;
  m.syncLiveActiveSelection = async () => {};
  m.schedulePendingLifecycleDrain = m.persistStickyState = m.scheduleValidatedPoolSave = () => {};
  m.maybeRunSilentPoolScreen = m.maintainValidatedPool = async () => {};
  m.replenishDepletedChainedPool = async () => ({ replenished: false });
  m.applyStickyTopology(names);
  if (chosen) m.stickyHealth.observeActive(chosen, m.tierForName(chosen));
  const writes = [], probes = [], closed = [];
  let leaf = chosen;
  m.putSelection = async (g, name) => {
    assert.equal(g, group);
    assert.ok(names.includes(name), 'only approved pool leaves may be written');
    writes.push(name);
    leaf = name;
    return { ok: true };
  };
  m.fetchGroupNow = async () => leaf;
  m.probeWebRoute = async () => { now += 10; return 1700; };
  m.closeConnectionsForDeadProxy = async name => closed.push(name);
  m.probeDelay = async (name, url = PRIMARY_PROBE_URL) => {
    probes.push([name, url]);
    const index = names.indexOf(name);
    if (index < 0) return name === front(labels[0]) ? 1 : 25;
    const delay = delays[labels[index]];
    return typeof delay === 'function' ? delay(url) : delay;
  };
  return { m, probes, writes, closed };
}

(async () => {
  await test('automatic schedule is durable, shared across stores and backwards compatible', async () => {
    const policy = load('core/ProxySettings');
    const log = { info() {}, warn() {}, error() {}, debug() {} };
    const disk = new Map();
    const get = (key, def) => disk.has(key) ? disk.get(key) : def;
    let refused = false, writes = 0;
    const prefs = { getString: get, getNumber: get, getBoolean: get, async putStringDurable(key, value) {
      if (refused) throw Error('flush failed');
      assert.equal(key, policy.KEY_AUTO_SCHEDULE);
      writes++;
      disk.set(key, value);
    }};
    const a = new policy.ProxySettingsStore(prefs, log);
    const b = new policy.ProxySettingsStore(prefs, log);
    await a.loadAll();
    assert.deepEqual(a.getAutoSchedule(), { probeIntervalSec: 20, switchCooldownSec: 60, autoSwitchEnabled: true,
      minGainMs: 30 });
    disk.set(policy.KEY_AUTO_PROBE_INTERVAL_SEC, 300);
    disk.set(policy.KEY_AUTO_SWITCH_COOLDOWN_SEC, 120);
    disk.set(policy.KEY_AUTO_SWITCH_ENABLED, false);
    await b.loadAll();
    assert.deepEqual(b.getAutoSchedule(), { probeIntervalSec: 300, switchCooldownSec: 120, autoSwitchEnabled: false,
      minGainMs: 30 });
    const { m } = await fixture({ JP: 120, US: 60 }, 'JP');
    m.settings = a;
    m.applyAutoScheduleValues(20, 60, true, 30);
    let resets = 0;
    m.stopStickyHeartbeat = () => { resets++; };
    m.startStickyHeartbeat = () => { resets++; };
    const original = m.getAutoSchedule();
    refused = true;
    await assert.rejects(m.updateAutoSchedule(600, 300, false, 80));
    assert.deepEqual(m.getAutoSchedule(), original);
    assert.deepEqual(a.getAutoSchedule(), original);
    assert.equal(resets, 0);
    refused = false;
    await m.updateAutoSchedule(20, 180, false, 50);
    assert.equal(writes, 1);
    assert.equal(resets, 0);
    assert.equal(m.stickyHealth.isAutoSwitchEnabled(), false);
    assert.equal((await b.loadAll()).chainAdvanced.switchCooldownSeconds, 180);
    assert.deepEqual(b.getAutoSchedule(), m.getAutoSchedule());
    await m.updateAutoSchedule(60, 60, true, 10);
    assert.equal(resets, 2);
    assert.equal(writes, 2);
    assert.equal(m.stickyHealth.isAutoSwitchEnabled(), true);
    assert.equal(m.stickyHealth.getProactiveCooldownSec(), 60);
    assert.deepEqual(policy.readAutoSchedule(disk.get(policy.KEY_AUTO_SCHEDULE)), m.getAutoSchedule());
    assert.equal(policy.readAutoSchedule('broken'), null);
    assert.equal(policy.readAutoSchedule('{"autoSwitchEnabled":"false"}'), null);
    assert.equal(policy.clampAutoGainMs(NaN), 30);
    assert.equal(policy.clampAutoGainMs(0), 5);
    assert.equal(policy.clampAutoGainMs(9999), 500);
  });
  for (const chained of [false, true]) {
    await test('patrol uses configured improvement immediately and enforces it at the final probe, chain=' + chained,
      async () => {
        const route = name => chained ? chain(name) : name;
        const { m, writes } = await fixture({ JP: 200, US: 165 }, 'JP', chained);
        for (let i = 0; i < 6; i++) {
          m.stickyHealth.recordChainProbe(route('JP'), 200);
          m.stickyHealth.recordChainProbe(route('US'), 165);
          now += 18000;
        }
        m.applyAutoScheduleValues(20, 60, true, 50);
        await m.stickyTick();
        assert.deepEqual(writes, []);
        m.applyAutoScheduleValues(20, 60, true, 30);
        now += 20000;
        await m.stickyTick();
        assert.deepEqual(writes, [route('US')]);
        for (const threshold of [10, 20, 30, 50, 80]) {
          assert.equal(upgradeAllowed(200, 200 - threshold + 1, 120, 60, false, threshold), false);
          assert.equal(upgradeAllowed(200, 200 - threshold, 120, 60, false, threshold), true);
          assert.equal(upgradeAllowed(200, 200 - threshold, 20, 60, false, threshold), false);
        }
        const late = await fixture({ JP: 200, US: 180 }, 'JP', chained);
        late.m.applyAutoScheduleValues(20, 60, true, 30);
        now += 120000;
        assert.equal(await late.m.stickySwitch(route('US'), late.m.tierForName(route('US')), 'latency upgrade'), false);
        assert.deepEqual(late.writes, []);
      });
  }

  for (const chained of [false, true]) {
    for (const boot of [false, true]) {
      await test('actual weighted route write changes for identical samples, chain=' + chained + ', boot=' + boot, async () => {
        const chosen = [];
        for (const preferLatency of [false, true]) {
          const { m, writes } = await fixture({ JP: 100, US: 145 }, '', chained);
          const route = name => chained ? chain(name) : name;
          for (const sample of [100, -1, 100, 100, 100]) m.stickyHealth.recordChainProbe(route('JP'), sample);
          for (let i = 0; i < 5; i++) m.stickyHealth.recordChainProbe(route('US'), 145);
          if (preferLatency) m.setAutoSelectScoreWeights({ latency: 100, success: 0, jitter: 0,
            nodeFailure: 0, hostFailure: 0, sampleConfidence: 0 });
          assert.equal(await m.runAutoSelectInternal(boot, m.lifecycleGeneration), true);
          assert.equal(writes.length, 1);
          chosen.push(writes[0]);
        }
        assert.deepEqual(chosen, chained ? [chain('US'), chain('JP')] : ['US', 'JP']);
      });
    }
    await test('a slower perfect-history route cannot displace a healthy incumbent, chain=' + chained, async () => {
      const { m } = await fixture({ JP: 91, US: 94 }, 'JP', chained);
      const route = name => chained ? chain(name) : name;
      const probeDelay = m.probeDelay.bind(m);
      m.probeDelay = async (...args) => {
        assert.equal(m.snapshot.verifiedExitReady, true,
          'the incumbent gate stays verified while alternatives are probed and scored');
        return probeDelay(...args);
      };
      for (let i = 0; i < 8; i++) m.stickyHealth.recordChainProbe(route('US'), 94);
      assert.equal(await m.runAutoSelectInternal(false, m.lifecycleGeneration), true);
      assert.equal(m.snapshot.activeNode, route('JP'));
      assert.equal(m.snapshot.verifiedExitReady, true);
    });
  }
  await test('a recently failed route waits while healthy alternatives exist and recovers after backoff', async () => {
    const { m } = await fixture({ JP: 90, US: 100, SG: 110 }, 'US');
    m.stickyHealth.recordChainProbe('JP', -1);
    const order = () => m.raceOrder(['JP', 'US', 'SG'], 'US');
    assert.equal(order().includes('JP'), false);
    assert.equal(order().includes('SG'), true);
    now += 46000;
    assert.equal(order().includes('JP'), true);
    m.stickyHealth.recordChainProbe('JP', -1);
    m.stickyHealth.recordChainProbe('JP', 90);
    assert.equal(order().includes('JP'), true);
  });
  await test('weighted cost wins before live RTT, incumbent and name, within the eligible set', async () => {
    const row = (name, delay, score) => ({ name, delay, score });
    const rows = [row('B', 80, 1), row('JP', 80, 900), row('C', 80, 0),
      row('US', 79, 999), row('A', 80, 1)];
    rows.sort((a, b) => compareRoutes(a, b, 'JP'));
    assert.deepEqual(rows.map(r => r.name), ['C', 'A', 'B', 'JP', 'US']);
    const { m, writes } = await fixture({ JP: 280, US: 40, SG: 140 }, 'JP');
    const departed = now;
    m.stickyHealth.markUpgrade('US');
    assert.ok(await m.runAutoSelect());
    assert.deepEqual(writes, ['SG']);
    now = departed + 299999;
    assert.equal(m.stickyHealth.isAbandoned('US'), true);
    now++;
    assert.equal(m.stickyHealth.isAbandoned('US'), false);
  });
  await test('upgrade boundaries use the default RTT gain, dramatic cooldown cap and floor', () => {
    for (const [current, candidate, elapsed, cooldown, allowed] of [
      [280, 250, 180, 180, true], [280, 251, 180, 180, false],
      [400, 370, 180, 180, true], [400, 371, 180, 180, false],
      [279, 249, 180, 180, true], [279, 250, 180, 180, false],
      [375, 225, 60, 300, true], [375, 226, 60, 300, false],
      [500, 301, 60, 300, false], [500, 300, 60, 300, true],
      [450, 60, 29, 1, false], [450, 60, 30, 1, true],
      [420, 420, 500, 180, false], [420, 421, 500, 180, false]
    ]) assert.equal(upgradeAllowed(current, candidate, elapsed, cooldown, false), allowed,
      `${current} -> ${candidate} at ${elapsed}s`);
  });
  await test('manual auto-select applies the one 29/30/31ms threshold after same-URL confirmation', async () => {
    for (const gain of [29, 30, 31]) {
      const { m, writes, probes } = await fixture({ JP: 200, US: 200 - gain }, 'JP');
      for (let round = 0; round < 3; round++) {
        m.stickyHealth.recordChainProbe('JP', 200);
        m.stickyHealth.recordChainProbe('US', 200 - gain);
      }
      assert.equal(await m.runAutoSelectInternal(false, m.lifecycleGeneration), true);
      assert.deepEqual(writes, gain >= 30 ? ['US'] : [], `gain ${gain}ms`);
      assert.equal(m.snapshot.activeNode, gain >= 30 ? 'US' : 'JP');
      assert.equal(probes.some(([, url]) => url !== PRIMARY_PROBE_URL), false,
        'shortlist and all confirmation rounds must use one URL');
    }
  });
  await test('fast auto-select publishes fresh shortlist results before its selector commit', async () => {
    const { m } = await fixture({ JP: 200, US: 160 }, 'JP');
    const originalPublish = m.publish.bind(m);
    const originalPut = m.putSelection.bind(m);
    let freshProgressPublished = false;
    m.publish = (state, changed) => {
      if (m.getMeasuredDelays().has('US')) { freshProgressPublished = true; }
      originalPublish(state, changed);
    };
    m.putSelection = async (...args) => {
      assert.equal(freshProgressPublished, true,
        'a fresh shortlist result should reach listeners before route proof/commit');
      return originalPut(...args);
    };
    assert.equal(await m.runAutoSelectInternal(false, m.lifecycleGeneration), true);
    assert.equal(m.snapshot.activeNode, 'US',
      'progress snapshot listeners must not abort or supersede the owner selection');
  });
  await test('fast auto-select shares its wall deadline with route proof and keeps rollback reserve', async () => {
    const { m } = await fixture({ JP: 200, US: 160 }, 'JP');
    m.stickyHealth.changedAt = Date.now() - 120_000;
    const start = now;
    let routeArgs;
    m.selectVerifiedRoute = async (...args) => { routeArgs = args; return 1800; };
    assert.equal(await m.runAutoSelectInternal(false, m.lifecycleGeneration), true);
    assert.ok(routeArgs[5] > 0 && routeArgs[5] <= 7500);
    assert.equal(routeArgs[7], start + 7500 - 1000);
    assert.equal(routeArgs[8], start + 7500);
  });
  for (const boot of [true, false]) {
    await test(`${boot ? 'boot' : 'manual'} grace is bounded by ${boot ? '10s' : '7.5s'} and a late sample cannot mutate history`, async () => {
      const late = deferred();
      const { m, writes } = await fixture({ JP: 330, US: 80, KR: () => late.promise }, boot ? '' : 'JP');
      const selecting = m.runAutoSelectInternal(boot, m.lifecycleGeneration);
      await ticks();
      const settleBudget = boot ? 350 : 1200;
      const pending = [...timers.values()];
      assert.deepEqual(pending.map(t => t.delay), boot ? [10000, settleBudget] : [settleBudget]);
      assert.deepEqual(writes, []);
      now += settleBudget;
      pending[boot ? 1 : 0].callback();
      assert.equal(await selecting, true);
      late.resolve(1);
      await ticks();
      assert.deepEqual(writes, ['US']);
      assert.equal(m.measuredDelays.has('KR'), false);
      assert.equal(m.stickyHealth.computeStats('KR'), null);
      assert.equal(timers.size, 0);
    });
  }
  for (const chained of [false, true]) {
    const route = name => chained ? chain(name) : name;
    const mode = chained ? 'chained' : 'standard';
    for (const boot of [false, true]) {
      await test(`${mode} ${boot ? 'boot' : 'manual'} compares fresh delays across regions and reputation`, async () => {
        const { m, writes } = await fixture({ JP: 450, US: 60, SG: 200 }, boot ? '' : 'JP', chained);
        for (let i = 0; i < 30; i++) m.stickyHealth.recordProbe(route('JP'), 18);
        m.measuredDelays.set(route('JP'), 5);
        m.measuredDelays.set(route('US'), 990);
        m.setAutoSelectScoreWeights({ latency: 42, success: 28, jitter: 5,
          nodeFailure: 18, hostFailure: 4, sampleConfidence: 3 });
        assert.equal(await m.runAutoSelectInternal(boot, m.lifecycleGeneration), true);
        await ticks();
        assert.deepEqual(writes, [route('US')]);
        assert.equal(m.snapshot.activeDelayMs, 60);
        assert.equal(m.getMeasuredDelays().get('US'), 60);
        assert.equal(m.stickyHealth.getActiveNode(), route('US'));
        if (chained) {
          assert.equal(m.snapshot.attribution.chainDelayMs, 60);
          assert.equal(m.snapshot.attribution.frontDelayMs, 25);
          assert.equal(m.snapshot.attribution.overheadMs, 35);
        }
      });
    }
    await test(`${mode} healthy fast incumbent survives region promotion, ties and stale cache`, async () => {
      const { m, writes } = await fixture({ US: 60, JP: 450, SG: 60 }, 'US', chained);
      m.snapshot.activeDelayMs = 1050;
      for (let i = 0; i < 8; i++) m.stickyHealth.recordProbe(route('JP'), 1);
      now += 300000;
      await m.stickyTick();
      assert.deepEqual(writes, []);
      assert.equal(m.snapshot.activeDelayMs, 60);
      assert.equal(await m.runAutoSelect(), true);
      assert.equal(m.snapshot.activeNode, route('US'));
    });
    await test(`${mode} first eligible patrol upgrades, rechecks incumbent and preserves connections`, async () => {
      const { m, writes, probes, closed } = await fixture({ JP: 450, US: 60, KR: 120 }, 'JP', chained);
      m.snapshot.activeDelayMs = 1;
      now += 59000;
      await m.stickyTick();
      assert.deepEqual(writes, []);
      now += 1000;
      await m.stickyTick();
      assert.deepEqual(writes, [route('US')]);
      assert.ok(probes.filter(([n, url]) => n === route('JP') && url === PRIMARY_PROBE_URL).length >= 2);
      assert.equal(m.snapshot.activeDelayMs, 60);
      assert.equal(m.getMeasuredDelays().get(route('US')), 60);
      assert.deepEqual(closed, []);
      assert.ok(m.stickyHealth.isAbandoned(route('JP')));
      assert.ok(JSON.parse(m.stickyHealth.exportStateJson()).abandoned.some(entry => entry.name === route('JP')));
    });
    await test(`${mode} failed active uses fastest multi-verified emergency replacement`, async () => {
      const { m, writes, closed } = await fixture({ HK: -1, JP: 450, US: 60,
        SG: url => url === FALLBACK_PROBE_URL ? -1 : 10 }, 'HK', chained);
      m.stickyHealth.applyPolicyOverrides(1, 120);
      now += 180000;
      await m.stickyTick();
      assert.deepEqual(writes, [route('US')]);
      assert.deepEqual(closed, [route('HK')]);
      assert.ok(m.stickyHealth.isQuarantined(route('HK')));
      assert.equal(m.getMeasuredDelays().get(route('HK')), 0);
      assert.equal(m.snapshot.activeDelayMs, 60);
    });
  }

  await test('late fast reply wins after six successes, tied names sort deterministically', async () => {
    const late = deferred();
    const pool = { JP1: 480, JP2: 481, JP3: 482, JP4: 483, JP5: 484, JP6: 485,
      US: () => late.promise, SG: 300 };
    const { m, writes } = await fixture(pool, 'JP1');
    const selecting = m.runAutoSelect();
    await ticks();
    assert.deepEqual(writes, []);
    late.resolve(57);
    assert.equal(await selecting, true);
    assert.deepEqual(writes, ['US']);
    for (const data of [{ Z: 90, A: 90 }, { A: 90, Z: 90 }]) {
      const { m } = await fixture(data, '');
      assert.equal(await m.runAutoSelectInternal(true, m.lifecycleGeneration), true);
      assert.equal(m.snapshot.activeNode, 'A');
    }
  });
  await test('grace waits for the active probe, deadline discards late replies', async () => {
    timers.clear();
    const late = deferred();
    const run = compareProbeWindow(['slow', 'active'], 2, 1000, 45, 'active',
      name => name === 'active' ? late.promise : Promise.resolve(450), () => true);
    await ticks();
    assert.deepEqual([...timers.values()].map(t => t.delay), [1000]);
    [...timers.values()][0].callback();
    const rows = await run;
    late.resolve(60);
    await ticks();
    assert.deepEqual(rows.map(r => r.name), ['slow']);
    assert.equal(timers.size, 0);
    assert.equal(pickFastestProbe([{ delay: NaN }, { delay: Infinity }]), null);
  });
  await test('boot waits for a live incumbent and keeps it on an equal RTT', async () => {
    const active = deferred();
    const { m, writes } = await fixture({ JP: 68, US: () => active.promise }, 'US');
    m.snapshot.verifiedExitReady = false;
    const selecting = m.runAutoSelectInternal(true, m.lifecycleGeneration);
    await ticks();
    assert.deepEqual([...timers.values()].map(t => t.delay), [10000]);
    active.resolve(68);
    assert.ok(await selecting);
    assert.deepEqual(writes, ['US']);
  });
  await test('fixed boot, explicit pending preference and fixed patrol retain user control', async () => {
    const { m, writes } = await fixture({ JP: 450, US: 60 }, 'JP');
    m.applyAutoScheduleValues(60, 180, false);
    assert.ok(await m.runAutoSelectInternal(true, m.lifecycleGeneration));
    now += 500000;
    await m.stickyTick();
    assert.deepEqual(writes, ['JP']);
    m.applyAutoScheduleValues(60, 180, true);
    m.preferredBootPlainNode = () => 'JP';
    assert.ok(await m.runAutoSelectInternal(true, m.lifecycleGeneration));
    assert.equal(m.snapshot.activeNode, 'JP');
  });
  await test('remembered boot uses one live proof, skips the candidate sweep and never publishes the web proof as latency', async () => {
    const { m, probes, writes } = await fixture({ JP: 450, US: 60 }, '');
    m.stickyHealth.getLastGoodNode = () => 'JP';
    assert.ok(await m.tryPipelinedRememberedBoot(m.lifecycleGeneration));
    assert.equal(m.snapshot.activeNode, 'JP', 'gate-ready remembered route returns after its own proof');
    assert.equal(m.snapshot.activeDelayMs, 0, 'the web proof is never presented as controller latency');
    assert.equal(m.snapshot.verifiedExitReady, false);
    await ticks();
    assert.equal(m.snapshot.activeNode, 'JP', 'cold start keeps the verified remembered route');
    assert.deepEqual(writes, ['JP'], 'only the remembered route is selected');
    assert.deepEqual(probes, [], 'cold start runs no controller delay sweep; full probing is user-initiated');
  });
  await test('chain batch and replenishment ignore front measurements and stale incumbent RTT', async () => {
    const { m, writes } = await fixture({ JP: 60, US: 450 }, 'JP', true);
    const targets = await m.getProbeTargets();
    assert.deepEqual(targets, [chain('JP'), chain('US')]);
    for (const name of targets) m.syncDelayFromExternalProbe(name, await m.pingNode(name));
    m.syncDelayFromExternalProbe(front('US'), 2);
    m.syncDelayFromExternalProbe('US', 3);
    assert.equal(m.getMeasuredDelays().get('US'), 450);
    assert.equal(m.measuredDelays.has(front('US')), false);
    m.snapshot.activeDelayMs = 999;
    assert.equal(await m.probeAndPromoteReplacementChains([chain('US')]), false);
    assert.deepEqual(writes, []);
    m.syncDelayFromExternalProbe(chain('US'), -1);
    assert.equal(m.getMeasuredDelays().get('US'), 0);
    assert.equal(m.stickyHealth.computeStats(chain('US')).failStreak, 0);
  });
  await test('plain and transit rows cannot consume the landing budget and remembered routes remain probe hints', async () => {
    const junk = Array.from({ length: 60 }, (_, i) => front('JP' + i));
    assert.deepEqual(filterLandingChainCandidates([...junk, 'DIRECT', chain('US')]), [chain('US')]);
    const { m, writes } = await fixture({ JP: 390, SG: 210, US: 45 }, '', true);
    m.stickyHealth.getLastGoodNodes = () => [chain('SG'), chain('JP')];
    assert.deepEqual(m.raceOrder([chain('US'), chain('JP'), chain('SG')], '', true),
      [chain('SG'), chain('JP'), chain('US')]);
    assert.ok(await m.runAutoSelectInternal(true, m.lifecycleGeneration));
    assert.deepEqual(writes, [chain('US')]);
  });
  await test('network change discards old measured rows and an in-flight batch cannot repopulate them', async () => {
    const pending = deferred();
    const { m } = await fixture({ JP: () => pending.promise, US: 60 }, 'US', true);
    m.syncDelayFromExternalProbe(chain('US'), 60);
    assert.equal(m.getMeasuredDelays().get('US'), 60);
    const ping = m.pingNode(chain('JP'));
    m.beginNetworkChange(true);
    pending.resolve(42);
    assert.equal(await ping, -2);
    assert.equal(m.getMeasuredDelays().size, 0);
    assert.equal(m.getLiveAliveNodeCount(), 0);
  });
  await test('handoff proof never becomes chain RTT and a slower front clamps overhead to zero', async () => {
    const { m } = await fixture({ JP: 390, US: 14 }, 'JP', true);
    assert.ok(await m.runAutoSelect());
    assert.equal(m.snapshot.attribution.chainDelayMs, 14);
    assert.equal(m.snapshot.attribution.frontDelayMs, 25);
    assert.equal(m.snapshot.attribution.overheadMs, 0);
    delete m.verifyAndSelectInitialExit;
    m.beginNetworkChange(true);
    assert.ok(await m.verifyAndSelectInitialExit(m.lifecycleGeneration));
    assert.equal(m.snapshot.activeDelayMs, 0);
    assert.equal(m.snapshot.attribution.chainDelayMs, 0);
    assert.equal(m.getMeasuredDelays().size, 0);
  });
  await test('manual selection invalidates an in-flight patrol even after the tap finishes', async () => {
    const pending = deferred(), started = deferred();
    const { m, writes } = await fixture({ JP: 450, US: () => { started.resolve(); return pending.promise; },
      SG: 120 }, 'JP');
    now += 300000;
    const patrol = m.stickyTick();
    await started.promise;
    assert.ok(await m.selectNode(m.snapshot.activeGroup, 'SG'));
    pending.resolve(40);
    await patrol;
    assert.deepEqual(writes, ['SG']);
    assert.equal(m.snapshot.activeDelayMs, 120);
  });
  await test('fast verified node beyond regional cap is rechecked alongside the incumbent', async () => {
    const delays = { 'JP active': 410 };
    for (let i = 0; i < 70; i++) delays['US ' + i] = 370;
    delays['DE late'] = 40;
    const { m } = await fixture(delays, 'JP active');
    assert.ok((await m.getProbeTargets()).includes('DE late'));
    m.syncDelayFromExternalProbe('DE late', 200);
    assert.ok((await m.getProbeTargets()).includes('JP active'));
    assert.ok(await m.runAutoSelect());
    assert.equal(m.snapshot.activeNode, 'DE late');
    assert.equal(m.snapshot.activeDelayMs, 40);
  });
  await test('oversized chain group admits only landings and retains provider, measured tail and active', async () => {
    const delays = {};
    for (let i = 0; i < 65; i++) delays['JP ' + i] = 350;
    Object.assign(delays, { 'JP measured': 44, 'JP active': 180 });
    const { m, writes } = await fixture(delays, 'JP active', true);
    const other = formatLandingChainName('second', 'JP other');
    const members = ['DIRECT', front('JP'), ...Object.keys(delays).map(chain), other];
    m.fetchGroupMembers = async () => members;
    m.fetchGroupMembersDetailed = async () => ({ ok: true, members });
    m.syncDelayFromExternalProbe(chain('JP measured'), 89);
    const targets = await m.getProbeTargets();
    assert.equal(targets.length, 60);
    for (const name of [chain('JP measured'), chain('JP active'), other]) assert.ok(targets.includes(name), name);
    assert.ok(!targets.includes('DIRECT') && !targets.includes(front('JP')));
    const probe = m.probeDelay;
    m.probeDelay = (name, ...args) => name === other ? Promise.resolve(230) : probe(name, ...args);
    assert.ok(await m.runAutoSelect());
    assert.deepEqual(writes, [chain('JP measured')]);
  });
  await test('temporary admission clears both errors and keeps chain evidence separate', async () => {
    const { m } = await fixture({ JP: 130, US: 75 }, 'JP', true);
    m.lastError = m.snapshot.lastError = SELECTION_BUSY_ERROR;
    m.buildActiveConfig = async () => ({ ok: true, signature: 'candidate' });
    m.hotReloadConfig = async () => true;
    m.isNetworkOffline = () => false;
    assert.equal(await m.admitOutOfPoolChainForProbe('US'), chain('US'));
    assert.equal(m.lastError, '');
    assert.equal(m.snapshot.lastError, '');
    m.syncDelayFromExternalProbe('US', 2);
    assert.equal(m.manualPoolAdmissionPending, false);
    assert.equal(m.getMeasuredDelays().has('US'), false);
  });
  await test('primary outage uses the alternate URL, offline probes never count as success', async () => {
    const { m, probes } = await fixture({ JP: url => url === PRIMARY_PROBE_URL ? -1 : 400,
      US: url => url === PRIMARY_PROBE_URL ? -1 : 60 }, '');
    assert.ok(await m.runAutoSelectInternal(true, m.lifecycleGeneration));
    assert.equal(m.snapshot.activeNode, 'US');
    assert.equal(probes.filter(([, url]) => url === FALLBACK_PROBE_URL).length, 2);
    const offline = await fixture({ JP: -2, US: -2 }, '');
    assert.equal(await offline.m.runAutoSelectInternal(true, offline.m.lifecycleGeneration), false);
    assert.deepEqual(offline.writes, []);
    for (const name of ['JP', 'US']) {
      assert.equal(offline.m.stickyHealth.computeStats(name), null);
      assert.equal(offline.m.getMeasuredDelays().has(name), false);
    }
  });
  await test('a primary-only incumbent outage compares both routes on the fallback URL', async () => {
    for (const chained of [false, true]) {
      const route = name => chained ? chain(name) : name;
      const { m, probes, writes } = await fixture({
        JP: url => url === PRIMARY_PROBE_URL ? -1 : 60,
        US: url => url === PRIMARY_PROBE_URL ? 10 : 450
      }, 'JP', chained);
      assert.ok(await m.runAutoSelect());
      assert.deepEqual(writes, [], 'a fallback proof of the incumbent must not issue a redundant selector PUT');
      assert.equal(m.snapshot.activeNode, route('JP'));
      assert.equal(m.snapshot.verifiedExitReady, true);
      assert.equal(m.snapshot.activeDelayMs, 60);
      for (const name of ['JP', 'US']) {
        assert.ok(probes.some(([leaf, url]) => leaf === route(name) && url === FALLBACK_PROBE_URL));
      }
      if (chained) {
        assert.equal(await m.probeAndPromoteReplacementChains([chain('US')]), false);
        assert.deepEqual(writes, [], 'proven incumbent is retained without a selector rewrite');
      }
    }
  });
  await test('a dual failure allows a slower working route after a fresh web proof', async () => {
    const { m, writes } = await fixture({ JP: -1, US: 470 }, 'JP');
    m.snapshot.activeDelayMs = 20;
    assert.ok(await m.runAutoSelect());
    assert.deepEqual(writes, ['US']);
    assert.equal(m.snapshot.activeDelayMs, 470);
    assert.equal(m.snapshot.verifiedExitReady, true);
  });
  await test('a primary-only patrol failure cannot erase healthy fallback evidence or trigger a switch', async () => {
    const { m, writes } = await fixture({ JP: url => url === PRIMARY_PROBE_URL ? -1 : 60, US: 350 }, 'JP', true);
    now += 300000;
    await m.stickyTick();
    assert.deepEqual(writes, []);
    assert.equal(m.snapshot.activeDelayMs, 60);
    assert.equal(m.getMeasuredDelays().get(chain('JP')), 60);
    assert.equal(m.stickyHealth.getActiveFailRounds(), 0);
  });
  await test('patrol ranks verified primary samples again after a fast candidate slows down', async () => {
    let reads = 0;
    const { m, writes } = await fixture({ JP: 500, US: () => ++reads === 1 ? 20 : 210,
      SG: url => url === FALLBACK_PROBE_URL ? 900 : 75 }, 'JP');
    now += 180000;
    await m.stickyTick();
    assert.deepEqual(writes, ['SG']);
    assert.equal(m.snapshot.activeDelayMs, 75);
  });
  await test('moderate upgrades need history, span and an independent front host', async () => {
    const { m, writes } = await fixture({ JP: 350, US: 260 }, 'JP');
    now += 300000;
    await m.stickyTick();
    now += 44000;
    await m.stickyTick();
    assert.deepEqual(writes, []);
    now += 1000;
    await m.stickyTick();
    assert.deepEqual(writes, ['US']);
    m.stickyHealth.trimProbeHistory();
    assert.equal(m.stickyHealth.isAbandoned('JP'), false);
    const shared = await fixture({ JP: 450, US: 30 }, 'JP', true);
    shared.m.getLoadedNodes().forEach(n => { n.server = 'shared.reserved.test'; });
    shared.m.applyStickyTopology([chain('JP'), chain('US')]);
    now += 300000;
    await shared.m.stickyTick();
    assert.deepEqual(shared.writes, []);
  });
  await test('a late replacement or warmup probe cannot replace newer measurements', async () => {
    for (const warmup of [false, true]) {
      const pending = deferred(), started = deferred();
      const { m, writes, probes } = await fixture({ JP: 450, SG: 90,
        US: () => { started.resolve(); return pending.promise; } }, 'JP', true);
      const selection = warmup
        ? m.probeSilentCandidates([chain('JP'), chain('US')], m.lifecycleGeneration, true)
        : m.probeAndPromoteReplacementChains([chain('US')]);
      await started.promise;
      assert.equal(probes.some(([name]) => name === chain('JP')), false);
      assert.ok(await m.selectNode(GROUP_FALLBACK, chain('SG')));
      m.syncDelayFromExternalProbe(chain('US'), 390);
      pending.resolve(20);
      assert.equal(await selection, warmup ? 0 : false);
      assert.equal(m.getMeasuredDelays().get('US'), 390);
      assert.deepEqual(writes, [chain('SG')]);
    }
  });
  await test('chain replacements use complete route delays and the winning route is verified', async () => {
    const { m, writes } = await fixture({ JP: 450, US: 190, SG: 55 }, 'JP', true);
    assert.ok(await m.probeAndPromoteReplacementChains([front('JP'), 'DIRECT', chain('US'), chain('SG')]));
    assert.deepEqual(writes, [chain('SG')]);
    assert.equal(m.snapshot.attribution.chainDelayMs, 55);
    assert.equal(m.snapshot.attribution.frontDelayMs, 0);
    assert.equal(m.snapshot.verifiedExitReady, true);
  });
  await test('missing old exit on hot reload compares eight landings concurrently before web verification', async () => {
    const io = kit['@kit.CoreFileKit'].fileIo;
    const saved = { ...io };
    const arrivals = new Map();
    const delays = { old: 100 };
    for (let i = 0; i < 9; i++) {
      const label = (i === 5 ? 'US ' : 'JP ') + i;
      delays[label] = () => {
        const reply = deferred();
        arrivals.set(chain(label), reply);
        return reply.promise;
      };
    }
    const { m, writes } = await fixture(delays, 'old', true);
    const members = ['DIRECT', front('JP'), ...Object.keys(delays).slice(1).map(chain)];
    m.fetchGroupMembersDetailed = async () => ({ ok: true, members });
    m.applyKernelConfig = async () => true;
    m.applyChainPolicy = m.applyAutoScheduleValues = m.restoreValidatedPool = () => {};
    let renamed = false;
    Object.assign(io, { openSync: () => ({ fd: 1 }), writeSync() {}, closeSync() {}, unlinkSync() {},
      open: async () => ({ fd: 1 }), write: async () => {}, close: async () => {}, unlink: async () => {}, rename: async (from, to) => { if (from.endsWith('.candidate')) renamed = true; },
      renameSync() { renamed = true; } });
    try {
      const pending = m.hotReloadConfig({ candidateSettings: { chainAdvanced: {} }, candidateNodes: [],
        candidateYaml: 'fixture', candidateRevision: m.selectionRevision, controllerPort: m.snapshot.controllerPort,
        mixedPort: m.snapshot.mixedPort, exitGroup: GROUP_FALLBACK, signature: 'updated' });
      await ticks();
      assert.equal(arrivals.size, 8);
      assert.ok(arrivals.has(chain('US 5')));
      assert.equal(m.snapshot.verifiedExitReady, false);
      assert.equal(renamed, false);
      for (const [name, reply] of arrivals) if (name !== chain('US 5')) reply.resolve(380);
      await ticks();
      assert.deepEqual(writes, []);
      arrivals.get(chain('US 5')).resolve(46);
      assert.ok(await pending);
      assert.deepEqual(writes, [chain('US 5')]);
      assert.equal(m.snapshot.activeDelayMs, 46);
      assert.equal(m.snapshot.verifiedExitReady, true);
      assert.equal(renamed, true);
    } finally {
      for (const key of Object.keys(io)) if (!Object.hasOwn(saved, key)) delete io[key];
      Object.assign(io, saved);
    }
  });
  await test('emergency verification shares eight slots and ranks primary RTT above secondary RTT', async () => {
    const delays = { HK: -1 };
    for (let i = 0; i < 10; i++) delays['JP ' + i] = url => url === PRIMARY_PROBE_URL ? 250 : 1;
    delays.US = url => url === PRIMARY_PROBE_URL ? 72 : 880;
    const { m, probes, writes } = await fixture(delays, 'HK');
    // Previous nearby samples may seed the order but cannot consume all eight slots.
    for (let i = 0; i < 10; i++) m.stickyHealth.recordChainProbe('JP ' + i, 50 + i);
    m.stickyHealth.applyPolicyOverrides(1, 120);
    now += 180000;
    await m.stickyTick();
    const verified = new Set(probes.map(([name]) => name).filter(name => name !== 'HK'));
    assert.equal(verified.size, 8);
    assert.ok(verified.has('US'));
    assert.deepEqual(writes, ['US']);
    assert.equal(m.snapshot.activeDelayMs, 72);
  });
  await test('final patrol recheck rejects a candidate that became slower', async () => {
    let reads = 0;
    const { m, writes } = await fixture({ JP: 300, US: () => ++reads >= 5 ? 590 : 60 }, 'JP');
    now += 180000;
    await m.stickyTick();
    assert.ok(reads >= 5);
    assert.deepEqual(writes, []);
    assert.equal(m.getMeasuredDelays().get('US'), 590);
    assert.equal(upgradeAllowed(200, 190, 900, 180, false), false);
    assert.equal(upgradeAllowed(450, 60, 59, 180, false), false);
    assert.equal(upgradeAllowed(450, 60, 60, 180, false), true);
  });
  await test('offline incumbent, invalid group member and failed proof never authorize a new exit', async () => {
    const { m, writes } = await fixture({ JP: -2, US: 15 }, 'JP', true);
    assert.equal(await m.runAutoSelect(), false);
    assert.deepEqual(writes, []);
    assert.equal(await m.selectVerifiedRoute(GROUP_FALLBACK, 'DIRECT', m.lifecycleGeneration,
      m.networkHandoffEpoch, NetworkWatcher.currentNetId()), -1);
    const f = await fixture({ JP: 450, US: 15 }, 'JP');
    f.m.probeWebRoute = async () => -1;
    assert.equal(await f.m.runAutoSelect(), false);
    assert.equal(f.m.snapshot.verifiedExitReady, false);
    assert.equal(f.m.snapshot.state, 'error');
  });
  await test('P1-3 user tap during manual attribution owns all subsequent snapshot fields', async () => {
    const pending = deferred(), started = deferred();
    const { m } = await fixture({ JP: 450, US: 60 }, 'JP', true);
    const probe = m.probeDelay;
    m.probeDelay = (name, ...args) => {
      if (name === front('US')) { started.resolve(); return pending.promise; }
      return probe(name, ...args);
    };
    const selecting = m.runAutoSelect();
    await started.promise;
    assert.equal(await m.selectNode(GROUP_FALLBACK, chain('JP')), true);
    const afterTap = JSON.stringify(m.snapshot);
    pending.resolve(8);
    assert.equal(await selecting, false);
    assert.equal(JSON.stringify(m.snapshot), afterTap);
    assert.equal(m.snapshot.attribution.activeChainName, chain('JP'));
    assert.equal(m.snapshot.attribution.frontDelayMs, 0);
  });
  await test('P1-3 stale attribution cannot publish over a new lifecycle, network, route or owner', async () => {
    for (const preempt of [
      m => m.lifecycleGeneration++, m => m.networkHandoffEpoch++, m => m.manualSelectionRevision++,
      m => { m.snapshot.activeNode = chain('JP'); }, m => { m.busy = true; }
    ]) {
      const pending = deferred(), started = deferred();
      const { m } = await fixture({ JP: 380, US: 64 }, 'JP', true);
      const probe = m.probeDelay;
      m.probeDelay = (name, ...args) => {
        if (name !== front('US')) return probe(name, ...args);
        started.resolve();
        return pending.promise;
      };
      const selecting = m.runAutoSelect();
      await started.promise;
      preempt(m);
      m.snapshot.lastError = SELECTION_BUSY_ERROR;
      const before = JSON.stringify(m.snapshot);
      let published = 0;
      m.publish = () => published++;
      pending.resolve(19);
      assert.equal(await selecting, false);
      assert.equal(published, 0);
      assert.equal(JSON.stringify(m.snapshot), before);
    }
  });
  await test('P1-3 real tap waits for a preempted PUT and re-verification of the old route', async () => {
    const pending = deferred(), started = deferred();
    const { m, writes } = await fixture({ JP: 440, US: 52, SG: 140 }, 'JP');
    const proofs = [];
    m.probeWebRoute = async () => {
      proofs.push(writes.at(-1));
      if (proofs.length === 1) { started.resolve(); return pending.promise; }
      return 1900;
    };
    const selecting = m.runAutoSelect();
    await started.promise;
    const choosing = m.selectNode(m.snapshot.activeGroup, 'SG');
    assert.equal(m.routeWriting, true);
    assert.equal(m.snapshot.verifiedExitReady, false);
    pending.resolve(2600);
    assert.equal(await selecting, false);
    assert.deepEqual(proofs, ['US', 'JP']);
    assert.equal(m.snapshot.activeNode, 'JP');
    assert.notEqual(m.snapshot.activeDelayMs, 1900);
    const [id, timer] = [...timers.entries()].find(([, t]) => t.delay === 150);
    timers.delete(id);
    timer.callback();
    assert.ok(await choosing);
    assert.deepEqual(proofs, ['US', 'JP', 'SG']);
    assert.equal(m.snapshot.activeDelayMs, 140);
    assert.equal(m.snapshot.verifiedExitReady, true);
  });
  await test('P1-3 superseded controller write rolls back and never publishes the attempted leaf', async () => {
    const { m, writes } = await fixture({ JP: 450, US: 60 }, 'JP');
    m.probeWebRoute = async () => { if (writes.length === 1) m.manualSelectionRevision++; return 1200; };
    assert.equal(await m.runAutoSelect(), false);
    assert.deepEqual(writes, ['US', 'JP']);
    assert.equal(m.snapshot.activeNode, 'JP');
    assert.equal(m.snapshot.verifiedExitReady, true);
    m.selectVerifiedRoute = async () => { m.manualSelectionRevision++; return 100; };
    assert.equal(await m.runAutoSelect(), false);
    assert.equal(m.snapshot.activeNode, 'JP');
  });
  await test('P1-3 failed restoration of a preempted write leaves web egress closed', async () => {
    const { m, writes } = await fixture({ JP: 450, US: 60 }, 'JP');
    m.probeWebRoute = async () => {
      if (writes.length === 1) { m.manualSelectionRevision++; return 1200; }
      return -1;
    };
    assert.equal(await m.runAutoSelect(), false);
    assert.deepEqual(writes, ['US', 'JP']);
    assert.equal(m.snapshot.activeNode, 'JP');
    assert.equal(m.snapshot.verifiedExitReady, false);
    assert.equal(m.snapshot.state, 'error');
  });
  await test('P1-3 losing a group read to a tap cannot replace live membership', async () => {
    const { m, writes } = await fixture({ JP: 450, US: 60 }, 'JP', true);
    const read = deferred();
    m.fetchGroupMembersDetailed = () => read.promise;
    const selecting = m.runAutoSelect();
    m.manualSelectionRevision++;
    m.liveChainMembers = [chain('JP')];
    read.resolve({ ok: true, members: [chain('US')] });
    assert.equal(await selecting, false);
    assert.deepEqual(m.liveChainMembers, [chain('JP')]);
    assert.deepEqual(writes, []);
  });
  await test('P1-4 busy is exported, transient and cleared on enable and successful selection', async () => {
    const { m } = await fixture({ JP: 450, US: 60 }, 'JP');
    assert.ok(SELECTION_BUSY_ERROR.length > 0);
    m.busy = true;
    m.waitForSelectionIdle = async () => false;
    assert.equal(await m.selectNode('fixture-group', 'US'), false);
    assert.equal(m.snapshot.lastError, '');
    m.busy = false;
    for (const operation of [() => m.enable(), () => m.runAutoSelect(), () => m.selectNode('fixture-group', 'US')]) {
      m.lastError = m.snapshot.lastError = SELECTION_BUSY_ERROR;
      assert.equal(await operation(), true);
      assert.equal(m.lastError, '');
      assert.equal(m.snapshot.lastError, '');
    }
  });
  await test('P1-4 a direct tap cancels pool preparation before any reload and waits only on writes or lifecycle', async () => {
    const pending = deferred(), started = deferred();
    const { m, writes } = await fixture({ JP: 390, US: 66 }, 'JP', true);
    delete m.replenishDepletedChainedPool;
    let reloads = 0;
    m.settings = { getCached: () => ({ chainAdvanced: { fallbackPoolSize: 60, landing: { name: '', server: '' } } }),
      saveGroupSelection: async () => {}, clearPendingPreferredNode: async () => {} };
    m.inspectChainedPoolHealth = async () => ({ members: [chain('JP')], aliveCount: 0,
      deadCount: 1, unusedSpareCount: 1 });
    m.buildActiveConfig = async () => { started.resolve(); return pending.promise; };
    m.hotReloadConfig = async () => { reloads++; return true; };
    const preparing = m.replenishDepletedChainedPool();
    await started.promise;
    assert.equal(m.selectionLocked(), false);
    assert.ok(await m.selectNode(GROUP_FALLBACK, chain('US')));
    pending.resolve({ ok: true });
    assert.equal((await preparing).replenished, false);
    assert.equal(reloads, 0);
    assert.deepEqual(writes, [chain('US')]);
    for (const lock of ['busy', 'routeWriting']) {
      m[lock] = true;
      const waiting = m.selectNode(GROUP_FALLBACK, chain('JP'));
      const [id, timer] = [...timers.entries()].find(([, t]) => t.delay === 150);
      timers.delete(id);
      now += 10000;
      timer.callback();
      assert.equal(await waiting, false);
      m[lock] = false;
      assert.equal(m.lastError, '');
      assert.equal(m.snapshot.lastError, '');
      assert.deepEqual(writes, [chain('US')]);
    }
  });
  await test('P1-4 heartbeat clears a snapshot-only busy banner and preserves a distinct error', async () => {
    const { m } = await fixture({ JP: 99 }, 'JP');
    m.lastError = 'other error';
    m.snapshot.lastError = SELECTION_BUSY_ERROR;
    await m.stickyTick();
    assert.equal(m.lastError, 'other error');
    assert.equal(m.snapshot.lastError, '');
    const ui = fs.readFileSync(path.join(root, 'ui/proxy/ProxyTabView.ets'), 'utf8');
    assert.match(ui, /import \{ SELECTION_BUSY_ERROR \} from '\.\.\/\.\.\/proxy\/core\/ProxyManager'/);
    assert.ok(!ui.includes(SELECTION_BUSY_ERROR));
  });
  await test('screening prioritizes RTT inside each tier, keeps hard vetoes and strict unknown handling', async () => {
    const config = defaultFilterConfig();
    const delays = { 'Japan fast': 60, 'United States slow': 450, unknown: 40, veto: 5, isolated: 2,
      flagged: 10, unreachable: 7, invalid: Infinity };
    for (const scoring of [false, true]) {
      config.enableScoring = scoring;
      config.requireStrictUnknownNotClean = true;
      const pipeline = new ScreeningPipeline(config, async name => delays[name], undefined, async name => name !== 'unreachable',
        async name => {
          if (name === 'unknown') return null;
          const sample = { purity: name.includes('slow') ? 99 : 82, complete: true, estimated: false,
            riskFlag: name === 'flagged', hardVeto: name === 'veto' };
          return { nodeName: name, ipure: sample, ipcece: sample, isolated: name === 'isolated' };
        });
      const report = await pipeline.run(Object.keys(delays).map(node), []);
      assert.deepEqual(report.evaluated.map(row => row.node.name),
        ['Japan fast', 'United States slow', 'unknown', 'flagged', 'unreachable']);
    }
  });
  finished = true;
})().catch(err => {
  console.error(err.stack);
  process.exitCode = 1;
}).finally(() => { Date.now = clock; NetworkWatcher.stop(); });
