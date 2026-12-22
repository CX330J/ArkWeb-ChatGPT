'use strict';

// Exercise the production coordinator and queue with a fake manager and clock.
// No network, device, account data or real credential store is involved.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = name => fs.readFileSync(path.join(root, name + '.ets'), 'utf8').replace(/\r/g, '');
const app = read('app/AppCoordinator');
function transpile(source) {
  const result = ts.transpileModule(source, { reportDiagnostics: true,
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS } });
  assert.deepEqual(result.diagnostics, []);
  return result.outputText;
}
function load(file, imports = {}) {
  const exports = {};
  new Function('exports', 'require', transpile(read(file)))(exports, name => {
    assert.ok(Object.hasOwn(imports, name), `unmocked import ${name}`);
    return imports[name];
  });
  return exports;
}
function blocks(source, ...names) {
  return names.map(name => {
    const match = source.match(new RegExp(`^( *)(?:private )?(?:async )?(?:function )?${name}\\([\\s\\S]*?^\\1}`, 'm'));
    assert.ok(match, `missing ${name}`);
    return match[0];
  }).join('\n');
}
function compile(source, bindings) {
  return new Function(...Object.keys(bindings), transpile(source) + '\nreturn Harness;')(...Object.values(bindings));
}
const contracts = load('contracts/ProxyContracts');
const { ProxyMode: mode, ProxyRuntimeState: state, LandingProtocol } = contracts;
const queue = load('app/ProxyLifecycleQueue');
const deps = { '../contracts/ProxyContracts': contracts };
const coordinator = load('app/CoordinatorHelpers', deps);
const policy = load('proxy/core/ProxyRecoveryPolicy', { '../../contracts/ProxyContracts': contracts });
const filterBase = { excludeMetadataNodes: true, allowedProtocols: ['ss'], blockedRegions: [],
  preferredRegions: ['JP'], dedupeMode: 'name', maxMultiplier: 0, ispFilter: '', nativeOnly: false,
  autoSilentScreen: true, minAliveThreshold: 10, enableAdvancedRules: false,
  weights: { ai: 1 }, enableMultiVerify: false, enableScoring: false };
assert.equal(coordinator.filterConfigChangesChainedRouting(filterBase,
  { ...filterBase, weights: { ai: 2 }, enableMultiVerify: true, enableScoring: true }), false,
  'screening weights and verification choices must not restart the chained kernel');
assert.equal(coordinator.filterConfigChangesChainedRouting(filterBase,
  { ...filterBase, preferredRegions: ['US'] }), true, 'route ordering preferences change the chain pool');
assert.equal(coordinator.filterConfigChangesChainedRouting(filterBase,
  { ...filterBase, minAliveThreshold: 12 }), true, 'the chained pool floor changes routing config');
const { redactSensitiveText } = load('core/logging/SafeLogger', {
  '@kit.PerformanceAnalysisKit': {}, '../constants/AppConfig': {}
});
let now = 0, encryptions = 0;
const Coordinator = compile(`
  ${app.match(/^const (?:CHAIN_APPLY_\w+|PROXY_ENABLE_RECOVERY_RETRY_MS): number = \d+;/gm).join('\n')}
  ${blocks(app, 'buildKernelReloadOutcome', 'buildEnableOutcome')}
  class Harness {
    ${blocks(app, 'saveChainConfig', 'fixedTransitIssue', 'runChainConfigTransition', 'chainSaveObsolete', 'chainApplyDeferred',
      'hasChainInputNodes', 'applySavedChain', 'chainFailureReason', 'chainApplyFailure', 'chainTransitionOutcome',
      'applyKernelConfigChange', 'enableKernelWithRecovery')}
  }`, { ...queue, ...contracts, ...coordinator, ...policy, ...load('app/LastExitMemory', deps),
    redactSensitiveText, Date: { now: () => now }, HUKS_PAYLOAD_PREFIX: 'sealed:',
    CoreServices: { vault: { async encryptString() { encryptions++; return 'sealed:fixture'; } } } });

const draft = { enabled: true, landing: { enabled: true, protocol: LandingProtocol.HTTP,
  server: 'example.invalid', port: 443, username: '', passwordEncrypted: '', uuidOrSecretEncrypted: '' } };
