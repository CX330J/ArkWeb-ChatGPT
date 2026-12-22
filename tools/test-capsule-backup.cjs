const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const commonGit = require('node:child_process').execFileSync('git', ['rev-parse', '--path-format=absolute', '--git-common-dir'], { cwd: path.resolve(__dirname, '..'), encoding: 'utf8' }).trim();
const workspace = process.env.ARKWEB_WORKSPACE_ROOT || path.resolve(commonGit, '../..');

const encoding = {
  TextEncoder: class {
    encodeInto(value) { return new TextEncoder().encode(value); }
  },
  TextDecoder: { create: (...params) => {
    const decoder = new TextDecoder(...params);
    return { decodeToString: (bytes) => decoder.decode(bytes) };
  } },
  Base64Helper: class {
    encodeToStringSync(bytes) { return Buffer.from(bytes).toString('base64'); }
    async encodeToString(bytes) { return this.encodeToStringSync(bytes); }
    async decode(value) { return this.decodeSync(value); }
    decodeSync(value) { return new Uint8Array(Buffer.from(value, 'base64')); }
  }
};

const cryptoFramework = {
  createRandom: () => ({ generateRandom: async (length) => ({ data: new Uint8Array(crypto.randomBytes(length)) }) }),
  createKdf: () => ({
    generateSecret: async ({ password, salt, iterations, keySize }) =>
      ({ data: crypto.pbkdf2Sync(password, salt, iterations, keySize, 'sha256') })
  }),
  createSymKeyGenerator: () => ({ convertKey: async ({ data }) => ({
    bytes: Buffer.from(data), clearMem() { this.bytes.fill(0); }
  }) }),
  CryptoMode: { DECRYPT_MODE: 1, ENCRYPT_MODE: 2 },
  createCipher: () => {
    let cipher, encrypt;
    return {
      init: async (mode, key, spec) => {
        encrypt = mode === cryptoFramework.CryptoMode.ENCRYPT_MODE;
        cipher = (encrypt ? crypto.createCipheriv : crypto.createDecipheriv)('aes-256-gcm', key.bytes, spec.iv.data);
        cipher.setAAD(spec.aad.data);
        if (!encrypt) cipher.setAuthTag(spec.authTag.data);
      },
      doFinal: async ({ data }) => {
        const output = [cipher.update(data), cipher.final()];
        if (encrypt) output.push(cipher.getAuthTag());
        return { data: new Uint8Array(Buffer.concat(output)) };
      }
    };
  }
};

function legacyEnvelope(snapshot, password) {
  const salt = Buffer.alloc(16, 0x35);
  const iv = Buffer.alloc(12, 0x80);
  const key = crypto.pbkdf2Sync(password, salt, 600000, 32, 'sha256');
  const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
  cipher.setAAD(Buffer.from('arkweb-capsule/1'));
  const contents = Buffer.concat([cipher.update(JSON.stringify(snapshot), 'utf8'), cipher.final(), cipher.getAuthTag()]);
  return {
    format: 'arkweb-capsule', version: 1, salt: salt.toString('base64'), iv: iv.toString('base64'),
    contents: contents.toString('base64')
  };
}

function nativeFiles(documents) {
  return {
    OpenMode: { READ_ONLY: 0, WRITE_ONLY: 1, CREATE: 2, TRUNC: 4 },
    open: async (name, mode) => {
      if (mode !== 0) documents.set(name, Buffer.alloc(0));
      if (!documents.has(name)) throw new Error('missing file');
      return { fd: { name, offset: 0 } };
    },
    close: async () => {},
    stat: async ({ name }) => ({ size: documents.get(name).byteLength }),
    read: async (descriptor, bytes, { length }) => {
      const data = documents.get(descriptor.name).subarray(descriptor.offset, descriptor.offset + length);
      new Uint8Array(bytes).set(data);
      descriptor.offset += data.byteLength;
      return data.byteLength;
    },
    write: async ({ name }, bytes, { length }) => {
      documents.set(name, Buffer.concat([documents.get(name), Buffer.from(bytes).subarray(0, length)]));
      return length;
    },
    fsync: async () => {},
    rename: async (from, to) => { documents.set(to, documents.get(from)); documents.delete(from); },
    unlink: async (name) => { documents.delete(name); },
    access: async (name) => documents.has(name),
    mkdir: async (name) => { documents.set(name, Buffer.alloc(0)); }
  };
}

