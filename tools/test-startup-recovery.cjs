'use strict';

// Cold-start recovery regressions. Each section below drives one startup path
// through its production source with platform stubs.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const Module = require('node:module');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = (relative) => fs.readFileSync(path.join(root, relative), 'utf8');
const transpile = (text) => ts.transpileModule(text, {
  compilerOptions: { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS }
}).outputText;
const flush = async () => { for (let i = 0; i < 40; i++) await Promise.resolve(); };
let passed = 0;
async function test(name, body) { await body(); passed++; console.log('PASS', name); }

function compileModule(relative, imports) {
  const source = transpile(read(relative).replace(/import lazy /g, 'import '));
  const module = { exports: {} };
  vm.runInThisContext('(function(require, exports, module) {' + source + '\n})', { filename: relative })(
    (id) => {
      if (!Object.hasOwn(imports, id)) throw new Error('unexpected dependency ' + id + ' in ' + relative);
      return imports[id];
    }, module.exports, module);
  return module.exports;
}

function stringConstants(relative) {
  return Object.fromEntries(Array.from(read(relative).matchAll(/export const ([A-Z_]+): string = '([^']+)';/g),
    ([, symbol, value]) => [symbol, value]));
}

/** Class members (methods and arrow-function fields) by name, as source text. */
function classMembers(relative, className, names) {
  const file = ts.createSourceFile(relative, read(relative), ts.ScriptTarget.Latest, true);
  const owner = file.statements.find((node) => ts.isClassDeclaration(node) && node.name.getText(file) === className);
  assert.ok(owner, className);
  const found = owner.members.filter((member) => member.name && names.includes(member.name.getText(file)));
  assert.deepEqual(found.map((member) => member.name.getText(file)).sort(), [...names].sort(), 'members of ' + className);
  return found.map((member) => member.getText(file)).join('\n');
}

