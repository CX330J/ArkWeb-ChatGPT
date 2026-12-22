'use strict';

// Run the production methods with a synchronous @Link watch and a deferred
// animateTo callback. No HarmonyOS runtime or device is needed.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const read = file => fs.readFileSync(path.join(__dirname, '../entry/src/main/ets', file), 'utf8');
const app = read('app/AppCoordinator.ets');
const panels = read('app/ShellPanels.ets');
const hub = read('ui/hub/ControlHubSheet.ets');
const pill = read('ui/shell/EdgeControlPill.ets');
const host = panels.split('export struct ControlHubModalHost {')[1].split('\n}')[0];

function blocks(source, ...names) {
  return names.map(name => {
    const match = source.match(new RegExp(`^( *)(?:export )?(?:function |private )?${name}\\([\\s\\S]*?^\\1}`, 'm'));
    assert.ok(match, `missing ${name}`);
    return match[0].replace(/^export /, '');
  }).join('\n');
}

function compile(code, dependencies) {
  const result = ts.transpileModule(code, {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }, reportDiagnostics: true
  });
  assert.deepEqual(result.diagnostics, []);
  return new Function(...Object.keys(dependencies), result.outputText + '\nreturn Harness;')(
    ...Object.values(dependencies));
}

const Coordinator = compile(`
  ${blocks(app, 'buildDefaultProxySnapshot', 'stabilizeTraffic', 'stabilizeAttribution',
    'copyProxySnapshot', 'shouldPollLiveTraffic')}
  class Harness {
    proxySnapshot = buildDefaultProxySnapshot();
    listeners = [];
    subs = null;
    pendingStorageRestoreScript = '';
    ${blocks(app, 'withActiveSubscription', 'refreshTrafficTick', 'subscribe', 'buildSnapshot', 'publish')}
  }`, {
  ProxyRuntimeState: { IDLE: 0, RUNNING: 1 }, ProxyMode: { DIRECT: 0 },
  HopAttributionStatus: { UNKNOWN: 0 }, DEFAULT_MIXED_PORT: 7890, DEFAULT_CONTROLLER_PORT: 9090
});

function checkProjection() {
  const c = new Coordinator();
  const original = c.proxySnapshot;
  const source = structuredClone(original);
  for (const key of ['verifiedExitReady', 'gateReason', 'networkTransitionPending',
    'approvedDirectNetworkId', 'pipelinedSwitchTick']) delete source[key];
  assert.equal(c.withActiveSubscription(source), original, 'omitted defaults must reuse the projection');

  // Vary every scalar independently, including route/gate signals and every
  // field of the mutable traffic and attribution records.
  for (const group of ['', 'traffic', 'attribution']) {
    for (const [key, value] of Object.entries(group ? original[group] : original)) {
      if (typeof value === 'object') continue;
      const input = structuredClone(original);
      const change = typeof value === 'boolean' ? !value : value + 1;
      (group ? input[group] : input)[key] = change;
      const next = c.withActiveSubscription(input);
      assert.notEqual(next, original, `${group}.${key}`);
      assert.deepEqual(next, input);
      for (const nested of ['traffic', 'attribution']) {
        assert.equal(next[nested] === original[nested], nested !== group, nested);
      }
      c.proxySnapshot = next;
      assert.equal(c.withActiveSubscription(structuredClone(input)), next, `duplicate ${key}`);
      if (group) {
        input[group][key] = value;
        assert.equal(next[group][key], change, 'manager mutation leaked into an old publish');
        assert.notEqual(c.withActiveSubscription(input), next, `missed in-place change to ${key}`);
      }
      c.proxySnapshot = original;
    }
  }
  c.subs = { getActiveId: () => 'saved' };
  c.proxySnapshot = c.withActiveSubscription(source);
  assert.equal(c.proxySnapshot.activeSubscriptionId, 'saved');
  assert.equal(source.activeSubscriptionId, '');
  assert.equal(c.withActiveSubscription(source), c.proxySnapshot, 'compare the resolved subscription ID');
  console.log('PASS stable proxy projection, field changes and detached manager records');
}

const HubTab = { ACCOUNTS: 0, PROXY: 1, ADVANCED: 2 };
const slots = ['accountsTabBuilder', 'proxyTabBuilder', 'advancedTabBuilder'];

