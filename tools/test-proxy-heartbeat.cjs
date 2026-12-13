// Exercise the real manager's timer ownership. No device/network calls.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const text = fs.readFileSync(harnessFile, 'utf8');
const boundary = text.indexOf('(async () => {');
assert.ok(boundary > 0);
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = Module._nodeModulePaths(__dirname);
harness._compile(text.slice(0, boundary) +
  '\nmodule.exports = { ProxyManagerImpl, timers };', harnessFile);
const { ProxyManagerImpl, timers } = harness.exports;
const log = { info() {}, debug() {}, warn() {}, error() {} };
const originalNow = Date.now;
let now = 1000000, passed = 0;
Date.now = () => now;

function fixture(foreground = true, failRounds = 0) {
  timers.clear();
  const manager = new ProxyManagerImpl(log);
  manager.appForeground = foreground;
  manager.autoProbeIntervalSec = 60;
  manager.persistValidatedPool = () => {};
  manager.stickyHealth.getActiveFailRounds = () => failRounds;
  manager.stickyHealth.isNetworkOffline = () => false;
  manager.startStickyHeartbeat();
  return manager;
}
function test(name, body) {
  body();
  passed++;
  console.log('PASS ' + name);
}
try {
  test('backgrounding preserves an already scheduled earlier health check', () => {
    const m = fixture();
    const original = m.stickyTimerId;
    now += 20000;
    m.setAppForeground(false);
    assert.equal(m.stickyTimerId, original,
      'Switching apps must not restart the pending health-check countdown');
    assert.equal(timers.get(original).delay, 60000);
  });
  test('foregrounding may bring a late background deadline forward', () => {
    const m = fixture(false);
    const original = m.stickyTimerId;
    const originalDeadline = m.stickyHeartbeatDueAt;
    now += 10000;
    m.setAppForeground(true);
    assert.notEqual(m.stickyTimerId, original);
    assert.equal(timers.has(original), false);
    assert.equal(m.stickyHeartbeatDueAt, now + 60000);
    assert.ok(m.stickyHeartbeatDueAt < originalDeadline);
  });
  test('repeated app switches never push the first deadline into the future', () => {
    const m = fixture();
    const original = m.stickyTimerId;
    const deadline = m.stickyHeartbeatDueAt;
    for (let i = 0; i < 10; i++) {
      now += 4500;
      m.setAppForeground(!m.appForeground);
      assert.equal(m.stickyHeartbeatDueAt, deadline);
      assert.equal(m.stickyTimerId, original);
    }
  });
  test('near-due check is not repeatedly delayed by the minimum timer clamp', () => {
    const m = fixture();
    const original = m.stickyTimerId;
    now = m.stickyHeartbeatDueAt - 200;
    m.setAppForeground(false);
    m.setAppForeground(true);
    assert.equal(m.stickyTimerId, original);
  });
  test('switching apps preserves proactive maintenance progress', () => {
    const m = fixture();
    m.stickyTickCount = 7;
    m.setAppForeground(false);
    m.setAppForeground(true);
    assert.equal(m.stickyTickCount, 7);
  });
  test('in-flight check owns rearming; foreground changes add no competing timer', () => {
    const m = fixture();
    timers.delete(m.stickyTimerId);
    m.stickyTimerId = -1;
    m.stickyHeartbeatDueAt = 0;
    m.stickyTickRunning = true;
    m.setAppForeground(false);
    m.setAppForeground(true);
    assert.equal(timers.size, 0);
    assert.equal(m.stickyTimerId, -1);
  });
  test('failure burst deadline is preserved when returning to the foreground', () => {
    const m = fixture(false, 1);
    m.rescheduleStickyHeartbeat();
    const original = m.stickyTimerId;
    const deadline = m.stickyHeartbeatDueAt;
    now += 2000;
    m.setAppForeground(true);
    assert.equal(m.stickyTimerId, original);
    assert.equal(m.stickyHeartbeatDueAt, deadline);
  });
  test('stopping heartbeat clears both its timer and its deadline', () => {
    const m = fixture();
    m.stopStickyHeartbeat();
    assert.equal(m.stickyTimerId, -1);
    assert.equal(m.stickyHeartbeatDueAt, 0);
    assert.equal(timers.size, 0);
    m.setAppForeground(false);
    assert.equal(timers.size, 0);
  });
  console.log('RESULT passed=' + passed);
} finally {
  Date.now = originalNow;
}