/** Value of a module-level `const NAME: type = <literal>;` so tests follow the shipped tuning. */
function moduleLiteral(relative, name) {
  const match = read(relative).match(new RegExp('^const ' + name + ': [^=]+= (.+);$', 'm'));
  assert.ok(match, name);
  return JSON.parse(match[1].replace(/'/g, '"'));
}

// ---------------------------------------------------------------------------
// Capsule restore journal: one that cannot be applied is set aside instead of
// failing every launch and every 重试.
// ---------------------------------------------------------------------------

const encoding = {
  TextEncoder: class { encodeInto(value) { return new TextEncoder().encode(value); } },
  TextDecoder: { create: (...params) => {
    const decoder = new TextDecoder(...params);
    return { decodeToString: (bytes) => decoder.decode(bytes) };
  } },
  Base64Helper: class {}
};

function memoryFiles(files) {
  return {
    OpenMode: { READ_ONLY: 0, WRITE_ONLY: 1, CREATE: 2, TRUNC: 4 },
    open: async (name, mode) => {
      if (mode !== 0) files.set(name, Buffer.alloc(0));
      if (!files.has(name)) throw new Error('missing file');
      return { fd: { name, offset: 0 } };
    },
    close: async () => {},
    stat: async ({ name }) => ({ size: files.get(name).byteLength }),
    read: async (descriptor, bytes, { length }) => {
      const data = files.get(descriptor.name).subarray(descriptor.offset, descriptor.offset + length);
      new Uint8Array(bytes).set(data);
      descriptor.offset += data.byteLength;
      return data.byteLength;
    },
    write: async ({ name }, bytes, { length }) => {
      files.set(name, Buffer.concat([files.get(name), Buffer.from(bytes).subarray(0, length)]));
      return length;
    },
    fsync: async () => {},
    rename: async (from, to) => {
      if (!files.has(from)) throw new Error('missing file');
      files.set(to, files.get(from)); files.delete(from);
    },
    unlink: async (name) => {
      if (!files.has(name)) throw new Error('missing file');
      files.delete(name);
    },
    access: async (name) => files.has(name),
    mkdir: async (name) => { files.set(name, Buffer.alloc(0)); }
  };
}

function capsuleApp() {
  const sub = stringConstants('proxy/subscription/Subscriptions.ets');
  const keys = stringConstants('core/constants/StorageKeys.ets');
  const proxyConstants = { DEFAULT_MIXED_PORT: 17892, DEFAULT_CONTROLLER_PORT: 19092,
    DEFAULT_CANDIDATE_POOL_SIZE: 60, DEFAULT_MAX_SLOTS_PER_HOST: 4,
    LEGACY_CANDIDATE_POOL_SIZE: 5, LEGACY_MAX_SLOTS_PER_HOST: 2 };
  const proxyImports = {
    '../../core/logging/SafeLogger': { appLogger: {} }, '../../contracts/ProxyContracts': {},
    '../../contracts/CoreContracts': {}, '../../contracts/NetworkAutomationContracts': {},
    './NetworkAutoRuleEngine': {}, './ProxyConstants': proxyConstants
  };
  if (/from '\.\/AutoSwitchPolicy'/.test(read('proxy/core/ProxySettings.ets'))) {
    proxyImports['./AutoSwitchPolicy'] = compileModule('proxy/core/AutoSwitchPolicy.ets', {});
  }
  const proxy = compileModule('proxy/core/ProxySettings.ets', proxyImports);
  const codec = compileModule('core/backup/CapsuleBackupCodec.ets', {
    '../constants/StorageKeys': keys, '../../proxy/core/ProxySettings': proxy, '@kit.ArkTS': { util: encoding }
  });
  const files = new Map();
  const io = memoryFiles(files);
  const prefs = new Map();
  const store = {
    hasSync: (key) => prefs.has(key),
    getSync: (key, fallback) => prefs.has(key) ? prefs.get(key) : fallback,
    putSync: (key, value) => { prefs.set(key, value); },
    deleteSync: (key) => { prefs.delete(key); },
    flush: async () => {}
  };
  const warnings = [];
  const events = [];
  const context = { filesDir: '/chat', eventHub: { emit: (name) => events.push(name) } };
  const backup = (name, deps = {}) => compileModule('core/backup/' + name + '.ets', deps);
  const policy = backup('CapsuleAppPolicy');
  const service = compileModule('core/backup/CapsuleBackupService.ets', {
    '@kit.AbilityKit': { bundleManager: { BundleFlag: { GET_BUNDLE_INFO_DEFAULT: 0 },
      getBundleInfoForSelfSync: () => ({ name: 'com.bowen.chatgpt' }) } },
    '@kit.ArkData': { preferences: { getPreferencesSync: () => store } },
    '@kit.ArkTS': { util: encoding },
    '@kit.CryptoArchitectureKit': { cryptoFramework: {} },
    '@kit.CoreFileKit': { fileIo: io, picker: {} },
    '../CoreServices': { CoreServices: { isInitialized: true, vault: {},
      logger: { warn: (tag, message) => warnings.push(message) } } },
    '../security/HuksVault': { HUKS_PAYLOAD_PREFIX: 'huks1:' },
    '../storage/PreferencesStore': { PREFS_FILE_NAME: 'fixture' },
    '../../proxy/subscription/Subscriptions': { ...sub, redactUrlSecrets: (url) => url },
    '../../proxy/core/ProxySettings': proxy,
    '../../proxy/core/ProxyConstants': proxyConstants,
    './CapsuleBackupCodec': codec,
    './CapsuleMergePolicy': {}, './PortableCapsule': {}, './PortableAccounts': {},
    './CapsuleAppPolicy': policy
  });
  const journal = context.filesDir + '/arkweb-capsule-restore-v1.json';
  return { service, codec, proxy, sub, files, io, prefs, store, warnings, events, context, journal };
}

function journalSnapshot(app) {
  const values = { mode: 'rule', enabled: true, mixedPort: 12001, controllerPort: 12002 };
  return {
    settings: app.codec.CAPSULE_FIELDS.map((field) => ({ id: field.id, value: Object.hasOwn(values, field.id)
      ? values[field.id] : field.type === 'string' ? '' : field.type === 'number' ? 0 : false })),
    subscriptions: [{ record: { id: 'restored-1', name: 'restored', url: 'https://example.test/sub',
      urlEncrypted: 'huks1:fixture', updatedAt: 1, nodeCount: 2, updateIntervalHours: 24, active: true },
    yaml: 'proxies: []\n' }],
    activeSubscription: 'restored-1'
  };
}

function seedLivePrefs(app) {
  app.prefs.set(app.proxy.KEY_PROXY_ENABLED, false);
  app.prefs.set(app.proxy.KEY_MIXED_PORT, 13000);
  app.prefs.set(app.sub.KEY_REGISTRY, '[]');
  app.prefs.set(app.sub.KEY_ACTIVE_ID, '');
  assert.ok(!app.prefs.has(app.proxy.KEY_PROXY_MODE), 'the restore adds a key the rollback must delete again');
  return new Map(app.prefs);
}

async function capsuleTests() {
  await test('unreadable pending restores are set aside once and boot continues', async () => {
    const wellFormed = capsuleApp();
    const skewed = journalSnapshot(wellFormed);
    skewed.settings.pop();
    const variants = {
      'non-JSON': Buffer.from('{"settings":[', 'utf8'),
      empty: Buffer.alloc(0),
      'invalid UTF-8': Buffer.from([0x7b, 0xff, 0xfe, 0x7d]),
      'wrong shape': Buffer.from('{"settings":{}}', 'utf8'),
      'field set from another app version': Buffer.from(JSON.stringify(skewed), 'utf8')
    };
    for (const [name, bytes] of Object.entries(variants)) {
      const app = capsuleApp();
      const live = seedLivePrefs(app);
      app.files.set(app.journal, bytes);
      await app.service.applyPendingCapsuleRestore(app.context);
      assert.ok(!app.files.has(app.journal), name + ': journal leaves the boot path');
      assert.deepEqual(app.files.get(app.journal + '.rejected'), bytes, name + ': original bytes kept aside');
      assert.deepEqual(app.prefs, live, name + ': live settings untouched');
      assert.deepEqual(app.events, [app.service.CAPSULE_RESTORE_REJECTED_EVENT], name + ': one notice');
      await app.service.applyPendingCapsuleRestore(app.context);
      assert.equal(app.events.length, 1, name + ': the next launch is a clean no-op');
    }
  });

  await test('a failed journal probe stays a retryable init failure', async () => {
    const app = capsuleApp();
    app.files.set(app.journal, Buffer.from('{', 'utf8'));
    app.io.access = async () => { throw new Error('probe I/O'); };
    await assert.rejects(app.service.applyPendingCapsuleRestore(app.context), /probe I\/O/);
    assert.ok(app.files.has(app.journal) && !app.files.has(app.journal + '.rejected'));
    assert.deepEqual(app.events, []);
  });

  await test('an apply failure rolls settings back, retries once, then sets the journal aside', async () => {
    const app = capsuleApp();
    const live = seedLivePrefs(app);
    const bytes = Buffer.from(JSON.stringify(journalSnapshot(app)), 'utf8');
    app.files.set(app.journal, bytes);
    app.store.flush = async () => { throw new Error('flush failed'); };
    await assert.rejects(app.service.applyPendingCapsuleRestore(app.context), /flush failed/);
    assert.deepEqual(app.prefs, live, 'half-applied in-memory values are undone');
    assert.ok(app.files.has(app.journal), 'the first failure keeps the journal for 重试');
    assert.deepEqual(app.events, []);
    await app.service.applyPendingCapsuleRestore(app.context);
    assert.deepEqual(app.prefs, live);
    assert.ok(!app.files.has(app.journal));
    assert.deepEqual(app.files.get(app.journal + '.rejected'), bytes);
    assert.deepEqual(app.events, [app.service.CAPSULE_RESTORE_REJECTED_EVENT]);
    assert.ok(app.warnings.includes('pending restore set aside: apply failed'));
  });

  await test('a transient apply failure succeeds on retry and resets the failure budget', async () => {
    const app = capsuleApp();
    seedLivePrefs(app);
    app.files.set(app.journal, Buffer.from(JSON.stringify(journalSnapshot(app)), 'utf8'));
    let failures = 1;
    app.store.flush = async () => { if (failures-- > 0) throw new Error('flush failed'); };
    await assert.rejects(app.service.applyPendingCapsuleRestore(app.context), /flush failed/);
    await app.service.applyPendingCapsuleRestore(app.context);
    assert.ok(!app.files.has(app.journal) && !app.files.has(app.journal + '.rejected'));
    assert.equal(app.prefs.get(app.proxy.KEY_PROXY_ENABLED), true);
    assert.equal(app.prefs.get(app.proxy.KEY_PROXY_MODE), 'rule');
    assert.equal(app.prefs.get(app.sub.KEY_ACTIVE_ID), 'restored-1');
    assert.equal(JSON.parse(app.prefs.get(app.sub.KEY_REGISTRY))[0].id, 'restored-1');
    assert.equal(app.files.get('/chat/' + app.sub.SUB_DIR + '/restored-1.yaml').toString(), 'proxies: []\n');
    assert.deepEqual(app.events, []);
    app.files.set(app.journal, Buffer.from(JSON.stringify(journalSnapshot(app)), 'utf8'));
    failures = 1;
    await assert.rejects(app.service.applyPendingCapsuleRestore(app.context), /flush failed/,
      'success cleared the budget, so the next failure is retried instead of set aside');
    assert.ok(app.files.has(app.journal));
  });

  await test('setting a journal aside falls back to deletion and never blocks boot', async () => {
    const renameFails = capsuleApp();
    renameFails.files.set(renameFails.journal, Buffer.from('{', 'utf8'));
    renameFails.io.rename = async () => { throw new Error('rename failed'); };
    await renameFails.service.applyPendingCapsuleRestore(renameFails.context);
    assert.ok(!renameFails.files.has(renameFails.journal) && !renameFails.files.has(renameFails.journal + '.rejected'));
    assert.equal(renameFails.events.length, 1);

    const stuck = capsuleApp();
    stuck.files.set(stuck.journal, Buffer.from('{', 'utf8'));
    stuck.io.rename = async () => { throw new Error('rename failed'); };
    stuck.io.unlink = async () => { throw new Error('unlink failed'); };
    delete stuck.context.eventHub;
    await stuck.service.applyPendingCapsuleRestore(stuck.context);
    assert.ok(stuck.files.has(stuck.journal), 'the file is stuck, but init still resolves');
    assert.ok(stuck.warnings.includes('pending restore could not be moved or removed'));
  });
}

// ---------------------------------------------------------------------------
// EntryAbility loadContent: bounded retry, then end the ability instead of a
// permanent blank window.
// ---------------------------------------------------------------------------

const ABILITY = 'entryability/EntryAbility.ets';
const RETRY_DELAYS_MS = moduleLiteral(ABILITY, 'LOAD_CONTENT_RETRY_DELAYS_MS');

function abilityFixture() {
  const timers = new Map();
  let nextTimer = 1;
  const calls = { loads: 0, terminate: 0, toasts: [], chrome: 0, errors: [] };
  const ctx = {
    console,
    appLogger: { info() {}, warn() {}, error: (tag, message) => calls.errors.push(message) },
    LOAD_CONTENT_RETRY_DELAYS_MS: RETRY_DELAYS_MS,
    RESTORE_REJECTED_NOTICE: moduleLiteral(ABILITY, 'RESTORE_REJECTED_NOTICE'),
    RESTORE_REJECTED_TOAST_MS: 3500,
    systemToastOptions: (message, duration) => ({ message, duration }),
    setTimeout: (fn, delay) => { const id = nextTimer++; timers.set(id, { fn, delay }); return id; },
    clearTimeout: (id) => { timers.delete(id); }
  };
  const members = classMembers(ABILITY, 'EntryAbility', ['contentLoadEpoch', 'contentRetryTimer',
    'restoreNoticePending', 'onRestoreRejected', 'loadIndexContent', 'retryIndexContent',
    'invalidateContentLoad', 'showRestoreNotice']);
  vm.runInNewContext(transpile('class Host {\n' + members + '\n}\nglobalThis.Host = Host;'), ctx);
  const window = { getUIContext: () => ({ getPromptAction: () => ({ showToast: (options) => calls.toasts.push(options) }) }) };
  const ability = Object.assign(new ctx.Host(), {
    mainWindow: window, contentReady: false,
    context: { terminateSelf: () => { calls.terminate++; return Promise.resolve(); } },
    logError: (message) => calls.errors.push(message),
    applyChromeAfterContent: () => { calls.chrome++; },
    queueWindowChromeReapply() {}
  });
  const results = [];
  const callbacks = [];
  const stage = {
    loadContent: (url, callback) => {
      assert.equal(url, 'pages/Index');
      calls.loads++;
      const result = results.shift() ?? 'ok';
      if (result === 'throw') { const err = new Error('sync'); err.code = 1300002; throw err; }
      if (result === 'hold') { callbacks.push(callback); return; }
      callback(result === 'ok' ? { code: 0 } : { code: result });
    }
  };
  const start = () => { ability.invalidateContentLoad(); ability.loadIndexContent(stage, window, ability.contentLoadEpoch, 0); };
  const fireTimers = () => {
    const pending = Array.from(timers.entries());
    timers.clear();
    for (const [, timer] of pending) timer.fn();
    return pending.map(([, timer]) => timer.delay);
  };
  return { ability, stage, window, results, callbacks, timers, calls, start, fireTimers };
}

async function abilityTests() {
  await test('loadContent success needs one attempt and arms the window chrome', async () => {
    const fx = abilityFixture();
    fx.start();
    assert.equal(fx.calls.loads, 1);
    assert.equal(fx.ability.contentReady, true);
    assert.equal(fx.calls.chrome, 1);
    assert.equal(fx.timers.size, 0);
  });

  await test('loadContent failures retry with the declared backoff and recover', async () => {
    const fx = abilityFixture();
    fx.results.push(1300002, 'throw');
    fx.start();
    assert.equal(fx.ability.contentReady, false);
    assert.deepEqual(fx.fireTimers(), [RETRY_DELAYS_MS[0]]);
    assert.deepEqual(fx.fireTimers(), [RETRY_DELAYS_MS[1]], 'a synchronous throw is retried like a callback error');
    assert.equal(fx.calls.loads, 3);
    assert.equal(fx.ability.contentReady, true);
    assert.equal(fx.calls.terminate, 0);
  });

  await test('loadContent that keeps failing ends the ability instead of a permanent blank window', async () => {
    const fx = abilityFixture();
    fx.results.push(...Array(RETRY_DELAYS_MS.length + 1).fill(1300002));
    fx.start();
    while (fx.timers.size > 0) fx.fireTimers();
    assert.equal(fx.calls.loads, RETRY_DELAYS_MS.length + 1, 'retries are bounded');
    assert.equal(fx.calls.terminate, 1);
    assert.equal(fx.ability.contentReady, false);
    assert.ok(fx.calls.errors.some((message) => /loadContent failed code=1300002 attempts=3; ending ability/.test(message)));
  });

  await test('a replaced or destroyed window stage cancels the retry and ignores stale callbacks', async () => {
    const fx = abilityFixture();
    fx.results.push(1300002);
    fx.start();
    assert.equal(fx.timers.size, 1);
    fx.ability.invalidateContentLoad();
    assert.equal(fx.timers.size, 0, 'onWindowStageDestroy clears the pending retry');

    const late = abilityFixture();
    late.results.push('hold');
    late.start();
    late.start();
    assert.equal(late.ability.contentReady, true, 'the replacement stage loaded');
    late.ability.contentReady = false;
    late.callbacks[0]({ code: 1300002 });
    assert.equal(late.timers.size, 0, 'the first stage callback is stale and cannot schedule a retry');
    assert.equal(late.calls.terminate, 0);
    late.callbacks[0]({ code: 0 });
    assert.equal(late.ability.contentReady, false);
  });

  await test('a set-aside restore shows one toast once Index content exists', async () => {
    const fx = abilityFixture();
    fx.ability.onRestoreRejected();
    assert.equal(fx.calls.toasts.length, 0, 'no UI context before loadContent completes');
    fx.start();
    assert.equal(fx.calls.toasts.length, 1);
    assert.equal(fx.calls.toasts[0].message, moduleLiteral(ABILITY, 'RESTORE_REJECTED_NOTICE'));
    fx.ability.showRestoreNotice();
    assert.equal(fx.calls.toasts.length, 1, 'the notice is one-shot');
    fx.ability.onRestoreRejected();
    assert.equal(fx.calls.toasts.length, 2, 'a later rejection with content ready shows immediately');

    const source = read(ABILITY);
    const onCreate = source.slice(source.indexOf('onCreate(want: Want'), source.indexOf('onNewWant('));
    assert.ok(onCreate.indexOf('CAPSULE_RESTORE_REJECTED_EVENT, this.onRestoreRejected') >= 0 &&
      onCreate.indexOf('CAPSULE_RESTORE_REJECTED_EVENT, this.onRestoreRejected') <
      onCreate.indexOf('AppCoordinator.preloadForAbility'), 'listener is registered before the coordinator init starts');
    assert.match(source.slice(source.indexOf('onDestroy(): void')),
      /eventHub\.off\(CAPSULE_RESTORE_REJECTED_EVENT, this\.onRestoreRejected\)/);
    assert.match(source.slice(source.indexOf('onWindowStageDestroy(): void')), /this\.invalidateContentLoad\(\);/);
  });
}

// ---------------------------------------------------------------------------
// MyAbilityStage proxy-core preload: at most one stage attempt per process.
// ---------------------------------------------------------------------------

function deferred() {
  let resolve, reject;
  const promise = new Promise((ok, fail) => { resolve = ok; reject = fail; });
  return { promise, resolve, reject };
}

/** One fresh "process": new module instances of the real MihomoCore and MyAbilityStage. */
function stageProcess() {
  const loads = [];
  const native = { loadCoreAsync: () => { const load = deferred(); loads.push(load); return load.promise; } };
  const { MihomoCore } = compileModule('proxy/core/MihomoCore.ets', {
    'libmihomo.so': { default: native },
    './ProxyRecoveryPolicy': { KERNEL_START_RETRY_DELAYS_MS: 0, KERNEL_START_RETRY_DELAY_MS: 0,
      KERNEL_START_STOP_WAIT_MS: 0, KERNEL_STOP_START_GRACE_MS: 0, shouldRetryKernelStart: () => false }
  });
  const coreInits = [];
  const logs = [];
  const noop = () => {};
  const WebviewController = new Proxy({}, { get: () => noop });
  const Stage = compileModule('application/MyAbilityStage.ets', {
    '@kit.AbilityKit': { AbilityStage: class {}, AbilityConstant: {} },
    '@kit.BasicServicesKit': { deviceInfo: { abiList: 'x86_64' } },
    '@kit.ArkWeb': { webview: { WebviewController, BackForwardCacheSupportedFeatures: class {},
      ArkWebEngineVersion: {}, RenderProcessMode: {}, SiteIsolationMode: {} } },
    '@kit.ArkData': { preferences: { getPreferencesSync: () => ({ getSync: (_key, fallback) => fallback }) } },
    '../core/constants/StorageKeys': {
      STAGE_STARTED_AT_MS: 'stage', LAST_PROXY_MODE: 'last_mode', LAST_PROXY_NETWORK_KEY: 'last_network'
    },
    '../core/constants/AppConfig': { WEB_CONNECTION_TIMEOUT_S: 15, WEB_SOCKET_IDLE_TIMEOUT_S: 90 },
    '../core/CoreServices': { CoreServices: { init: () => { const init = deferred(); coreInits.push(init); return init.promise; } } },
    '../core/logging/SafeLogger': { appLogger: { info: (tag, message) => logs.push(message), warn: noop,
      errorObject: (tag, message) => logs.push(message) } },
    '../proxy/core/MihomoCore': { MihomoCore },
    '../proxy/core/WebEgressGate': { WebEgressGate: { setAdvancedSecurityReady: noop } },
    '../contracts/NetworkAutomationContracts': { NetworkTransportType: { WIFI: 'wifi' } },
    '../app/LastExitMemory': { networkKeysEqual: (left, right) => left === right },
    '../proxy/core/NetworkWatcher': { NetworkWatcher: {
      queryCurrentEnvironment: () => ({ online: false, transport: 'offline', ssid: '', networkKey: 'offline' })
    } },
    '@ohos.app.ability.appRecovery': { default: { enableAppRecovery: noop, RestartFlag: {}, SaveOccasionFlag: {},
      SaveModeFlag: {} } },
    '../core/performance/Wave3Telemetry': { Wave3Telemetry: { phase: noop }, monotonicNowMs: () => 0 },
    '../core/performance/MemoryPressureBridge': { MemoryPressureBridge: { dispatch: noop } }
  }).default;
  const launch = () => {
    const stage = new Stage();
    stage.context = { bundleCodeDir: '/bundle', filesDir: '/files' };
    stage.onCreate();
    return stage;
  };
  return { MihomoCore, loads, coreInits, logs, launch };
}

const failed = { ok: false, path: 'libmihomo_core.so', version: '', error: 'dlopen failed' };

async function stageTests() {
  await test('a failed stage preload is not re-run after CoreServices.init or a second stage', async () => {
    const proc = stageProcess();
    proc.launch();
    assert.equal(proc.loads.length, 1, 'the preload starts before CoreServices.init resolves');
    proc.loads[0].resolve(failed);
    await flush();
    assert.ok(proc.logs.includes('corePreload ok=0 in 0ms'));
    proc.coreInits[0].resolve();
    await flush();
    assert.equal(proc.loads.length, 1, 'CoreServices.init no longer triggers a second stage dlopen');
    proc.launch();
    proc.coreInits[1].resolve();
    await flush();
    assert.equal(proc.loads.length, 1, 'the stage preloads once per process');
    assert.equal(proc.MihomoCore.isAvailable(), false);
  });

  await test('the coordinator joins an in-flight stage preload and keeps its own retry', async () => {
    const proc = stageProcess();
    proc.launch();
    const coordinator = proc.MihomoCore.loadAsync('/bundle', '/files');
    assert.equal(proc.loads.length, 1, 'ensureCoreLoadedAsync shares the stage attempt');
    proc.loads[0].resolve(failed);
    assert.deepEqual(await coordinator, failed);
    proc.coreInits[0].resolve();
    await flush();
    assert.equal(proc.loads.length, 1);
    const retry = proc.MihomoCore.loadAsync('/bundle', '/files');
    assert.equal(proc.loads.length, 2, 'the gate 重试 path still reaches the native loader');
    proc.loads[1].resolve({ ok: true, path: 'libmihomo_core.so', version: 'v1' });
    assert.equal((await retry).ok, true);
    proc.launch();
    assert.equal(proc.loads.length, 2, 'a loaded kernel is never reloaded');
  });

  await test('a stage preload that fails to start is not retried by the stage either', async () => {
    const proc = stageProcess();
    proc.MihomoCore.loadAsync = () => { throw new Error('bridge missing'); };
    proc.launch();
    proc.coreInits[0].resolve();
    await flush();
    assert.ok(proc.logs.includes('corePreload ok=0 exception'));
    assert.equal(proc.logs.filter((message) => message === 'corePreload ok=0 exception').length, 1);
  });
}

(async () => {
  await capsuleTests();
  await abilityTests();
  await stageTests();
  console.log('Startup recovery: ' + passed + ' tests passed.');
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
