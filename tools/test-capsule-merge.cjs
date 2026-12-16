// Exercise the production codecs and conflict planner with synthetic data only.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const dir = path.resolve(__dirname, '../entry/src/main/ets/core/backup');
function load(name, imports) {
  const source = fs.readFileSync(path.join(dir, name + '.ets'), 'utf8');
  const js = ts.transpileModule(source, { compilerOptions: {
    module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021
  }}).outputText;
  const api = {};
  new Function('require', 'exports', js)(key => { assert.ok(Object.hasOwn(imports, key), key); return imports[key]; }, api);
  return api;
}
const codec = load('CapsuleBackupCodec', { '../constants/StorageKeys': {}, '../../proxy/core/ProxySettings': {} });
const { planCapsuleMerge } = load('CapsuleMergePolicy', { './CapsuleBackupCodec': codec });
function row(id, name = id, url = 'https://example.invalid/' + id, yaml = 'fixture-' + id) {
  return { record: { id, name, url, urlEncrypted: '', updatedAt: 1, nodeCount: 2,
    updateIntervalHours: 4, active: false, enabled: true }, yaml };
}
function snapshot(values = {}, subscriptions = [], active = '', gain) {
  const settings = codec.CAPSULE_FIELDS.map(f => ({ id: f.id, value: values[f.id] ?? null }));
  return { settings, subscriptions, activeSubscription: active, minGainMs: gain };
}
const value = (s, id) => s.settings.find(field => field.id === id).value;
const group = (group, node) => ({ group, node });
const rule = (id, pattern, action = 'enable_standard') =>
  ({ id, pattern, matchMode: 'exact', action, enabled: true, note: '' });
const rules = (...ssidRules) => JSON.stringify({ enabled: true, cellularAction: 'enable_standard', ssidRules });
const local = snapshot({ enabled: true, probeInterval: 60, mixedPort: 18001, controllerPort: 18002, lastNetwork: 'original',
  mode: 'standard', groupSelections: JSON.stringify([group('A', 'old'), group('B', 'keep')]),
  networkAutomation: rules(rule('r1', 'alpha'), rule('r2', 'beta')) },
  [row('source'), row('local')], 'local', 30);
const backup = snapshot({ enabled: false, probeInterval: 60, mixedPort: 19001, controllerPort: 19002, lastNetwork: 'untrusted',
  autoSelect: false, groupSelections: JSON.stringify([group('A', 'new'), group('C', 'add')]),
  networkAutomation: rules(rule('r3', ' ALPHA ', 'disable_proxy'), rule('r4', 'gamma')) },
  [row('renamed', 'changed', 'https://example.invalid/source'), row('added')], 'renamed', 80);
