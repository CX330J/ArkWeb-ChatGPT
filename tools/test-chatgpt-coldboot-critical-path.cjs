'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const source = fs.readFileSync(path.join(root, 'entry/src/main/ets/app/AppCoordinator.ets'), 'utf8')
  .replace(/\r/g, '');

function methodBody(name) {
  const start = source.indexOf('  private async ' + name + '(');
  assert.notEqual(start, -1, 'method exists: ' + name);
  const next = source.indexOf('\n  private ', start + 1);
  assert.notEqual(next, -1, 'method boundary exists after: ' + name);
  return source.slice(start, next);
}

const runInit = methodBody('runInit');
const runtimeBranch = methodBody('initRuntimeBranch');
const earlyProxyStart = methodBody('startProxyEarlyIfReady');

assert.match(runInit, /this\.readInstalledVersionNameAsync\(\)\s*\.then\(/,
  'installed version metadata is refreshed asynchronously');
assert.doesNotMatch(runInit, /await\s+this\.readInstalledVersionNameAsync\(/,
  'installed version metadata is not awaited by startup');
const branches = runInit.match(/const branches: Array<Promise<void>> = \[([\s\S]*?)\n      \];/);
assert.ok(branches, 'cold-start branches remain explicit');
assert.match(branches[1], /this\.initProfileBranch\(/,
  'active-profile restore remains part of the cold-start barrier');
assert.doesNotMatch(branches[1], /installedVersionReady|readInstalledVersionNameAsync/,
  'version metadata does not join the cold-start barrier');

assert.doesNotMatch(runInit, /loadFilterConfig\(|cloneFilterConfig\(/,
  'runInit reuses the runtime branch filter snapshot');
assert.match(runtimeBranch, /await this\.startProxyEarlyIfReady\(settings\)/,
  'runtime branch prepares the filter snapshot before resolving');
assert.equal((earlyProxyStart.match(/this\.loadFilterConfig\(\)/g) || []).length, 1,
  'startup filter config is decoded once');
assert.equal((earlyProxyStart.match(/this\.cloneFilterConfig\(this\.filterConfig\)/g) || []).length, 1,
  'startup filter draft is cloned once');

console.log('PASS ChatGPT cold-start critical-path metadata and filter deduplication');
