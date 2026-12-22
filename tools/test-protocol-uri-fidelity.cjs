'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const Module = require('node:module');
const ts = require('D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (module, filename) => module._compile(ts.transpileModule(
  fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.NetworkKit') return { http: {} };
  if (name === 'libmihomo.so') return {};
  if (name.endsWith('/proxy/core/MihomoCore')) return { MihomoCore: {} };
  if (name.endsWith('/proxy/filter/RegionDict')) return { classifyNodeRegion: () => ({}) };
  if (name.endsWith('/proxy/config/ConfigBuilder')) return {
    q: value => JSON.stringify(value),
    blockScalarNameOf: () => null,
    YamlBlockScalarTracker: class { isPayload() { return false; } }
  };
  if (name.endsWith('/core/logging/SafeLogger')) return { appLogger: { warn() {} } };
  if (name.endsWith('/proxy/contracts/ProxyContracts')) return { LandingProtocol: {} };
  return originalLoad.call(this, name, parent, main);
};
const { normalizeSubscriptionFallback } = require('../entry/src/main/ets/proxy/subscription/SubscriptionLoader.ets');
const { passesProtocolGate } = require('../entry/src/main/ets/proxy/chain/ChainValidator.ets');

const loader = fs.readFileSync('entry/src/main/ets/proxy/subscription/SubscriptionLoader.ets', 'utf8');
const chain = fs.readFileSync('entry/src/main/ets/proxy/chain/ChainBuilder.ets', 'utf8');
const validator = fs.readFileSync('entry/src/main/ets/proxy/chain/ChainValidator.ets', 'utf8');

assert.match(loader, /reality-opts:/);
assert.match(loader, /public-key: '\s*\+ q\(publicKey\)/);
assert.match(loader, /short-id: '\s*\+ q\(shortId\)/);
assert.match(loader, /client-fingerprint/);
assert.match(loader, /spider-x/);
assert.match(loader, /grpc-opts:/);
assert.match(loader, /grpc-service-name/);
assert.match(loader, /network === 'h2'/);
assert.match(loader, /network === 'http'/);
assert.match(loader, /'-opts:'/);
assert.match(loader, /plugin-opts:/);
assert.match(loader, /congestion-controller/);
assert.match(loader, /udp-relay-mode/);
assert.match(loader, /salamander/);
assert.match(loader, /return false;[\s\S]*appendTransportOpts/);
assert.match(chain, /socks5\+tls:\/\//);
assert.match(chain, /secureHttp/);
assert.match(chain, /secureSocks/);
assert.match(validator, /if \(hasReality\)/);
assert.match(validator, /return true;/);
const reality = normalizeSubscriptionFallback(
  'vless://' + '00000000-0000-4000-8000-000000000001@reality.test:443?type=tcp&security=reality&pbk=A_B-123&sid=ab12&fp=firefox&spx=%2Fentry#Reality');
assert.equal(reality.ok, true);
assert.match(reality.yaml, /reality-opts:\n\s+public-key: "A_B-123"\n\s+short-id: "ab12"\n\s+spider-x: "\/entry"/);
assert.match(reality.yaml, /client-fingerprint: "firefox"/);
const realityProxy = reality.yaml.split('\n').filter(line => /^\s*-?\s*(type:|network:|tls:|reality-opts:|public-key:|short-id:|spider-x:|client-fingerprint:)/.test(line));
assert.equal(passesProtocolGate(realityProxy), true, 'round-tripped VLESS Reality must pass ChainValidator');
assert.equal(normalizeSubscriptionFallback(
  'vless://' + '00000000-0000-4000-8000-000000000001@reality.test:443?type=tcp&security=reality&sid=ab12').ok, false);
console.log('PASS protocol URI fidelity: generated Reality URI YAML and ChainValidator round trip plus D-02..D-05 coverage');
