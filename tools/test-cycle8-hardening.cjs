// Focused regression tests for Cycle 8 network identity and vault hygiene.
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

let capturedPlain = null;
let failInit = true;
let failFinish = false;
const abortedHandles = [];
const kit = {
  '@kit.CryptoArchitectureKit': {
    cryptoFramework: {
      createRandom: () => ({ generateRandomSync: len => ({ data: new Uint8Array(len).fill(7) }) })
    }
  },
  '@kit.UniversalKeystoreKit': {
    huks: {
      HuksTag: { HUKS_TAG_ALGORITHM: 1, HUKS_TAG_KEY_SIZE: 2, HUKS_TAG_PURPOSE: 3,
        HUKS_TAG_BLOCK_MODE: 4, HUKS_TAG_PADDING: 5, HUKS_TAG_NONCE: 6, HUKS_TAG_AE_TAG: 7 },
      HuksKeyAlg: { HUKS_ALG_AES: 1 }, HuksKeySize: { HUKS_AES_KEY_SIZE_256: 256 },
      HuksKeyPurpose: { HUKS_KEY_PURPOSE_ENCRYPT: 1, HUKS_KEY_PURPOSE_DECRYPT: 2 },
      HuksCipherMode: { HUKS_MODE_GCM: 1 }, HuksKeyPadding: { HUKS_PADDING_NONE: 1 },
      isKeyItemExist: async () => true,
      generateKeyItem: async () => undefined,
      initSession: async (_alias, options) => {
        capturedPlain = options.inData;
        if (failInit) throw new Error('simulated HUKS failure');
        return { handle: 42 };
      },
      finishSession: async () => {
        if (failFinish) throw new Error('simulated finish failure');
        return { outData: new Uint8Array([1]) };
      },
      abortSession: async handle => { abortedHandles.push(handle); }
    }
  },
  '@kit.BasicServicesKit': { SuppressWarnings: () => {}, SuppressWarningsType: { SYSCAP: 'SYSCAP' } }
  , '@kit.PerformanceAnalysisKit': { hilog: { info() {}, debug() {}, warn() {}, error() {}, fatal() {} } }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.hasOwn(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};
global.canIUse = () => true;
const root = path.resolve(__dirname, '../entry/src/main/ets');
const network = require(path.join(root, 'proxy/core/NetworkAutoRuleEngine.ets'));
const lastExit = require(path.join(root, 'app/LastExitMemory.ets'));
const vaultModule = require(path.join(root, 'core/security/HuksVault.ets'));
const { NetworkTransportType, NetworkAutoAction, SsidMatchMode } =
  require(path.join(root, 'contracts/NetworkAutomationContracts.ets'));
const { ProxyMode } = require(path.join(root, 'contracts/ProxyContracts.ets'));

assert.equal(network.normalizeSsid('  "Cafe\u0301"  '), 'Caf\u00e9');
assert.equal(network.isUnknownWifiSsid('<unknown ssid>'), true);
assert.equal(network.buildNetworkKey(NetworkTransportType.WIFI, '  "Home"  '), 'wifi:home');
assert.equal(network.buildNetworkKey(NetworkTransportType.WIFI, '<unknown ssid>'), 'wifi:<unknown>');

const config = {
  enabled: true, respectManualOverrideUntilNetworkChanges: true,
  cellularAction: NetworkAutoAction.ENABLE_STANDARD,
  defaultWifiAction: NetworkAutoAction.KEEP,
  ethernetAction: NetworkAutoAction.KEEP,
  offlineAction: NetworkAutoAction.KEEP,
  ssidRules: [{ id: 'home', pattern: 'home', matchMode: SsidMatchMode.EXACT,
    action: NetworkAutoAction.DISABLE_PROXY, enabled: true, note: '' }]
};
const suppressed = network.evaluateNetworkPolicy(config, {
  transport: NetworkTransportType.WIFI, ssid: 'HOME', networkKey: 'wifi:home', online: true, detectedAt: 0
}, 'wifi:HOME');
assert.equal(suppressed.suppressedByManualOverride, true);
assert.equal(lastExit.networkKeysEqual('wifi:Cafe\u0301', 'WIFI:caf\u00e9'), true);
assert.equal(lastExit.shouldAutomationOverrideLastExit(lastExit.LastProxyMode.STANDARD, true, true,
  'wifi:Cafe\u0301', 'wifi:caf\u00e9'), false);
assert.equal(lastExit.shouldAutomationOverrideLastExit(lastExit.LastProxyMode.STANDARD, true, true,
  'wifi:home', 'cellular'), true);
assert.equal(lastExit.resolveLastExitRequirement(lastExit.LastProxyMode.STANDARD).targetMode, ProxyMode.STANDARD);

const vault = new vaultModule.HuksVault();
vault.ready = true;
assert.rejects(() => vault.encryptBytes(new Uint8Array(vaultModule.MAX_VAULT_INPUT_BYTES + 1)), /exceeds/);
assert.rejects(() => vault.decryptString(vaultModule.HUKS_PAYLOAD_PREFIX
  + 'A'.repeat(vaultModule.MAX_VAULT_BASE64_CHARS + 1)), /exceeds/);
const plain = new Uint8Array([1, 2, 3]);
assert.rejects(() => vault.encryptBytes(plain), /simulated HUKS failure/).then(() => {
  assert.deepEqual(Array.from(capturedPlain), [0, 0, 0]);
  assert.deepEqual(Array.from(plain), [1, 2, 3]);

  failInit = false;
  failFinish = true;
  return assert.rejects(() => vault.encryptBytes(plain), /simulated finish failure/).then(() => {
    assert.deepEqual(abortedHandles, [42], 'failed finish aborts the allocated HUKS session');
    const envelope = new Uint8Array(30);
    envelope[0] = 1;
    return assert.rejects(() => vault.decryptBytes(envelope), /simulated finish failure/).then(() => {
      assert.deepEqual(abortedHandles, [42, 42], 'failed decrypt finish aborts its allocated HUKS session');

  const stringVault = new vaultModule.HuksVault();
  let capturedStringPlain = null;
  let capturedStringEnvelope = null;
  stringVault.encryptBytes = bytes => {
    capturedStringPlain = bytes;
    capturedStringEnvelope = new Uint8Array([1, 2, 3]);
    return Promise.resolve(capturedStringEnvelope);
  };
  return stringVault.encryptString('secret').then(payload => {
    assert.match(payload, /^huks1:/);
    assert.deepEqual(Array.from(capturedStringPlain), [0, 0, 0, 0, 0, 0]);
    assert.deepEqual(Array.from(capturedStringEnvelope), [0, 0, 0]);
    let capturedEnvelope = null;
    let returnedPlain = null;
    stringVault.decryptBytes = bytes => {
      capturedEnvelope = bytes;
      returnedPlain = new Uint8Array([115, 101, 99, 114, 101, 116]);
      return Promise.resolve(returnedPlain);
    };
    return stringVault.decryptString(payload).then(value => {
      assert.equal(value, 'secret');
      assert.deepEqual(Array.from(capturedEnvelope), [0, 0, 0]);
      assert.deepEqual(Array.from(returnedPlain), [0, 0, 0, 0, 0, 0]);
      console.log('Cycle 8 hardening: 12 regression tests passed.');
    });
  });
    });
  });
});
