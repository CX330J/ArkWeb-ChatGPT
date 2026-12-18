'use strict';
// Drive the actual ArkTS gate against a recording loopback boundary. The
// companion native test exercises real sockets using this same call order.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const file = path.resolve(__dirname, '../entry/src/main/ets/proxy/core/WebEgressGate.ets');
const native = { webEgressPort: () => 31999 };
const stub = {
  '@kit.ArkWeb': { webview: {
    ProxyConfig: class { clearImplicitRules() {} insertProxyRule() {} },
    ProxyController: { applyProxyOverride(config, done) { done(); } }
  } },
  'libmihomo.so': { default: native },
  '../../core/logging/SafeLogger': { appLogger: { info() {}, error() {} } }
};
const output = ts.transpileModule(fs.readFileSync(file, 'utf8'), {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;
const compiled = {};
new Function('require', 'exports', output)(name => {
  assert.ok(Object.hasOwn(stub, name), `unexpected dependency ${name}`);
  return stub[name];
}, compiled);
const gate = compiled.WebEgressGate;
const events = [];
let active = -1, queued = 0, forwarded = 0, dropped = 0, paused = false, deny = false;
native.webEgressBlock = wait => {
  events.push(wait ? 'pause' : 'block');
  if (!wait || active === 0) { dropped += queued; queued = 0; }
  paused = !!wait;
  active = -1;
};
native.webEgressRoute = (port, networkId) => {
  events.push(port === 0 ? 'direct' : 'proxy');
  if (deny) { events.push('denied'); return false; }
  if (port === 0) assert.ok(networkId > 0);
  if (paused && port > 0) forwarded += queued;
  queued = 0; paused = false; active = port;
  return true;
};
function enqueue(n = 1) {
  assert.equal(active, -1); assert.equal(paused, true);
  assert.equal(gate.isOpen(), false);
  queued += n;
}
let complete = false;
process.on('beforeExit', () => { if (!complete && !process.exitCode) throw Error('unsettled ingress'); });
(async () => {
  await gate.initialize();
  gate.setAdvancedSecurityReady(true);
  assert.equal(gate.open(false, 0, 71), true);
  events.length = 0;
  gate.beginHandoff();
  const epoch = gate.generation();
  enqueue(4);
  gate.beginHandoff();
  assert.equal(gate.generation(), epoch);
  assert.equal(forwarded, 0);
  assert.equal(gate.open(true, 17890, 0, 'verified-cellular'), true);
  assert.deepEqual(events, ['pause', 'proxy'], 'do not flush unsent CONNECTs when the replacement is verified');
  assert.equal(forwarded, 4); assert.equal(dropped, 0);
  assert.equal(gate.open(true, 17890, 0, 'verified-cellular'), true);
  assert.equal(forwarded, 4, 'a repeated open never duplicates requests');
  console.log('PASS direct cut followed by one verified proxy release, four queued requests delivered once');
  for (const [proxy, key, expectedOpen, expected] of [
    [true, 'verified-cellular', true, ['pause', 'proxy']],
    [true, 'changed-route', true, ['pause', 'block', 'proxy']],
    [true, '', false, ['pause', 'block']],
    [false, '', true, ['pause', 'block', 'direct']]
  ]) {
    events.length = 0; gate.beginHandoff(); enqueue();
    assert.equal(gate.open(proxy, 17890, 74, key), expectedOpen);
    assert.deepEqual(events, expected);
  }
  console.log('PASS retaining a verified proxy still requires the exact key, never transfer a stream to DIRECT');
  for (const kind of ['invalid', 'empty', 'denied', 'stopped', 'direct']) {
    gate.open(false, 0, 31);
    const before = forwarded;
    events.length = 0; gate.beginHandoff(); enqueue();
    if (kind === 'invalid') assert.equal(gate.open(true, -1, 31, 'valid'), false);
    if (kind === 'empty') assert.equal(gate.open(true, 17890, 0, ''), false);
    if (kind === 'denied') {
      deny = true; assert.equal(gate.open(true, 17890, 0, 'valid'), false); deny = false;
    }
    if (kind === 'stopped') gate.block();
    if (kind === 'direct') assert.equal(gate.open(false, 0, 33), true);
    assert.equal(queued, 0); assert.equal(forwarded, before);
    assert.ok(events.includes('block'));
    if (kind !== 'direct') assert.equal(gate.isOpen(), false);
    gate.block();
  }
  console.log('PASS invalid ports, missing identity, native rejection, hard stop and direct replacement discard the queue');
  gate.open(false, 0, 29);
  gate.beginHandoff(); enqueue(); gate.block();
  events.length = 0;
  gate.beginHandoff(); enqueue();
  assert.equal(gate.open(true, 17890, 0, 'new-epoch'), true);
  assert.deepEqual(events, ['pause', 'block', 'proxy'], 'a canceled DIRECT cut must not survive into a later pause');
  assert.equal(gate.isWaitingForRoute(), false);
  console.log('PASS a hard stop clears the previous handoff identity');
  complete = true;
})().catch(err => { console.error(err.stack); process.exitCode = 1; });
