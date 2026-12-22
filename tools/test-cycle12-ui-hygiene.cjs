// Cycle 12: UI hot-path redraw, list-scroll allocation and timer/async
// teardown hygiene regression suite for NodeExplorerView, ChainedProxyCard,
// FingerprintDetailSheet and SubscriptionSheet.
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = (rel) => fs.readFileSync(path.join(root, rel), 'utf8');

const nodeExplorer = read('ui/proxy/NodeExplorerView.ets');
const chainedCard = read('ui/advanced/ChainedProxyCard.ets');
const fingerprintSheet = read('ui/accounts/FingerprintDetailSheet.ets');
const subscriptionSheet = read('ui/proxy/SubscriptionSheet.ets');
const automationCard = read('ui/proxy/NetworkAutomationCard.ets');
const proxyTab = read('ui/proxy/ProxyTabView.ets');

let passed = 0;
function test(name, body) {
  body();
  passed++;
  console.log('PASS ' + name);
}

/** Extracts a method body by its declaration marker and the next sibling marker. */
function methodBody(source, signature, nextMarker) {
  const start = source.indexOf(signature);
  assert.ok(start >= 0, 'missing signature: ' + signature);
  const end = source.indexOf(nextMarker, start + signature.length);
  assert.ok(end > start, 'missing end marker for: ' + signature);
  return source.slice(start, end);
}

function countMatches(source, regex) {
  const matches = source.match(regex);
  return matches === null ? 0 : matches.length;
}