function fixture() {
  now = encryptions = 0;
  const snap = { state: state.RUNNING, mode: mode.STANDARD, lastError: '' };
  const calls = [], notices = [], writes = [], remembered = [];
  const manager = {
    invalidateStandbyChain() {}, getSnapshot: () => ({ ...snap }), getLoadedNodes: () => [{ name: 'fixture' }], isBusy: () => false,
    async setMode(next) { calls.push('mode'); snap.mode = next; },
    async restartIfRunning() { calls.push('restart'); return true; },
    async enableForStartup() { calls.push('recover'); snap.state = state.RUNNING; return true; }
  };
  const c = Object.assign(new Coordinator(), {
    disposed: false, proxyRequired: true, manualDirectIntent: false, chainSaveRequestSeq: 0,
    appliedChainConfigSignature: '', subscriptions: [], subs: null, proxyManager: manager,
    lifecycleQueue: new queue.ProxyLifecycleQueue(() => manager.isBusy()),
    settings: { getCached: () => ({ chainAdvanced: {} }), async saveChainAdvanced(value) { writes.push(structuredClone(value)); } },
    cloneChainConfig: structuredClone, cancelDirectPrewarm() {}, async persistLastProxyMode(value) { remembered.push(value); },
    publish() {}, refreshProxyData() {}, refreshGateView() {}, toast(message) { notices.push(message); },
    async pauseProxyTransition(ms) { now += ms; assert.ok(now < 4000, 'unbounded wait'); }
  });
  return { c, manager, snap, calls, notices, writes, remembered };
}
async function checkSaves() {
  for (const flags of [{ proxyRequired: false }, { manualDirectIntent: true }, {}]) {
    const { c, manager, snap, calls, notices, writes, remembered } = fixture();
    Object.assign(c, flags);
    if (!Object.keys(flags).length) Object.assign(snap, { state: state.IDLE, mode: mode.DIRECT });
    manager.isBusy = () => true;
    await c.saveChainConfig(draft, 'fixture');
    assert.equal(writes.length, 1);
    assert.equal(writes[0].landing.passwordEncrypted, 'sealed:fixture');
    assert.deepEqual(calls, []);
    assert.deepEqual(remembered, [], 'saving a draft cannot override DIRECT on cold start');
    assert.deepEqual(notices, ['链式配置已保存，开启代理后生效']);
    assert.equal(now, 0);
  }
  for (const required of [false, true]) {
    const { c, manager, notices, calls, writes } = fixture();
    c.proxyRequired = required;
    manager.getLoadedNodes = () => [];
    await c.saveChainConfig(draft, '');
    assert.deepEqual(notices, ['链式配置已保存，请先添加订阅节点']);
    assert.deepEqual(calls, []);
    assert.equal(writes.length, 1);
    assert.equal(c.proxyRequired, required);
  }
  for (const release of [0, 880, 2500, Infinity]) {
    const { c, manager, notices, writes, calls } = fixture();
    manager.isBusy = () => writes.length > 0 && now < release;
    await c.saveChainConfig(draft, 'fixture');
    assert.equal(encryptions, 1);
    assert.equal(writes.length, 1);
    assert.equal(c.chainSaving, false);
    assert.equal(now, Math.min(release, 2500));
    assert.deepEqual(calls, release === Infinity ? [] : ['mode']);
    if (release === Infinity) assert.match(notices[0], /已保存，代理正忙/);
    else assert.deepEqual(notices, ['链式配置已保存']);
  }
  {
    const { c, manager, snap, notices, writes } = fixture();
    let switches = 0;
    manager.isBusy = () => switches === 1 && now < 160;
    manager.setMode = async next => { if (++switches > 1) snap.mode = next; };
    await c.saveChainConfig(draft, 'fixture');
    assert.equal(switches, 2, 'retry the raced mode refusal');
    assert.equal(writes.length, 1);
    assert.equal(encryptions, 1);
    assert.deepEqual(notices, ['链式配置已保存']);
  }
  {
    const { c, manager, snap, notices } = fixture();
    manager.getLoadedNodes = () => [];
    c.subscriptions = [{ nodeCount: 12 }];
    manager.setMode = async () => { snap.lastError = 'mode refused'; };
    await c.saveChainConfig(draft, '');
    assert.match(notices[0], /应用失败：mode refused/, 'cold cache still requires the requested live mode');
  }
  {
    const { c, manager, snap, notices } = fixture();
    snap.mode = mode.CHAINED;
    manager.restartIfRunning = async () => { snap.state = state.ERROR; snap.lastError = 'invalid landing server'; return false; };
    manager.enableForStartup = async () => false;
    await c.saveChainConfig(draft, '');
    assert.match(notices[0], /应用失败：invalid landing server/);
  }
  {
    const { c, calls, notices, writes } = fixture();
    await c.saveChainConfig({ ...draft, landing: { ...draft.landing, port: 0 } }, '');
    assert.match(notices[0], /请填写有效的落地服务器和端口/);
    assert.deepEqual(writes, []);
    c.settings.saveChainAdvanced = async () => { throw new Error('disk unavailable'); };
    await c.saveChainConfig(draft, '');
    assert.deepEqual(calls, []);
    assert.equal(notices[1], '保存失败：disk unavailable');
    assert.equal(c.chainSaving, false);
  }
  for (const unchanged of [true, false]) {
    const { c, snap, calls, notices } = fixture();
    snap.mode = mode.CHAINED;
    if (unchanged) c.appliedChainConfigSignature = JSON.stringify(draft);
    await c.saveChainConfig(draft, '');
    assert.deepEqual(calls, unchanged ? ['mode'] : ['mode', 'restart']);
    assert.deepEqual(notices, ['链式配置已保存']);
  }
  for (const error of ['missing libmihomo_core.so\npassword=fixture', '']) {
    const { c, snap, manager, notices } = fixture();
    manager.setMode = async () => { snap.state = state.ERROR; snap.lastError = error; };
    manager.enableForStartup = async () => false;
    await c.saveChainConfig(draft, '');
    assert.match(notices[0], /链式配置已保存，应用失败：.+/);
    if (error) assert.match(notices[0], /libmihomo_core\.so/);
    assert.doesNotMatch(notices[0], /fixture|内核切换\/重启未完成|\n/);
    assert.equal(c.chainError, notices[0]);
    assert.equal(c.proxyRequired, true);
  }
  {
    const { c, snap, manager, notices } = fixture();
    manager.setMode = async () => { snap.state = state.ERROR; };
    manager.enableForStartup = async () => { snap.state = state.RUNNING; snap.mode = mode.CHAINED; return true; };
    await c.saveChainConfig(draft, '');
    assert.deepEqual(notices, ['链式配置已保存'], 'successful recovery uses the live mode');
  }
  {
    const { c, notices, calls, manager } = fixture();
    manager.isBusy = () => true;
    let latest;
    c.pauseProxyTransition = async () => {
      manager.isBusy = () => false;
      latest = c.saveChainConfig({ ...draft, enabled: false }, '');
    };
    await c.saveChainConfig(draft, '');
    await latest;
    assert.deepEqual(notices, ['链式配置已保存']);
    assert.deepEqual(calls, ['mode', 'restart']);
    assert.equal(c.chainConfig.enabled, false);
  }
  {
    const { c, manager, calls, notices } = fixture();
    manager.isBusy = () => true;
    c.pauseProxyTransition = async () => { c.disposed = true; c.lifecycleQueue.dispose(); };
    await c.saveChainConfig(draft, '');
    assert.deepEqual(calls, []);
    assert.deepEqual(notices, []);
  }
  console.log('PASS chain persistence, idle budget, live recovery, redacted failures and cancellation');
}

