'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = relative => fs.readFileSync(path.join(root, relative), 'utf8').replace(/\r/g, '');
const index = read('pages/Index.ets');
const hub = read('ui/hub/ControlHubSheet.ets');
const shell = read('app/ShellPanels.ets');

function section(source, start, end) {
  const from = source.indexOf(start);
  const to = source.indexOf(end, from + start.length);
  assert.ok(from >= 0 && to > from, 'section bounds found: ' + start);
  return source.slice(from, to);
}

const hubBindSheet = section(index, '.bindSheet($$this.hubVisible, this.hubModalBuilder, {',
  '\n\n      // 指纹详情半模态。');
assert.match(hubBindSheet, /onWillDismiss: \(action: DismissSheetAction\): void => \{/);
assert.match(hubBindSheet, /action\.dismiss\(\)/,
  'native dismissal owns the final drag offset instead of the callback resetting visibility');
assert.match(hubBindSheet,
  /onWillSpringBackWhenDismiss:\s*\(_action: SpringBackAction\): void => \{\}/,
  'the sheet does not restart a spring-back animation from the dismissal callback');
assert.match(hubBindSheet, /detents: \[SheetSize\.MEDIUM, SheetSize\.LARGE\]/);
assert.match(hubBindSheet, /detentSelection: this\.hubSheetSize\(\)/);
assert.match(hubBindSheet, /scrollSizeMode: ScrollSizeMode\.CONTINUOUS/);
assert.doesNotMatch(index, /restingHubSize|rememberHubSize/,
  'a remembered detent cannot be reapplied during the dismissal gesture');

const selectTab = section(hub, 'private selectTab(tab: HubTab): void {',
  '\n  /**\n   * One fully transparent label cell.');
assert.match(selectTab, /this\.markTabVisited\(tab\);\s*this\.currentTab = tab;/,
  'tab content switches immediately, before the thumb glides');
assert.doesNotMatch(selectTab, /animateAt120Hz|setTimeout|postFrameCallback/,
  'the tab body does not wait on an animation callback that can overlap sheet teardown');

const segmentedBar = section(hub, 'private segmentedBar() {', '\n  /**\n   * Tab bodies mount');
assert.equal((segmentedBar.match(/\.animation\(/g) || []).length, 1,
  'only the sliding thumb owns a tab-switch animation');
assert.match(segmentedBar,
  /\.translate\(\{ x: this\.segmentThumbTranslateX\(\), y: 0 \}\)[\s\S]*?\.animation\(this\.measuredReady\(\) \? \{[\s\S]*?FRAME_RATE_120HZ/,
  'thumb translation is the only animated tab-switch property');

const activeTabBody = section(hub, 'private activeTabBody() {', '\n  build() {');
assert.equal((activeTabBody.match(/\.backgroundColor\(this\.palette\(\)\.bgPage\)/g) || []).length, 4);
assert.equal((activeTabBody.match(/\.clip\(true\)/g) || []).length, 4,
  'mounted tab content stays opaque and clipped while the sheet is resized');

const hostBuild = section(shell, '  build() {\n    ControlHubSheet({', '\n  }\n}\n\n/** Editable mobile-US fingerprint sheet host.');
assert.doesNotMatch(hostBuild, /\.animation\(|\.transition\(/,
  'ShellPanels does not add a second animation around the sheet content host');
assert.match(hostBuild, /accountsTabBuilder: \(\): void => \{/);
assert.match(hostBuild, /proxyTabBuilder: \(\): void => \{/);
assert.match(hostBuild, /advancedTabBuilder: \(\): void => \{/);

console.log('PASS ChatGPT half-sheet dismissal keeps native detent ownership and isolates tab animation');
