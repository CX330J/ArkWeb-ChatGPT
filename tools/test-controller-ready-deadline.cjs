// The injected HttpRequest can outlive both its native timeout and destroy().
// Only loopback version probes are given the short readiness deadline.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { ProxyManagerImpl, WebEgressGate, log };', file);
const { ProxyManagerImpl, WebEgressGate: gate, log } = harness.exports;
const { http } = require('@kit.NetworkKit');
http.RequestMethod = { GET: 'GET', PUT: 'PUT', HEAD: 'HEAD' };
http.HttpDataType = { STRING: 0 };
const jobs = new Map();
let now = 1000, serial = 0, completed = false;
Date.now = () => now;
global.setTimeout = (fn, delay) => { jobs.set(++serial, { fn, at: now + delay }); return serial; };
global.clearTimeout = id => jobs.delete(id);
async function advance(ms) {
  const end = now + ms;
  for (let i = 0; i < 500; ++i) {
    await new Promise(resolve => setImmediate(resolve));
    const next = [...jobs].filter(([, j]) => j.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
    if (!next) { now = end; return; }
    jobs.delete(next[0]); now = next[1].at; next[1].fn();
  }
  throw Error('unbounded readiness loop');
}
function fixture(replies) {
  assert.equal(jobs.size, 0);
  const m = new ProxyManagerImpl(log);
  const calls = [], start = now;
  let current = true, result, elapsed;
  m.snapshot.controllerPort = 21090;
  m.snapshot.networkTransitionPending = true;
  m.snapshot.verifiedExitReady = false;
  m.secret = 'test-only';
  http.createHttp = () => {
    const entry = { destroys: 0 };
    return {
      request(url, options) {
        const response = replies[calls.length];
        Object.assign(entry, { url, options, at: now - start });
        calls.push(entry);
        return new Promise((resolve, reject) => {
          entry.resolve = resolve;
          entry.reject = reject;
          if (response) {
            setTimeout(() => response[1] < 0 ? reject(Error('refused')) :
              resolve({ responseCode: response[1], result: '{}' }), response[0]);
          }
        });
      },
      destroy() { entry.destroys++; }
    };
  };
  const promise = m.waitForControllerReady(() => current).then(value => {
    result = value; elapsed = now - start;
  });
  return { m, calls, promise, stop() { current = false; }, result: () => result, elapsed: () => elapsed };
}
function check(f, ok) {
  assert.equal(f.result(), ok);
  assert.equal(f.m.snapshot.verifiedExitReady, false);
  assert.equal(f.m.snapshot.networkTransitionPending, true);
  assert.equal(gate.isOpen(), false, 'readiness alone cannot open the web gate');
  assert.equal(f.m.pendingNetworkProbes.size, 0);
  for (const c of f.calls) {
    assert.equal(c.destroys, 1);
    assert.equal(c.url, 'http://127.0.0.1:21090/version');
    assert.equal(c.options.method, 'GET');
    assert.equal(c.options.header.Authorization, 'Bearer test-only');
    assert.equal(c.options.usingCache, false);
    assert.equal(c.options.usingProxy, false);
    assert.ok(c.options.readTimeout > 0 && c.options.readTimeout <= 2000);
    assert.ok(c.options.connectTimeout <= c.options.readTimeout && c.options.connectTimeout <= 700);
    assert.ok(c.at + c.options.readTimeout <= 6000);
  }
}
process.on('beforeExit', () => { if (!completed && !process.exitCode) throw Error('unsettled controller probe'); });
(async () => {
  const healthy = fixture([[3, 200]]);
  await advance(3); check(healthy, true);
  assert.equal(healthy.calls.length, 1); assert.equal(healthy.elapsed(), 3);
  console.log('PASS authenticated local controller answers in 3 ms, no extra readiness request');
  const stalled = fixture([null, [3, 200]]);
  await advance(249); assert.equal(stalled.result(), undefined);
  await advance(60); check(stalled, true);
  assert.equal(stalled.calls.length, 2);
  assert.ok(stalled.elapsed() >= 250 && stalled.elapsed() < 300);
  stalled.calls[0].reject(Error('late session close')); await advance(0);
  check(stalled, true);
  console.log('PASS unresponsive first read is replaced and verified after', stalled.elapsed(), 'ms');
  const slow = fixture([[3913, 200], [330, 200]]);
  await advance(1200); check(slow, true);
  assert.equal(slow.calls.length, 2);
  await advance(4000); check(slow, true);
  console.log('PASS delayed first response cannot overtake a healthy second read', slow.elapsed(), 'ms');
  const hung = fixture([]);
  await advance(5999); assert.equal(hung.result(), undefined);
  await advance(1); check(hung, false);
  assert.equal(hung.elapsed(), 6000);
  assert.ok(hung.calls.length <= 8);
  console.log('PASS non-settling HTTP promises respect the 6000 ms wall limit without a request storm');
  const stale = fixture([null, [1, 200]]);
  await advance(35); stale.stop(); stale.m.cancelNetworkProbes(); await advance(400);
  stale.calls[0].resolve({ responseCode: 200, result: '{}' }); await advance(0);
  check(stale, false); assert.equal(stale.calls.length, 1);
  console.log('PASS stop and teardown cancel the read and late successes cannot revive readiness');
  const denied = fixture([[1, 401], [1, 403], [1, -1], [7, 200]]);
  await advance(200); check(denied, true);
  assert.equal(denied.calls.length, 4);
  const revoked = fixture([[3, 401], [1, 200]]);
  await advance(4); revoked.stop(); await advance(45);
  assert.equal(revoked.calls.length, 1); check(revoked, false);
  console.log('PASS failed authorization never releases the gate and cancellation during backoff stops new calls');
  const noWrite = fixture([[1, 200]]);
  await advance(1); check(noWrite, true);
  const write = noWrite.m.control('/proxies/fixture', 'PUT', '{}');
  const read = noWrite.m.control('/proxies/fixture');
  noWrite.m.cancelNetworkProbes(); await advance(6400);
  for (const rec of noWrite.calls.slice(1)) {
    assert.equal(rec.destroys, 0); assert.equal(rec.options.readTimeout, 10000);
    rec.resolve({ responseCode: 200, result: '{}' });
  }
  assert.ok((await write).ok && (await read).ok);
  assert.equal(jobs.size, 0);
  console.log('PASS route writes and selection readbacks are never given the readiness cutoff');
  completed = true;
})().catch(e => { console.error(e.stack); process.exitCode = 1; });
