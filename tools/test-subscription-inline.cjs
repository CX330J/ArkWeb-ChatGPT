"use strict";
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const src = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/ui/proxy/SubscriptionSheet.ets'), 'utf8');
const card = src.slice(src.indexOf('  subscriptionCard(record:'), src.indexOf('  build() {'));
const identity = src.slice(src.indexOf('  cardIdentity(record:'), src.indexOf('  private identityNameColor('));
assert.doesNotMatch(card + identity, /Column\(/);
assert.match(card, /Row\(\{ space: 6 \}\) \{\s*this\.cardIdentity\(record\)\s*Row\(\{ space: 4 \}\) \{/);
assert.deepEqual([...card.matchAll(/this\.(\w+)\(record\)/g)].map(m => m[1]),
  ['cardIdentity', 'standardPill', 'chainPill', 'refreshAction', 'deleteAction']);
assert.match(identity, /Text\(record\.name\)[\s\S]*?\.maxLines\(1\)[\s\S]*?\.layoutWeight\(1\)\s*Text\(record\.nodeCount\.toString\(\)\)/);
assert.match(identity, /accessibilityText\(record\.name [\s\S]*节点/);
const actions = src.slice(src.indexOf('  refreshAction(record:'), src.indexOf('  cardIdentity(record:'));
assert.equal((actions.match(/\.layoutWeight\(1\)/g) || []).length, 5, 'four equal actions and the spinner');
for (const handler of ['activateStandard', 'onPoolToggle', 'beginRefresh', 'confirmDelete']) {
  assert.ok(actions.includes(`this.${handler}(record`), handler);
}
const [, percent, min, max] = card.match(/\.width\('([0-9]+)%'\)\s*\.constraintSize\(\{ minWidth: (\d+), maxWidth: (\d+) \}\)/);
for (const viewport of [320, 360, 390, 420, 700]) {
  const inner = viewport - 2 * (16 + 8 + 0.5 + 1) - 12;
  const actionBand = Math.max(+min, Math.min(+max, inner * Number(percent) / 100));
  const labelSpace = (actionBand - 3 * 4) / 4 - 2 * 8 - 1;
  assert.ok(labelSpace >= 2 * 11 * 1.2, 'two CJK glyphs at 1.2x');
  assert.ok(inner - actionBand - 6 >= 2 * 14 + 4 + 3 * 8, 'identity and three-digit count at ' + viewport);
}
console.log('PASS one subscription row, four actions, stable spinner and phone/tablet width budgets');

const fixture = fs.readFileSync(path.join(__dirname, '../entry/src/ohosTest/ets/pages/SheetBench.ets'), 'utf8');
assert.match(fixture, /SubscriptionSheet\(\{/);
assert.match(fixture, /systemToastOptions\(/);
assert.doesNotMatch(fixture, /AppCoordinator|CoreServices|PreferencesStore|WebCookieManager|https?:|@kit.NetworkKit/);
assert.doesNotMatch(fs.readFileSync(path.join(__dirname, '../entry/src/main/module.json5'), 'utf8'), /SheetBench/);
