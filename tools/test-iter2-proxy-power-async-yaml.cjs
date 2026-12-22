'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const source = fs.readFileSync(path.resolve(__dirname, '../entry/src/main/ets/proxy/core/ProxyManager.ets'), 'utf8');
function body(signature, nextSignature) {
  const start = source.indexOf(signature);
  assert.ok(start >= 0, 'missing method: ' + signature);
  const end = source.indexOf(nextSignature, start + signature.length);
  assert.ok(end > start, 'missing method boundary: ' + nextSignature);
  return source.slice(start, end);
}
const foreground = body('  setAppForeground(foreground: boolean): void {', '  private async stickyTick(): Promise<void> ');
const warmup = body('  private armPostBootSilentWarmup(', '  /** Cancel a pending staggered warm-up');
const silentScreen = body('  private async maybeRunSilentPoolScreen(', '  private async silentScreenChainedPass(');
const patrol = body('  private async patrolLatency(', '  private logUpgradeRejection(');
const maintenance = body('  private async maintainValidatedPool(', '  private persistStickyState(');
const yamlWriter = body('  private async writeYamlAtomically(', '  /** Candidate was consumed by hot reload');

assert.match(foreground, /clearPostBootSilentWarmup\(\)/);
// P0: returning to foreground resumes bounded replenishment only; the silent
// full-pool warm-up is no longer scheduled automatically.
assert.match(foreground, /schedulePostBootPoolReplenish\(this\.lifecycleGeneration\)/);
assert.doesNotMatch(foreground, /schedulePostBootSilentWarmup\(/);
assert.doesNotMatch(foreground, /armPostBootSilentWarmup\([^;]*15000/);
assert.match(warmup, /if \(!this\.appForeground\) \{ return; \}/);
assert.match(silentScreen, /if \(!manual && !this\.appForeground\) \{ return 0; \}/);
assert.match(patrol, /if \(!this\.appForeground \|\|/);
assert.match(maintenance, /if \(!this\.appForeground \|\| this\.manualProbePasses/);
const stickyTick = body('  private async stickyTick(): Promise<void> {', '  private async patrolLatency(');
assert.match(stickyTick, /tickActiveHealth\(probeFn, switchFn, probeFn\)/);
assert.match(stickyTick, /!proactiveSwitched && this\.appForeground\) \{\s*await this\.maybeRunSilentPoolScreen/);

assert.match(yamlWriter, /this\.yamlWriteTail\.then\(async/);
assert.match(yamlWriter, /previous === yaml/);
assert.match(yamlWriter, /await fileIo\.open\(/);
assert.match(yamlWriter, /await fileIo\.write\(/);
assert.match(yamlWriter, /await fileIo\.close\(/);
assert.match(yamlWriter, /await fileIo\.rename\(/);
assert.doesNotMatch(source, /fileIo\.(?:open|write|close|rename)Sync\(/);
assert.match(source, /await this\.writeYamlAtomically\(tmpPath, configPath, yaml, false\)/);
assert.match(source, /await this\.writeYamlAtomically\(candidate \+ '\.tmp', candidate, cfg\.candidateYaml, true\)/);
console.log('Iter-2 proxy power and async YAML invariants: all checks passed.');
