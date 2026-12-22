'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = relative => fs.readFileSync(path.join(root, relative), 'utf8').replace(/\r/g, '');
const index = read('pages/Index.ets');
const hub = read('ui/hub/ControlHubSheet.ets');
const advanced = read('ui/advanced/AdvancedProxyTabView.ets');
const score = read('ui/advanced/AutoSelectScoreCard.ets');
const smartFilter = read('ui/advanced/SmartFilterPanel.ets');
const proxyTab = read('ui/proxy/ProxyTabView.ets');

function methodBody(source, start, end) {
  const from = source.indexOf(start);
  const to = source.indexOf(end, from + start.length);
  assert.ok(from >= 0 && to > from, 'method bounds found: ' + start);
  return source.slice(from, to);
}

const hubSizeMethod = methodBody(index, 'private hubSheetSize(): SheetSize | undefined {',
  '\n  private hubKeyboardInset(')
  .replace('private hubSheetSize(): SheetSize | undefined {', 'function hubSheetSize() {');
const hubSizeOutput = ts.transpileModule(hubSizeMethod + '\nreturn hubSheetSize;', {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
}).outputText;
const hubSheetSize = Function('SheetSize', hubSizeOutput)({ MEDIUM: 'medium', LARGE: 'large' });

for (const state of [
  { hubVisible: false, hubKeyboardHeight: 320, fpVisible: false, subVisible: false },
  { hubVisible: true, hubKeyboardHeight: 0, fpVisible: false, subVisible: false },
  { hubVisible: true, hubKeyboardHeight: 320, fpVisible: true, subVisible: false },
  { hubVisible: true, hubKeyboardHeight: 320, fpVisible: false, subVisible: true }
]) {
  assert.equal(hubSheetSize.call(state), undefined,
    'dismiss and non-keyboard sheet states leave detent selection uncontrolled');
}
const keyboardExpanded = hubSheetSize.call({
  hubVisible: true, hubKeyboardHeight: 320, fpVisible: false, subVisible: false,
});
assert.equal(keyboardExpanded, 'large', 'keyboard may still request the large detent');

const visibleChanged = methodBody(index, 'private onHubVisibleChanged(): void {',
  '\n  private nativeChromeCover(');
assert.match(visibleChanged, /this\.hubSheetDismissing = true/);
assert.doesNotMatch(index, /restingHubSize|rememberHubSize/,
  'sheet dismissal no longer feeds a stale resting detent back into bindSheet');
assert.match(index, /detentSelection: this\.hubSheetSize\(\)/);
assert.match(index, /onWillSpringBackWhenDismiss:\s*\(_action: SpringBackAction\): void => \{\}/,
  'hub dismissal owns the spring-back callback without restarting the detent animation');
const willDismiss = methodBody(index,
  'onWillDismiss: (action: DismissSheetAction): void => {', '\n            detents:');
assert.match(willDismiss, /action\.dismiss\(\)/);
assert.doesNotMatch(willDismiss, /this\.hubVisible\s*=\s*false/,
  'onWillDismiss leaves visibility to the native dismissal lifecycle');
assert.match(index, /scrollSizeMode: ScrollSizeMode\.CONTINUOUS/,
  'sheet content no longer follows a changing detent during content expansion');
assert.match(index, /this\.hubSheetDismissing = false;\s*this\.hubSheetPresented = true/);
assert.match(index, /this\.hubSheetDismissing = false;\s*this\.hubKeyboardHeight = 0/);

const activeBody = methodBody(hub, 'private activeTabBody() {', '\n  build() {');
assert.equal((activeBody.match(/\.backgroundColor\(this\.palette\(\)\.bgPage\)/g) || []).length, 4,
  'each mounted hub tab and the wrapping stack paints an opaque page background');
assert.equal((activeBody.match(/\.clip\(true\)/g) || []).length, 4,
  'each mounted hub tab and the wrapping stack clips outgoing content');
assert.match(activeBody, /\.height\('100%'\)\s*\.backgroundColor\(this\.palette\(\)\.bgPage\)\s*\.clip\(true\)/,
  'hub tab panels are opaque and clipped during continuous detent resize');
assert.match(activeBody, /\.height\('100%'\)[\s\S]*?\.backgroundColor\(this\.palette\(\)\.bgPage\)\s*\.clip\(true\)\s*\n\s*\}/,
  'hub active-tab stack paints an opaque clipped surface');
const advancedTabStack = methodBody(advanced, 'Stack({ alignContent: Alignment.TopStart }) {',
  '\n          Blank().height(24)');
assert.doesNotMatch(advancedTabStack, /\.opacity\(|\.translate\(|\.animation\(/,
  'advanced sub-tabs do not cross-fade or translate overlapping trees');
assert.equal((advancedTabStack.match(/\.backgroundColor\(ProxyUiColors\.bg\(this\.darkMode\)\)/g) || []).length, 2,
  'both advanced sub-tabs paint opaque surfaces');
assert.ok((advancedTabStack.match(/\.clip\(true\)/g) || []).length >= 2,
  'both advanced sub-tabs and their parent clip child content');

const scoreExpanded = methodBody(score, 'if (this.expanded) {', '\n    }\n    .width(\'100%\')');
assert.match(scoreExpanded, /\.clip\(true\)/);
assert.match(scoreExpanded, /\.transition\(TransitionEffect\.translate\(/,
  'score-weight expansion keeps a geometry-only reveal');
assert.doesNotMatch(scoreExpanded, /dropdownExpandTransition/,
  'score-weight expansion does not cross-fade in a delayed sheet relayout');
assert.match(hub, /\.layoutWeight\(1\)[\s\S]*?\.alignItems\(HorizontalAlign\.Start\)/,
  'hub body consumes the remaining height below its fixed header');
const tabBody = methodBody(hub,
  '      // ===== 5. Tab body =====',
  '\n    .width(\'100%\')\n    .height(\'100%\')\n    .backgroundColor(this.palette().bgPage)');
assert.doesNotMatch(tabBody, /\.height\('100%'\)\s*\.layoutWeight\(1\)/,
  'hub body does not combine a percentage height with layoutWeight');
assert.match(tabBody, /\.layoutWeight\(1\)[\s\S]*?\.backgroundColor\(this\.palette\(\)\.bgPage\)\s*\.clip\(true\)/,
  'hub body paints an opaque clipped surface while consuming remaining height');
assert.doesNotMatch(smartFilter, /\.transition\(dropdownExpandTransition\(\)\)/,
  'filter expand/collapse no longer cross-fades old and new content');
assert.match(smartFilter, /\.backgroundColor\(ProxyUiColors\.bg\(this\.darkMode\)\)\s*\.clip\(true\)/,
  'filter root paints an opaque surface and clips its animated children');
assert.doesNotMatch(proxyTab, /\.transition\(dropdownExpandTransition\(\)\)/,
  'proxy auto-schedule panel no longer cross-fades');
assert.match(proxyTab, /\.backgroundColor\(ProxyUiColors\.bg\(this\.darkMode\)\)\s*\.clip\(true\)/,
  'proxy root paints an opaque surface and clips its children');

console.log('PASS sheet dismissal detent, score expansion, and tab crossfade regressions');
