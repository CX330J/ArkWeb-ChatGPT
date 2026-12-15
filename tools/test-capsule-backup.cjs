const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const workspace = process.env.ARKWEB_WORKSPACE_ROOT || path.resolve(__dirname, '../..');

const encoding = {
  TextEncoder: class {
    encodeInto(value) { return new TextEncoder().encode(value); }
  },
  TextDecoder: { create: (...params) => {
    const decoder = new TextDecoder(...params);
    return { decodeToString: (bytes) => decoder.decode(bytes) };
  } },
  Base64Helper: class {
    decodeSync(value) { return new Uint8Array(Buffer.from(value, 'base64')); }
  }
};

const cryptoFramework = {
  createKdf: () => ({
    generateSecret: async ({ password, salt, iterations, keySize }) =>
      ({ data: crypto.pbkdf2Sync(password, salt, iterations, keySize, 'sha256') })
  }),
  createSymKeyGenerator: () => ({ convertKey: async ({ data }) => Buffer.from(data) }),
  CryptoMode: { DECRYPT_MODE: 1 },
  createCipher: () => {
    let cipher;
    return {
      init: async (mode, key, spec) => {
        assert.equal(mode, cryptoFramework.CryptoMode.DECRYPT_MODE);
        cipher = crypto.createDecipheriv('aes-256-gcm', key, spec.iv.data);
        cipher.setAAD(spec.aad.data);
        cipher.setAuthTag(spec.authTag.data);
      },
      doFinal: async ({ data }) => ({ data: new Uint8Array(Buffer.concat([cipher.update(data), cipher.final()])) })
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
  const source = path.join(workspace, 'ArkWeb-' + name, 'entry/src/main/ets');
  const from = (relative) => constants(path.join(source, relative));
  const sub = from('proxy/subscription/Subscriptions.ets');
  const dock = from('core/constants/StorageKeys.ets');
  const proxy = compile(path.join(source, 'proxy/core/ProxySettings.ets'), {
    '../../core/logging/SafeLogger': {appLogger:{}}, '../../contracts/ProxyContracts':{},
    '../../contracts/NetworkAutomationContracts':{}, './NetworkAutoRuleEngine':{}, './ProxyConstants':{}
  });
  const codec = compile(path.join(source, 'core/backup/CapsuleBackupCodec.ets'), {
    '../constants/StorageKeys': dock, '../../proxy/core/ProxySettings': proxy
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
  const service = compile(path.join(source, 'core/backup/CapsuleBackupService.ets'), {
    '@kit.AbilityKit': { bundleManager: { BundleFlag: { GET_BUNDLE_INFO_DEFAULT: 0 },
      getBundleInfoForSelfSync: () => ({ name }) } },
    '@kit.ArkData': { preferences: { getPreferencesSync: () => store } },
    '@kit.ArkTS': { util: encoding },
    '@kit.CryptoArchitectureKit': { cryptoFramework },
    '@kit.CoreFileKit': { fileIo: nativeFiles(documents),
      picker: { DocumentSaveOptions: class {}, DocumentSelectOptions: class {}, DocumentViewPicker: class {
        save() { return Promise.resolve(['/share/test.arkwebbackup']); }
        select() { return Promise.resolve(['/share/test.arkwebbackup']); }
      } } },
    '../CoreServices': { CoreServices: { isInitialized: true, vault, logger: { warn() {} } } },
    '../security/HuksVault': { HUKS_PAYLOAD_PREFIX: 'huks1:' },
    '../storage/PreferencesStore': { PREFS_FILE_NAME: 'fixture' },
    '../../proxy/subscription/Subscriptions': { ...sub, redactUrlSecrets: () => '<redacted>' },
    '../../proxy/core/ProxySettings': proxy,
    './CapsuleBackupCodec': codec
  });
  return { name, prefs, context, service, dock, proxy, sub, vault };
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
  source.prefs.set(source.proxy.KEY_GROUP_SELECTIONS, JSON.stringify({ Proxy: '节点 ' + source.name }));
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

async function verifyRestore(source, target, snapshot, expected, files) {
  const verifyLocal = seedAppSettings(target, files);
  target.prefs.set(target.proxy.KEY_AUTO_SELECT_ON_START, false);
  assert.equal(await target.service.scheduleCapsuleRestore(target.context, snapshot), false);
  await target.service.applyPendingCapsuleRestore(target.context);
  await target.service.applyPendingCapsuleRestore(target.context);
  verifyLocal();
  assert.equal(target.prefs.get(target.proxy.KEY_PROXY_ENABLED), false);
  assert.deepEqual(target.proxy.readAutoSchedule(target.prefs.get(target.proxy.KEY_AUTO_SCHEDULE)), liveSchedule);
  assert.equal(target.prefs.get(target.proxy.KEY_MIXED_PORT), 10301);
  assert.equal(target.prefs.get(target.proxy.KEY_GROUP_SELECTIONS), source.prefs.get(source.proxy.KEY_GROUP_SELECTIONS));
  assert.ok(!target.prefs.has(target.proxy.KEY_AUTO_SELECT_ON_START));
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
  await verifyRestore(source, target, unlocked, expected, files);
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
  await assert.rejects(() => target.service.scheduleCapsuleRestore(target.context, invalid.snapshot));
}

(async () => {
  for (const name of apps) {
    const files = new Map();
    const source = createApp(name, files);
    seedAppSettings(source, files);
    const expected = await seedProxy(source, files);
    assert.equal(await source.service.exportCapsule(source.context), true);
    const archive = files.get(archivePath).toString();
    const envelope = JSON.parse(archive);
    assert.equal(envelope.format, 'arkweb-capsule');
    assert.equal(envelope.version, 3);
    assert.equal(envelope.snapshot.minGainMs, liveSchedule.minGainMs);
    assert.equal(envelope.snapshot.subscriptions[0].record.url, expected.url);
    assert.equal(envelope.snapshot.subscriptions[0].record.urlEncrypted, '');
    assert.doesNotMatch(archive, /dockSide|dockPosition|"language"|fingerprint|local-account|huks1:/);
    for (const targetName of apps.filter((other) => other !== name)) {
      const target = createApp(targetName, files);
      const { snapshot, encryptedArchive } = await target.service.openCapsule(target.context);
      assert.equal(encryptedArchive, '');
      assert.deepEqual(snapshot, envelope.snapshot);
      await verifyRestore(source, target, snapshot, expected, files);
      console.log(`${name} -> ${targetName}: proxy restored, local settings preserved`);
    }
    if (name === 'ChatGPT') await verifyOlderVersions(source, expected, envelope, files);
  }
  console.log('Capsule backup passed all twelve cross-app paths, live patrol schedules, vault re-encryption, and legacy V1/V2 imports.');
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
