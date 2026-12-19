const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const read = (relativePath) => fs.readFileSync(path.join(root, relativePath), 'utf8');

const selfTestHtml = read('entry/src/main/resources/rawfile/fp_selftest.html');
assert.match(selfTestHtml, /\.card\s*\{[^}]*overflow-wrap:\s*anywhere;/s,
  'P3-1: self-test cards should wrap long values without breaking every word');
assert.doesNotMatch(selfTestHtml, /word-break:\s*break-all/,
  'P3-1: break-all must not return');
assert.match(selfTestHtml, /\.row\s*\{[^}]*min-width:\s*0;/s,
  'P3-1: flex rows must be allowed to shrink');
assert.match(selfTestHtml, /\.v\s*\{[^}]*min-width:\s*0;[^}]*overflow-wrap:\s*anywhere;[^}]*word-break:\s*normal;/s,
  'P3-1: values should shrink and wrap while preserving normal word breaking');

const backupPanel = read('entry/src/main/ets/ui/hub/CapsuleBackupPanel.ets');
assert.match(backupPanel,
  /const prefix: string = service \+ ' · ';\s*if \(account\.name\.startsWith\(prefix\)\) \{ return account\.name; \}\s*return prefix \+ account\.name;/,
  'P3-2: account labels should not prepend a service prefix that is already present');

const index = read('entry/src/main/ets/pages/Index.ets');
const topBarAt = index.indexOf('this.selfTestTopBar()', index.indexOf('build()'));
const webAt = index.indexOf("Web({ src: '', controller: this.controller", topBarAt);
const columnOpenAt = index.indexOf('Column() {', index.indexOf('build()'));
assert.ok(columnOpenAt > 0 && webAt > columnOpenAt,
  'P3-3: expected the primary Web inside the build Column');
assert.doesNotMatch(index.slice(columnOpenAt, webAt), /网络暂停 · 重试/,
  'P3-3: retry pill must not participate in Column layout before Web');
const retryBlockAt = index.indexOf("Button('网络暂停 · 重试')", webAt);
const retryBlockEnd = index.indexOf('\n      }', retryBlockAt);
const retryBlock = index.slice(index.lastIndexOf('if (', retryBlockAt), retryBlockEnd);
assert.ok(retryBlockAt > webAt && retryBlockEnd > retryBlockAt,
  'P3-3: retry pill must be an overlay after Web');
assert.match(retryBlock, /!this\.ui\.proxyGateReady && !this\.benchMode && this\.retainedNetworkDocument &&\s*!this\.hubVisible && this\.ui\.proxyGateError\.length > 0/,
  'P3-3: overlay retry pill must only appear when manual retry is needed');
assert.match(retryBlock, /FlexAlign\.End[\s\S]*HorizontalAlign\.Center[\s\S]*padding\(\{ bottom: 24 \}\)[\s\S]*hitTestBehavior\(HitTestMode\.Transparent\)/,
  'P3-3: retry pill must float at bottom-center with transparent hit-testing');
assert.match(retryBlock, /\.accessibilityText\(this\.ui\.proxyGateError \+ '，点击重试'\)[\s\S]*\.onClick\(\(\): void => \{ this\.coordinator\.retryProxyGate\(\); \}\)/,
  'P3-3: retry pill must preserve accessible error text and retry action');
assert.match(index,
  /if \(this\.ui\.initialized && !this\.hubVisible && !this\.selfTestBarVisible\(\)\)\s*\{\s*EdgeControlPill\(/,
  'P3-3: EdgeControlPill must be hidden on the self-test page');
assert.match(index,
  /if \(!this\.ui\.proxyGateReady && !this\.benchMode\)\s*\{\s*if \(!this\.hubVisible && this\.ui\.proxyGateError\.length > 0 && !this\.retainedNetworkDocument\)/,
  'P3-3: full-screen gate error branch should remain in the Stack for non-retained documents');

console.log('PASS: emulator P3-1/P3-2/P3-3 UI regression assertions');