const before = JSON.stringify([local, backup]);
for (const useBackup of [false, true]) {
  const plan = planCapsuleMerge(local, backup, useBackup);
  const merged = plan.snapshot;
  assert.equal(plan.added, 1);
  assert.equal(plan.subscriptionsInConflict, 1);
  assert.equal(plan.settingsInConflict, 5);
  assert.equal(plan.changed, true);
  assert.deepEqual(merged.subscriptions.map(r => r.record.id), ['source', 'local', 'added']);
  assert.equal(merged.subscriptions[0].record.name, useBackup ? 'changed' : 'source');
  assert.equal(merged.activeSubscription, useBackup ? 'source' : 'local');
  assert.equal(merged.subscriptions.filter(s => s.record.active).length, 1);
  assert.equal(merged.subscriptions.find(s => s.record.active).record.id, merged.activeSubscription);
  assert.equal(value(merged, 'enabled'), !useBackup);
  assert.equal(value(merged, 'autoSelect'), false);
  assert.equal(value(merged, 'mode'), 'standard');
  assert.equal(value(merged, 'mixedPort'), 18001);
  assert.equal(value(merged, 'controllerPort'), 18002);
  assert.equal(value(merged, 'lastNetwork'), 'original');
  assert.equal(merged.minGainMs, useBackup ? 80 : 30);
  const selections = JSON.parse(value(merged, 'groupSelections'));
  assert.deepEqual(selections, [group('A', useBackup ? 'new' : 'old'), group('B', 'keep'), group('C', 'add')]);
  const wifi = JSON.parse(value(merged, 'networkAutomation')).ssidRules;
  assert.deepEqual(wifi.map(r => r.id), ['r1', 'r2', 'r4']);
  assert.equal(wifi[0].action, useBackup ? 'disable_proxy' : 'enable_standard');
  assert.equal(JSON.stringify([local, backup]), before);
  const again = planCapsuleMerge(merged, backup, useBackup);
  assert.equal(again.added, 0);
  assert.equal(again.changed, false, 'no duplicate or rewrite on repeat import');
  if (useBackup) assert.equal(again.subscriptionsInConflict + again.settingsInConflict, 0);
}
console.log('PASS either conflict choice imports unrelated settings, subscriptions, groups and Wi-Fi rules exactly once');
const empty = planCapsuleMerge(snapshot(), backup, false);
assert.equal(empty.settingsInConflict + empty.subscriptionsInConflict, 0);
assert.equal(empty.added, 2);
const defaults = planCapsuleMerge(snapshot({}, [], '', 30), backup, false);
assert.equal(defaults.snapshot.minGainMs, 80, 'an unstored default cannot suppress the imported threshold');
assert.equal(defaults.settingsInConflict, 0);
assert.throws(() => planCapsuleMerge(snapshot(), snapshot({ networkAutomation: '{' }), false));
assert.equal(empty.snapshot.activeSubscription, 'renamed');
assert.equal(value(empty.snapshot, 'mixedPort'), null);
assert.equal(value(empty.snapshot, 'controllerPort'), null);
assert.equal(value(empty.snapshot, 'lastNetwork'), null);
const unchanged = planCapsuleMerge(local, snapshot(), true);
assert.equal(unchanged.changed, false);
assert.equal(unchanged.snapshot.subscriptions.length, 2);
console.log('PASS empty imports cannot erase local data and source device ports and approvals never transfer');
const ambiguous = snapshot({}, [row('local', 'bad', 'https://example.invalid/source')]);
assert.throws(() => planCapsuleMerge(local, ambiguous, true));
const forged = row('forged'); forged.record.urlEncrypted = 'fixture-foreign';
assert.throws(() => planCapsuleMerge(local, snapshot({}, [forged]), true));
assert.throws(() => planCapsuleMerge(local, snapshot({}, [row('dup'), row('dup')]), false));
assert.throws(() => planCapsuleMerge(local, snapshot({}, [row('missing', 'missing', '', null)]), true));
assert.throws(() => planCapsuleMerge(local, snapshot({}, [], 'nonexistent'), true));
assert.throws(() => planCapsuleMerge(local, snapshot({ networkAutomation: '{' }), false));
assert.throws(() => planCapsuleMerge(local, snapshot({}, Array.from({ length: 1023 }, (_, i) => row('extra' + i))), false));
assert.equal(JSON.stringify([local, backup]), before);
console.log('PASS contradictory identities, foreign ciphertext, duplicate or oversized registries and invalid sources fail closed');
const stale = row('source', 'edited', 'https://example.invalid/source', null);
const renamed = planCapsuleMerge(local, snapshot({}, [stale]), true);
assert.equal(renamed.snapshot.subscriptions[0].yaml, 'fixture-source');
const replacement = row('source', 'new endpoint', 'https://example.invalid/replacement', null);
const changed = planCapsuleMerge(local, snapshot({}, [replacement]), true);
assert.equal(changed.snapshot.subscriptions[0].yaml, null);
assert.equal(changed.snapshot.activeSubscription, 'local');
console.log('PASS absent cached YAML is retained only for the same subscription endpoint');
