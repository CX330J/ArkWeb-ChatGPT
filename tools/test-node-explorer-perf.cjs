'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const file = path.resolve(__dirname,
  '../entry/src/main/ets/ui/proxy/NodeExplorerView.ets');
const source = fs.readFileSync(file, 'utf8').replace(/\r/g, '');

function body(start, end) {
  const from = source.indexOf(start);
  const to = source.indexOf(end, from + start.length);
  assert.ok(from >= 0 && to > from, 'method bounds found: ' + start);
  return source.slice(from, to);
}

function test(name, check) {
  check();
  console.log('PASS ' + name);
}

test('row identity is computed once and shared with keys and model updates', () => {
  const publish = body('private publishVisibleWindows(', 'private updateRowModels(');
  assert.match(publish, /windowRowIdentities\(nextPrimary, false\)/);
  assert.match(publish, /windowRowKeys\(nextPrimary, '', nextPrimaryIdentities\)/);
  assert.match(publish, /updateRowModels\(nextPrimary, nextPrimaryIdentities\)/);
  assert.match(publish, /windowRowIdentities\(nextTimedOut, true\)/);
  assert.equal((source.match(/NodeExplorerRowModel\.identity\(/g) || []).length, 1,
    'identity has one call site in the shared identity pass');
  assert.match(source, /\(model: NodeExplorerRowModel\) => model\.nodeName/,
    'LazyForEach retains stable model.nodeName keys');
});

test('@Observed row fields are assigned only after equality checks', () => {
  const update = body('private updateRowModels(', 'private windowRowIdentities(');
  const fields = ['nodeName', 'sourceName', 'delayMs', 'pinging', 'flagPrefix', 'badgeText',
    'badgePill', 'displayName', 'subTag', 'delayText', 'active', 'purity',
    'showPoolBadges', 'eligible'];
  for (const field of fields) {
    assert.match(update, new RegExp('if \\(model\\.' + field + ' !== [^\\n]+\\) \\{ model\\.' + field + ' ='));
  }
});

test('same-reference rebuilds skip fingerprints unless the watched input changed', () => {
  const rebuild = body('private rebuildDataSource(', 'private rebuildFilterKey(');
  assert.match(rebuild, /if \(!sameNodesReference \|\| this\.nodesFingerprintDirty\)\s*\{\s*nodesFingerprint = nodeDelayAliveFingerprint\(this\.nodes\)/s);
  const purity = body('private refreshPurityLookup(', 'private animateGuarded(');
  assert.match(purity, /const sameReference: boolean = this\.purityEntriesSource === this\.purityEntries/);
  assert.match(purity, /if \(sameReference && !this\.purityFingerprintDirty\)\s*\{\s*return;/s);
  assert.match(purity, /purityEntriesFingerprint\(this\.purityEntries\)/);
  const chained = body('private refreshChainedEligibleSet(', 'private isChainedEligible(');
  assert.match(chained, /const sameReference: boolean = this\.chainedEligibleSource === this\.chainedEligibleNames/);
  assert.match(chained, /if \(sameReference && !this\.chainedFingerprintDirty\)\s*\{\s*return;/s);
  assert.match(chained, /namesFingerprint\(this\.chainedEligibleNames\)/);
  assert.match(source, /@Prop @Watch\('scheduleNodesRebuild'\) nodes:/);
  assert.match(source, /@Prop @Watch\('schedulePurityRebuild'\) purityEntries:/);
  assert.match(source, /@Prop @Watch\('scheduleChainedEligibleRebuild'\) chainedEligibleNames:/);
});

test('both inner Lists and region Scroll boost at 120Hz and lifecycle releases the pump', () => {
  const scrollAttachments = source.match(/\.onDidScroll\(\(\) => \{\s*if \(shouldAllowScrollBoost\(this\.appForeground, 1\)\) \{\s*this\.scrollBooster\.coalescedBoostFor\(FRAME_BOOST_SCROLL_MS,\s*FRAME_BOOST_SCROLL_COALESCE_MS\);\s*\}\s*\}\)\s*\.onScrollStop\(\(\) => this\.scrollBooster\.stop\(\)\)/gs) || [];
  assert.equal(scrollAttachments.length, 3,
    'primary List, timed-out List, and horizontal region Scroll each attach both callbacks');
  const disappear = body('aboutToDisappear(): void {', 'private releaseCaches(');
  assert.match(disappear, /this\.scrollBooster\.dispose\(\)/);
  assert.match(source, /private scrollBooster: DisplaySync120HzBooster = new DisplaySync120HzBooster\(\)/);
  assert.match(source, /@StorageProp\(APP_FOREGROUND_KEY\) @Watch\('onAppForegroundChanged'\)/);
  assert.match(source, /private onAppForegroundChanged\(\): void \{\s*if \(!shouldAllowScrollBoost\(this\.appForeground, 1\)\)\s*\{\s*this\.scrollBooster\.stop\(\);/s);
});
