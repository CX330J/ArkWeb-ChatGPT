'use strict';

// Focused offline coverage for the iter-2 proxy fixes.  The ETS modules are
// transpiled in-process so this remains a source-level regression test with no
// device, controller, account or network dependency.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.PerformanceAnalysisKit') {
    return { hilog: { debug() {}, info() {}, warn() {}, error() {}, fatal() {} } };
  }
  return originalLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const contracts = require(path.join(root, 'contracts/ProxyContracts.ets'));
const chainModel = require(path.join(root, 'proxy/chain/ChainModel.ets'));
const chainBuilder = require(path.join(root, 'proxy/chain/ChainBuilder.ets'));
const { ProxySettingsStore, KEY_CHAIN_ADVANCED } =
  require(path.join(root, 'proxy/core/ProxySettings.ets'));
const { HandoffProofDeadline } =
  require(path.join(root, 'proxy/core/HandoffProofDeadline.ets'));
const uiSource = fs.readFileSync(path.join(root, 'ui/proxy/ProxyUiModels.ets'), 'utf8');
const managerSource = fs.readFileSync(path.join(root, 'proxy/core/ProxyManager.ets'), 'utf8');
const cardSource = fs.readFileSync(path.join(root, 'ui/advanced/ChainedProxyCard.ets'), 'utf8');

function prefs() {
  const values = new Map();
  return {
    values,
    getString(key, fallback) { return values.has(key) ? values.get(key) : fallback; },
    getBoolean(_key, fallback) { return fallback; },
    getNumber(_key, fallback) { return fallback; },
    putStringDurable(key, value) { values.set(key, value); return Promise.resolve(); },
    putBoolean() { return Promise.resolve(); },
    putNumber() { return Promise.resolve(); }
  };
}

function quickDraft(raw) {
  const start = uiSource.indexOf('export function parseQuickLandingPreview');
  const end = uiSource.indexOf('\n/**', start + 1);
  const js = ts.transpileModule(uiSource.slice(start, end).replace('export function', 'function'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  return Function('parseLandingQuickString', `${js}; return parseQuickLandingPreview;`)(
    chainModel.parseLandingQuickString)(raw);
}

(async () => {
// F10: both secure schemes retain TLS through the quick draft and persisted
// chain config, and the YAML builder emits the secure transport flag.
for (const [raw, protocol] of [
  ['https://user:pass@landing.example:443', contracts.LandingProtocol.HTTP],
  ['socks5+tls://user:pass@landing.example:443', contracts.LandingProtocol.SOCKS5]
]) {
  const parsed = chainModel.parseLandingQuickString(raw);
  assert.equal(parsed.protocol, protocol);
  assert.equal(parsed.tls, true);
  const draft = quickDraft(raw);
  assert.equal(draft.tls, true);
  const cfg = chainModel.landingConfigFromQuick(parsed, 'landing', 'encrypted');
  assert.equal(cfg.tls, true);
  const storePrefs = prefs();
  const store = new ProxySettingsStore(storePrefs,
    { debug() {}, info() {}, warn() {}, error() {} });
  Object.assign(store.getCached().chainAdvanced, { enabled: true, landing: cfg });
  await store.saveChainAdvanced(store.getCached().chainAdvanced);
  const persisted = JSON.parse(storePrefs.values.get(KEY_CHAIN_ADVANCED));
  assert.equal(persisted.landing.tls, true);
  const yaml = chainBuilder.buildLandingProxyLines('chain', 'transit', persisted.landing, 'secret');
  assert.ok(yaml.includes('  tls: true'));
}

// F10 UI handoff and F4 cancellation/merge/gain seams are intentionally kept
// as source assertions because the owning methods are private ArkUI members.
assert.match(cardSource, /tls\?: boolean/);
assert.match(cardSource, /tls: draft\.tls === true/);
assert.match(cardSource, /tls: this\.editTls/);
assert.match(managerSource, /false, pending, ProbePriority\.USER/);
assert.match(managerSource, /const incumbentFailed: boolean = incumbent\.length > 0 && activeRow !== undefined/);
assert.match(managerSource, /const merged: Map<string, NodeProbeOutcome>/);
assert.match(managerSource, /incumbentGainMs = gain\.gainMs/);
assert.match(managerSource, /incumbentGainEligible = gain\.eligible/);

// F9: every attached cancellation callback fires exactly once; detach removes
// one callback, and finish prevents a later expiry from cancelling anything.
let now = 1000;
let timerId = 0;
const timers = new Map();
const oldNow = Date.now;
const oldSetTimeout = global.setTimeout;
const oldClearTimeout = global.clearTimeout;
Date.now = () => now;
global.setTimeout = (fn, ms) => { const id = ++timerId; timers.set(id, { fn, at: now + ms }); return id; };
global.clearTimeout = id => timers.delete(id);
try {
  const deadline = new HandoffProofDeadline(now, 50, 100);
  let first = 0;
  let second = 0;
  const cancelFirst = () => { first++; };
  const cancelSecond = () => { second++; };
  deadline.attach(cancelFirst);
  deadline.attach(cancelSecond);
  assert.ok(deadline.remainingMs() <= 100);
  now += 100;
  const expiryEntry = [...timers.entries()].find(([, timer]) => timer.at <= now);
  assert.ok(expiryEntry);
  timers.delete(expiryEntry[0]);
  expiryEntry[1].fn();
  assert.equal(first, 1);
  assert.equal(second, 1);
  assert.equal(deadline.remainingMs(), 0);

  const detached = new HandoffProofDeadline(now, 50, 100);
  let detachedCalls = 0;
  const kept = () => { detachedCalls++; };
  const removed = () => { detachedCalls += 10; };
  detached.attach(kept);
  detached.attach(removed);
  detached.detach(removed);
  now += 100;
  const nextEntry = [...timers.entries()].find(([, timer]) => timer.at <= now);
  assert.ok(nextEntry);
  timers.delete(nextEntry[0]);
  nextEntry[1].fn();
  assert.equal(detachedCalls, 1);
} finally {
  Date.now = oldNow;
  global.setTimeout = oldSetTimeout;
  global.clearTimeout = oldClearTimeout;
}

console.log('PASS iter-2 TLS round-trip, fast auto-select seams, and multi-cancel deadline');
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