async function checkFanout() {
  // The JS harness invokes builders explicitly. ArkUI needs independent
  // observed inputs to schedule just the builder whose snapshot changed.
  for (const field of ['accountsUi', 'proxyUi', 'advancedUi']) {
    assert.match(host, new RegExp(`@State private ${field}: AppUiSnapshot`));
  }
  const c = new Coordinator();
  let traffic = { ...c.proxySnapshot.traffic };
  Object.assign(c, {
    hubVisible: true, isAppForeground: () => true, trafficRefreshTimerId: -1,
    proxyManager: { refreshTraffic: async () => traffic, manualProbeResumeText: () => '已测 3/4' }, syncTrafficRefresh() {},
    chainConfig: { enabled: false }, activeProfile: { id: 'a' }, updateState: {}
  });
  c.proxySnapshot = c.withActiveSubscription({ ...c.proxySnapshot, state: 1 });
  c.publish();
  let sheet;
  const inputs = [];
  const Host = compile(`class Harness {
    ${host.slice(host.indexOf('@State private ui:')).replace(/@State |@Builder/g, '')}
  }`, {
    HubTab, buildDefaultAppUiSnapshot: () => ({}), ControlHubSheet: props => { sheet = props; },
    AccountTabHost: props => { inputs[0] = props.ui; },
    ProxyTabHost: props => { inputs[1] = props.ui; },
    AdvancedTabHost: props => { inputs[2] = props.ui; }
  });
  const watch = host.match(/@Link\s+@Watch\('(\w+)'\)\s+currentTab: HubTab/);
  assert.ok(watch, 'host must catch page and sheet tab changes without waiting for a publish');
  const view = new Host();
  view.coordinator = c;
  view.currentTab = HubTab.PROXY;
  view.aboutToAppear();
  view.build();
  function renderSlots() {
    for (const slot of slots) sheet[slot]();
    assert.equal(inputs[view.currentTab], c.snapshot);
  }
  renderSlots();
  assert.match(panels, /ProxyTabView\(\{\s*snapshot: this\.ui\.proxySnapshot,/);
  const changeTab = tab => {
    view.currentTab = tab;
    view[watch[1]]();
    renderSlots();
  };
  changeTab(HubTab.ADVANCED);
  changeTab(HubTab.ACCOUNTS);
  for (const tab of [HubTab.ACCOUNTS, HubTab.PROXY, HubTab.ADVANCED, HubTab.PROXY]) {
    if (tab !== view.currentTab) changeTab(tab);
    const before = inputs.slice();
    function checkVisibleOnly() {
      view.build();
      renderSlots();
      assert.equal(sheet.proxySnapshot, c.proxySnapshot);
      assert.equal(sheet.activeProfile, c.activeProfile);
      assert.equal(sheet.updateState, c.updateState);
      for (const other of [0, 1, 2]) {
        if (other !== tab) assert.equal(inputs[other], before[other], `hidden ${slots[other]} changed`);
      }
    }
    for (const key of Object.keys(traffic)) {
      traffic = { ...traffic, [key]: traffic[key] + 1 };
      c.refreshTrafficTick();
      await new Promise(setImmediate);
      checkVisibleOnly();
      assert.deepEqual(inputs[tab].proxySnapshot.traffic, traffic);
    }
    const last = c.snapshot;
    c.refreshTrafficTick();
    await new Promise(setImmediate);
    assert.equal(c.snapshot, last, 'unchanged traffic should not publish');
    c.batchTestStatusText = `batch-${tab}`;
    c.activeProfile = { id: `profile-${tab}` };
    c.updateState = { checking: tab === HubTab.PROXY };
    c.publish();
    checkVisibleOnly();
    assert.equal(inputs[tab].proxySnapshot, last.proxySnapshot);
    assert.equal(inputs[tab].batchTestStatusText, `batch-${tab}`);
    assert.equal(inputs[tab].batchResumeText, c.batchTesting ? '' : '已测 3/4');
  }
  view.aboutToDisappear();
  assert.equal(c.listeners.length, 0);
  console.log('PASS visible tab and header stay live, hidden props freeze and catch up on switch');
}

function checkSegments() {
  let animations = 0;
  let nextTimerId = 0;
  const timers = new Map();
  const scheduleTimeout = (callback, delay) => {
    assert.equal(delay, 16, 'tab mounts wait for the current UI frame');
    nextTimerId++;
    timers.set(nextTimerId, callback);
    return nextTimerId;
  };
  const flushTimers = () => {
    const callbacks = Array.from(timers.values());
    timers.clear();
    for (const callback of callbacks) callback();
  };
  const Sheet = compile(`
    ${blocks(hub, 'hubTabIndex', 'computeSegmentThumbOffsetPercent')}
    class Harness {
      ${blocks(hub, 'aboutToAppear', 'aboutToDisappear', 'onCurrentTabChanged', 'markTabVisited',
        'scheduleTabMount', 'flushPendingTabMount', 'clearPendingTabMount', 'measuredReady',
        'segmentThumbPosition', 'segmentThumbTranslateX', 'selectTab')}
    }`, {
    HubTab, HUB_TAB_COUNT: 3, SEGMENT_THUMB_ORIGIN: { x: 0, y: 0 }, TAB_SWITCH_ANIM_MS: 180,
    setTimeout: scheduleTimeout, clearTimeout: timerId => timers.delete(timerId),
    curves: { responsiveSpringMotion() {} }, animateAt120Hz(ctx, ms, curve, apply) { animations++; apply(); }
  });
  for (const start of [HubTab.PROXY, HubTab.ADVANCED]) {
    const sheet = Object.assign(new Sheet(), {
      currentTab: start, segmentTrackInnerWidthVp: 0, getUIContext() {},
      visitedAccounts: false, visitedProxy: false, visitedAdvanced: false,
      pendingVisitedAccounts: false, pendingVisitedProxy: false, pendingVisitedAdvanced: false,
      tabMountTimer: -1, disposed: false, lifecycleEpoch: 0
    });
    sheet.aboutToAppear();
    assert.equal(sheet.visitedProxy || sheet.visitedAdvanced, false,
      'initial tab content waits until after the sheet frame');
    flushTimers();
    assert.equal(sheet.segmentThumbPosition().x, start === HubTab.PROXY ? '33.33%' : '66.67%');
    assert.equal(sheet.segmentThumbTranslateX(), 0);
    sheet.selectTab(3 - start);
    sheet.onCurrentTabChanged();
    assert.equal(animations, 0);
    assert.equal(sheet.currentTab, 3 - start);
    flushTimers();
    sheet.segmentTrackInnerWidthVp = 360;
    assert.equal(sheet.segmentThumbPosition().x, 0);
    assert.equal(sheet.segmentThumbTranslateX(), (3 - start) * 120);
    sheet.selectTab(HubTab.ACCOUNTS);
    sheet.onCurrentTabChanged();
    flushTimers();
    assert.ok(sheet.visitedAccounts && sheet.visitedProxy && sheet.visitedAdvanced);
    assert.equal(animations, 1);
    animations = 0;
  }
  const remount = Object.assign(new Sheet(), {
    currentTab: HubTab.PROXY, segmentTrackInnerWidthVp: 0, getUIContext() {},
    visitedAccounts: false, visitedProxy: false, visitedAdvanced: false,
    pendingVisitedAccounts: false, pendingVisitedProxy: false, pendingVisitedAdvanced: false,
    tabMountTimer: -1, disposed: false, lifecycleEpoch: 0
  });
  remount.aboutToAppear();
  assert.equal(timers.size, 1, 'first-open mount is queued once');
  remount.aboutToDisappear();
  assert.equal(timers.size, 0, 'dismissal cancels a pending first-open mount');
  remount.aboutToAppear();
  flushTimers();
  assert.equal(remount.visitedProxy, true, 'reopen schedules a fresh lifecycle-safe mount');
  assert.match(hub, /onClick\(\(\) => \{\s*this\.selectTab\(tab\);/);
  assert.equal((hub.match(/\.visibility\(this\.currentTab === HubTab\.\w+ \? Visibility\.Visible : Visibility\.None\)/g) || []).length, 3);
  console.log('PASS lazy mounted tabs, direct-open thumb anchors and measured-only glide');
}

function checkIme() {
  const pending = [];
  let boosts = 0, disposals = 0, writes = 0, top = 400;
  const Pill = compile(`class Harness {
    ${blocks(pill, 'aboutToAppear', 'aboutToDisappear', 'onImeHeightChanged')}
  }`, {
    Curve: {}, PILL_ANIM_MS: 180, FRAME_RATE_120HZ: {},
    DisplaySync120HzBooster: class {
      boostFor(ms) { assert.equal(ms, 450); boosts++; }
      dispose() { disposals++; }
    }
  });
  const view = Object.assign(new Pill(), {
    lifecycleEpoch: 0, imeBooster: null, fabTopVp: 400, ime: 0,
    restorePersistedPosition() {}, clearAutoCollapse() {},
    onPillFadeChanged() { this.fadeMounted = true; },
    cancelPillFade() { this.fadeMounted = false; },
    imeHeightVp() { assert.ok(!this.disposed); return this.ime; },
    renderedTop(y) { assert.ok(!this.disposed); return y - this.ime; },
    getUIContext: () => ({ animateTo: (_, apply) => pending.push(apply) })
  });
  Object.defineProperty(view, 'displayTopVp', { get: () => top, set(value) { top = value; writes++; } });
  view.aboutToAppear();
  assert.equal(view.fadeMounted, true);
  view.ime = 100;
  view.onImeHeightChanged();
  view.onImeHeightChanged();
  pending.shift()();
  pending.shift()();
  assert.deepEqual([top, writes, boosts], [300, 1, 1]);
  view.ime = 150;
  view.onImeHeightChanged();
  view.onImeHeightChanged();
  view.aboutToDisappear();
  assert.equal(view.fadeMounted, false);
  assert.equal(view.imeBooster, null);
  assert.equal(view.imeWasVisible, false);
  assert.equal(disposals, 1);
  view.onImeHeightChanged();
  pending.shift()();
  view.aboutToAppear();
  pending.shift()();
  assert.deepEqual([top, writes, pending.length], [300, 1, 0], 'late callback after disposal or remount');
  view.ime = 0;
  view.onImeHeightChanged();
  pending.shift()();
  assert.deepEqual([top, writes, boosts, view.fabTopVp], [400, 2, 2, 400]);
  console.log('PASS IME disposal, remount epoch, equality guard and boost reset');
}

async function main() {
  for (const source of [app, panels, hub, pill]) assert.doesNotMatch(source, /\.bypassVsyncCondition\s*\(/);
  checkProjection();
  await checkFanout();
  checkSegments();
  checkIme();
}

main().catch(error => { console.error(error); process.exitCode = 1; });
