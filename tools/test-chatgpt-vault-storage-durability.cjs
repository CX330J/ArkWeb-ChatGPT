'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.ARKWEB_TYPESCRIPT || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const files = new Map();
let failRead = false;
const fileIo = {
  OpenMode: { READ_WRITE: 1, CREATE: 2, TRUNC: 4 },
  async access(filePath) { return files.has(filePath); },
  async mkdir(filePath) { files.set(filePath, null); },
  async readText(filePath) {
    if (failRead && filePath.endsWith('/vault.enc')) { throw new Error('read failure'); }
    if (!files.has(filePath)) { throw new Error('missing file'); }
    return files.get(filePath);
  },
  async open(filePath) { return { fd: filePath }; },
  async write(filePath, text) { files.set(filePath, text); return Buffer.byteLength(text); },
  async fsync() {},
  async close() {},
  async rename(source, destination) {
    files.set(destination, files.get(source));
    files.delete(source);
  },
  async unlink(filePath) { files.delete(filePath); },
  async listFile(directory) {
    return [...files.keys()].filter(filePath => filePath.startsWith(directory + '/'))
      .map(filePath => filePath.slice(directory.length + 1));
  },
  async rmdir(directory) { files.delete(directory); },
  async stat() { return { isDirectory() { return false; } }; }
};
const logger = { debug() {}, info() {}, warn() {}, error() {}, errorObject() {} };
const originalLoad = Module._load;
Module._load = function(request, parent, isMain) {
  if (request === '@kit.CoreFileKit') { return { fileIo }; }
  if (request === '@kit.ArkWeb') { return { webview: {} }; }
  if (request === '@kit.ArkData') { return { preferences: {} }; }
  if (request === '@kit.AbilityKit') { return { common: {} }; }
  if (request === '@kit.BasicServicesKit') { return {}; }
  if (request.endsWith('/logging/SafeLogger')) { return { appLogger: logger }; }
  return originalLoad.call(this, request, parent, isMain);
};
require.extensions['.ets'] = (loaded, filePath) => {
  const source = fs.readFileSync(filePath, 'utf8').replaceAll('import lazy ', 'import ');
  loaded._compile(ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filePath);
};

const { ProfileRepository } = require(path.join(root, 'profiles/ProfileRepository.ets'));
const { PreferencesStore } = require(path.join(root, 'core/storage/PreferencesStore.ets'));
Module._load = originalLoad;

