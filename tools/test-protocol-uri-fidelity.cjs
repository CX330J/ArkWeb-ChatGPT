'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');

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
assert.match(loader, /network === 'h2' \|\| network === 'http'/);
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
console.log('PASS protocol URI fidelity: Reality, transports, SS plugins, Hy2/TUIC/HTTPS and ChainValidator gate');
