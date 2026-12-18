'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || process.env.TYPESCRIPT_MODULE ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));

let createHttpCalls = 0;
let requests = [];
const http = {
  RequestMethod: { GET: 'GET' },
  HttpDataType: { STRING: 'string' },
  createHttp() {
    createHttpCalls++;
    return {
      request(url, options) {
        requests.push({ url, options });
        return Promise.resolve({
          responseCode: 200,
          result: '{"version":"1.2.0","tagName":"v1.2.0","title":"ChatGPT 1.2.0"}'
        });
      },
      destroy() {}
    };
  }
};
const kit = { '@kit.NetworkKit': { connection: {}, http } };
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.prototype.hasOwnProperty.call(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};
require.extensions['.ets'] = (mod, file) => {
  mod._compile(ts.transpileModule(fs.readFileSync(file, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, file);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const checkerSource = fs.readFileSync(path.join(root, 'core/update/GitHubUpdateChecker.ets'), 'utf8');
const coordinatorSource = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8');
const checker = require(path.join(root, 'core/update/GitHubUpdateChecker.ets'));

assert.equal(checker.resolveUpdateProxySetting(true, 17894, false), null);
assert.equal(checker.resolveUpdateProxySetting(true, 0, true), null);
assert.equal(checker.resolveUpdateProxySetting(true, 65536, true), null);
assert.equal(checker.resolveUpdateProxySetting(false, 0, false), false);
assert.deepEqual(checker.resolveUpdateProxySetting(true, 17894, true), {
  host: '127.0.0.1', port: 17894, exclusionList: []
});

(async () => {
  createHttpCalls = 0;
  requests = [];
  const closed = await checker.fetchLatestGitHubRelease('1.0.0', 17894, true, false);
  assert.equal(closed.errorMessage, '代理未就绪，已跳过更新检查');
  assert.equal(createHttpCalls, 0);

  const missingPort = await checker.fetchLatestGitHubRelease('1.0.0', 0, true, true);
  assert.equal(missingPort.errorMessage, '代理未就绪，已跳过更新检查');
  assert.equal(createHttpCalls, 0);

  const direct = await checker.fetchLatestGitHubRelease('1.0.0', 0, false, true);
  assert.equal(typeof direct.status, 'string');
  assert.equal(createHttpCalls, 1);
  assert.equal(requests[0].options.usingProxy, false);
  assert.equal(requests[0].options.reuseConnections, false);

  requests = [];
  const proxied = await checker.fetchLatestGitHubRelease('1.0.0', 17894, true, true);
  assert.equal(proxied.status, direct.status);
  assert.equal(requests[0].options.usingProxy.port, 17894);
  assert.equal(requests[0].options.reuseConnections, false);

  assert.match(checkerSource, /resolveUpdateProxySetting\(proxyRequired, proxyPort, gateOpen\)/);
  assert.match(checkerSource, /代理未就绪，已跳过更新检查/);
  assert.match(checkerSource, /reuseConnections:\s*false/);
  assert.match(coordinatorSource, /fetchLatestGitHubRelease\(currentVersion, proxyPort, this\.proxyRequired,\s*WebEgressGate\.isOpen\(\)\)/);
  assert.match(coordinatorSource, /!manual && this\.proxyRequired/);
  assert.match(coordinatorSource, /this\.proxySnapshot\.state !== ProxyRuntimeState\.RUNNING/);
  console.log('All Wave 2b update egress cases passed');
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
