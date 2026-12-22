'use strict';

// Source-contract regressions for the ChatGPT P0 probe/controller fixes.
const assert = require('node:assert/strict');
const fs = require('node:fs');

const native = fs.readFileSync('tools/mihomo/cshared_main.go', 'utf8');
const start = native.slice(native.indexOf('func MihomoStart()'), native.indexOf('// MihomoStop'));
const stop = native.slice(native.indexOf('func MihomoStop()'), native.indexOf('// MihomoIsRunning'));
assert.match(start, /lifecycleMu\.Lock\(\)[\s\S]*?route\.ReCreateServer\(&route\.Config\{/,
  'start serializes lifecycle work and recreates the controller');
assert.doesNotMatch(start, /if !controllerStarted/,
  'every start must use the current YAML controller address and secret');
assert.match(stop, /route\.StopEmbedServer\(\)[\s\S]*?controllerStarted = false[\s\S]*?executor\.Shutdown\(\)/,
  'stop closes the embedded controller, clears its state and then shuts down the executor');
console.log('PASS P0 controller lifecycle: serialized stop/recreate across standby restarts');

const constants = fs.readFileSync('entry/src/main/ets/proxy/core/ProxyConstants.ets', 'utf8');
const manager = fs.readFileSync('entry/src/main/ets/proxy/core/ProxyManager.ets', 'utf8');
assert.match(constants, /MANUAL_PROBE_TIMEOUT_MS: number = 5000/);
assert.match(manager, /const roundBudget: number = MANUAL_PROBE_TIMEOUT_MS;/g);
assert.match(manager, /const primaryBudget: number = Math\.max\(1, Math\.floor\(roundBudget \* 0\.65\)\)/);
assert.match(manager, /const MANUAL_AUTO_SELECT_PROBE_TIMEOUT_MS: number = FAST_PROBE_TIMEOUT_MS/,
  'shortlist pre-screening remains separate from final manual latency measurements');
console.log('PASS manual batch/single probes use a 5 s shared budget while shortlist probes stay fast');
