'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const src = fs.readFileSync(harnessFile, 'utf8');
const boundary = src.indexOf('(async () => {');
assert.ok(boundary > 0);
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(src.slice(0, boundary) + '\nmodule.exports = {root};', harnessFile);
const { root } = harness.exports;
const { composeFallbackOrder, scoreTransitForPool } = require(path.join(root, 'proxy/chain/FallbackComposer.ets'));
const { buildChainedPool } = require(path.join(root, 'proxy/chain/ChainBuilder.ets'));
const { TransitSelectionMode } = require(path.join(root, 'contracts/ProxyContracts.ets'));
const { ProxySettingsStore } = require(path.join(root, 'proxy/core/ProxySettings.ets'));
const log = { info() {}, warn() {}, error() {}, debug() {} };
const config = new ProxySettingsStore({}, log).getCached().chainAdvanced;
Object.assign(config, { enabled: true, fallbackPoolSize: 60, strictProtocolGate: true,
  transitMode: TransitSelectionMode.AUTO_FALLBACK_POOL });
Object.assign(config.landing, { enabled: true, protocol: 'http', server: 'landing.example.test', port: 443 });
function node(region, i, type = 'trojan', airport = 'fixture') {
  const name = region + ' ' + String(i).padStart(3, '0');
  const server = 'r' + i + '.example.test';
  return { name, airport, server, type, port: 443, regionCode: region, delayMs: -1, alive: false,
    lines: ['- name: ' + name, '  type: ' + type, '  server: ' + server, '  port: 443', '  password: fixture-only'] };
}
const nodes = Array.from({ length: 220 }, (_, i) =>
  node(i < 100 ? 'US' : i < 140 ? 'JP' : i < 180 ? 'SG' : 'HK', i));
const rows = nodes.map(n => ({ name: n.name, country: n.regionCode, port: n.port, server: n.server,
  isNear: n.regionCode !== 'US', isTrojan: true, degraded: false,
  healthScore: scoreTransitForPool(undefined), airport: n.airport }));
function counts(list) {
  return ['HK', 'SG', 'JP', 'US'].map(code => list.filter(row => (row.country || row.regionCode) === code).length);
}
const first = composeFallbackOrder(rows, 60, 4);
const actual = buildChainedPool(nodes, config, '', new Map(), new Set(), '');
const before = JSON.stringify(nodes);
const bad = Array.from({ length: 60 }, (_, i) => node('HK', 300 + i, 'ss'));
const nested = Array.from({ length: 10 }, (_, i) => node('HK', 400 + i));
for (const n of nested) n.lines.push('  dialer-proxy: unavailable');
const good = Array.from({ length: 12 }, (_, i) => node('SG', 500 + i));
const mixed = buildChainedPool([...bad, ...nested, ...good], { ...config, fallbackPoolSize: 10 },
  '', new Map(), new Set(), '');
console.log('first 60 by region HK/SG/JP/US', counts(first), 'actual', counts(actual.pairs),
  'eligible after strict gate', mixed.pairs.length);
assert.deepEqual(counts(first), [16, 16, 16, 12]);
assert.deepEqual(counts(actual.pairs), [16, 16, 16, 12]);
assert.equal(mixed.pairs.length, 10, 'incompatible and nested entries must not consume the shortlist');
assert.ok(mixed.pairs.every(p => p.regionCode === 'SG'));
assert.deepEqual(mixed.validationIssues, []);
assert.deepEqual(composeFallbackOrder(rows.slice().reverse(), 60, 4), first, 'order is reproducible');
assert.equal(new Set(first.slice(0, 3).map(r => r.country)).size, 3);
const measured = rows.map(r => ({ ...r, healthScore: r.name === 'SG 179' ? 12 :
  r.name === 'JP 139' ? 13 : r.name === 'HK 180' ? scoreTransitForPool(0) : r.healthScore }));
const ranked = composeFallbackOrder(measured, 60, 4);
assert.deepEqual(ranked.slice(0, 2).map(r => r.name), ['SG 179', 'JP 139']);
assert.ok(!ranked.some(r => r.name === 'HK 180'));
const multi = rows.map((r, i) => ({ ...r, airport: i % 2 ? 'b' : 'a' }));
const balanced = composeFallbackOrder(multi, 12, 4);
assert.equal(balanced.filter(n => n.airport === 'a').length, 6);
assert.equal(balanced.filter(n => n.airport === 'b').length, 6);
for (const key of ['a', 'b']) {
  assert.equal(new Set(balanced.filter(n => n.airport === key && n.isNear).slice(0, 3).map(n => n.country)).size, 3);
}
const fixed = { ...config, transitMode: TransitSelectionMode.SINGLE_NODE, pinnedTransitNode: 'JP 100' };
const pinned = buildChainedPool(nodes, fixed, '', new Map(), new Set(), '');
assert.equal(pinned.pairs.length, 1);
assert.match(pinned.pairs[0].chainName, /JP 100/);
const unsafe = buildChainedPool([...bad, ...good], { ...fixed, pinnedTransitNode: bad[0].name },
  '', new Map(), new Set(), '');
assert.equal(unsafe.pairs.length, 0, 'invalid pin must not be silently replaced');
assert.equal(JSON.stringify(nodes), before);
console.log('PASS unknown near regions, remote reserve, measured speed, failures, independent subscriptions, strict admission and pin');
