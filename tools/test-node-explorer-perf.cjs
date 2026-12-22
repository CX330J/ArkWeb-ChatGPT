'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript');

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
  assert.match(source, /ForEach\(this\.visibleRowsState,[\s\S]*?\}, \(model: NodeExplorerRowModel\) => model\.nodeName\)/,
    'ForEach retains stable primary model.nodeName keys');
  assert.match(source, /ForEach\(this\.visibleTimedOutRowsState,[\s\S]*?\}, \(model: NodeExplorerRowModel\) => 't_' \+ model\.nodeName\)/,
    'ForEach retains stable timed-out model.nodeName keys');
});

test('@Observed row fields are assigned only after equality checks', () => {
  const update = body('private updateRowModel(', 'private updateRowModels(');
  const fields = ['nodeName', 'sourceName', 'delayMs', 'pinging', 'flagPrefix', 'badgeText',
    'badgePill', 'displayName', 'subTag', 'delayText', 'active', 'purity',
    'showPoolBadges', 'eligible'];
  for (const field of fields) {
    assert.match(update, new RegExp('if \\(model\\.' + field + ' !== [^\\n]+\\) \\{ model\\.' + field + ' ='));
  }
});

test('vertical scroll defers structural work and drains once on idle', () => {
  assert.match(source, /@Prop @Watch\('onScrollActiveChanged'\) scrollActive: boolean = false;/);
  assert.match(source, /private pendingStructuralRebuild: boolean = false;/);
  assert.match(source, /private onScrollActiveChanged\(\): void \{[\s\S]*?this\.scheduleRebuild\(false\);/);
  const rebuild = body('private rebuildDataSource(', 'private rebuildFilterKey(');
  assert.match(rebuild, /if \(this\.scrollActive && !resetWindow\) \{[\s\S]*?patchVisibleRowModelsFromLatest\(\);[\s\S]*?return;/);
  assert.match(source, /private patchVisibleRowModelsFromLatest\(\): void/);
});

test('first-open rebuild is deferred and probe progress patches mounted rows only', () => {
  const appear = body('aboutToAppear(): void {', 'aboutToDisappear(): void {');
  assert.match(appear, /this\.scheduleRebuild\(true\)/);
  assert.doesNotMatch(appear, /this\.rebuildDataSource\(/);
  const schedule = body('private scheduleRebuild(', 'private rebuildDataSource(');
  assert.match(schedule, /setTimeout\(/);
  assert.match(schedule, /NODE_REBUILD_DEBOUNCE_MS/);
  assert.match(schedule, /epoch !== this\.lifecycleEpoch/);
  const rebuild = body('private rebuildDataSource(', 'private rebuildFilterKey(');
  const probeFastPath = rebuild.slice(0, rebuild.indexOf('// Host echo lands first'));
  assert.match(probeFastPath, /this\.batchTesting \|\| this\.pingingNodeName\.length > 0/);
  assert.match(probeFastPath, /this\.patchVisibleRowModelsFromLatest\(\)/);
  assert.doesNotMatch(probeFastPath, /filterAndSortNodes\(/);
  assert.match(source, /@Prop @Watch\('scheduleDataRebuild'\) batchTesting: boolean = false/);
  assert.match(source, /\.scrollBar\(BarState\.Off\)/);
});

test('latency/status updates patch mounted models without replacing the ForEach arrays', () => {
  const publish = body('private publishVisibleWindows(', 'private patchRowModelsInPlace(');
  assert.match(publish, /windowModelKeys\('', nextPrimaryIdentities\)/);
  assert.match(publish, /patchRowModelsInPlace\(this\.visibleRowsState, nextPrimary, nextPrimaryIdentities\)/);
  assert.match(publish, /patchRowModelsInPlace\(this\.visibleTimedOutRowsState, nextTimedOut, nextTimedOutIdentities\)/);
  assert.match(source, /private updateRowModel\(model: NodeExplorerRowModel, node: ProxyNode, key: string\): void/);
  assert.match(source, /this\.visibleRowsState = this\.updateRowModels\(nextPrimary, nextPrimaryIdentities\)/,
    'structural changes still replace the bounded state window');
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

test('row publication keys invalidate stale region and subtitle metadata', () => {
  const modelFile = path.resolve(__dirname, '../entry/src/main/ets/ui/proxy/NodeListModel.ets');
  const modelSource = fs.readFileSync(modelFile, 'utf8').replace(/\r/g, '');
  const start = modelSource.indexOf('export function buildNodeRowSnapshotKey(');
  const end = modelSource.indexOf('\n}', start) + 2;
  assert.ok(start >= 0 && end > start, 'snapshot key helper found');
  const helper = modelSource.slice(start, end)
    .replace('export function buildNodeRowSnapshotKey(', 'function buildNodeRowSnapshotKey(');
  const rowKeys = body('private windowRowKeys(', 'private windowKeysEqual(')
    .replace('private windowRowKeys(rows: Array<ProxyNode>, prefix: string, identities: Array<string>): Array<string> {',
      'function windowRowKeys(rows, prefix, identities) {');
  const output = ts.transpileModule(helper + '\n' + rowKeys + '\nreturn windowRowKeys;', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  const windowRowKeys = Function(output)();
  const view = {
    pingingNodeName: '',
    isRowActive: () => false,
    purityFor: () => -1,
    poolMarkFor: () => '-'
  };
  const baseNode = {
    name: 'Synthetic JP', airport: 'synthetic', server: '203.0.113.1', port: 443,
    delayMs: 100, alive: true, regionCode: 'JP', regionLabel: 'Japan', regionTier: 1,
    type: 'trojan', multiplier: 1, ispTag: 'ISP-A', isNativeTag: false
  };
  const changedNode = { ...baseNode, regionCode: 'US', type: 'vless',
    multiplier: 2, ispTag: 'ISP-B', isNativeTag: true };
  const base = windowRowKeys.call(view, [baseNode], '', ['Synthetic JP']);
  const changed = windowRowKeys.call(view, [changedNode], '', ['Synthetic JP']);
  assert.notDeepEqual(changed, base,
    'same identity/latency must produce a new publication key after metadata changes');
  const keys = body('private windowRowKeys(', 'private windowKeysEqual(');
  for (const field of ['node.regionCode', 'node.type', 'node.multiplier',
    'node.ispTag', 'node.isNativeTag']) {
    assert.match(keys, new RegExp(field.replace('.', '\\.')),
      'windowRowKeys forwards ' + field);
  }
  const fingerprint = body('function nodeDelayAliveFingerprint(', '\n/** Fingerprint of purity');
  for (const field of ['node.regionCode', 'node.regionLabel', 'node.regionTier',
    'node.multiplier', 'node.ispTag', 'node.isNativeTag']) {
    assert.match(fingerprint, new RegExp(field.replace('.', '\\.')),
      'same-reference rebuild fingerprint covers ' + field);
  }
  const fingerprintStart = source.indexOf('function mixHash32(');
  const fingerprintEnd = source.indexOf('/** Fingerprint of purity entries', fingerprintStart);
  const fingerprintSource = source.slice(fingerprintStart, fingerprintEnd);
  const fingerprintOutput = ts.transpileModule(fingerprintSource +
    '\nreturn nodeDelayAliveFingerprint;', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  const nodeFingerprint = Function(fingerprintOutput)();
  assert.notEqual(nodeFingerprint([baseNode]), nodeFingerprint([changedNode]),
    'same-reference metadata updates must trigger the node rebuild');
  const equal = body('private nodeArraysEqual(', 'private publishVisibleWindows(');
  for (const field of ['regionCode', 'regionLabel', 'regionTier',
    'multiplier', 'ispTag', 'isNativeTag']) {
    assert.match(equal, new RegExp('left\\.' + field + ' !== right\\.' + field),
      'timeout rows compare ' + field + ' before retaining old node objects');
  }
  const equalityMethod = equal.replace(
    'private nodeArraysEqual(a: Array<ProxyNode>, b: Array<ProxyNode>): boolean {',
    'function nodeArraysEqual(a, b) {');
  const equalityOutput = ts.transpileModule(equalityMethod + '\nreturn nodeArraysEqual;', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  const nodeArraysEqual = Function(equalityOutput)();
  assert.equal(nodeArraysEqual([baseNode], [changedNode]), false,
    'timeout rows must replace stale same-name objects after metadata updates');
});

test('state-backed windows publish stable row identities without nested list churn', () => {
  const publish = body('private publishVisibleWindows(', 'private updateRowModels(');
  assert.match(publish, /this\.visibleRowsState = this\.updateRowModels\(nextPrimary, nextPrimaryIdentities\)/);
  assert.match(publish, /this\.visibleTimedOutRowsState = this\.updateRowModels\(nextTimedOut, nextTimedOutIdentities\)/);
  assert.doesNotMatch(source, /List\(\{ scroller: this\.(primary|timeout)Scroller/);
  assert.doesNotMatch(source, /LazyForEach\(this\.(primary|timeout)Source/);
  assert.match(source, /ForEach\(this\.visibleRowsState,[\s\S]*?NodeExplorerLazyRow\(\{/);
  assert.match(source, /ForEach\(this\.visibleTimedOutRowsState,[\s\S]*?NodeExplorerLazyRow\(\{/);
});

test('the single region Scroll keeps its 120Hz boost and lifecycle release', () => {
  const scrollBoosts = source.match(/coalescedBoostFor\(FRAME_BOOST_SCROLL_MS,\s*FRAME_BOOST_SCROLL_COALESCE_MS\)/g) || [];
  assert.equal(scrollBoosts.length, 1, 'only the horizontal region Scroll attaches a boost callback');
  assert.match(source, /\.onScrollStop\(\(\) => this\.scrollBooster\.stop\(\)/);
  const disappear = body('aboutToDisappear(): void {', 'private releaseCaches(');
  assert.match(disappear, /this\.scrollBooster\.dispose\(\)/);
  assert.match(source, /private scrollBooster: DisplaySync120HzBooster = new DisplaySync120HzBooster\(\)/);
  assert.match(source, /@StorageProp\(APP_FOREGROUND_KEY\) @Watch\('onAppForegroundChanged'\)/);
  assert.match(source, /private onAppForegroundChanged\(\): void \{\s*if \(!shouldAllowScrollBoost\(this\.appForeground, 1\)\)\s*\{\s*this\.scrollBooster\.stop\(\);/s);
  assert.match(source, /Scroll\(\) \{[\s\S]*?\.scrollable\(ScrollDirection\.Horizontal\)\s*\.scrollBar\(BarState\.Off\)/,
    'the region filter Scroll hides its scrollbar explicitly');
  const hubSource = fs.readFileSync(path.resolve(__dirname,
    '../entry/src/main/ets/ui/hub/ControlHubSheet.ets'), 'utf8').replace(/\r/g, '');
  assert.match(hubSource, /Scroll\(\) \{[\s\S]*?\.constraintSize\(\{ maxHeight: 132 \}\)\s*\.scrollBar\(BarState\.Off\)/,
    'the ControlHub update notes Scroll hides its scrollbar explicitly');
});
