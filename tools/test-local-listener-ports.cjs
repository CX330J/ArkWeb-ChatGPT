'use strict';
// Exercise the shipped port selection policy against loopback sockets only.
// Model NetworkKit's alternate successful bind and explicit EADDRINUSE paths.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const dgram = require('node:dgram');
const { randomInt } = require('node:crypto');
const ts = require(process.env.ARKWEB_TYPESCRIPT || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.join(__dirname, '../entry/src/main/ets/proxy/core');
const read = file => fs.readFileSync(path.join(root, file + '.ets'), 'utf8').replace(/\r/g, '');
const code = ts.transpileModule(read('ProxyListenerPorts'), { compilerOptions: {
  module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021
} }).outputText;
const api = {};
let opened = 0, closed = 0, binds = 0, permission = true, silentRebind = false, bindDelayMs = 0;
// Windows may allocate a TCP ephemeral port reserved for UDP by another
// service. Keep that host-only constraint out of the simulated OS allocator.
// Never filter explicit binds, including permission and conflict tests.
function fixtureUdpAvailable(port) {
  return new Promise((resolve, reject) => {
    const check = dgram.createSocket('udp4');
    check.once('error', err => {
      check.close();
      if (err.code === 'EACCES' || err.code === 'EADDRINUSE') resolve(false);
      else reject(err);
    });
    check.once('listening', () => check.close(() => resolve(true)));
    check.bind({ port, address: '127.0.0.1', exclusive: true });
  });
}
function localSocket(udp) {
  let local;
  return {
    async bind(address) {
      assert.equal(address.address, '127.0.0.1');
      assert.equal(address.family, 1);
      if (bindDelayMs > 0) await new Promise(resolve => setTimeout(resolve, bindDelayMs));
      binds++;
      if (!permission) throw { code: 201 };
      const bind = port => new Promise((resolve, reject) => {
        const socket = udp ? dgram.createSocket('udp4') : net.createServer();
        socket.once('error', err => {
          if (udp) socket.close();
          reject(err.code === 'EADDRINUSE' ? { code: 2301098 } : err);
        });
        socket.once('listening', () => { opened++; local = socket; resolve(); });
        const args = { port, address: address.address, host: address.address, exclusive: true };
        if (udp) socket.bind(args);
        else socket.listen(args);
      });
      if (address.port !== 0) {
        try { return await bind(address.port); }
        catch (err) {
          if (!silentRebind || err.code !== 2301098) throw err;
        }
      }
      if (udp || process.platform !== 'win32') return bind(0);
      // Windows can hand out a whole consecutive range excluded for UDP.
      // Retry unrelated ephemeral numbers instead of walking that range.
      for (let attempt = 0; attempt < 16; attempt++) {
        try { await bind(randomInt(49152, 65536)); }
        catch (err) {
          if (err.code === 2301098 || err.code === 'EACCES') continue;
          throw err;
        }
        let available = false;
        try { available = await fixtureUdpAvailable(local.address().port); }
        finally {
          if (!available) {
            await this.close();
            local = undefined;
          }
        }
        if (available) return;
      }
      throw Error('Unable to allocate a shared loopback TCP/UDP test port');
    },
    async getLocalAddress() { return local.address(); },
    async close() {
      if (local) await new Promise(resolve => local.close(() => { closed++; resolve(); }));
    }
  };
}
const sdk = { constructTCPSocketInstance: () => localSocket(false), constructUDPSocketInstance: () => localSocket(true) };
const defaults = { DEFAULT_MIXED_PORT: 17892, DEFAULT_CONTROLLER_PORT: 19092 };
const storage = new Map();
Function('require', 'exports', 'AppStorage', code)(id => {
  if (id === '@kit.NetworkKit') return { socket: sdk };
  if (id === './ProxyConstants') return defaults;
  if (id === './ProxySettings') return { KEY_MIXED_PORT: 'mixed', KEY_CONTROLLER_PORT: 'control' };
  throw Error('Unexpected module ' + id);
}, api, { setOrCreate: (k, v) => storage.set(k, v) });
function prefs(initial) {
  return {
    writes: 0, fail: false, raw: '',
    getString(_key, fallback) { return this.raw || fallback; },
    getNumber(key) { return key === 'mixed' ? initial.mixedPort : initial.controllerPort; },
    async putStringDurable(key, value) {
      assert.equal(key, api.LISTENER_SETTINGS);
      if (this.fail) throw Error('disk');
      this.writes++;
      this.raw = value;
    }
  };
}
async function hold(udp, port = 0) {
  const h = localSocket(udp);
  await h.bind({ address: '127.0.0.1', family: 1, port });
  return { port: (await h.getLocalAddress()).port, close: () => h.close() };
}
async function freePair() {
  const m = await hold(false);
  try {
    const c = await hold(false);
    try { return { mixedPort: m.port, controllerPort: c.port }; }
    finally { await c.close(); }
  } finally { await m.close(); }
}
(async () => {
  const udpHeld = await hold(true);
  try { assert.equal(await fixtureUdpAvailable(udpHeld.port), false, 'occupied UDP is not a free fixture'); }
  finally { await udpHeld.close(); }
  const pair = await freePair();
  assert.deepEqual(await api.checkListenerPair(pair, true), pair);
  for (const rebind of [false, true]) {
    silentRebind = rebind;
    for (const [field, udp] of [['mixedPort', false], ['mixedPort', true], ['controllerPort', false]]) {
      const other = field === 'mixedPort' ? 'controllerPort' : 'mixedPort';
      const blocker = await hold(udp, pair[field]);
      try {
        const store = prefs(pair);
        const session = new api.ListenerSession();
        const first = session.prepare(store);
        assert.equal(session.prepare(store), first, 'startup and standby coalesce');
        const selected = await first;
        assert.ok(selected, 'expected a usable pair after a single conflict');
        assert.equal(selected[other], pair[other], 'free port stays fixed');
        assert.notEqual(selected[field], pair[field]);
        assert.equal(store.writes, 0);
        assert.equal(session.view().changed, true);
        const n = binds;
        assert.deepEqual(await session.forConfig(store, true), selected);
        assert.equal(binds, n, 'hot reload must not probe its own listeners');
        session.confirm(store, pair);
        assert.equal(store.writes, 0, 'stale controller cannot confirm');
        session.confirm(store, selected);
        await new Promise(resolve => setImmediate(resolve));
        assert.equal(store.writes, 1);
        assert.deepEqual(JSON.parse(store.raw).confirmed, selected);
        assert.deepEqual(await new api.ListenerSession().prepare(store), selected);
        await assert.rejects(api.checkListenerPair(pair, false), /已被占用/);
      } finally { await blocker.close(); }
    }
  }
  const saved = prefs(pair), session = new api.ListenerSession();
  assert.deepEqual(await session.prepare(saved), pair);
  session.confirm(saved, pair);
  assert.equal(saved.writes, 0, 'no conflict means no churn');
  const next = await freePair();
  saved.fail = true;
  await assert.rejects(session.stage(saved, next), /disk/);
  assert.equal(session.view().pending, undefined);
  saved.fail = false;
  await session.stage(saved, next);
  assert.deepEqual(session.view().pending, next);
  const raceStore = prefs(pair), raceSession = new api.ListenerSession();
  assert.deepEqual(await raceSession.prepare(raceStore), pair);
  const raceNext = await freePair();
  bindDelayMs = 20;
  const raceFirst = raceSession.stage(raceStore, raceNext);
  const raceSecond = raceSession.stage(raceStore, raceNext);
  const raceResults = await Promise.allSettled([raceFirst, raceSecond]);
  bindDelayMs = 0;
  assert.equal(raceResults.filter(result => result.status === 'fulfilled').length, 1,
    'only one concurrent stage call reaches port probing');
  const rejected = raceResults.find(result => result.status === 'rejected');
  assert.ok(rejected && /正在保存端口/.test(rejected.reason.message),
    'the second concurrent save reports the staging lock');
  assert.deepEqual(await session.prepare(saved), pair, 'running controller remains pinned');
  const boot = new api.ListenerSession();
  assert.deepEqual(await boot.forConfig(saved, false), next);
  assert.deepEqual(JSON.parse(saved.raw), { confirmed: pair }, 'unconfirmed start rolls back on next launch');
  boot.confirm(saved, next);
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(JSON.parse(saved.raw), { confirmed: next });
  const retry = new api.ListenerSession();
  permission = false;
  assert.equal(await retry.prepare(saved), null, 'no silent switch on a permission error');
  assert.equal(retry.view().verified, false);
  permission = true;
  assert.deepEqual(await retry.prepare(saved), next);
  for (const x of [0, -1, 1.1, 65536, Infinity, NaN, next.controllerPort]) {
    await assert.rejects(api.checkListenerPair({ ...next, mixedPort: x }, false));
  }
  assert.equal(opened, closed, 'every successful temporary bind is released');
  const manager = read('ProxyManager');
  assert.match(manager, /wireDependencies\([\s\S]*proxyListeners\.prepare\(prefs\)/);
  assert.match(manager, /await proxyListeners\.forConfig\(this\.listenerPrefs, candidate\)/);
  assert.equal((manager.match(/mixedPort: ports\.mixedPort,\s*controllerPort: ports\.controllerPort/g) || []).length, 2);
  assert.equal((manager.match(/proxyListeners\.confirm\(this\.listenerPrefs,/g) || []).length, 2);
  console.log('PASS loopback TCP/UDP conflicts, silent reassignment, durable rollback, no port churn, released=' + closed);
})().catch(err => { console.error(err); process.exitCode = 1; });
