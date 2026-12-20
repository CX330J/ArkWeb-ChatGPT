'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const fixture = new Module(file, module);
fixture.filename = file;
fixture.paths = module.paths;
fixture._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { NetworkWatcher, environment, callbacks, timers };', file);
const { NetworkWatcher: watcher, environment: net, callbacks, timers } = fixture.exports;
let now = 1000;
Date.now = () => now;
function tick() {
  const job = [...timers.entries()][0];
  assert.ok(job, 'confirmation step is armed');
  timers.delete(job[0]);
  now += job[1].delay;
  job[1].callback();
}
function begin(ssid) {
  watcher.stop();
  timers.clear();
  Object.assign(net, { netId: 1, bearer: 1, ssid: 'old' });
  const published = [];
  watcher.start(env => published.push(env));
  net.netId = 2;
  net.ssid = ssid;
  callbacks.netAvailable({ netId: 2 });
  return published;
}

try {
  {
    const published = begin('old');
    assert.equal([...timers.values()][0].delay, 80);
    net.ssid = 'new';
    tick();
    assert.deepEqual(published, [], 'one changed read is not enough');
    assert.equal([...timers.values()][0].delay, 80);
    tick();
    assert.equal(published.at(-1).ssid, 'new', 'two matching reads confirm early');
  }
  {
    const published = begin('old');
    tick();
    net.ssid = '<unknown ssid>';
    for (let i = 0; i < 4; i++) tick();
    assert.equal(published.at(-1).ssid, '<unknown ssid>', 'a stale read followed by unresolved identity settles UNKNOWN');
  }
  {
    const published = begin('old');
    for (let i = 0; i < 4; i++) tick();
    net.ssid = 'new';
    tick();
    assert.equal(published.at(-1).networkKey, 'unknown', 'a new SSID first seen at 500 ms stays UNKNOWN after one read');
    assert.equal(published.some(env => env.ssid === 'new'), false, 'a single final-step read cannot approve a new SSID');
  }
  {
    const published = begin('<unknown ssid>');
    for (let i = 0; i < 5; i++) tick();
    assert.equal(published.at(-1).networkKey, 'wifi:<unknown>', 'unresolved Wi-Fi never becomes direct');
  }
  {
    begin('old');
    watcher.stop();
    assert.equal(timers.size, 0, 'stop clears the active stepped timer');
  }
  console.log('PASS stepped Wi-Fi early confirmation, stale/unknown hold, and stop teardown');
} finally {
  watcher.stop();
  timers.clear();
}
