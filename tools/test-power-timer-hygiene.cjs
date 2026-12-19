'use strict';

// Static seams for the power/stability pass. These checks stay device-free and
// catch regressions that would otherwise require a long foreground/background run.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const coordinator = fs.readFileSync(path.join(root, 'entry/src/main/ets/app/AppCoordinator.ets'), 'utf8');
const manager = fs.readFileSync(path.join(root, 'entry/src/main/ets/proxy/core/ProxyManager.ets'), 'utf8');
const watcher = fs.readFileSync(path.join(root, 'entry/src/main/ets/proxy/core/NetworkWatcher.ets'), 'utf8');

assert.match(coordinator, /shouldPollLiveTraffic\(this\.disposed, this\.isAppForeground\(\), this\.hubVisible/);
assert.match(coordinator, /this\.trafficRefreshTimerId = setTimeout/);
assert.match(coordinator, /this\.trafficRefreshGeneration\+\+/);
assert.match(coordinator, /generation !== this\.trafficRefreshGeneration/);
assert.doesNotMatch(coordinator, /trafficRefreshTimerId = setInterval/);

assert.match(manager, /private trafficRequest: Promise<ProxyTraffic> \| null/);
assert.match(manager, /if \(this\.trafficRequest !== null\)/);
assert.match(manager, /private stickyHeartbeatGeneration: number/);
assert.match(manager, /generation === this\.stickyHeartbeatGeneration/);
assert.match(manager, /if \(this\.pendingNetworkEvaluation !== null\)/);
assert.match(manager, /trimMemoryCaches\(\): void/);

assert.match(watcher, /pendingGeneration\+\+/);
assert.match(manager, /if \(!manual && !this\.appForeground\) \{ return 0; \}/);
assert.match(manager, /if \(!this\.appForeground \|\| this\.manualProbePasses > 0\) \{ return; \}/);
assert.match(watcher, /if \(NetworkWatcher\.debounceTimer !== 0\)/);

console.log('Power/timer hygiene: all invariants passed.');
