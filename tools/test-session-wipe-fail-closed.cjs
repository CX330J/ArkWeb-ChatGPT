/* P1-1 regression: the account-switch IndexedDB / CacheStorage purge fails
 * closed, and the native WebStorage.deleteOrigin backstop runs before the
 * cookie wipe.
 *
 * The generated page scripts execute in a node:vm sandbox that mimics a
 * document (location.origin, indexedDB, caches). Like ArkWeb, runJs returns
 * a JSON-quoted string for string results and '{}' for a Promise.
 *
 * Usage: node tools/test-session-wipe-fail-closed.cjs
 */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.resolve(__dirname, '../entry/src/main/ets');
function load(relative, mocks) {
  const source = fs.readFileSync(path.join(root, relative + '.ets'), 'utf8');
  const js = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS } }).outputText;
  const module = { exports: {} };
  Function('require', 'module', 'exports', js)(name => {
    assert.ok(Object.hasOwn(mocks, name), 'unexpected dependency: ' + name);
    return mocks[name];
  }, module, module.exports);
  return module.exports;
}
const policy = load('app/WebSecurityPolicy', {});
const appConfig = load('core/constants/AppConfig', { '../../app/WebSecurityPolicy': policy });
const nativeWebStorage = { getOrigins: null, deleted: [] };
const session = load('profiles/SessionIsolator', {
  '@kit.ArkWeb': { webview: { WebStorage: {
    getOrigins: () => nativeWebStorage.getOrigins(),
    deleteOrigin: origin => { nativeWebStorage.deleted.push(origin); }
  } } },
  '@kit.BasicServicesKit': {},
  '../core/constants/AppConfig': appConfig,
  '../fingerprint/FingerprintScriptBuilder': { escapeJsStringLiteral: value => value }
});
const { SessionIsolator, ArkWebSandboxOps } = session;
const coordinator = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8');
const isolatorSource = fs.readFileSync(path.join(root, 'profiles/SessionIsolator.ets'), 'utf8');
const silent = { debug() {}, info() {}, warn() {}, error() {} };
const repo = { async loadVault() { return null; }, async saveVault() {} };
const tick = ms => new Promise(resolve => setTimeout(resolve, ms));

/**
 * Simulated document. `watchdog`: 'real' keeps the 4 s page watchdog, 'fast'
 * fires it after 5 ms, 'never' suppresses it (a throttled renderer).
 */
function makePage(options = {}) {
  const dbs = new Set(options.dbs || ['conversations', 'keyval']);
  const cacheNames = new Set(options.caches || ['assets-v1']);
  const watchdog = options.watchdog || 'real';
  const window = {
    location: { origin: options.origin === undefined ? 'https://chatgpt.com' : options.origin },
    localStorage: { clear() {} },
    sessionStorage: { clear() {} },
    caches: {
      keys: async () => Array.from(cacheNames),
      delete: async name => cacheNames.delete(name)
    },
    indexedDB: {
      databases: () => options.hangDatabases ? new Promise(() => {})
        : Promise.resolve(Array.from(dbs, name => ({ name }))),
      deleteDatabase(name) {
        const request = {};
        setTimeout(() => { dbs.delete(name); if (request.onsuccess) request.onsuccess(); }, 1);
        return request;
      }
    }
  };
  const pageSetTimeout = (fn, ms) => {
    if (ms === session.PURGE_JS_WATCHDOG_MS && watchdog === 'never') return 0;
    return setTimeout(fn, ms === session.PURGE_JS_WATCHDOG_MS && watchdog === 'fast' ? 5 : ms);
  };
  const globals = { window, setTimeout: pageSetTimeout, clearTimeout, JSON, String };
  globals.Promise = options.noPromise ? undefined : Promise;
  const context = vm.createContext(globals);
  const scripts = [];
  async function runJs(script) {
    scripts.push(script);
    if (options.detached) return '';
    const result = vm.runInContext(script, context);
    if (options.navigateTo !== undefined && scripts.length === 1) {
      window.location.origin = options.navigateTo;
    }
    if (typeof result === 'string') return JSON.stringify(result);
    if (result && typeof result.then === 'function') return '{}';
    return '';
  }
  return { runJs, scripts, dbs, cacheNames, window };
}

function makeOps(options = {}) {
  const calls = [];
  return {
    calls,
    async fetchAllCookies() { return []; },
    configCookieSync() {},
    saveCookieSync() { calls.push('saveCookie'); },
    clearAllCookiesSync() { calls.push('clearCookies'); },
    clearSessionCookieSync() { calls.push('clearSessionCookies'); },
    deleteAllStorageData() { calls.push('deleteAllData'); },
    deleteHttpAuthCredentials() { calls.push('deleteHttpAuth'); },
    existCookie() { return false; },
    listStorageOrigins() {
      calls.push('listOrigins');
      return options.list ? options.list() : Promise.resolve(options.origins || []);
    },
    deleteOriginStorage(origin) {
      calls.push('deleteOrigin:' + origin);
      if (options.deleteFails && options.deleteFails(origin)) throw new Error('17100011');
    }
  };
}

