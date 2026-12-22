'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

let ts;
for (const candidate of [process.env.TYPESCRIPT_PATH, 'typescript',
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js'].filter(Boolean)) {
  try {
    ts = require(candidate);
    break;
  } catch (error) {
    if (candidate === process.env.TYPESCRIPT_PATH) throw error;
  }
}
if (!ts) throw Error('TypeScript is required; set TYPESCRIPT_PATH if it is not installed locally.');

require.extensions['.ets'] = (loadedModule, filename) => {
  loadedModule._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

let nativeResult = JSON.stringify({ ok: false, yaml: '', error: 'native rejected fixture', providers: [] });
const nativeStub = {
  normalizeSubscription() { return nativeResult; },
  async normalizeSubscriptionAsync() { return nativeResult; }
};
const previousLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.NetworkKit') {
    return { connection: {}, http: {
      createHttp() { throw Error('Network access is forbidden in this test.'); },
      RequestMethod: { GET: 'GET' }, HttpDataType: { STRING: 'string' }
    } };
  }
  if (name === '@kit.PerformanceAnalysisKit') {
    return { hilog: { info() {}, debug() {}, warn() {}, error() {} } };
  }
  if (name === '@kit.ArkTS') return { taskpool: {} };
  if (name.endsWith('/MihomoCore')) return { MihomoCore: nativeStub };
  if (name === 'libmihomo.so') throw Error('Native loading is forbidden in this test.');
  return previousLoad.call(this, name, parent, main);
};

const etsRoot = path.resolve(__dirname, '../entry/src/main/ets');
const { ProxyMode } = require(path.join(etsRoot, 'contracts/ProxyContracts.ets'));
const { ConfigBuilder } = require(path.join(etsRoot, 'proxy/config/ConfigBuilder.ets'));
const { SubscriptionLoader, normalizeSubscriptionFallback } = require(
  path.join(etsRoot, 'proxy/subscription/SubscriptionLoader.ets'));

async function main() {
  const rejected = await SubscriptionLoader.parsePasted([
    'proxies:', '  - name: Good', '    type: ss', '    server: good.example.com',
    '    port: 8388', '    cipher: aes-128-gcm'
  ].join('\n'));
  assert.equal(rejected.ok, false, 'native ok:false must not fall through to TS fallback');
  assert.match(rejected.error, /native rejected fixture/);

  const parsed = SubscriptionLoader.parseYaml([
    'proxies:',
    '  - name: DIRECT', '    type: direct', '    server: 203.0.113.5', '    port: 443',
    '  - name: Good', '    type: ss', '    server: good.example.com', '    port: 8388',
    '    cipher: aes-128-gcm',
    'proxy-groups:', '  - name: Relay', '    type: relay', '    proxies: [Good]',
    'rules:', '  - IP-ASN,13335,PROXY', '  - SRC-GEOIP,CN,PROXY',
    '  - AND,((GEOSITE,google),(NETWORK,TCP)),PROXY', '  - DOMAIN,example.com,PROXY'
  ].join('\n'));
  assert.deepEqual(parsed.proxies.map(node => node.name), ['Good']);
  assert.equal(parsed.groups[0].type, 'relay');

  const config = ConfigBuilder.buildMihomoConfig({
    mixedPort: 17891, controllerPort: 19091, controllerSecret: 'synthetic-test-secret',
    filesDir: '/synthetic/p0-test', parsed, groupSelections: new Map(), mode: ProxyMode.STANDARD
  });
  assert.doesNotMatch(config, /type: relay/);
  assert.doesNotMatch(config, /203\.0\.113\.5/);
  assert.doesNotMatch(config, /IP-ASN|SRC-GEOIP|GEOSITE/);
  assert.match(config, /DOMAIN,example\.com,ChatGPT/);

  const fallback = normalizeSubscriptionFallback([
    'vless://uuid@good.example.com:443?security=reality&pbk=key&fp=chrome&type=ws&path=%2Fchat#Reality',
    'wireguard://unsupported@good.example.com:51820#ignored'
  ].join('\n'));
  assert.equal(fallback.ok, true);
  assert.equal((fallback.yaml.match(/client-fingerprint:/g) || []).length, 1);
  console.log('PASS: ChatGPT parser P0 guards');
}

main().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
}).finally(() => {
  Module._load = previousLoad;
});
