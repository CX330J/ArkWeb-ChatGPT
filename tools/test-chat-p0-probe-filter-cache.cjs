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
