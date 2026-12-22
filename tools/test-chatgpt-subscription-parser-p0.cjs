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

  const httpVless = normalizeSubscriptionFallback(
    'vless://uuid@good.example.com:443?security=tls&type=tcp&headerType=http&host=edge.example.com&path=%2Fhttp#http');
  assert.equal(httpVless.ok, true);
  assert.match(httpVless.yaml, /network: http/);
  assert.match(httpVless.yaml, /path: \[/);
  assert.match(httpVless.yaml, /\/http/);
  assert.match(httpVless.yaml, /Host: \["edge\.example\.com"\]/);

  const h2Vless = normalizeSubscriptionFallback(
    'vless://uuid@good.example.com:443?security=tls&type=http&host=edge.example.com&path=%2Fh2#h2');
  assert.equal(h2Vless.ok, true);
  assert.match(h2Vless.yaml, /network: h2/);
  assert.match(h2Vless.yaml, /h2-opts:/);

  for (const transport of [
    ['httpupgrade', /network: ws[\s\S]*v2ray-http-upgrade: true/],
    ['xhttp', /network: xhttp[\s\S]*xhttp-opts:[\s\S]*mode: "auto"/],
    ['splithttp', /network: xhttp[\s\S]*xhttp-opts:[\s\S]*mode: "auto"/]
  ]) {
    const modern = normalizeSubscriptionFallback(
      `vless://uuid@good.example.com:443?security=tls&type=${transport[0]}&host=edge.example.com&path=%2Fmodern#modern`);
    assert.equal(modern.ok, true);
    assert.match(modern.yaml, transport[1]);
  }

  const trojanWs = normalizeSubscriptionFallback(
    'trojan://pass@good.example.com:443?security=tls&type=ws&host=edge.example.com&path=%2Fws#trojan-ws');
  assert.equal(trojanWs.ok, true);
  assert.match(trojanWs.yaml, /type: trojan[\s\S]*network: ws/);
  const trojanGrpc = normalizeSubscriptionFallback(
    'trojan://pass@good.example.com:443?security=tls&type=grpc&serviceName=chat#trojan-grpc');
  assert.equal(trojanGrpc.ok, true);
  assert.match(trojanGrpc.yaml, /network: grpc[\s\S]*grpc-service-name: "chat"/);

  const invalidFlow = normalizeSubscriptionFallback(
    'vless://uuid@good.example.com:443?security=tls&flow=xtls-rprx-direct#invalid-flow');
  assert.equal(invalidFlow.ok, false);

  const vmessPayload = Buffer.from(JSON.stringify({
    v: '2', ps: null, add: 'good.example.com', port: 443,
    id: 'uuid', aid: null, net: 'ws', host: 'edge.example.com', path: '/vmess', tls: 'tls'
  })).toString('base64');
  const vmess = normalizeSubscriptionFallback('vmess://' + vmessPayload);
  assert.equal(vmess.ok, true);
  assert.match(vmess.yaml, /type: vmess[\s\S]*port: 443[\s\S]*alterId: 0/);

  const ssCredentials = Buffer.from('aes-256-gcm:pass').toString('base64url');
  const obfs = normalizeSubscriptionFallback(
    `ss://${ssCredentials}@good.example.com:8388?plugin=${encodeURIComponent('obfs-local;obfs=http;obfs-host=bing.com')}#obfs`);
  assert.equal(obfs.ok, true);
  assert.match(obfs.yaml, /plugin: "obfs"[\s\S]*mode: "http"[\s\S]*host: "bing\.com"/);
  const v2ray = normalizeSubscriptionFallback(
    `ss://${ssCredentials}@good.example.com:8388?plugin=${encodeURIComponent('v2ray-plugin;tls;host=edge.example.com;path=/ws')}#v2ray`);
  assert.equal(v2ray.ok, true);
  assert.match(v2ray.yaml, /plugin: "v2ray-plugin"[\s\S]*mode: "websocket"[\s\S]*tls: true/);
  const v2rayDefault = normalizeSubscriptionFallback(
    `ss://${ssCredentials}@good.example.com:8388?plugin=${encodeURIComponent('v2ray-plugin')}#v2ray-default`);
  assert.equal(v2rayDefault.ok, true);
  assert.match(v2rayDefault.yaml, /plugin: "v2ray-plugin"[\s\S]*mode: "websocket"/);
  console.log('PASS: ChatGPT subscription parser P0/P1 guards');
}

main().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
}).finally(() => {
  Module._load = previousLoad;
});
