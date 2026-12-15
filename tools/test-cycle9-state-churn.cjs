/* Cycle 9 regression checks for extracted hot-path helpers and state guards. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (module, filename) => {
  const result = ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS },
    reportDiagnostics: true
  });
  assert.equal(result.diagnostics.length, 0,
    'helper transpilation diagnostics: ' + filename);
  module._compile(result.outputText, filename);
};

const root = path.join(__dirname, '../entry/src/main/ets');
const index = fs.readFileSync(path.join(root, 'pages/Index.ets'), 'utf8');
const navigation = require(path.join(root, 'component/WebNavigationHelpers.ets'));
const contextMenu = require(path.join(root, 'component/WebContextMenuState.ets'));

assert.equal(navigation.isHttpOrHttpsUrl('https://chatgpt.com/'), true);
assert.equal(navigation.isHttpOrHttpsUrl('resource://rawfile/fp_selftest.html'), false);
assert.equal(navigation.canonicalHandoffUrl('https://chatgpt.com'), 'https://chatgpt.com/');
assert.equal(navigation.canonicalHandoffUrl('https://chatgpt.com/c/1'), 'https://chatgpt.com/c/1');
assert.equal(navigation.canonicalHandoffUrl('resource://rawfile/page.html'), 'resource://rawfile/page.html');
assert.equal(navigation.mayBeExternalScheme('mailto:user@example.com'), true);
assert.equal(navigation.mayBeExternalScheme('https://chatgpt.com'), true);
assert.equal(navigation.mayBeExternalScheme('resource://rawfile/page.html'), false);

const editable = contextMenu.classifyWebContextMenu(true, 0, '', '');
assert.equal(editable.type, contextMenu.WebContextMenuType.EDITABLE);
assert.equal(editable.height, 200);
const image = contextMenu.classifyWebContextMenu(false, 1, '', '');
assert.equal(image.type, contextMenu.WebContextMenuType.IMAGE);
assert.equal(image.height, 100);
const selection = contextMenu.classifyWebContextMenu(false, 0, 'selected', '');
assert.equal(selection.type, contextMenu.WebContextMenuType.SELECTION);
assert.equal(selection.height, 50);
const link = contextMenu.classifyWebContextMenu(false, 0, '', 'https://example.com');
assert.equal(link.type, contextMenu.WebContextMenuType.LINK);
assert.equal(link.height, 100);
assert.equal(contextMenu.classifyWebContextMenu(false, 0, '', ''), null,
  'blank long-press remains delegated to the system menu');

assert.equal(/\.bypassVsyncCondition\s*\(/.test(index), false);
assert.match(index, /const changed: boolean = previous\.currentUrl/,
  'load-state projection compares fields before assigning @State');
assert.match(index, /if \(changed\) \{\s*this\.webLoadState = state;/s,
  'load-state projection skips duplicate assignments');
assert.match(index, /if \(!this\.firstPaintSeen\) \{\s*this\.firstPaintSeen = true;/s,
  'first-paint callbacks guard duplicate writes');
assert.match(index, /if \(this\.dispatchFailed\) \{\s*this\.dispatchFailed = false;/s,
  'dispatch failure reset is equality guarded');
assert.match(index, /private menuState: WebContextMenuState = new WebContextMenuState\(\);/,
  'context-menu payload is a plain field rather than ArkUI state');
assert.match(index, /const classification = classifyWebContextMenu\(/,
  'context-menu classification is delegated to the extracted helper');
assert.match(index, /from '\.\.\/component\/WebNavigationHelpers'/,
  'navigation helpers remain extracted out of Index.ets');
assert.match(index, /from '\.\.\/component\/WebContextMenuState'/,
  'context-menu state remains extracted out of Index.ets');
console.log('PASS Cycle 9 helper extraction, context-menu classification and state-churn guards');
