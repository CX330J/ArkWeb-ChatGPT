'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const source = fs.readFileSync(path.resolve(__dirname,
  '../entry/src/main/ets/proxy/core/ProxyManager.ets'), 'utf8');
function section(start, end) {
  const from = source.indexOf(start);
  assert.notEqual(from, -1, 'missing source marker: ' + start);
  const to = source.indexOf(end, from + start.length);
  assert.notEqual(to, -1, 'missing source marker: ' + end);
  return source.slice(from, to);
}

const replenish = section('async replenishDepletedChainedPool(',
  'private async inspectChainedPoolHealth(');
assert.match(replenish, /if \(!this\.hotReloadSupported\)\s*\{\s*return empty;/,
  'unsupported hot reload must stop background pool rebuilds before inspecting or building configs');
assert.ok(replenish.indexOf('if (!this.hotReloadSupported)') < replenish.indexOf('buildActiveConfig(false, true)'),
  'capability short circuit must precede config construction');
assert.match(replenish, /if \(!this\.hotReloadSupported\)\s*\{\s*return unchanged;/,
  'a newly rejected background reload must return without cooldown/status=0 spam');
assert.doesNotMatch(replenish, /recordAppliedPool\(|appliedPoolVersion\s*=/,
  'background replenish must not advance the applied pool version');

const reload = section('private async hotReloadConfig(', 'private async ');
assert.match(reload, /this\.lastHotReloadRejectReason = 'unsupported' \+\s*this\.lastApplyKernelStatusCode\.toString\(\);/,
  '405/501 must retain a stable non-empty capability reason');
assert.match(reload, /lastApplyKernelStatusCode === 405 \|\| this\.lastApplyKernelStatusCode === 501/,
  'both HTTP 405 and 501 must mark hot reload unsupported');
assert.match(reload, /if \(this\.lastHotReloadRejectReason\.length === 0\)/,
  'the unsupported capability diagnostic must be emitted once');
assert.match(reload, /if \(this\.hotReloadCapabilityGeneration !== generation\)[\s\S]*?this\.lastHotReloadRejectReason = '';/,
  'a new core lifecycle generation must reset stale capability state');
assert.match(reload, /const capability: ControlResult = await this\.control\([\s\S]*?codex-hot-reload-capability-probe[\s\S]*?if \(this\.lastApplyKernelStatusCode === 405 \|\| this\.lastApplyKernelStatusCode === 501\)[\s\S]*?return false;[\s\S]*?if \(this\.lastApplyKernelStatusCode !== 400\)/,
  'the non-mutating route probe must reject unsupported cores before handoff');
assert.ok(reload.indexOf('if (this.lastApplyKernelStatusCode !== 400)') < reload.indexOf('WebEgressGate.beginHandoff();'),
  'the route cut must occur only after the safe probe confirms PUT capability');
assert.match(reload, /if \(submitted && !committed[\s\S]*?let restored: boolean = reloadUnsupportedCode > 0;/,
  '405/501 rollback must prove the untouched route without another config reload');

const explicit = section('private async rebuildChainedConfigForPreferredNode(',
  'private async ');
assert.match(explicit, /if \(!reloaded\)[\s\S]*?return this\.restartLiveConfigForSelection\(/,
  'an explicit preferred-pool change must retain its verified restart fallback');

const startup = section('const proof: number = retainedIncumbent ? bestDelay :',
  'if (!current() || this.snapshot.activeNode !== expectedActive || proof <= 0)');
assert.match(startup,
  /Math\.max\(1, probeStartedAt \+ totalBudgetMs - Date\.now\(\)\), undefined,\s*initial \? undefined : probeStartedAt \+ totalBudgetMs -\s*\(bestName !== expectedActive \? 1000 : 0\),\s*initial \|\| bestName === expectedActive \? undefined : probeStartedAt \+ totalBudgetMs/,
  'automatic candidate writes are capped before the total deadline and preserve incumbent rollback time');
assert.match(source, /private routeDeadlineBudget\(deadlineAt: number \| undefined, requestedMs: number\): number/,
  'writeRoute must consume its absolute candidate/rollback deadline');

console.log('ChatGPT F-04/F-07 mitigation: 12 focused assertions passed.');