test('no forbidden vsync bypass or diagnostic-log relocation in touched UI files', () => {
  for (const [name, source] of [
    ['NodeExplorerView', nodeExplorer],
    ['ChainedProxyCard', chainedCard],
    ['FingerprintDetailSheet', fingerprintSheet],
    ['SubscriptionSheet', subscriptionSheet]
  ]) {
    assert.equal(/\.bypassVsyncCondition\s*\(/.test(source), false,
      name + ' must never call bypassVsyncCondition');
    assert.equal(source.includes('本地诊断日志'), false,
      name + ' must not add the diagnostic log outside 通用设置');
  }
});

test('NodeExplorerView recognizes in-place delay/alive and purity input updates', () => {
  assert.match(nodeExplorer, /function mixHash32\(/);
  assert.match(nodeExplorer, /function nodeDelayAliveFingerprint\(/);
  assert.match(nodeExplorer, /function purityEntriesFingerprint\(/);
  assert.match(nodeExplorer, /function namesFingerprint\(/);
  const rebuild = methodBody(nodeExplorer, 'private rebuildDataSource(', 'private rebuildFilterKey(');
  assert.match(rebuild, /if \(!sameNodesReference \|\| this\.nodesFingerprintDirty\)/);
  assert.match(rebuild, /nodeDelayAliveFingerprint\(this\.nodes\)/);
  assert.match(rebuild, /this\.cachedNodesFingerprint !== nodesFingerprint/);
  assert.match(rebuild, /const sameNodesReference: boolean = this\.cachedNodesSource === this\.nodes/);
  assert.match(rebuild, /this\.refreshPurityLookup\(\)/);
  assert.match(rebuild, /this\.refreshChainedEligibleSet\(\)/);
  const purity = methodBody(nodeExplorer, 'private refreshPurityLookup(', 'private animateGuarded(');
  assert.match(purity, /purityEntriesFingerprint\(this\.purityEntries\)/);
  assert.match(purity, /buildPurityScoreMap\(this\.purityEntries\)/);
  assert.match(purity, /this\.purityByName = buildPurityScoreMap/);
});

test('NodeExplorerView coalesces filter/data rebuilds with disposal + epoch guards', () => {
  const schedule = methodBody(nodeExplorer, 'private scheduleRebuild(', 'private rebuildDataSource(');
  assert.match(schedule, /setTimeout\(/);
  assert.match(schedule, /NODE_REBUILD_DEBOUNCE_MS/);
  assert.match(schedule, /this\.disposed/);
  assert.match(schedule, /epoch !== this\.lifecycleEpoch/);
  assert.match(schedule, /this\.pendingWindowReset/);
  assert.match(schedule, /this\.rebuildDataSource\(reset\)/);
  const appear = methodBody(nodeExplorer, 'aboutToAppear(): void {', 'aboutToDisappear(): void {');
  assert.match(appear, /this\.scheduleRebuild\(true\)/);
  assert.doesNotMatch(appear, /this\.rebuildDataSource\(/);
  const rebuild = methodBody(nodeExplorer, 'private rebuildDataSource(', 'private rebuildFilterKey(');
  assert.match(rebuild, /this\.batchTesting \|\| this\.pingingNodeName\.length > 0/);
  assert.match(rebuild, /this\.patchVisibleRowModelsFromLatest\(\)/);
  assert.match(rebuild, /this\.pendingStructuralRebuild = true/);
  assert.match(nodeExplorer, /private onFilterChanged\(\): void \{\s*this\.scheduleRebuild\(true\);/s);
  assert.match(nodeExplorer, /private scheduleDataRebuild\(\): void \{\s*this\.scheduleRebuild\(false\);/s);
  assert.match(nodeExplorer, /@Prop @Watch\('scheduleNodesRebuild'\) nodes:/);
  assert.match(nodeExplorer, /@Prop @Watch\('scheduleDataRebuild'\) activeNodeName:/);
  assert.match(nodeExplorer, /@Prop @Watch\('schedulePurityRebuild'\) purityEntries:/);
  assert.match(nodeExplorer, /private scheduleNodesRebuild\(\): void \{\s*this\.nodesFingerprintDirty = true;/s);
  assert.match(nodeExplorer, /private schedulePurityRebuild\(\): void \{\s*this\.purityFingerprintDirty = true;/s);
  // The filter key participates in the cached rebuild inputs.
  assert.match(nodeExplorer, /private rebuildFilterKey\(\): string/);
  assert.match(nodeExplorer, /const filterChanged: boolean = this\.cachedFilterKey !== filterKey;/);
});

test('NodeExplorerView publishes visible windows only on element-wise key changes', () => {
  const publish = methodBody(nodeExplorer, 'private publishVisibleWindows(', 'private windowRowKeys(');
  assert.match(publish, /this\.windowRowKeys\(nextPrimary, '', nextPrimaryIdentities\)/);
  assert.match(publish, /this\.windowRowKeys\(nextTimedOut, 't_', nextTimedOutIdentities\)/);
  // Structural @State replacement is gated on element-wise identity keys; live
  // visual/status changes patch the mounted row models in place instead.
  assert.match(publish, /this\.windowModelKeys\('', nextPrimaryIdentities\)/);
  assert.match(publish, /this\.windowModelKeys\('t_', nextTimedOutIdentities\)/);
  assert.match(publish, /if \(!this\.windowKeysEqual\(this\.visibleRowsIdentityKeys, nextPrimaryIdentityKeys\)\) \{[\s\S]*?this\.visibleRowsState = this\.updateRowModels\(nextPrimary, nextPrimaryIdentities\);\s*\} else \{\s*this\.patchRowModelsInPlace\(this\.visibleRowsState, nextPrimary, nextPrimaryIdentities\);/);
  assert.match(publish, /if \(!this\.windowKeysEqual\(this\.visibleTimedOutRowsIdentityKeys, nextTimedOutIdentityKeys\)\) \{[\s\S]*?this\.visibleTimedOutRowsState = this\.updateRowModels\(nextTimedOut, nextTimedOutIdentities\);\s*\} else \{\s*this\.patchRowModelsInPlace\(this\.visibleTimedOutRowsState, nextTimedOut, nextTimedOutIdentities\);/);
  assert.match(publish, /if \(!structuralChanged\) \{ return; \}/);
  assert.equal(countMatches(publish, /this\.visibleRowsState =/g), 1);
  assert.equal(countMatches(publish, /this\.visibleTimedOutRowsState =/g), 1);
  const keysEqual = methodBody(nodeExplorer, 'private windowKeysEqual(', 'private bucketCount(');
  assert.match(keysEqual, /a\.length !== b\.length/);
  assert.match(keysEqual, /a\[i\] !== b\[i\]/);
  const bucketsEqual = methodBody(nodeExplorer, 'private bucketsEqual(', 'private expandVisibleRows(');
  assert.match(bucketsEqual, /a\[i\]\.matchCode !== b\[i\]\.matchCode/);
  assert.match(bucketsEqual, /a\[i\]\.count !== b\[i\]\.count/);
  // Expand actions reuse the guarded publisher instead of raw state writes.
  const expand = methodBody(nodeExplorer, 'private expandVisibleRows(', 'private purityFor(');
  assert.match(expand, /this\.publishVisibleWindows\(\)/);
  assert.equal(/this\.visibleRows\s*=/.test(expand.split('private expandTimedOutRows')[0]), false);
});

test('NodeExplorerView keeps O(1) chained-pool lookup and cached purity map', () => {
  const chained = methodBody(nodeExplorer, 'private refreshChainedEligibleSet(', 'private isChainedEligible(');
  assert.match(chained, /new Set<string>\(\)/);
  assert.match(chained, /sameReference && !this\.chainedFingerprintDirty/);
  assert.match(chained, /namesFingerprint\(this\.chainedEligibleNames\)/);
  assert.match(chained, /this\.chainedEligibleFingerprint === fingerprint/);
  const lookup = methodBody(nodeExplorer, 'private isChainedEligible(', 'private poolMarkFor(');
  assert.match(lookup, /this\.chainedEligibleSet\.has\(nodeName\)/);
  assert.equal(/for\s*\(/.test(lookup), false, 'membership lookup must stay O(1)');
  const purityFor = methodBody(nodeExplorer, 'private purityFor(', 'private refreshPurityLookup(');
  assert.match(purityFor, /purityScoreOf\(this\.purityByName, nodeName\)/);
});

test('NodeExplorerView guards timers/animations and tears down caches deterministically', () => {
  const debounce = methodBody(nodeExplorer, 'private scheduleSearchDebounce(', 'private onFilterChanged(');
  assert.match(debounce, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
  assert.match(debounce, /this\.searchDebounceTimer = -1/);
  const select = methodBody(nodeExplorer, 'private selectNode(', 'private isRowActive(');
  assert.match(select, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
  assert.match(select, /this\.pendingActiveName = ''/);
  const disappear = methodBody(nodeExplorer, 'aboutToDisappear(): void {', 'private releaseCaches(');
  assert.match(disappear, /this\.disposed = true;/);
  assert.match(disappear, /this\.lifecycleEpoch\+\+;/);
  assert.match(disappear, /this\.clearSearchDebounce\(\)/);
  assert.match(disappear, /this\.clearPendingActiveTimer\(\)/);
  assert.match(disappear, /this\.releaseCaches\(\)/);
  const release = methodBody(nodeExplorer, 'private releaseCaches(', 'private clearSearchDebounce(');
  assert.match(release, /this\.purityByName\.clear\(\)/);
  assert.match(release, /this\.chainedEligibleSet\.clear\(\)/);
  assert.match(release, /this\.regionMemo\.clear\(\)/);
  assert.match(release, /this\.primaryRowsAll = \[\]/);
  assert.match(release, /this\.visibleRowsKeys = \[\]/);
  // All animations go through the epoch/disposal-guarded helper.
  assert.equal(countMatches(nodeExplorer, /animateAt120Hz\(/g), 1);
  const anim = methodBody(nodeExplorer, 'private animateGuarded(', 'private clearPendingActiveTimer(');
  assert.match(anim, /curves\.responsiveSpringMotion\(0\.3, 0\.9\)/);
  assert.match(anim, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
  // Drawer expand/collapse keeps the 120 Hz spring recipe used by 自动优选巡检.
  assert.match(nodeExplorer, /this\.animateGuarded\(DROPDOWN_ANIM_MS/);
  assert.match(nodeExplorer, /\.transition\(dropdownExpandTransition\(\)\)/);
  assert.match(read('ui/theme/DesignTokens.ets'), /expectedFrameRateRange: FRAME_RATE_120HZ/);
  assert.match(automationCard, /curves\.responsiveSpringMotion\(0\.3, 0\.9\)/);
  assert.match(proxyTab, /animateAt120Hz\(this\.getUIContext\(\), DROPDOWN_ANIM_MS,\s*curves\.responsiveSpringMotion\(0\.3, 0\.9\)/);
});

test('NodeExplorerView preserves accessibility labels and actions', () => {
  for (const label of [
    "'地区筛选 '", "'节点 '", "'测速节点 '", "'搜索节点'", "'清空搜索'",
    "'仅看可用开关'", "'显示全部节点，清除筛选'", "'立即筛查测速'",
    "'展开更多节点，已显示 '", "'收起超时节点'", "'展开 '"
  ]) {
    assert.ok(nodeExplorer.includes(label), 'missing accessibility label ' + label);
  }
});

test('ChainedProxyCard guards rendered @State writes and async/timer lanes', () => {
  for (const setter of [
    'setProbing', 'setLandingExpanded', 'setPreparingChain',
    'setAdvancedExpanded', 'setQuickImportFeedback'
  ]) {
    assert.match(chainedCard, new RegExp('private ' + setter + '\\('));
  }
  const probingSetter = methodBody(chainedCard, 'private setProbing(', 'private setLandingExpanded(');
  assert.match(probingSetter, /if \(this\.probing !== value\)/);
  const feedback = methodBody(chainedCard, 'private setQuickImportFeedback(', 'private animateGuarded(');
  assert.match(feedback, /if \(this\.quickImportOk !== ok\)/);
  assert.match(feedback, /if \(this\.quickImportMessage !== message\)/);
  const sync = methodBody(chainedCard, 'private syncFromConfig(', 'private noteLandingEdit(');
  assert.match(sync, /if \(this\.editName !== nextName\)/);
  assert.match(sync, /if \(this\.editServer !== config\.landing\.server\)/);
  assert.match(sync, /if \(this\.editSkipCertVerify !== config\.landing\.skipCertVerify\)/);
  const draft = methodBody(chainedCard, 'private applyQuickDraft(', 'private runQuickImport(');
  assert.match(draft, /if \(this\.editName !== editor\.name\)/);
  assert.match(draft, /if \(this\.editSecret !== editor\.secret\)/);
  assert.match(chainedCard, /if \(this\.editName !== value\)/);
  assert.match(chainedCard, /if \(this\.editProtocol !== next\)/);
  assert.match(chainedCard, /if \(this\.editSkipCertVerify !== on\)/);

  // Probe timer, save microtask and animation are all disposal/epoch guarded.
  const probe = methodBody(chainedCard, 'private runAttributionProbe(', 'private syncFromConfig(');
  assert.match(probe, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
  const saving = methodBody(chainedCard, 'onSavingPropChanged(): void {', 'private runAttributionProbe(');
  assert.match(saving, /const epoch: number = this\.lifecycleEpoch;/);
  assert.match(saving, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
  assert.equal(countMatches(chainedCard, /animateAt120Hz\(/g), 1);
  const anim = methodBody(chainedCard, 'private animateGuarded(', 'onConfigPropChanged(): void {');
  assert.match(anim, /curves\.responsiveSpringMotion\(0\.3, 0\.9\)/);
  assert.match(anim, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);

  const disappear = methodBody(chainedCard, 'aboutToDisappear(): void {', 'private clearProbingTimer(');
  assert.match(disappear, /this\.disposed = true;/);
  assert.match(disappear, /this\.lifecycleEpoch\+\+;/);
  assert.match(disappear, /this\.clearProbingTimer\(\)/);
  assert.match(disappear, /this\.transitCacheSource = null/);
  assert.match(disappear, /this\.transitCacheResult = \[\]/);
});

test('ChainedProxyCard has a single landing validation helper (no duplicate predicate)', () => {
  assert.equal(countMatches(chainedCard, /function hasUsableLandingEndpoint\(/g), 1);
  assert.ok(countMatches(chainedCard, /hasUsableLandingEndpoint\(/g) >= 3,
    'helper definition + hasLandingEndpoint + saveNow');
  assert.equal(/next\.landing\.port > 65535/.test(chainedCard), false,
    'inline duplicate port validation is removed');
  for (const label of [
    '链式出口总开关', '落地代理', '保存配置', '链路检测', '开始链路检测',
    '高级设置', '解析代理链接', '保存并启用链式出口'
  ]) {
    assert.ok(chainedCard.includes(label), 'missing accessibility label ' + label);
  }
});

test('FingerprintDetailSheet demotes non-rendered draft fields to plain private fields', () => {
  for (const field of ['draftDeviceLabel', 'draftBuildId', 'draftPlatformVersion']) {
    assert.equal(new RegExp('@State\\s+private\\s+' + field + '\\b').test(fingerprintSheet), false,
      field + ' must not be @State');
    assert.match(fingerprintSheet, new RegExp('private\\s+' + field + ':'));
  }
  // Persistence semantics are preserved in buildDraft.
  const build = methodBody(fingerprintSheet, 'private buildDraft(): MobileUsFingerprint {', 'private trySave(');
  assert.match(build, /deviceLabel: this\.draftDeviceLabel/);
  assert.match(build, /buildId: this\.draftBuildId/);
  assert.match(build, /platformVersion: this\.draftPlatformVersion/);
});

test('FingerprintDetailSheet equality-guards @State writes and save errors', () => {
  for (const setter of [
    'setDraftPresetId', 'setDraftDeviceModel', 'setDraftAndroidVersion',
    'setDraftChromeMajor', 'setDraftChromeFullVersion', 'setDraftUserAgent',
    'setDraftScreenWidthText', 'setDraftScreenHeightText', 'setDraftDprText',
    'setDraftHardwareConcurrency', 'setDraftDeviceMemory', 'setDraftMaxTouchPoints',
    'setDraftWebglVendor', 'setDraftWebglRenderer', 'setDraftTimezone',
    'setDraftLocale', 'setDraftSeedText', 'setDraftCanvasNoise',
    'setDraftWebglNoise', 'setDraftAudioNoise', 'setDraftClientRectsNoise',
    'setDraftWebrtcProtection', 'setDraftHideWebView', 'setAutoSyncUa',
    'setAdvancedExpanded'
  ]) {
    assert.match(fingerprintSheet, new RegExp('private ' + setter + '\\('));
  }
  assert.match(fingerprintSheet, /if \(this\.draftDeviceModel !== value\)/);
  assert.match(fingerprintSheet, /if \(this\.draftTimezone !== value\)/);
  assert.match(fingerprintSheet, /if \(this\.autoSyncUa !== value\)/);
  // saveErrors is only assigned inside its element-wise guarded setter.
  assert.equal(countMatches(fingerprintSheet, /this\.saveErrors\s*=/g), 1);
  const saveErrors = methodBody(fingerprintSheet, 'private setSaveErrors(', 'private animateGuarded(');
  assert.match(saveErrors, /this\.saveErrors\[i\] !== errors\[i\]/);
  assert.match(saveErrors, /this\.saveErrors = errors\.slice\(\)/);
  assert.match(fingerprintSheet, /this\.setSaveErrors\(\[\]\)/);
  assert.match(fingerprintSheet, /this\.setSaveErrors\(validation\.errors\)/);
});

test('FingerprintDetailSheet guards animations and disclosure lifecycle', () => {
  assert.equal(countMatches(fingerprintSheet, /animateAt120Hz\(/g), 1);
  assert.match(fingerprintSheet, /this\.animateGuarded\(CHIP_ANIM_MS/g);
  assert.match(fingerprintSheet, /this\.animateGuarded\(DROPDOWN_ANIM_MS/g);
  const anim = methodBody(fingerprintSheet, 'private animateGuarded(', 'syncFromProfile(): void {');
  assert.match(anim, /curves\.responsiveSpringMotion\(0\.3, 0\.9\)/);
  assert.match(anim, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
  const disappear = methodBody(fingerprintSheet, 'aboutToDisappear(): void {', 'private setDraftPresetId(');
  assert.match(disappear, /this\.disposed = true;/);
  assert.match(disappear, /this\.lifecycleEpoch\+\+;/);
  assert.match(disappear, /this\.scrollBooster\.dispose\(\)/);
  for (const label of [
    '随机换机', '指纹自检', '保存并应用指纹', 'CPU 核心', 'Canvas 2D 噪声',
    '展开高级参数', '自动按机型同步 UA'
  ]) {
    assert.ok(fingerprintSheet.includes(label), 'missing accessibility label ' + label);
  }
});

test('SubscriptionSheet guards async submit, timers, animations and mirrored state', () => {
  // Duplicate errorText reset inside validateAndSubmit is gone.
  assert.equal(countMatches(subscriptionSheet, /this\.errorText\s*=/g), 1);
  const validate = methodBody(subscriptionSheet, 'private async validateAndSubmit(', '// ---- mode-aware helpers');
  assert.equal(countMatches(validate, /this\.setErrorText\(''\)/g), 1,
    'validateAndSubmit clears error text once before validation');
  assert.match(validate, /const epoch: number = this\.lifecycleEpoch;/);
  assert.ok(countMatches(validate, /epoch (?:!==|===) this\.lifecycleEpoch/g) >= 3,
    'post-await, catch and finally branches all check the epoch');
  const refresh = methodBody(subscriptionSheet, 'private beginRefresh(', 'private confirmDelete(');
  assert.match(refresh, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
  assert.match(refresh, /this\.refreshTimer = -1/);
  const activate = methodBody(subscriptionSheet, 'private activateStandard(', 'private onPoolToggle(');
  assert.match(activate, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
  assert.match(activate, /this\.optimisticTimer = -1/);
  assert.equal(countMatches(subscriptionSheet, /setTimeout\(/g), 3);
  const poolTimer = methodBody(subscriptionSheet, 'private armPoolOptimisticTimer(', '/** AA-safe ink');
  assert.match(poolTimer, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
  assert.match(poolTimer, /this\.poolOptimisticTimer = -1/);
  assert.equal(countMatches(subscriptionSheet, /animateAt120Hz\(/g), 1);
  const anim = methodBody(subscriptionSheet, 'private animateGuarded(', 'private onActiveSubscriptionChanged(');
  assert.match(anim, /curves\.responsiveSpringMotion\(0\.3, 0\.9\)/);
  assert.match(anim, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
  assert.equal(countMatches(subscriptionSheet, /this\.animateGuarded\(PILL_ANIM_MS/g), 3);
  assert.match(subscriptionSheet, /this\.animateGuarded\(DROPDOWN_ANIM_MS,[\s\S]*?this\.addSource = nextSource/);

  const disappear = methodBody(subscriptionSheet, 'aboutToDisappear(): void {', 'private clearOptimisticTimer(');
  assert.match(disappear, /this\.disposed = true;/);
  assert.match(disappear, /this\.lifecycleEpoch\+\+;/);
  assert.match(disappear, /this\.scrollBooster\.dispose\(\)/);
  assert.match(disappear, /this\.clearRefreshTimer\(\)/);
  assert.match(disappear, /this\.clearOptimisticTimer\(\)/);
  assert.match(disappear, /this\.clearPoolOptimisticTimer\(\)/);
});

test('SubscriptionSheet equality-guards rendered state and removes duplicate pool logic', () => {
  for (const setter of ['setErrorText', 'setSubmitting', 'setRefreshingId', 'setOptimisticActiveId']) {
    assert.match(subscriptionSheet, new RegExp('private ' + setter + '\\('));
  }
  assert.match(subscriptionSheet, /if \(this\.errorText !== text\)/);
  assert.match(subscriptionSheet, /if \(this\.submitting !== value\)/);
  assert.match(subscriptionSheet, /if \(this\.refreshingId === nextId\)/);
  assert.match(subscriptionSheet, /if \(this\.optimisticActiveId === nextId\)/);
  assert.match(subscriptionSheet, /if \(this\.poolSelectionLocal\) \{\s*this\.poolSelectionLocal = false;/s);
  assert.match(subscriptionSheet, /if \(this\.poolEnabledIds\.length > 0\)/);
  assert.match(subscriptionSheet, /this\.stringArraysEqual\(this\.poolEnabledIds, next\)/);
  const useDefault = methodBody(subscriptionSheet, 'private useDefaultAllPool(', 'private headerSummaryText(');
  assert.match(useDefault, /!this\.poolSelectionLocal && this\.subscriptions\.length === 0/);
  assert.ok(countMatches(subscriptionSheet, /this\.useDefaultAllPool\(\)/g) >= 2);
  for (const label of [
    '正在更新订阅 ', '普通代理', '链式前置池', '删除订阅 ', '关闭订阅管理',
    '订阅名称输入框', '订阅链接输入框', '订阅配置粘贴框', '添加订阅', '完成'
  ]) {
    assert.ok(subscriptionSheet.includes(label), 'missing accessibility label ' + label);
  }
});

test('all four surfaces have deterministic lifecycle teardown', () => {
  for (const [name, source] of [
    ['NodeExplorerView', nodeExplorer],
    ['ChainedProxyCard', chainedCard],
    ['FingerprintDetailSheet', fingerprintSheet],
    ['SubscriptionSheet', subscriptionSheet]
  ]) {
    assert.match(source, /aboutToDisappear\(\): void \{[\s\S]*?this\.disposed = true;/, name);
    assert.match(source, /aboutToDisappear\(\): void \{[\s\S]*?this\.lifecycleEpoch\+\+;/, name);
    assert.match(source, /aboutToAppear\(\): void \{[\s\S]*?this\.disposed = false;/, name);
  }
});

console.log('Cycle 12 UI hygiene: ' + passed + ' tests passed.');