const sessionSource = fs.readFileSync(path.join(root, 'profiles/SessionIsolator.ets'), 'utf8');
const sessionJs = ts.transpileModule(sessionSource, {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;
const sessionModule = { exports: {} };
Function('require', 'module', 'exports', sessionJs)(request => {
  if (request === '@kit.ArkWeb') { return { webview: {} }; }
  if (request === '../core/constants/AppConfig') {
    return { isAllowedChatGptHost: origin => /(^|\.)chatgpt\.com$/i.test(origin.replace(/^https?:\/\//, '').split('/')[0]) };
  }
  if (request === '../fingerprint/FingerprintScriptBuilder') {
    return { escapeJsStringLiteral: value => value };
  }
  return {};
}, sessionModule, sessionModule.exports);
const { SessionIsolator } = sessionModule.exports;

const secureVault = {
  async encryptString(plain) { return 'sealed:' + plain; },
  async decryptString(cipher) {
    if (cipher === 'decrypt-failure') { throw new Error('decrypt failure'); }
    if (!cipher.startsWith('sealed:')) { throw new Error('invalid cipher'); }
    return cipher.slice('sealed:'.length);
  }
};

function cookie(index) {
  return {
    name: 'session_' + index.toString(), value: 'value', domain: '.chatgpt.com', path: '/',
    expiresDate: '', isSessionCookie: true, isHttpOnly: true, isSecure: true, samesitePolicy: 1
  };
}

function makeSessionIsolator(repo, capturedCookies) {
  const ops = {
    async fetchAllCookies() { return capturedCookies; },
    configCookieSync() {}, saveCookieSync() {}, clearAllCookiesSync() {},
    clearSessionCookieSync() {}, deleteAllStorageData() {}, deleteHttpAuthCredentials() {},
    existCookie() { return false; }
  };
  return new SessionIsolator(repo, logger, ops);
}

async function checkVaultReadStates() {
  const repo = new ProfileRepository(secureVault, logger);
  await repo.init('/vault-test');
  const profileId = repo.getActiveProfile().id;
  const vaultPath = repo.vaultPath(profileId);
  assert.equal(await repo.loadVault(profileId), null, 'a missing vault with a zero cookie count is a fresh session');

  const payload = {
    profileId,
    cookies: Array.from({ length: 20 }, (_, index) => cookie(index)),
    storage: { origin: 'https://chatgpt.com', localStorage: [], sessionStorage: [], capturedAt: 1 },
    lastUrl: 'https://chatgpt.com/',
    savedAt: 1
  };
  await repo.saveVault(profileId, payload);
  failRead = true;
  await assert.rejects(repo.loadVault(profileId), 'read errors are not converted to a missing vault');
  const readFailureRestore = makeSessionIsolator(repo, []);
  await readFailureRestore.restoreProfileSession(profileId);
  assert.equal(readFailureRestore.isLastRestoreHealthy(), false, 'read errors cannot certify a fresh session');
  failRead = false;

  files.set(vaultPath, 'decrypt-failure');
  await assert.rejects(repo.loadVault(profileId), 'HUKS failures remain errors');
  files.set(vaultPath, 'sealed:not-json');
  await assert.rejects(repo.loadVault(profileId), 'invalid JSON remains an error');
  files.set(vaultPath, '');
  await assert.rejects(repo.loadVault(profileId), 'an empty file is not a missing vault');
  files.delete(vaultPath);
  await assert.rejects(repo.loadVault(profileId), 'missing files contradicting a saved cookie count are errors');

  await repo.clearVault(profileId);
  assert.equal(await repo.loadVault(profileId), null, 'an explicitly cleared vault is a true missing session');
}

async function checkCaptureOverwriteShield() {
  let saved = 0;
  const repo = {
    async loadVault() { throw new Error('transient vault read failure'); },
    async saveVault() { saved++; }
  };
  const storageJson = JSON.stringify({
    origin: 'https://chatgpt.com', localStorage: [], sessionStorage: [], capturedAt: 2
  });
  const partial = makeSessionIsolator(repo, [cookie(1)]);
  const partialPayload = await partial.captureActiveProfile('profile-a', 'https://chatgpt.com/',
    async () => storageJson, false, false);
  assert.equal(partialPayload.cookies.length, 1);
  assert.equal(saved, 0, 'partial capture cannot overwrite a vault after a read failure');
  await assert.rejects(partial.captureActiveProfile('profile-a', 'https://chatgpt.com/',
    async () => storageJson, false, true), 'durable capture fails closed after an unreadable vault');
  assert.equal(saved, 0);

  const completeJar = makeSessionIsolator(repo, Array.from({ length: 20 }, (_, index) => cookie(index)));
  await completeJar.captureActiveProfile('profile-a', 'https://chatgpt.com/', async () => storageJson, false, false);
  assert.equal(saved, 0, 'a complete cookie count without a completed page load is not trusted');
  const authenticatedCapture = await completeJar.captureActiveProfile('profile-a', 'https://chatgpt.com/',
    async () => storageJson, true, true);
  assert.equal(authenticatedCapture.cookies.length, 20);
  assert.equal(saved, 1, 'a completed authenticated capture may repair the unreadable vault');
}

async function checkPreferenceRollback() {
  const prefs = new PreferencesStore();
  const memory = new Map([['stable', 'previous']]);
  let disk = new Map(memory);
  const gates = [];
  prefs.store = {
    getSync(key, fallback) { return memory.has(key) ? memory.get(key) : fallback; },
    hasSync(key) { return memory.has(key); },
    putSync(key, value) { memory.set(key, value); },
    deleteSync(key) { memory.delete(key); },
    flush() {
      const snapshot = new Map(memory);
      return new Promise((resolve, reject) => gates.push({
        commit() { disk = snapshot; resolve(); },
        fail() { reject(new Error('simulated flush failure')); }
      }));
    }
  };
  const pending = assert.rejects(prefs.putStringDurable('stable', 'uncommitted'), /保存失败/);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(prefs.getString('stable', ''), 'previous', 'reads expose the prior durable value while flushing');
  gates.shift().fail();
  await pending;
  assert.equal(memory.get('stable'), 'previous', 'failed durable write rolls back in-memory state');
  const laterFlush = prefs.putString('unrelated', 'ok');
  await new Promise(resolve => setImmediate(resolve));
  gates.shift().commit();
  await laterFlush;
  assert.equal(disk.get('stable'), 'previous', 'later flush cannot persist the failed draft');
}

(async () => {
  await checkVaultReadStates();
  await checkCaptureOverwriteShield();
  await checkPreferenceRollback();
  console.log('PASS vault read/decrypt errors, overwrite guard, restore health and durable preference rollback');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
