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
  '\nmodule.exports = { root };', harnessFile);
const { root } = harness.exports;
const load = name => require(path.join(root, 'proxy', name + '.ets'));
const { StickyHealthController, PoolTier } = load('chain/StickyHealthController');
const { LatencyHealthController, upgradeAllowed } = load('core/ProxyRankingPolicy');
const { AutoSwitchPolicy } = load('core/AutoSwitchPolicy');

function topology() {
  return ['active', 'candidate'].map(name => ({
    name,
    frontName: name,
    frontHost: name + '.independent.test',
    provider: name,
    tier: PoolTier.NEAR
  }));
}

function makeStickyPath(degraded, gain) {
  let nowSec = 10_000;
  const controller = new StickyHealthController(() => nowSec);
  controller.setTopology(topology(), []);
  controller.observeActive('active', PoolTier.NEAR);
  controller.setUpgradeThreshold(30);
  const active = degraded ? 400 : 200;
  const samples = degraded ? 3 : 2;
  for (let i = 0; i < samples; i++) {
    controller.recordChainProbe('active', active);
    controller.recordChainProbe('candidate', active - gain);
    nowSec++;
  }
  // Keep all history inside the freshness window while retaining a deterministic clock.
  nowSec = 10_002;
  const chosen = degraded
    ? controller.findProactiveCandidate()
    : controller.findFastUpgradeCandidate();
  return chosen;
}

function makeRankingPath(gain) {
  const controller = new LatencyHealthController();
  controller.setTopology(topology(), []);
  controller.observeActive('active', PoolTier.NEAR);
  controller.applyAutoSchedule(20, 60, true);
  controller.setUpgradeThreshold(30);
  controller.changedAt = Date.now() - 120_000;
  controller.recordChainProbe('active', 200);
  controller.recordChainProbe('candidate', 200 - gain);
  controller.recordChainProbe('candidate', 200 - gain);
  return controller.canUpgrade('active', 200, {
    name: 'candidate', delay: 200 - gain, score: 0
  }, false);
}

let passed = 0;
function check(name, action) {
  action();
  passed++;
  console.log('PASS ' + name);
}

const paths = [
  { name: 'StickyHealthController degraded', check: gain => makeStickyPath(true, gain),
    rejected: '', accepted: 'candidate' },
  { name: 'StickyHealthController healthy', check: gain => makeStickyPath(false, gain),
    rejected: '', accepted: 'candidate' },
  { name: 'ProxyRankingPolicy / LatencyHealthController', check: makeRankingPath,
    rejected: false, accepted: true },
  { name: 'shared AutoSwitchPolicy', check: gain => AutoSwitchPolicy.evaluateGain(200, 200 - gain, 30).eligible,
    rejected: false, accepted: true }
];
for (const item of paths) {
  check(item.name + ' uses the exact 29/30/31ms boundaries', () => {
    assert.equal(item.check(29), item.rejected);
    assert.equal(item.check(30), item.accepted);
    assert.equal(item.check(31), item.accepted);
  });
}

check('ProxyRankingPolicy rejects a sub-threshold gain before cooldown evaluation', () => {
  assert.equal(upgradeAllowed(200, 171, 120, 60, false, 30), false);
  assert.equal(upgradeAllowed(200, 170, 120, 60, false, 30), true);
  assert.equal(upgradeAllowed(200, 169, 120, 60, false, 30), true);
});

console.log('RESULT passed=' + passed);
