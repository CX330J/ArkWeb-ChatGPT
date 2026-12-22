'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const file = path.resolve(__dirname,
  '../entry/src/main/ets/ui/proxy/ProxyTabView.ets');
const source = fs.readFileSync(file, 'utf8').replace(/\r/g, '');
const componentStart = source.indexOf('@Component\nexport struct ProxyTabView');
assert.ok(componentStart >= 0, 'ProxyTabView component found');
const component = source.slice(componentStart);

function test(name, check) {
  check();
  console.log('PASS ' + name);
}

test('node list uses ObjectLink instead of Prop deep-copy semantics', () => {
  assert.match(component, /@ObjectLink nodes: Array<ProxyNode>;/,
    'nodes is a non-initialized ObjectLink');
  assert.doesNotMatch(component, /@Prop nodes: Array<ProxyNode>/,
    'nodes is not a Prop');
});

test('node list has no local array copy or projection', () => {
  assert.doesNotMatch(component,
    /this\.nodes\s*(?:\.slice\(|\.map\(|\.filter\(|\.concat\(|\.toSorted\(|\.toReversed\()/,
    'ProxyTabView does not clone or project this.nodes');
  assert.doesNotMatch(component, /\[\s*\.\.\.this\.nodes\s*\]/,
    'ProxyTabView does not spread this.nodes into a new array');
  assert.match(component, /NodeExplorerView\(\{\s*nodes: this\.nodes,/s,
    'NodeExplorerView receives the same node-list reference');
});

test('empty-state behavior still reads the linked list directly', () => {
  assert.match(component, /if \(this\.nodes\.length === 0\) \{ this\.onManageSubscriptions\(\); \}/,
    'empty node list still opens subscription management');
  assert.match(component, /const hasSource: boolean = this\.batchTesting \|\| \(this\.nodes\?\.length \?\? 0\) > 0/,
    'hero source detection still uses the linked node list');
});