function constants(filename) {
  return Object.fromEntries(Array.from(fs.readFileSync(filename,'utf8')
    .matchAll(/export const ([A-Z_]+): string = '([^']+)';/g),
  ([, symbol, value]) => [symbol, value]));
}

function compile(filename, imports) {
  const original = fs.readFileSync(filename, 'utf8').replace(/import lazy /g, 'import ');
  const source = ts.transpileModule(original, {
    compilerOptions: { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const module = { exports: {} };
  vm.runInThisContext('(function(require, exports, module) {' + source + '\n})', { filename })(
    (id) => {
      if (!Object.hasOwn(imports, id)) throw new Error('unexpected dependency ' + id);
      return imports[id];
    }, module.exports, module);
  return module.exports;
}

function createApp(name, documents) {
  const source = name === 'ChatGPT' ? path.resolve(__dirname, '../entry/src/main/ets') :
    path.join(workspace, 'ArkWeb-' + name, 'entry/src/main/ets');
  const from = (relative) => constants(path.join(source, relative));
  const sub = from('proxy/subscription/Subscriptions.ets');
  const dock = from('core/constants/StorageKeys.ets');
  const autoPolicyFile = path.join(source, 'proxy/core/AutoSwitchPolicy.ets');
  const proxySettingsFile = path.join(source, 'proxy/core/ProxySettings.ets');
  // Only some apps have ProxySettings depend on AutoSwitchPolicy; in others the policy imports ProxySettings.
  const settingsUsesPolicy = /from '\.\/AutoSwitchPolicy'/.test(fs.readFileSync(proxySettingsFile, 'utf8'));
  const autoPolicy = settingsUsesPolicy ? compile(autoPolicyFile, {}) : null;
  const proxyConstants = { DEFAULT_MIXED_PORT: 17892, DEFAULT_CONTROLLER_PORT: 19092,
    DEFAULT_CANDIDATE_POOL_SIZE: 60, DEFAULT_MAX_SLOTS_PER_HOST: 4,
    LEGACY_CANDIDATE_POOL_SIZE: 5, LEGACY_MAX_SLOTS_PER_HOST: 2 };
  const proxyImports = {
    '../../core/logging/SafeLogger': {appLogger:{}}, '../../contracts/ProxyContracts':{},
    '../../contracts/NetworkAutomationContracts':{}, './NetworkAutoRuleEngine':{}, './ProxyConstants':proxyConstants
  };
  if (autoPolicy !== null) { proxyImports['./AutoSwitchPolicy'] = autoPolicy; }
  const proxy = compile(proxySettingsFile, proxyImports);
  const codec = compile(path.join(source, 'core/backup/CapsuleBackupCodec.ets'), {
    '../constants/StorageKeys': dock, '../../proxy/core/ProxySettings': proxy, '@kit.ArkTS': { util: encoding }
  });
  const prefs = new Map();
  const vault = {
    encryptString: async (value) => 'huks1:' + name + ':' + value,
    decryptString: async (value) => {
      assert.ok(value.startsWith('huks1:' + name + ':'));
      return value.slice(name.length + 7);
    }
  };
  const store = {
    hasSync: (key) => prefs.has(key),
    getSync: (key, fallback) => prefs.get(key) ?? fallback,
    putSync: (key, value) => prefs.set(key, value),
    deleteSync: (key) => prefs.delete(key),
    flush: async () => {}
  };
  const context = { filesDir: '/' + name, getApplicationContext: () => ({
    restartApp: () => { throw new Error('fixture defers restart'); }
  }) };
  const bundleNames = { ChatGPT: 'com.bowen.chatgpt', Muse: 'com.muse.arkweb', Gemini: 'com.arkweb.gemini',
    Omni: 'com.arkweb.omni' };
  const backup = (module, deps = {}) => compile(path.join(source, 'core/backup', module + '.ets'), deps);
  const policy = backup('CapsuleAppPolicy');
  const portable = backup('PortableCapsule', { './CapsuleAppPolicy': policy, './CapsuleBackupCodec': codec,
    '@kit.ArkTS': { util: encoding }, '@kit.CryptoArchitectureKit': { cryptoFramework } });
  const accounts = backup('PortableAccounts', { './CapsuleAppPolicy': policy });
  const planner = backup('CapsuleMergePolicy', { './CapsuleBackupCodec': codec });
  const io = nativeFiles(documents);
  const service = compile(path.join(source, 'core/backup/CapsuleBackupService.ets'), {
    '@kit.AbilityKit': { bundleManager: { BundleFlag: { GET_BUNDLE_INFO_DEFAULT: 0 },
      getBundleInfoForSelfSync: () => ({ name: bundleNames[name] }) } },
    '@kit.ArkData': { preferences: { getPreferencesSync: () => store } },
    '@kit.ArkTS': { util: encoding },
    '@kit.CryptoArchitectureKit': { cryptoFramework },
    '@kit.CoreFileKit': { fileIo: io,
      picker: { DocumentSaveOptions: class {}, DocumentSelectOptions: class {}, DocumentViewPicker: class {
        save() { return Promise.resolve(['/share/test.arkwebbackup']); }
        select() { return Promise.resolve(['/share/test.arkwebbackup']); }
      } } },
    '../CoreServices': { CoreServices: { isInitialized: true, vault, logger: { warn() {} } } },
    '../security/HuksVault': { HUKS_PAYLOAD_PREFIX: 'huks1:' },
    '../storage/PreferencesStore': { PREFS_FILE_NAME: 'fixture' },
    '../../proxy/subscription/Subscriptions': { ...sub, redactUrlSecrets: () => '<redacted>' },
    '../../proxy/core/ProxySettings': proxy,
    '../../proxy/core/ProxyConstants': proxyConstants,
    './CapsuleBackupCodec': codec,
    './CapsuleMergePolicy': planner, './PortableCapsule': portable, './PortableAccounts': accounts,
    './CapsuleAppPolicy': policy
  });
  return { name, prefs, context, service, dock, proxy, sub, vault, accounts, io, codec };
}

const archivePath = '/share/test.arkwebbackup';
const accountSetting = 'fixture-local-account';
const profileFile = '/profiles/current.json';
const apps = ['ChatGPT', 'Muse', 'Gemini', 'Omni'];
const liveSchedule = {probeIntervalSec: 30, switchCooldownSec: 120, autoSwitchEnabled: false, minGainMs: 50};

async function seedProxy(source, files) {
  const url = 'https://example.test/sub?token=fixture-' + source.name;
  const yaml = '# YAML 保留换行 ' + source.name + '\r\nproxies: []\r\n';
  const subscription = { id: 'source-1', name: '测试订阅 ' + source.name, url: '<redacted>',
    urlEncrypted: await source.vault.encryptString(url), updatedAt: 1234, nodeCount: 12,
    updateIntervalHours: 4, active: true, enabled: false };
  source.prefs.set(source.proxy.KEY_PROXY_ENABLED, false);
  source.prefs.set(source.proxy.KEY_AUTO_PROBE_INTERVAL_SEC, 60);
  source.prefs.set(source.proxy.KEY_AUTO_SWITCH_COOLDOWN_SEC, 180);
  source.prefs.set(source.proxy.KEY_AUTO_SWITCH_ENABLED, true);
  source.prefs.set(source.proxy.KEY_AUTO_SCHEDULE, JSON.stringify(liveSchedule));
  source.prefs.set(source.proxy.KEY_MIXED_PORT, 10301);
  source.prefs.set(source.proxy.KEY_GROUP_SELECTIONS, JSON.stringify([{ group: 'Proxy', node: '节点 ' + source.name }]));
  source.prefs.set(source.proxy.KEY_CHAIN_ADVANCED, JSON.stringify({ enabled: true, landing: {
    server: 'example.test', port: 8080, passwordEncrypted: await source.vault.encryptString('fixture: secret'),
    uuidOrSecretEncrypted: ''
  } }));
  source.prefs.set(source.sub.KEY_REGISTRY, JSON.stringify([subscription]));
  source.prefs.set(source.sub.KEY_ACTIVE_ID, subscription.id);
  files.set(source.context.filesDir + '/subscriptions/source-1.yaml', Buffer.from(yaml));
  return { url, yaml, subscription };
}

function seedAppSettings(app, files) {
  const local = new Map([[app.dock.EDGE_PILL_SIDE, 'right'], [app.dock.EDGE_PILL_Y_RATIO, 0.28],
    [app.dock.US_LOCALE_FORCE_ENABLED, true], [accountSetting, 'local-account-' + app.name]]);
  for (const [key, value] of local) app.prefs.set(key, value);
  const path = app.context.filesDir + profileFile;
  const profile = Buffer.from('local-fingerprint-' + app.name);
  files.set(path, profile);
  return () => {
    for (const [key, value] of local) assert.equal(app.prefs.get(key), value);
    assert.deepEqual(files.get(path), profile);
  };
}

function proxyOnly(snapshot) { return { snapshot, accountCount: 0, skippedAccounts: false }; }
const current = () => true;
const noAccounts = async () => { throw Error('Unexpected account import'); };
async function verifyRestore(source, target, snapshot, expected, files, contents = proxyOnly(snapshot)) {
  const verifyLocal = seedAppSettings(target, files);
  target.prefs.set(target.proxy.KEY_AUTO_SELECT_ON_START, false);
  target.prefs.set(target.proxy.KEY_MIXED_PORT, 13222);
  const preview = await target.service.previewCapsuleRestore(target.context, contents);
  const journal = target.context.filesDir + '/arkweb-capsule-restore-v1.json';
  const before = JSON.stringify(contents);
  const result = await target.service.scheduleCapsuleRestore(target.context, preview, true, async (from, data) => {
    assert.equal(from, source.name.toLowerCase());
    assert.equal(data, contents.accountsJson);
    assert.ok(files.has(journal + '.tmp') && !files.has(journal));
    return 1;
  }, current);
  assert.equal(result.accountsAdded, contents.accountCount);
  assert.equal(result.proxy, 'pending');
  assert.equal(JSON.stringify(contents), before);
  assert.doesNotMatch(files.get(journal).toString(), /only-in-selected-account|synthetic-session-value|accountsJson|passphrase/);
  await assert.rejects(target.service.previewCapsuleRestore(target.context, contents), /重启/);
  await assert.rejects(target.service.scheduleCapsuleRestore(target.context, preview, true, noAccounts, current), /重启/);
  await target.service.applyPendingCapsuleRestore(target.context);
  await target.service.applyPendingCapsuleRestore(target.context);
  verifyLocal();
  assert.equal(target.prefs.get(target.proxy.KEY_PROXY_ENABLED), false);
  assert.deepEqual(target.proxy.readAutoSchedule(target.prefs.get(target.proxy.KEY_AUTO_SCHEDULE)), liveSchedule);
  assert.equal(target.prefs.get(target.proxy.KEY_MIXED_PORT), 13222);
  assert.equal(target.prefs.get(target.proxy.KEY_GROUP_SELECTIONS), source.prefs.get(source.proxy.KEY_GROUP_SELECTIONS));
  assert.equal(target.prefs.get(target.proxy.KEY_AUTO_SELECT_ON_START), false);
  const persisted = JSON.parse(target.prefs.get(target.sub.KEY_REGISTRY))[0];
  assert.equal(persisted.enabled, false);
  assert.equal(await target.vault.decryptString(persisted.urlEncrypted), expected.url);
  assert.equal(target.prefs.get(target.sub.KEY_ACTIVE_ID), expected.subscription.id);
  assert.equal(files.get(target.context.filesDir + '/subscriptions/source-1.yaml').toString(), expected.yaml);
  const chain = JSON.parse(target.prefs.get(target.proxy.KEY_CHAIN_ADVANCED));
  assert.equal(await target.vault.decryptString(chain.landing.passwordEncrypted), 'fixture: secret');
  assert.ok(!files.has(target.context.filesDir + '/arkweb-capsule-restore-v1.json'));
}

async function verifyOlderVersions(source, expected, envelope, files) {
  const target = createApp('Gemini', files);
  const password = 'backup-test-only';
  const legacySnapshot = { ...envelope.snapshot,
    settings: [...envelope.snapshot.settings, { id: 'dockSide', value: 'left' },
      { id: 'dockPosition', value: 0.82 }, { id: 'language', value: false },
      { id: accountSetting, value: 'try-to-overwrite' }],
    fingerprint: { presetId: 'fixture', acceptLanguage: 'en-US', userAgent: 'old-test-mobile', brands: [] }
  };
  files.set(archivePath, Buffer.from(JSON.stringify({ ...envelope, version: 2, snapshot: legacySnapshot })));
  const plaintextLegacy = await target.service.openCapsule(target.context);
  assert.equal(plaintextLegacy.encryptedArchive, '');
  assert.deepEqual(plaintextLegacy.snapshot, envelope.snapshot);
  await verifyRestore(source, target, plaintextLegacy.snapshot, expected, files);

  const legacy = legacyEnvelope(legacySnapshot, password);
  const legacyArchive = JSON.stringify(legacy);
  files.set(archivePath, Buffer.from(legacyArchive));
  const { snapshot: lockedSnapshot, encryptedArchive } = await target.service.openCapsule(target.context);
  assert.equal(lockedSnapshot, null);
  assert.equal(encryptedArchive, legacyArchive);
  const unlocked = await target.service.decryptCapsuleSnapshot(encryptedArchive, password);
  assert.deepEqual(unlocked, envelope.snapshot);
  await verifyRestore(source, createApp('Gemini', files), unlocked, expected, files);
  files.set(archivePath, Buffer.from(JSON.stringify(envelope)));
  const v3 = await target.service.openCapsule(target.context);
  assert.equal(v3.version, 3);
  assert.deepEqual(v3.snapshot, envelope.snapshot);
  await verifyRestore(source, createApp('Gemini', files), v3.snapshot, expected, files);
  await assert.rejects(() => target.service.decryptCapsuleSnapshot(encryptedArchive, 'wrong-password'));
  const tampered = { ...legacy };
  tampered.contents = (tampered.contents[0] === 'A' ? 'B' : 'A') + tampered.contents.slice(1);
  await assert.rejects(() => target.service.decryptCapsuleSnapshot(JSON.stringify(tampered), password));

  const contaminated = { ...envelope, snapshot: legacySnapshot };
  files.set(archivePath, Buffer.from(JSON.stringify(contaminated)));
  await assert.rejects(() => target.service.openCapsule(target.context));
  const invalid = structuredClone(envelope);
  invalid.snapshot.subscriptions[0].record.id = '../foreign';
  files.set(archivePath, Buffer.from(JSON.stringify(invalid)));
  await assert.rejects(() => target.service.openCapsule(target.context));
  await assert.rejects(() => target.service.previewCapsuleRestore(target.context, proxyOnly(invalid.snapshot)));
}

async function verifyCapsuleListenerPortNormalization(snapshot) {
  const cases = [
    { mixed: 0, controller: 19092, expected: { mixed: 17892, controller: 19092 } },
    { mixed: 21000, controller: 21000, expected: { mixed: 17892, controller: 19092 } },
    { mixed: 1, controller: 65535, expected: { mixed: 1, controller: 65535 } }
  ];
  for (const item of cases) {
    const files = new Map();
    const app = createApp('ChatGPT', files);
    const restored = structuredClone(snapshot);
    restored.subscriptions = [];
    restored.activeSubscription = '';
    restored.settings.find(setting => setting.id === 'chain').value = '{}';
    restored.settings.find(setting => setting.id === 'mixedPort').value = item.mixed;
    restored.settings.find(setting => setting.id === 'controllerPort').value = item.controller;
    files.set(app.context.filesDir + '/arkweb-capsule-restore-v1.json', Buffer.from(JSON.stringify(restored)));
    await app.service.applyPendingCapsuleRestore(app.context);
    assert.equal(app.prefs.get(app.proxy.KEY_MIXED_PORT), item.expected.mixed,
      JSON.stringify(Array.from(app.prefs.entries())));
    assert.equal(app.prefs.get(app.proxy.KEY_CONTROLLER_PORT), item.expected.controller,
      JSON.stringify(Array.from(app.prefs.entries())));
  }
}

function selectedAccount(source) {
  const app = source.name.toLowerCase();
  const service = app === 'omni' ? 'muse' : app;
  const domain = { muse: 'muse.ai', chatgpt: 'chatgpt.com', gemini: 'gemini.google.com' }[service];
  return source.accounts.encodePortableAccounts(app, [{ service, id: 'fixture', name: 'only-in-selected-account',
    accentColor: '#2456AB', isIncognito: false, session: { profileId: 'fixture', savedAt: 400,
      cookies: [{ name: 'fixture', value: 'synthetic-session-value', domain, path: '/', expiresDate: '',
        isSessionCookie: true, isHttpOnly: true, isSecure: true, samesitePolicy: 1 }],
      storage: { origin: 'https://' + domain, localStorage: [], sessionStorage: [], capturedAt: 400 } } }]);
}

function testSubscriptionCodecBounds(codec) {
  const settings = codec.CAPSULE_FIELDS.map((field) => ({ id: field.id,
    value: field.type === 'string' ? '' : field.type === 'number' ? 0 : false }));
  const subscriptions = [];
  for (let i = 0; i < codec.MAX_CAPSULE_SUBSCRIPTIONS; i++) {
    subscriptions.push({ record: { id: 'sub-' + i, name: '', url: '', urlEncrypted: '',
      updatedAt: 0, nodeCount: 0, updateIntervalHours: 24, active: false }, yaml: null });
  }
  const source = { settings, subscriptions, activeSubscription: '' };
  const result = codec.readCapsuleSnapshot(source, false);
  assert.equal(result.subscriptions.length, codec.MAX_CAPSULE_SUBSCRIPTIONS);
  assert.notEqual(result.subscriptions, subscriptions, 'subscription array must be detached');
  assert.notEqual(result.subscriptions[0].record, subscriptions[0].record, 'subscription records must be detached');
  subscriptions[0].record.name = 'mutated';
  assert.equal(result.subscriptions[0].record.name, '', 'source mutation cannot alter the parsed snapshot');
  assert.throws(() => codec.readCapsuleSnapshot({ ...source,
    subscriptions: subscriptions.concat([{ record: { id: 'overflow', name: '', url: '', urlEncrypted: '',
      updatedAt: 0, nodeCount: 0, updateIntervalHours: 24, active: false }, yaml: null }]) }, false));
}

async function exerciseFailures(source, opened) {
  const files = new Map();
  const app = createApp(source.name, files);
  const { context, service, proxy, prefs, io } = app;
  const journal = context.filesDir + '/arkweb-capsule-restore-v1.json';
  const preview = await service.previewCapsuleRestore(context, opened);
  const commit = hook => service.scheduleCapsuleRestore(context, preview, true, hook, current);
  const clean = () => { assert.ok(!files.has(journal) && !files.has(journal + '.tmp')); };
  await assert.rejects(service.scheduleCapsuleRestore(context, preview, true, noAccounts, () => false), /取消/);
  clean();
  prefs.set(proxy.KEY_PROXY_ENABLED, true);
  await assert.rejects(commit(noAccounts), /变更/);
  clean();
  prefs.delete(proxy.KEY_PROXY_ENABLED);
  await assert.rejects(commit(async () => { throw Error('fixture account failure'); }));
  clean();
  const rename = io.rename;
  io.rename = async () => { throw Error('fixture rename failure'); };
  assert.deepEqual(await commit(async () => 1), { accountsAdded: 1, proxy: 'failed' });
  clean();
  io.rename = rename;
  let resolve;
  const gate = new Promise(r => { resolve = r; });
  const first = commit(async () => { await gate; return 0; });
  await assert.rejects(commit(noAccounts));
  resolve();
  assert.equal((await first).proxy, 'pending');
  await service.applyPendingCapsuleRestore(context);
  clean();
  const same = await service.previewCapsuleRestore(context, opened);
  assert.equal(same.changed, false);
  assert.equal(same.conflicts, 0);
  assert.deepEqual(await service.scheduleCapsuleRestore(context, same, false, async () => 0, current),
    { accountsAdded: 0, proxy: 'unchanged' });
  clean();
  const other = structuredClone(opened);
  other.snapshot.settings.find(field => field.id === 'enabled').value = true;
  const extra = structuredClone(other.snapshot.subscriptions[0]);
  extra.record.id = 'second'; extra.record.url = 'https://other.invalid/config'; extra.record.active = false;
  other.snapshot.subscriptions.push(extra);
  const conflict = await service.previewCapsuleRestore(context, other);
  assert.equal(conflict.conflicts, 1);
  assert.equal(conflict.added, 1);
  assert.equal((await service.scheduleCapsuleRestore(context, conflict, false, async () => 0, current)).proxy, 'pending');
  await service.applyPendingCapsuleRestore(context);
  assert.equal(prefs.get(proxy.KEY_PROXY_ENABLED), false);
  assert.equal(JSON.parse(prefs.get(app.sub.KEY_REGISTRY)).length, 2);
  clean();
}

(async () => {
  const password = 'fixture passphrase only';
  for (const name of apps) {
    const files = new Map();
    const source = createApp(name, files);
    if (name === 'ChatGPT') testSubscriptionCodecBounds(source.codec);
    seedAppSettings(source, files);
    const expected = await seedProxy(source, files);
    const selected = selectedAccount(source);
    await assert.rejects(source.service.exportCapsule(source.context, ''));
    assert.equal(await source.service.exportCapsule(source.context, password, undefined, () => false), false);
    assert.ok(!files.has(archivePath));
    assert.equal(await source.service.exportCapsule(source.context, password), true);
    assert.equal(JSON.parse(files.get(archivePath).toString()).accounts, undefined);
    assert.equal(await source.service.exportCapsule(source.context, password, selected), true);
    const archive = files.get(archivePath).toString();
    const envelope = JSON.parse(archive);
    assert.equal(envelope.format, 'arkweb-capsule');
    assert.equal(envelope.version, 4);
    assert.equal(envelope.snapshot, undefined);
    assert.ok(envelope.accounts.length && envelope.proxy.length);
    assert.doesNotMatch(archive, /only-in-selected-account|synthetic-session-value|passphrase|example\.test|fixture|dockSide|dockPosition|fingerprint|local-account|huks1:/);
    const own = await source.service.unlockPortableBackup(archive, password);
    assert.equal(own.snapshot.minGainMs, liveSchedule.minGainMs);
    assert.equal(own.snapshot.subscriptions[0].record.url, expected.url);
    assert.equal(own.snapshot.subscriptions[0].record.urlEncrypted, '');
    assert.equal(own.accountsJson, selected);
    await assert.rejects(source.service.unlockPortableBackup(archive, 'wrong password'));
    for (const targetName of apps) {
      const targetFiles = new Map([[archivePath, Buffer.from(archive)]]);
      const target = createApp(targetName, targetFiles);
      const file = await target.service.openCapsule(target.context);
      assert.equal(file.snapshot, null);
      assert.equal(file.version, 4);
      const opened = await target.service.unlockPortableBackup(file.encryptedArchive, password);
      const allowed = targetName === name || targetName === 'Omni';
      assert.equal(opened.accountCount, allowed ? 1 : 0);
      assert.equal(opened.accountsJson, allowed ? selected : undefined);
      assert.equal(opened.skippedAccounts, !allowed);
      assert.deepEqual(opened.snapshot, own.snapshot);
      await verifyRestore(source, target, opened.snapshot, expected, targetFiles, opened);
      console.log(`${name} -> ${targetName}: proxy + ${allowed ? 'selected accounts' : 'settings only'}`);
    }
    await exerciseFailures(source, own);
    if (name === 'ChatGPT') {
      await verifyOlderVersions(source, expected, { format: envelope.format, version: 3, snapshot: own.snapshot }, files);
      await verifyCapsuleListenerPortNormalization(own.snapshot);
    }
  }
  console.log('PASS encrypted transfers, all 16 ownership paths, V1/V2/V3, concurrency, stale previews and interruption.');
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
