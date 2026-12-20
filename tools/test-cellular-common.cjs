'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require('D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (module, filename) => module._compile(
  ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
const root = path.resolve(__dirname, '../entry/src/main/ets/proxy/core');
const { ManualProbeProgress } = require(path.join(root, 'ManualProbeProgress.ets'));
const { PRIMARY_PROBE_URL, FALLBACK_PROBE_URL, WEB_ROUTE_PROOF_URL } =
  require(path.join(root, 'ProxyConstants.ets'));
assert.equal(PRIMARY_PROBE_URL, 'https://www.gstatic.com/generate_204');
assert.equal(FALLBACK_PROBE_URL, 'https://cp.cloudflare.com/generate_204');
assert.ok(WEB_ROUTE_PROOF_URL.startsWith('https://'));
assert.equal(WEB_ROUTE_PROOF_URL, PRIMARY_PROBE_URL, 'fresh native proof can share the low-traffic URL, never cached results');

async function checkpointTest() {
  let saved = '';
  const prefs = {
    getString: () => saved,
    putStringDurable: async (key, value) => { saved = value; }
  };
  const progress = new ManualProbeProgress();
  progress.attach(prefs);
  for (const value of [-1, -2, 0, NaN, Infinity]) {
    progress.record('a:b', 5, 'c:d', value);
  }
  progress.flush();
  await progress.saving;
  assert.equal(saved, '', 'failed attempts never become completed checkpoints');
  progress.record('a:b', 5, 'c:d', 75);
  progress.flush();
  await progress.saving;
  const restored = new ManualProbeProgress();
  restored.attach(prefs);
  assert.deepEqual([...restored.resume('a:b', new Set(['c:d', 'e:f']), 5)], ['c:d']);
  const snapshot = JSON.parse(saved);
  snapshot[0].rows.push({ id: 'e:f', delay: -1 });
  saved = JSON.stringify(snapshot);
  restored.attach(prefs);
  assert.equal(restored.resume('a:b', new Set(['c:d', 'e:f']), 5).size, 0,
    'legacy failure checkpoints must allow retry after a process or network change');
}

const filename = path.join(root, 'ProxyManager.ets');
const source = fs.readFileSync(filename, 'utf8');
const ast = ts.createSourceFile(filename, source, ts.ScriptTarget.Latest, true);
const managerClass = ast.statements.find(s => ts.isClassDeclaration(s) && s.name.text === 'ProxyManagerImpl');
const proof = managerClass.members.find(m => m.name?.getText(ast) === 'probeWebRoute').getText(ast);
const compiled = ts.transpileModule('class ProofFixture {\n' + proof + '\n}', {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;

async function proofTests() {
  for (const row of [
    [200, {}, true], [204, {}, true], [302, {}, true], [403, {}, true], [404, {}, true],
    [407, {}, false], [408, {}, false], [429, {}, false], [503, {}, false],
    [200, { isReusedConnection: true }, false],
    [200, { isProxyConnection: false }, false],
    [200, { isCacheHit: true }, false]
  ]) {
    const [code, extra, expected] = row;
    let destroyed = 0;
    const http = {
      RequestMethod: { HEAD: 'HEAD' },
      createHttp: () => ({
        request: async (url, options) => {
          assert.equal(url, WEB_ROUTE_PROOF_URL);
          assert.equal(options.method, 'HEAD');
          assert.equal(options.usingProxy.host, '127.0.0.1');
          assert.equal(options.usingProxy.port, 17890);
          assert.equal(options.usingCache, false);
          assert.equal(options.reuseConnections, false);
          assert.equal(options.connectTimeout, 1234);
          return { responseCode: code, connectionExtraInfo: {
            isReusedConnection: false, isProxyConnection: true, isCacheHit: false, ...extra
          }, performanceTiming: {
            dnsTiming: 1, tcpTiming: 2, tlsTiming: 3, firstReceiveTiming: 4, totalFinishTiming: 5
          }};
        },
        destroy: () => { destroyed++; }
      })
    };
    const Proof = Function('http', 'WEB_ROUTE_PROOF_URL', 'STARTUP_PROBE_TIMEOUT_MS',
      compiled + '\nreturn ProofFixture;')(http, WEB_ROUTE_PROOF_URL, 8500);
    const fixture = new Proof();
    fixture.snapshot = { mixedPort: 17890 };
    fixture.waitForNetworkProbe = promise => promise;
    fixture.logInfo = () => {};
    assert.equal((await fixture.probeWebRoute(1234)) > 0, expected,
      'fresh website proof status ' + code + ' flags ' + JSON.stringify(extra));
    assert.equal(destroyed, 1, 'request resources released once');
  }
}

(async () => {
  await checkpointTest();
  await proofTests();
  console.log('PASS retryable checkpoints, empty latency endpoints and fresh website-specific proofs');
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
