/* Focused regression tests for the Wave 7 startup / backup hygiene pass.
 *
 * Covers:
 *   - PreferencesStore sync init visibility, same-tick flush coalescing,
 *     dirty follow-up flushes, and durable flush ordering/failure propagation;
 *   - CoreServices parallel preferences + vault initialization with retry;
 *   - SubscriptionUpdater single-flight sharing, signature skip, busy skip,
 *     and guard cleanup even when the failure logger throws;
 *   - SubscriptionLoader pure-TS fallback (YAML / URI / Base64 UTF-8);
 *   - CapsuleBackupCodec UTF-8 byte budget for settings + subscriptions;
 *   - SessionIsolator WebStorage entry / field-length bounds.
 *
 * Usage: node tools/test-startup-backup-hygiene.cjs [path/to/typescript.js]
 */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));

require.extensions['.ets'] = (m, f) => {
  m._compile(ts.transpileModule(fs.readFileSync(f, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, f);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const logger = { debug() {}, info() {}, warn() {}, error() {}, errorObject() {} };
let preferenceStore = null;

function loadWith(handler, loader) {
  const original = Module._load;
  Module._load = function (name, parent, main) {
    const handled = handler(name, parent, main);
    if (handled !== undefined) {
      return handled;
    }
    return original.call(this, name, parent, main);
  };
  try {
    return loader();
  } finally {
    Module._load = original;
  }
}

function deferred() {
  let resolve, reject;
  const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
}

function tick() { return new Promise(resolve => setImmediate(resolve)); }

function makeFakeStore() {
  const puts = new Map();
  const removals = [];
  const state = { flushCalls: 0, gates: [], flushFails: false };
  state.flush = async () => {
    state.flushCalls++;
    const gate = deferred();
    state.gates.push(gate);
    if (state.flushFails) {
      await gate.promise;
      throw new Error('fixture flush failed');
    }
    await gate.promise;
  };
  state.store = {
    putSync(key, value) { puts.set(key, value); },
    deleteSync(key) { removals.push(key); },
    flush: state.flush
  };
  return { state, puts, removals };
}

function b64(text) {
  return Buffer.from(text, 'utf8').toString('base64');
}

let passed = 0;
async function test(name, body) {
  await body();
  passed++;
  console.log('PASS ' + name);
}

(async () => {
  // ---------------------------------------------------------------- startup
  const { PreferencesStore } = loadWith((name) => {
    if (name === '@kit.ArkData') {
      return { preferences: { getPreferencesSync: () => preferenceStore } };
    }
    if (name === '@kit.PerformanceAnalysisKit') return { hilog: logger };
    if (name === '@kit.AbilityKit') return { common: {} };
    if (name === '@kit.BasicServicesKit') return { BusinessError: Error };
    return undefined;
  }, () => require(path.join(root, 'core/storage/PreferencesStore.ets')));

  await test('PreferencesStore is ready synchronously after init() starts', async () => {
    const fake = makeFakeStore();
    preferenceStore = fake.state.store;
    const prefs = new PreferencesStore();
    assert.equal(prefs.isReady(), false);
    const ready = prefs.init({});
    assert.equal(prefs.isReady(), true, 'store must be assigned before awaiting init');
    await ready;
    assert.equal(prefs.getString('missing', 'fallback'), 'fallback');
  });

  await test('same-tick non-durable writes coalesce into one flush', async () => {
    const fake = makeFakeStore();
    preferenceStore = fake.state.store;
    const prefs = new PreferencesStore();
    await prefs.init({});
    const pending = [
      prefs.putString('a', '1'),
      prefs.putNumber('b', 2),
      prefs.putBoolean('c', true),
      prefs.remove('d')
    ];
    await tick();
    assert.equal(fake.state.flushCalls, 1, 'one flush for the whole burst');
    assert.equal(fake.puts.get('a'), '1');
    assert.equal(fake.puts.get('b'), 2);
    assert.equal(fake.puts.get('c'), true);
    assert.deepEqual(fake.removals, ['d']);
    fake.state.gates[0].resolve();
    await Promise.all(pending);
    assert.equal(fake.state.flushCalls, 1);
  });

  await test('write during in-flight flush triggers exactly one dirty follow-up', async () => {
    const fake = makeFakeStore();
    preferenceStore = fake.state.store;
    const prefs = new PreferencesStore();
    await prefs.init({});
    const first = prefs.putString('a', '1');
    await tick();
    assert.equal(fake.state.flushCalls, 1);
    const duringA = prefs.putString('b', '2');
    const duringB = prefs.putString('c', '3');
    await tick();
    assert.equal(fake.state.flushCalls, 1, 'no overlapping flush while first is in flight');
    fake.state.gates[0].resolve();
    await tick();
    assert.equal(fake.state.flushCalls, 2, 'one follow-up flush covers both writes');
    fake.state.gates[1].resolve();
    await Promise.all([first, duringA, duringB]);
    assert.equal(fake.puts.get('b'), '2');
    assert.equal(fake.puts.get('c'), '3');
    assert.equal(fake.state.flushCalls, 2);
  });

  await test('durable write waits for the coalesced pump and propagates flush failure', async () => {
    const fake = makeFakeStore();
    preferenceStore = fake.state.store;
    const prefs = new PreferencesStore();
    await prefs.init({});
    const nonDurable = prefs.putString('a', '1');
    await tick();
    assert.equal(fake.state.flushCalls, 1);
    const durable = prefs.putStringDurable('critical', 'yes');
    await tick();
    assert.equal(fake.state.flushCalls, 1, 'durable flush must not overlap the pump');
    assert.equal(fake.puts.get('critical'), 'yes');
    fake.state.flushFails = true;
    fake.state.gates[0].resolve();
    await tick();
    assert.equal(fake.state.flushCalls, 2, 'durable write performs its own observed flush');
    fake.state.gates[1].resolve();
    await assert.rejects(durable, /保存失败/);
    await nonDurable;
  });

  // ------------------------------------------------------------ CoreServices
  const corePath = path.join(root, 'core/CoreServices.ets');
  const coreState = { prefsInits: 0, vaultInits: 0, prefsImpl: null, vaultImpl: null };
  class FakePrefs {
    init() { coreState.prefsInits++; return coreState.prefsImpl(); }
  }
  class FakeVault {
    init() { coreState.vaultInits++; return coreState.vaultImpl(); }
  }
  const { RetryableInit } = require(path.join(root, 'core/RetryableInit.ets'));
  const { CoreServices } = loadWith((name, parent) => {
    if (parent && parent.filename === corePath) {
      if (name === './logging/SafeLogger') return { SafeLogger: class {}, appLogger: logger };
      if (name === './RetryableInit') return { RetryableInit };
      if (name === './security/HuksVault') return { HuksVault: FakeVault };
      if (name === './storage/PreferencesStore') return { PreferencesStore: FakePrefs };
    }
    if (name === '@kit.AbilityKit') return { common: {} };
    return undefined;
  }, () => require(corePath));

  await test('CoreServices runs prefs + vault init in parallel and retries after failure', async () => {
    coreState.prefsImpl = () => Promise.reject(new Error('prefs down'));
    coreState.vaultImpl = () => Promise.resolve();
    await assert.rejects(CoreServices.init({}), /prefs down/);
    assert.equal(coreState.prefsInits, 1);
    assert.equal(coreState.vaultInits, 1, 'vault init starts without waiting for prefs');
    assert.equal(CoreServices.isInitialized, false);

    const prefsGate = deferred();
    const vaultGate = deferred();
    coreState.prefsImpl = () => prefsGate.promise;
    coreState.vaultImpl = () => vaultGate.promise;
    const pending = CoreServices.init({});
    assert.equal(coreState.prefsInits, 2, 'retry starts prefs init again');
    assert.equal(coreState.vaultInits, 2, 'retry starts vault init again');
    prefsGate.resolve();
    await tick();
    assert.equal(CoreServices.isInitialized, false, 'not complete until vault resolves');
    vaultGate.resolve();
    await pending;
    assert.equal(CoreServices.isInitialized, true);
  });

  // ------------------------------------------------------ SubscriptionUpdater
  const updaterPath = path.join(root, 'proxy/subscription/SubscriptionUpdater.ets');
  const { SubscriptionUpdater, subscriptionDue } = loadWith((name, parent) => {
    if (name === './Subscriptions' && parent && parent.filename === updaterPath) {
      return { redactUrlSecrets: (text) => text, Subscriptions: class {} };
    }
    return undefined;
  }, () => require(updaterPath));

  await test('SubscriptionUpdater single-flight, signature skip, busy skip and error cleanup', async () => {
    assert.equal(subscriptionDue(0, 24, 100000000), false);
    assert.equal(subscriptionDue(1, 24, 100000000), true);

    function fakeSubs(refresh) {
      const record = { id: 's1', name: 'S1', updatedAt: 1, updateIntervalHours: 1 };
      return {
        inits: 0,
        refreshed: [],
        async init() { this.inits++; },
        list() { return [record]; },
        hasRefreshableSource() { return true; },
        getActiveId() { return 's1'; },
        async refreshSubscription(id) {
          this.refreshed.push(id);
          if (refresh !== undefined) {
            return refresh(id);
          }
          return { ok: true };
        }
      };
    }
    const reset = () => {
      SubscriptionUpdater.inFlight = null;
      SubscriptionUpdater.lastCheckAt = 0;
    };

    // Concurrent triggers share the exact same in-flight promise.
    reset();
    let finishRefresh;
    const gate = new Promise((resolve) => { finishRefresh = resolve; });
    const subs = fakeSubs(async () => { await gate; return { ok: true }; });
    const p1 = SubscriptionUpdater.maybeUpdate(subs, () => false, async () => true);
    const p2 = SubscriptionUpdater.maybeUpdate(subs, () => false, async () => true);
    assert.equal(p1, p2, 'concurrent calls must share one round');
    finishRefresh();
    const outcome = await p1;
    assert.equal(outcome.updated, true);
    assert.equal(SubscriptionUpdater.inFlight, null);
    assert.equal(subs.refreshed.length, 1);

    // Busy skip must not consume the 30-minute throttle.
    reset();
    const busySubs = fakeSubs();
    assert.equal(await SubscriptionUpdater.maybeUpdate(busySubs, () => true, async () => true), null);
    assert.equal(SubscriptionUpdater.lastCheckAt, 0);
    const afterBusy = await SubscriptionUpdater.maybeUpdate(busySubs, () => false, async () => true);
    assert.equal(afterBusy.updated, true);
    assert.equal(busySubs.refreshed.length, 1);

    // Unchanged signature skips the pool reload entirely.
    reset();
    const unchangedSubs = fakeSubs();
    let reloads = 0;
    const unchanged = await SubscriptionUpdater.maybeUpdate(
      unchangedSubs, () => false, async () => true,
      { computeSignature: () => 'sig', onPoolReload: async () => { reloads++; return true; } });
    assert.equal(unchanged.updated, true);
    assert.equal(reloads, 0);

    // Changed signature invokes the reload hook; absent hooks fall back.
    reset();
    const changedSubs = fakeSubs();
    let sigCalls = 0;
    let changedReloads = 0;
    await SubscriptionUpdater.maybeUpdate(
      changedSubs, () => false, async () => true,
      { computeSignature: () => 'sig-' + (++sigCalls),
        onPoolReload: async () => { changedReloads++; return true; } });
    assert.equal(changedReloads, 1);
    reset();
    const fallbackSubs = fakeSubs();
    let fallbackReloads = 0;
    await SubscriptionUpdater.maybeUpdate(fallbackSubs, () => false,
      async () => { fallbackReloads++; return true; });
    assert.equal(fallbackReloads, 1);

    // A throwing logger/error path must clear the single-flight guard.
    reset();
    const originalWarn = console.warn;
    console.warn = () => { throw new Error('logger failed'); };
    try {
      const broken = fakeSubs();
      broken.init = async () => { throw new Error('init failed'); };
      const failed = await SubscriptionUpdater.maybeUpdate(broken, () => false, async () => true);
      assert.equal(failed, null);
      assert.equal(SubscriptionUpdater.inFlight, null);
    } finally {
      console.warn = originalWarn;
    }
    const recovered = await SubscriptionUpdater.maybeUpdate(fakeSubs(), () => false, async () => true);
    assert.equal(recovered.updated, true);
  });

  // ------------------------------------------------------ SubscriptionLoader
  const {
    normalizeSubscriptionFallback,
    parseSubscriptionTextFallback
  } = loadWith((name) => {
    if (name === '@kit.NetworkKit') return { http: { createHttp() { throw new Error('unused'); } } };
    if (name.endsWith('/core/MihomoCore')) {
      return { MihomoCore: { normalizeSubscription() { throw new Error('native unavailable'); } } };
    }
    if (name.endsWith('/filter/RegionDict')) {
      return { classifyNodeRegion() { return { code: 'XX', label: '', tier: 0 }; } };
    }
    if (name.endsWith('/config/ConfigBuilder')) return {
      q: value => String(value),
      blockScalarNameOf: () => null,
      YamlBlockScalarTracker: class { isPayload() { return false; } }
    };
    return undefined;
  }, () => require(path.join(root, 'proxy/subscription/SubscriptionLoader.ets')));

  await test('fallback normalization preserves YAML, URI list and Base64 UTF-8 semantics', () => {
    const yaml = 'proxies:\n  - name: Direct A\n    type: ss\n    server: a.example.test\n    port: 443';
    const yamlResult = normalizeSubscriptionFallback(yaml);
    assert.equal(yamlResult.ok, true);
    assert.equal(yamlResult.yaml, yaml);

    const uriList = 'ss://' + b64('aes-128-gcm:pass') + '@a.example.test:443#Node%20A\n' +
      'trojan://secret@b.example.test:443?sni=b.example.test#Node%20B\n';
    const uriResult = normalizeSubscriptionFallback(uriList);
    assert.equal(uriResult.ok, true);
    assert.ok(uriResult.yaml.includes('proxies:'));
    assert.ok(uriResult.yaml.includes('name: Node A'));
    assert.ok(uriResult.yaml.includes('name: Node B'));

    const unicodeYaml = 'proxies:\n  - name: 测试节点\n    type: ss\n    server: c.example.test\n    port: 443';
    const decoded = normalizeSubscriptionFallback(b64(unicodeYaml));
    assert.equal(decoded.ok, true);
    assert.ok(decoded.yaml.includes('name: 测试节点'), 'UTF-8 base64 decode must preserve multi-byte text');

    const padded = normalizeSubscriptionFallback(b64(uriList));
    assert.equal(padded.ok, true);
    assert.equal(padded.yaml, uriResult.yaml, 'base64 URI list matches plain URI list');

    const bom = normalizeSubscriptionFallback('\uFEFF' + yaml);
    assert.equal(bom.ok, true);
    assert.equal(bom.yaml, yaml);
  });

  await test('pasted fallback parses nodes and rejects non-subscription text', () => {
    const list = 'ss://' + b64('aes-128-gcm:pass') + '@a.example.test:443#Node%20A\n';
    const parsed = parseSubscriptionTextFallback(list);
    assert.equal(parsed.ok, true);
    assert.equal(parsed.data.proxies.length, 1);
    assert.equal(parsed.data.proxies[0].name, 'Node A');
    const invalid = parseSubscriptionTextFallback('not a subscription');
    assert.equal(invalid.ok, false);
    const empty = normalizeSubscriptionFallback('   ');
    assert.equal(empty.ok, false);
  });

  // ----------------------------------------------------- backup / session caps
  const keyProxy = new Proxy({}, { get: (_target, prop) => 'stub.' + String(prop) });
  const codecPath = path.join(root, 'core/backup/CapsuleBackupCodec.ets');
  const codec = loadWith((name) => {
    if (name.endsWith('/constants/StorageKeys')) return keyProxy;
    if (name.endsWith('/proxy/core/ProxySettings')) return keyProxy;
    return undefined;
  }, () => require(codecPath));

  function validSnapshot() {
    return {
      settings: codec.CAPSULE_FIELDS.map((field) => ({
        id: field.id,
        value: field.type === 'string' ? 'x' : field.type === 'number' ? 1 : true
      })),
      subscriptions: [],
      activeSubscription: ''
    };
  }

  await test('capsule UTF-8 byte length and snapshot byte budgets are enforced', () => {
    const MAX = codec.MAX_CAPSULE_BYTES;
    assert.equal(codec.capsuleTextByteLength('ascii'), 5);
    assert.equal(codec.capsuleTextByteLength('中文'), 6);
    assert.equal(codec.capsuleTextByteLength('\uD83D\uDE80'), 4);
    assert.equal(codec.capsuleTextByteLength('\uD800'), 3);
    assert.equal(codec.capsuleTextByteLength('x'.repeat(MAX + 1)), MAX + 1);

    const valid = codec.readCapsuleSnapshot(validSnapshot(), false);
    assert.equal(valid.settings.length, codec.CAPSULE_FIELDS.length);

    // 22M CJK chars is below MAX in UTF-16 length but above MAX in UTF-8 bytes.
    const oversized = validSnapshot();
    const stringField = codec.CAPSULE_FIELDS.find((field) => field.type === 'string');
    const cjk = '中'.repeat(Math.ceil(MAX / 3));
    assert.ok(cjk.length < MAX);
    oversized.settings.find((setting) => setting.id === stringField.id).value = cjk;
    assert.throws(() => codec.readCapsuleSnapshot(oversized, false), /备份格式无效/);

    const oversizedYaml = validSnapshot();
    oversizedYaml.subscriptions.push({
      record: {
        id: 'sub-1', name: 'Sub', url: 'https://example.test/sub', urlEncrypted: '',
        updatedAt: 1, nodeCount: 1, updateIntervalHours: 24, active: true
      },
      yaml: 'y'.repeat(MAX + 1)
    });
    assert.throws(() => codec.readCapsuleSnapshot(oversizedYaml, false), /备份格式无效/);
  });

  const sessionPath = path.join(root, 'profiles/SessionIsolator.ets');
  const session = loadWith((name) => {
    if (name === '@kit.ArkWeb') return { webview: {} };
    if (name.endsWith('/core/constants/AppConfig')) {
      return { isAllowedChatGptHost: host => host === 'chatgpt.com' };
    }
    if (name.endsWith('/fingerprint/FingerprintScriptBuilder')) {
      return { escapeJsStringLiteral: value => value };
    }
    return undefined;
  }, () => require(sessionPath));

  await test('WebStorage capture and sanitize enforce entry and field-length bounds', () => {
    const MAX_FIELD = session.MAX_VAULT_STORAGE_FIELD_LENGTH;
    const MAX_ENTRIES = session.MAX_VAULT_STORAGE_ENTRIES;
    assert.equal(MAX_FIELD, 64 * 1024);
    const over = 'v'.repeat(MAX_FIELD + 1);
    const atLimit = 'k'.repeat(MAX_FIELD);

    const clean = session.sanitizeStorageSnapshot({
      origin: 'https://chatgpt.com',
      capturedAt: 123,
      localStorage: [
        { key: 'ok', value: '1' },
        { key: '', value: 'drop-empty-key' },
        { key: 'bigvalue', value: over },
        { key: atLimit, value: 'edge-key' },
        { key: 'bigkey' + over, value: 'edge-value' },
        { key: 'edgevalue', value: atLimit }
      ],
      sessionStorage: [
        { key: 's-ok', value: '2' },
        { key: 's-big', value: over }
      ]
    });
    assert.deepEqual(clean.localStorage.map(entry => entry.key), ['ok', atLimit, 'edgevalue']);
    assert.deepEqual(clean.sessionStorage.map(entry => entry.key), ['s-ok']);

    const parsed = session.parseStorageCaptureJson(JSON.stringify({
      origin: 'https://chatgpt.com',
      capturedAt: 77,
      localStorage: [
        { key: 'ok', value: '1' },
        { key: 'big', value: over },
        { key: 'edge', value: atLimit }
      ],
      sessionStorage: [
        { key: 's-ok', value: '2' },
        { key: 's-big', value: over }
      ]
    }));
    assert.equal(parsed.origin, 'https://chatgpt.com');
    assert.deepEqual(parsed.localStorage.map(entry => entry.key), ['ok', 'edge']);
    assert.deepEqual(parsed.sessionStorage.map(entry => entry.key), ['s-ok']);

    const many = Array.from({ length: MAX_ENTRIES + 25 },
      (_, i) => ({ key: 'k' + i, value: 'v' }));
    const capped = session.sanitizeStorageSnapshot({
      origin: '', capturedAt: 1, localStorage: many, sessionStorage: many
    });
    assert.equal(capped.localStorage.length, MAX_ENTRIES);
    assert.equal(capped.sessionStorage.length, MAX_ENTRIES);
    const cappedParsed = session.parseStorageCaptureJson(JSON.stringify({
      origin: 'x', capturedAt: 1, localStorage: many, sessionStorage: many
    }));
    assert.equal(cappedParsed.localStorage.length, MAX_ENTRIES);
    assert.equal(cappedParsed.sessionStorage.length, MAX_ENTRIES);
  });

  console.log(`Startup / backup hygiene: ${passed} tests passed.`);
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