const JAR_MUTATIONS = ['clearCookies', 'clearSessionCookies', 'deleteAllData', 'deleteHttpAuth', 'saveCookie'];
function assertJarUntouched(ops, label) {
  const touched = ops.calls.filter(call => JAR_MUTATIONS.includes(call) || call.startsWith('deleteOrigin:'));
  assert.deepEqual(touched, [], label + ': the outgoing session must stay intact on abort');
}

async function sanitize(ops, page, events = []) {
  const isolator = new SessionIsolator(repo, silent, ops);
  return isolator.sanitizeWebSandbox(() => { events.push('clearCache'); return true; },
    page ? page.runJs : undefined, () => { events.push('dirty'); });
}

let passed = 0;
async function test(name, fn) {
  await fn();
  passed++;
  console.log('PASS ' + name);
}

(async () => {
  await test('confirmed purge on chatgpt.com deletes IndexedDB/CacheStorage, then the native backstop runs', async () => {
    const page = makePage();
    const ops = makeOps({ origins: ['https://chatgpt.com', 'https://accounts.google.com'] });
    const events = [];
    assert.equal(await sanitize(ops, page, events), true);
    assert.equal(page.dbs.size, 0, 'every IndexedDB database is deleted');
    assert.equal(page.cacheNames.size, 0, 'every CacheStorage entry is deleted');
    assert.deepEqual(events, ['dirty', 'clearCache']);
    assert.deepEqual(ops.calls, ['listOrigins', 'deleteOrigin:https://chatgpt.com',
      'deleteOrigin:https://auth.openai.com', 'clearCookies', 'clearSessionCookies', 'deleteAllData',
      'deleteHttpAuth', 'saveCookie'], 'first-party origins are deleted before the cookie / WebStorage wipe');
  });

  for (const [label, options] of [
    ['about:blank behind a closed gate', { origin: 'null' }],
    ['a literal about:blank origin', { origin: 'about:blank' }],
    ['a third-party SSO document', { origin: 'https://accounts.google.com' }],
    ['a look-alike host', { origin: 'https://chatgpt.com.evil.example' }],
    ['a missing controller or torn-down renderer', { detached: true }]
  ]) {
    await test('purge on ' + label + ' fails closed before the jar is touched', async () => {
      const page = makePage(options);
      const ops = makeOps({ origins: ['https://chatgpt.com'] });
      const events = [];
      assert.equal(await sanitize(ops, page, events), false);
      assertJarUntouched(ops, label);
      assert.deepEqual(ops.calls, [], label + ': the native backstop does not run either');
      assert.deepEqual(events, ['dirty'], label + ': only the dirty marker is written');
      assert.equal(page.scripts.length, 1, label + ': only the origin probe runs, never the purge');
      if (!options.detached) assert.equal(page.dbs.size, 2, label + ': no purge ran on the wrong document');
    });
  }

  await test('a navigation between the origin probe and the purge start fails closed', async () => {
    const page = makePage({ navigateTo: 'https://accounts.google.com' });
    const ops = makeOps({ origins: ['https://chatgpt.com'] });
    assert.equal(await sanitize(ops, page), false);
    assertJarUntouched(ops, 'navigation race');
    assert.equal(page.dbs.size, 2, 'the guarded script refuses to purge the new document');
  });

  await test('a page watchdog firing publishes "timeout", never "done", and fails closed', async () => {
    const page = makePage({ hangDatabases: true, watchdog: 'fast' });
    const ops = makeOps({ origins: ['https://chatgpt.com'] });
    const started = Date.now();
    assert.equal(await sanitize(ops, page), false);
    assert.ok(Date.now() - started < session.PURGE_POLL_TIMEOUT_MS, 'a timeout sentinel aborts without waiting');
    assert.equal(Object.values(page.window).filter(value => value === 'timeout').length, 1);
    assertJarUntouched(ops, 'watchdog');
  });

  await test('a purge that never settles times out the native poll and fails closed', async () => {
    const page = makePage({ hangDatabases: true, watchdog: 'never' });
    const ops = makeOps({ origins: ['https://chatgpt.com'] });
    const started = Date.now();
    assert.equal(await sanitize(ops, page), false);
    assert.ok(Date.now() - started >= session.PURGE_POLL_TIMEOUT_MS - 50, 'the poll waits for its full cap');
    assertJarUntouched(ops, 'poll timeout');
  });

  await test('a purge that cannot start publishes "failed" and fails closed', async () => {
    const page = makePage({ noPromise: true });
    const ops = makeOps({ origins: ['https://chatgpt.com'] });
    assert.equal(await sanitize(ops, page), false);
    assert.equal(Object.values(page.window).filter(value => value === 'failed').length, 1);
    assertJarUntouched(ops, 'start failure');
  });

  await test('a rejecting or throwing runJs fails closed', async () => {
    for (const runJs of [async () => { throw new Error('renderer gone'); }, () => { throw new Error('sync'); }]) {
      const ops = makeOps({ origins: ['https://chatgpt.com'] });
      const isolator = new SessionIsolator(repo, silent, ops);
      assert.equal(await isolator.sanitizeWebSandbox(() => true, runJs, () => {}), false);
      assertJarUntouched(ops, 'runJs failure');
    }
  });

  await test('native origin listing failure or hang fails closed before the cookie wipe', async () => {
    const rejected = makeOps({ list: () => Promise.reject(new Error('Storage origin list unavailable')) });
    assert.equal(await sanitize(rejected, makePage()), false);
    assert.deepEqual(rejected.calls, ['listOrigins']);
    const thrown = makeOps({ list: () => { throw new Error('sync failure'); } });
    assert.equal(await sanitize(thrown, null), false);
    assert.deepEqual(thrown.calls, ['listOrigins']);
    const hung = makeOps({ list: () => new Promise(() => {}) });
    const started = Date.now();
    assert.equal(await sanitize(hung, null), false);
    assert.ok(Date.now() - started >= session.NATIVE_ORIGIN_LIST_TIMEOUT_MS - 50, 'the listing wait is bounded');
    assert.deepEqual(hung.calls, ['listOrigins']);
  });

  await test('a listed first-party origin that cannot be deleted fails closed', async () => {
    const ops = makeOps({ origins: ['https://chatgpt.com/'], deleteFails: origin => origin === 'https://chatgpt.com/' });
    assert.equal(await sanitize(ops, makePage()), false);
    assert.deepEqual(ops.calls, ['listOrigins', 'deleteOrigin:https://chatgpt.com/']);
  });

  await test('unlisted known origins are deleted best effort and listed forms are not repeated', async () => {
    const ops = makeOps({ origins: ['https://chatgpt.com/', 'https://cdn.oaistatic.com', 'https://example.com'],
      deleteFails: origin => origin === 'https://auth.openai.com' });
    assert.equal(await sanitize(ops, makePage()), true);
    assert.deepEqual(ops.calls.filter(call => call.startsWith('deleteOrigin:')), [
      'deleteOrigin:https://chatgpt.com/', 'deleteOrigin:https://cdn.oaistatic.com',
      'deleteOrigin:https://auth.openai.com'], 'third-party origins are left to deleteAllData');
  });

  await test('the no-page path (cold-start incognito restore) still runs the native backstop', async () => {
    const ops = makeOps({ origins: [] });
    const isolator = new SessionIsolator(repo, silent, ops);
    assert.equal(await isolator.sanitizeWebSandbox(undefined, undefined, () => {}), true);
    assert.deepEqual(ops.calls, ['listOrigins', 'deleteOrigin:https://chatgpt.com',
      'deleteOrigin:https://auth.openai.com', 'clearCookies', 'clearSessionCookies', 'deleteAllData',
      'deleteHttpAuth', 'saveCookie']);
  });

  await test('isPurgeOriginCovered accepts only ChatGPT origins', () => {
    for (const origin of ['https://chatgpt.com', 'https://auth.openai.com']) {
      assert.equal(session.isPurgeOriginCovered(origin), true, origin);
    }
    for (const origin of ['', 'null', 'about:blank', 'https://accounts.google.com', 'http://chatgpt.com',
      'https://chatgpt.com.evil.example']) {
      assert.equal(session.isPurgeOriginCovered(origin), false, JSON.stringify(origin));
    }
  });

  await test('ArkWebSandboxOps maps WebStorage.getOrigins and deleteOrigin', async () => {
    const ops = new ArkWebSandboxOps();
    nativeWebStorage.getOrigins = async () => [{ origin: 'https://chatgpt.com', usage: 1, quota: 2 },
      { origin: '' }, null, { origin: 42 }];
    assert.deepEqual(await ops.listStorageOrigins(), ['https://chatgpt.com']);
    nativeWebStorage.getOrigins = async () => { throw { code: 17100012 }; };
    assert.deepEqual(await ops.listStorageOrigins(), [], '17100012 means no origin holds storage');
    nativeWebStorage.getOrigins = async () => { throw { code: 401 }; };
    await assert.rejects(ops.listStorageOrigins(), /unavailable/);
    nativeWebStorage.getOrigins = async () => ({ origin: 'https://chatgpt.com' });
    await assert.rejects(ops.listStorageOrigins(), /malformed/);
    ops.deleteOriginStorage('https://chatgpt.com');
    assert.deepEqual(nativeWebStorage.deleted, ['https://chatgpt.com']);
  });

  await test('account switch, incognito and clear wiring still passes the live page to the purge', () => {
    const start = coordinator.indexOf('  private wipeSandbox(isolator: SessionIsolator): Promise<boolean> {');
    const end = coordinator.indexOf('  listBackupAccounts()', start);
    assert.ok(start > 0 && end > start, 'wipeSandbox is present');
    const wipe = coordinator.slice(start, end);
    assert.match(wipe, /return isolator\.sanitizeWebSandbox\(/);
    assert.match(wipe, /\(script: string\): Promise<string> => this\.runJs\(script\)/);
    assert.doesNotMatch(isolatorSource, /timed out; continuing/);
    assert.doesNotMatch(isolatorSource, /parsePurgeReport/, 'the untrusted Promise report is no longer parsed');
  });

  console.log(`Session wipe fail-closed: ${passed} tests passed.`);
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
