'use strict';
// Drive the actual ArkTS gate against a recording loopback boundary. The
// companion native test exercises real sockets using this same call order.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const file = path.resolve(__dirname, '../entry/src/main/ets/proxy/core/WebEgressGate.ets');
const native = { webEgressPort: () => 31999 };
let now = 100000;
const stub = {
  '../../core/performance/Wave3Telemetry': { monotonicNowMs: () => now },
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
function openDirect(networkId) {
  const grant = { networkId, networkKey: 'wifi:fixture', observation: 1, handoffEpoch: gate.generation(), validated: true };
  gate.setDirectAuthority(() => grant);
  return gate.open(false, 0, networkId, '', undefined, grant);
}
let complete = false;
process.on('beforeExit', () => { if (!complete && !process.exitCode) throw Error('unsettled ingress'); });
(async () => {
  await gate.initialize();
  gate.setAdvancedSecurityReady(true);
  assert.equal(openDirect(71), true);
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
    assert.equal(proxy ? gate.open(true, 17890, 74, key) : openDirect(74), expectedOpen);
    assert.deepEqual(events, expected);
  }
  console.log('PASS retaining a verified proxy still requires the exact key, never transfer a stream to DIRECT');
  for (const kind of ['invalid', 'empty', 'denied', 'stopped', 'direct']) {
    assert.ok(openDirect(31));
    const before = forwarded;
    events.length = 0; gate.beginHandoff(); enqueue();
    if (kind === 'invalid') assert.equal(gate.open(true, -1, 31, 'valid'), false);
    if (kind === 'empty') assert.equal(gate.open(true, 17890, 0, ''), false);
    if (kind === 'denied') {
      deny = true; assert.equal(gate.open(true, 17890, 0, 'valid'), false); deny = false;
    }
    if (kind === 'stopped') gate.block();
    if (kind === 'direct') assert.equal(openDirect(33), true);
    assert.equal(queued, 0); assert.equal(forwarded, before);
    assert.ok(events.includes('block'));
    if (kind !== 'direct') assert.equal(gate.isOpen(), false);
    gate.block();
  }
  console.log('PASS invalid ports, missing identity, native rejection, hard stop and direct replacement discard the queue');
  assert.ok(openDirect(29));
  gate.beginHandoff(); enqueue(); gate.block();
  events.length = 0;
  gate.beginHandoff(); enqueue();
  assert.equal(gate.open(true, 17890, 0, 'new-epoch'), true);
  assert.deepEqual(events, ['pause', 'block', 'proxy'], 'a canceled DIRECT cut must not survive into a later pause');
  assert.equal(gate.isWaitingForRoute(), false);
  console.log('PASS a hard stop clears the previous handoff identity');
  for (const fromProxy of [false, true]) {
    assert.ok(fromProxy ? gate.open(true, 17890, 29, 'verified') : openDirect(29));
    events.length = 0;
    const delivered = forwarded;
    gate.beginHandoff();
    const firstEpoch = gate.generation();
    enqueue(2);
    now += 11999;
    gate.beginHandoff();
    assert.equal(gate.isWaitingForRoute(), true);
    assert.equal(gate.generation(), firstEpoch);
    now++;
    if (fromProxy) gate.beginHandoff();
    assert.equal(gate.isWaitingForRoute(), false, 'the original deadline is exclusive');
    assert.equal(gate.generation(), firstEpoch + 1);
    gate.beginHandoff();
    assert.deepEqual(events, ['pause', 'block'], 'no repeated pause or repeated hard cut');
    assert.equal(queued, 0);
    deny = true;
    assert.equal(gate.open(true, 17890, 0, 'verified'), false);
    deny = false;
    gate.beginHandoff();
    assert.equal(gate.isWaitingForRoute(), false, 'a rejected route does not reset the budget');
    assert.ok(gate.open(true, 17890, 0, 'verified'));
    assert.equal(forwarded, delivered);
    gate.beginHandoff();
    enqueue();
    now += 11999;
    assert.ok(gate.open(true, 17890, 0, 'verified'));
    assert.equal(forwarded, delivered + 1, 'a verified new route owns a fresh budget');
  }
  console.log('PASS proxy and DIRECT pauses expire exactly once and only a verified reopen resets the budget');
  for (const firstAction of ['open', 'block', 'clock failure']) {
    const delivered = forwarded;
    events.length = 0;
    gate.beginHandoff();
    enqueue();
    now = firstAction === 'clock failure' ? 0 : now + 12001;
    if (firstAction === 'block') {
      gate.block();
      gate.beginHandoff();
    }
    assert.ok(gate.open(true, 17890, 0, 'verified'));
    assert.deepEqual(events, ['pause', 'block', 'proxy'], firstAction);
    assert.equal(forwarded, delivered);
  }
  console.log('PASS a late open, hard cut or lost clock cannot revive a stale queue');
  now = 200000;
  const block = native.webEgressBlock;
  native.webEgressBlock = wait => { if (wait) throw Error('pause unavailable'); block(wait); };
  events.length = 0;
  gate.beginHandoff();
  assert.deepEqual(events, ['block']);
  assert.ok(!gate.isOpen() && !gate.isWaitingForRoute());
  native.webEgressBlock = () => { throw Error('cut unavailable'); };
  gate.beginHandoff();
  assert.ok(!gate.isProtected() && !gate.isWaitingForRoute());
  assert.equal(gate.open(false, 0, 29), false);
  native.webEgressBlock = block;
  await gate.initialize();
  assert.ok(gate.open(true, 17890, 0, 'verified'));
  gate.beginHandoff();
  enqueue();
  gate.setAdvancedSecurityReady(false);
  assert.ok(!gate.isWaitingForRoute() && !gate.isOpen());
  assert.equal(queued, 0);
  assert.equal(gate.open(true, 17890, 0, 'verified'), false);
  console.log('PASS failed native pauses and revoked proxy hardening cannot retain a resumable route');
  complete = true;
})().catch(err => { console.error(err.stack); process.exitCode = 1; });