function checkRunner() {
  const smart = read('ui/advanced/SmartFilterPanel');
  const presets = smart.slice(smart.indexOf('ForEach(PREF_PRESETS'), smart.indexOf('\n            }', smart.indexOf('ForEach(PREF_PRESETS')));
  assert.match(presets, /\(preset: PrefPreset\) => preset\.label\)/,
    'preset chips use stable identity keys');
  assert.doesNotMatch(presets, /draftRev|isPrefSelected/,
    'preset key does not depend on draft or selection state');
  const runner = smart.slice(smart.indexOf('  runnerCard() {'), smart.indexOf('  prefChip('));
  const row = runner.match(/^      Row\([^\n]*\) \{\n        Text\('智能筛选'\)[\s\S]*?^      \}$/m)?.[0];
  assert.ok(row, 'title and action must share a Row');
  const [title, action] = row.split('        Button(');
  assert.match(title, /\.fontSize\(TITLE_SECTION\)\s*\.fontWeight\(WEIGHT_SEMI\)[\s\S]*?\.layoutWeight\(1\)/);
  assert.match(action, /^this\.screeningActive \? '停止筛选' : '开始筛选', \{ type: ButtonType.Normal \}/);
  for (const attr of ['fontSize(BUTTON_PRIMARY)', 'fontWeight(WEIGHT_MEDIUM)', 'height(BUTTON_PRIMARY_HEIGHT)',
    'borderRadius(BUTTON_PRIMARY_RADIUS)', 'padding(PRIMARY_INSETS)', 'clickEffect(', 'accessibilityText(',
    'readableForegroundOn(ProxyUiColors.danger(', 'ProxyUiColors.chipSelected(']) assert.ok(action.includes(attr), attr);
  assert.doesNotMatch(action, /\.width\('100%'\)|\.layoutWeight\(/);
  assert.doesNotMatch(smart, /一键智能筛选|PrimaryButton\(/);
  for (const text of ['Progress({', '推荐节点 · Top 3',
    'this.onApplyScreenedNode(node.name)', '应用筛选结果', 'this.onApplyResult()']) {
    assert.ok(runner.includes(text), text);
  }
  const poolCard = read('ui/advanced/PoolTargetCard');
  assert.doesNotMatch(runner, /后台自动补池/);
  assert.match(poolCard, /后台自动补池[\s\S]*?pending: this\.saving[\s\S]*?this\.onToggleAutoSilentScreen\(on\)/);
  assert.match(smart, /if \(this\.preferencesExpanded\)[\s\S]*?过滤无效节点[\s\S]*?仅原生[\s\S]*?多次验证[\s\S]*?保存偏好/);
  assert.match(smart, /this\.disposed \|\| epoch !== this\.lifecycleEpoch[\s\S]*?this\.preferencesExpanded = !this\.preferencesExpanded/);
  const handler = action.match(/\.onClick\(\(\) => \{([\s\S]*?)\n          \}\)/)[1];
  const Runner = compile(`class Harness { tap() { ${handler} } }`, { cloneFilterConfig: structuredClone });
  const events = [], draft = { preferredRegions: ['JP'] };
  const panel = Object.assign(new Runner(), {
    emitDraft() { events.push('draft'); return draft; },
    onStartScreening(config) { assert.notEqual(config, draft); assert.deepEqual(config, draft); events.push('start'); },
    onCancelScreening() { events.push('cancel'); }
  });
  panel.tap(); panel.screeningActive = true; panel.tap(); panel.disposed = true; panel.tap();
  assert.deepEqual(events, ['draft', 'start', 'cancel']);
  console.log('PASS compact same-row action, exact draft, stop and result controls');
}

function checkMotion() {
  const widgets = read('ui/proxy/ProxyUiWidgets');
  const frame = load('core/performance/FrameRateHelper', { '@kit.ArkGraphics2D': {}, '@kit.ArkUI': {}, '../constants/StorageKeys': {}, '../notifications/NotificationModels': {} });
  const curves = { responsiveSpringMotion: (response, damping) => ({ response, damping }) };
  const theme = load('ui/theme/DesignTokens', { '@kit.ArkUI': { curves }, '../../contracts/ProxyContracts': contracts,
    '../../core/performance/FrameRateHelper': frame });
  const animation = theme.dropdownAnimation();
  assert.equal(animation.expectedFrameRateRange.expected, 120);
  assert.equal(animation.expectedFrameRateRange.max, 120);
  assert.equal(animation.duration, theme.DROPDOWN_ANIM_MS);
  assert.deepEqual(animation.curve, { response: 0.3, damping: 0.9 });
  global.TransitionEffect = {
    OPACITY: { combine(move) { return { animation: options => ({ move, options }) }; } },
    translate: offset => offset
  };
  try {
    assert.deepEqual(theme.dropdownExpandTransition(), { move: { y: -8 }, options: animation });
  } finally { delete global.TransitionEffect; }
  assert.match(widgets, /sys\.symbol\.chevron_down[\s\S]*?\.rotate\(\{ angle: this\.isOpen \? 180 : 0 \}\)\s*\.animation\(dropdownAnimation\(\)\)/);
  assert.match(widgets, /DropdownChevron\(\{ isOpen: this\.isOpen, ink: this\.ink/);
  // The form, result and status inserts have no independent disclosure action.
  const panels = [
    ['proxy/ProxyTabView', ['scheduleExpanded'], 1],
    ['proxy/NetworkAutomationCard', ['expanded'], 3],
    ['proxy/NodeExplorerView', ['expanded', 'showTimedOut'], 2],
    ['advanced/ChainedProxyCard', ['landingExpanded', 'advancedExpanded'], 6],
    ['advanced/AutoSelectScoreCard', ['expanded'], 1],
    ['advanced/PoolTargetCard', ['expanded'], 1],
    ['advanced/SmartFilterPanel', ['preferencesExpanded'], 4],
    ['accounts/AccountTabView', [], 2],
    ['accounts/FingerprintDetailSheet', ['advancedExpanded'], 3],
    ['hub/CapsuleBackupPanel', ['diagExpanded'], 2],
    ['hub/ControlHubSheet', ['updateDrawerOpen'], 2],
    ['proxy/SubscriptionSheet', [], 5]
  ];
  for (const [file, fields, minimum] of panels) {
    const source = read('ui/' + file).replace(/\/\*[\s\S]*?\*\/|^\s*\/\/.*$/gm, '');
    const transitions = source.match(/\.clip\(true\)\s*\.transition\((?:dropdownExpandTransition\(\)|TransitionEffect\.translate\(\{ y: DROPDOWN_SLIDE_Y_VP \}\)\.animation\(dropdownAnimation\(\))\)/g) || [];
    assert.ok(transitions.length >= minimum, `${file} clipped reveals`);
    assert.doesNotMatch(source, /\.transition\(TransitionEffect\.OPACITY/,
      `${file} must not cross-fade collapsed content`);
    assert.doesNotMatch(source, /[▴▾]|TransitionEffect\.OPACITY\.animation|bypassVsyncCondition/, file);
    assert.match(source, /aboutToDisappear\(\): void \{[^}]*this\.disposed = true;[^}]*this\.lifecycleEpoch\+\+;/, file);
    assert.match(source, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/, file);
    for (const key of fields) {
      assert.match(source, new RegExp(`Dropdown(?:Label|Chevron)\\(\\{ isOpen: this\\.${key}\\b`), `${file} ${key}`);
      assert.match(source, new RegExp(`if \\(this\\.${key}\\b`), `${file} ${key} visibility`);
    }
    if (fields.length) assert.match(source, /(?:animateGuarded\(|animateAt120Hz\(this\.getUIContext\(\), )DROPDOWN_ANIM_MS/, file);
  }
  for (const file of ['advanced/SmartFilterPanel', 'proxy/ProxyTabView']) {
    const source = read('ui/' + file).replace(/\/\*[\s\S]*?\*\/|^\s*\/\/.*$/gm, '');
    assert.doesNotMatch(source, /\.transition\(dropdownExpandTransition\(\)\)/,
      `${file} must not use an opacity cross-fade`);
  }
  // Execute guarded animations with a callback deferred beyond disposal or reuse.
  for (const [file, methods, field] of [
    ['advanced/PoolTargetCard', ['toggleDetails'], 'expanded'],
    ['advanced/AutoSelectScoreCard', ['toggleDetails'], 'expanded'],
    ['advanced/ChainedProxyCard', ['toggleLandingEditor', 'animateGuarded', 'setLandingExpanded'], 'landingExpanded'],
    ['hub/ControlHubSheet', ['setUpdateDrawerOpen', 'animateDrawer'], 'updateDrawerOpen']
  ]) {
    let apply;
    const View = compile(`class Harness { ${blocks(read('ui/' + file), ...methods)} }`, {
      curves, DROPDOWN_ANIM_MS: theme.DROPDOWN_ANIM_MS, animateAt120Hz: frame.animateAt120Hz
    });
    const view = Object.assign(new View(), { [field]: false, lifecycleEpoch: 1, disposed: false,
      getUIContext: () => ({ animateTo(options, update) { assert.deepEqual(options, animation); apply = update; } }) });
    view[methods[0]](true); apply(); assert.equal(view[field], true, file);
    view[methods[0]](false); view.disposed = true; apply(); assert.equal(view[field], true, file);
    view.disposed = false; view.lifecycleEpoch++; apply(); assert.equal(view[field], true, file);
    view[methods[0]](false); apply(); assert.equal(view[field], false, file);
  }
  console.log('PASS shared 120 Hz slide, rotation, clipped panels and stale animation guards');
}

function checkActions() {
  const ui = path.join(root, 'ui');
  const sources = new Map();
  for (const file of fs.readdirSync(ui, { recursive: true }).filter(name => name.endsWith('.ets'))) {
    const source = fs.readFileSync(path.join(ui, file), 'utf8');
    sources.set(path.basename(file, '.ets'), source);
    assert.doesNotMatch(source, /\.bypassVsyncCondition\s*\(/, file);
    if (!file.endsWith('CapsuleBackupPanel.ets')) assert.doesNotMatch(source, /本地诊断日志/, file);
  }
  const actions = {
    ControlHubSheet: 'onToggleProxy onCheckAppUpdate onDismissAppUpdate onOpenUpdateUrl onNavCommand onClose',
    AccountTabView: 'onCreateProfile onClearSession onDeleteProfile onEditFingerprint onRegenerateFingerprint onRenameProfile onOpenSelfTest onOpenIncognito onSwitchProfile',
    FingerprintDetailSheet: 'onSave onRandomize onOpenSelfTest',
    ProxyTabView: 'onToggleProxy onSmartSelect onBatchTest onManageSubscriptions onRefreshSubscription onAutoScheduleChange onAutomationMasterToggle onAutomationBaseChange onAutomationSaveRule onAutomationDeleteRule onAutomationToggleRule onAutomationOverrideToggle onAutomationRunOnce onRequestAutoScreen onSelectNode onPingNode',
    NetworkAutomationCard: 'onSaveSsidRule onDeleteSsidRule onToggleSsidRule onMasterToggle onBaseActionChange onManualOverrideToggle onRunOnceNow',
    NodeExplorerView: 'onSelectNode onRequestAutoScreen onPingNode expandVisibleRows expandTimedOutRows',
    SubscriptionSheet: 'onRefreshSubscription onDeleteSubscription onAddSubscription onActivateSubscription onToggleSubscriptionEnabled onClose',
    AdvancedProxyTabView: 'onChainToggle onRunAttributionProbe onChainConfigChange onChainSave onPoolTargetSave onAutoSelectWeightsSave onStartScreening onCancelScreening onApplyResult onApplyScreenedNode onFilterConfigChange onFilterSave onToggleAutoSilentScreen',
    ChainedProxyCard: 'onChainToggle onRunAttributionProbe onConfigChange onSave saveNow runQuickImport',
    PoolTargetCard: 'onSave onToggleAutoSilentScreen', AutoSelectScoreCard: 'onSave',
    SmartFilterPanel: 'onSave onStartScreening onCancelScreening onApplyResult onApplyScreenedNode',
    CapsuleBackupPanel: 'onBack pickBackup unlockLegacy refreshDiagnostics copyDiagnostics clearDiagnostics',
    EdgeControlPill: 'onOpenHub onPositionCommitted'
  };
  for (const [component, names] of Object.entries(actions)) {
    for (const name of names.split(' ')) assert.ok(sources.get(component).includes(`this.${name}(`), `${component}.${name}`);
  }
  assert.match(sources.get('CapsuleBackupPanel'), /Text\('通用设置'\)[\s\S]+this\.diagnosticsCard\(\)/);
  assert.match(sources.get('AccountTabView'), /CapsuleBackupPanel\(\{/);
  const host = read('app/ShellPanels');
  for (const method of ['saveChainConfig', 'setChainEnabled', 'startSmartScreening', 'cancelSmartScreening',
    'applyScreeningResult', 'setAutoSilentScreenEnabled', 'setMinAliveThreshold', 'setAutoSelectScoreWeights',
    'saveFilterConfig', 'toggleProxy', 'selectNode', 'updateAutoSchedule', 'runAutomationNow', 'upsertSsidRule']) {
    assert.ok(host.includes(`this.coordinator?.${method}(`), method);
  }
  console.log('PASS capsule action bindings, general settings diagnostics and vsync invariants');
}

checkSaves().then(() => {
  checkRunner();
  checkMotion();
  checkActions();
}).catch(error => { console.error(error); process.exitCode = 1; });
