'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const source = fs.readFileSync(path.join(root, 'profiles/SessionIsolator.ets'), 'utf8');
const coordinator = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8');
const loadedModule = { exports: {} };
const js = ts.transpileModule(source, { compilerOptions: {
  target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
} }).outputText;
Function('require', 'module', 'exports', js)(name => {
  if (name === '@kit.ArkWeb') return { webview: {} };
  if (name === '../core/constants/AppConfig') {
    return { isAllowedChatGptHost: host => host === 'chatgpt.com' };
  }
  if (name === '../fingerprint/FingerprintScriptBuilder') {
    return { escapeJsStringLiteral: value => value };
  }
  throw new Error('unexpected dependency: ' + name);
}, loadedModule, loadedModule.exports);

const { SessionIsolator } = loadedModule.exports;
const logger = { debug() {}, info() {}, warn() {}, error() {} };
const payload = {
  profileId: 'profile-a', lastUrl: 'https://chatgpt.com/', savedAt: 1,
  storage: { origin: 'https://chatgpt.com', localStorage: [], sessionStorage: [], capturedAt: 1 },
  cookies: [{ name: 'session', value: 'value', domain: '.chatgpt.com', path: '/',
    expiresDate: '', isSessionCookie: true, isHttpOnly: true, isSecure: true, samesitePolicy: 1 }]
};

function makeIsolator(vault, options = {}) {
  const repo = { async loadVault() {
    if (options.loadFails) throw new Error('vault unavailable');
    return vault;
  } };
  const ops = {
    async fetchAllCookies() { return []; },
    configCookieSync() { if (options.cookieFails) throw new Error('cookie rejected'); },
    saveCookieSync() { if (options.saveFails) throw new Error('save failed'); },
    clearAllCookiesSync() {}, clearSessionCookieSync() {}, deleteAllStorageData() {},
    deleteHttpAuthCredentials() {}, existCookie() { return false; }
  };
  return new SessionIsolator(repo, logger, ops);
}

(async () => {
  const fresh = makeIsolator(null);
  assert.equal(await fresh.restoreProfileSession('profile-a'), null);
  assert.equal(fresh.isLastRestoreHealthy(), true, 'missing vault preserves the live fresh session');

  const complete = makeIsolator(payload);
  await complete.restoreProfileSession('profile-a');
  assert.equal(complete.isLastRestoreHealthy(), true, 'fully restored and persisted cookies are healthy');

  const rejected = makeIsolator(payload, { cookieFails: true });
  await rejected.restoreProfileSession('profile-a');
  assert.equal(rejected.isLastRestoreHealthy(), false, 'a rejected cookie cannot certify the jar');

  const unsaved = makeIsolator(payload, { saveFails: true });
  await unsaved.restoreProfileSession('profile-a');
  assert.equal(unsaved.isLastRestoreHealthy(), false, 'a failed cookie save cannot certify the jar');

  const unreadable = makeIsolator(null, { loadFails: true });
  await unreadable.restoreProfileSession('profile-a');
  assert.equal(unreadable.isLastRestoreHealthy(), false, 'vault read failure is not a fresh empty vault');

  assert.equal((coordinator.match(/cookieJarRestoreHealthy = isolator\.isLastRestoreHealthy\(\);/g) || []).length,
    2, 'cold restore and account switch both consume the isolator health result');
  assert.match(coordinator, /expectedCookieCount, await this\.hasLiveMuseCookiesSafe\(\)/,
    'cold restore awaits the live cookie probe before honoring the marker');
  assert.match(coordinator, /private async hasLiveMuseCookiesSafe\(\): Promise<boolean>/);
  assert.match(coordinator, /await webview\.WebCookieManager\.fetchCookie\('https:\/\/chatgpt\.com'\)/);
  assert.doesNotMatch(coordinator, /fetchCookieSync\(/,
    'cold restore does not synchronously query cookie contents on the UI thread');
  console.log('Cookie restore health: 10 checks passed.');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
