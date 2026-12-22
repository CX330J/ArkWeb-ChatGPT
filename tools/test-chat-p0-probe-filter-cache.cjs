'use strict';

// Source-contract regressions for the ChatGPT P0 probe/controller fixes.
const assert = require('node:assert/strict');
const fs = require('node:fs');

const native = fs.readFileSync('tools/mihomo/cshared_main.go', 'utf8');
const stopCoreIdx = native.indexOf('func stopCoreLocked()');
const initIdx = native.indexOf('func MihomoInit(', stopCoreIdx);
const startIdx = native.indexOf('func MihomoStart()', initIdx);
const stopIdx = native.indexOf('func MihomoStop()', startIdx);
const isRunningIdx = native.indexOf('func MihomoIsRunning()', stopIdx);
const stopCore = native.slice(stopCoreIdx, initIdx);
const start = native.slice(startIdx, stopIdx);
const stop = native.slice(stopIdx, isRunningIdx);
assert.match(start, /lifecycleMu\.Lock\(\)[\s\S]*?route\.(?:ReCreateServer|StartEmbedServer)\(&route\.Config\{/,
  'start serializes lifecycle work and recreates the controller');
assert.match(stopCore, /route\.StopEmbedServer\(\)[\s\S]*?controllerStarted\s*=\s*false[\s\S]*?executor\.Shutdown\(\)/,
  'stopCoreLocked closes the embedded controller, resets controllerStarted, and shuts down the executor');
assert.match(stop, /lifecycleMu\.Lock\(\)[\s\S]*?stopCoreLocked\(\)/,
  'stop serializes lifecycle work and delegates to stopCoreLocked');
console.log('PASS P0 controller lifecycle: serialized stop/recreate across standby restarts');

const constants = fs.readFileSync('entry/src/main/ets/proxy/core/ProxyConstants.ets', 'utf8');
const manager = fs.readFileSync('entry/src/main/ets/proxy/core/ProxyManager.ets', 'utf8');
assert.match(constants, /MANUAL_PROBE_TIMEOUT_MS: number = 5000/);
assert.match(manager, /const roundBudget: number = MANUAL_PROBE_TIMEOUT_MS;/g);
assert.match(manager, /const primaryBudget: number = Math\.max\(1, Math\.floor\(roundBudget \* 0\.65\)\)/);
assert.match(manager, /const MANUAL_AUTO_SELECT_PROBE_TIMEOUT_MS: number = FAST_PROBE_TIMEOUT_MS/,
  'shortlist pre-screening remains separate from final manual latency measurements');
console.log('PASS manual batch/single probes use a 5 s shared budget while shortlist probes stay fast');

const app = fs.readFileSync('entry/src/main/ets/app/AppCoordinator.ets', 'utf8');
const shell = fs.readFileSync('entry/src/main/ets/app/ShellPanels.ets', 'utf8');
const saveStart = app.indexOf('  saveFilterConfig(config: NodeFilterConfig): void {');
const persistStart = app.indexOf('  private scheduleFilterConfigPersist(', saveStart);
const transitionStart = app.indexOf('  private async runFilterConfigTransition(', persistStart);
const transitionEnd = app.indexOf('\n  /**', transitionStart);
assert.ok(saveStart >= 0 && persistStart > saveStart && transitionStart > persistStart && transitionEnd > transitionStart);
const save = app.slice(saveStart, persistStart);
const persist = app.slice(persistStart, transitionStart);
const transition = app.slice(transitionStart, transitionEnd);
assert.match(save, /this\.filterConfig = committed;[\s\S]*this\.filterDraft = this\.cloneFilterConfig\(committed\)[\s\S]*this\.publish\(\)/,
  'committed and draft values publish synchronously');
assert.doesNotMatch(save, /await |lifecycleQueue\.enqueue/,
  'the save callback cannot await disk flush or enqueue display preferences');
assert.match(persist, /filterPersistRevision[\s\S]*putStringDurable[\s\S]*FILTER_PERSIST_DEBOUNCE_MS/,
  'preference writes are coalesced and revision guarded in the background');
assert.doesNotMatch(transition, /putStringDurable/,
  'the proxy lifecycle lane only applies a changed chained-routing config');
assert.match(shell, /onFilterSave:[\s\S]*this\.coordinator\?\.saveFilterConfig\(/,
  'ShellPanels forwards the callback without awaiting persistence');
const passivePolicy = manager.slice(manager.indexOf('  updateAutoSilentScreenPolicy('),
  manager.indexOf('  isAutoSilentScreenEnabled()', manager.indexOf('  updateAutoSilentScreenPolicy(')));
assert.doesNotMatch(passivePolicy, /schedulePostBootSilentWarmup|clearPostBootSilentWarmup|silentPolicyRevision/,
  'saved screening policy does not start or cancel a probe pass');
console.log('PASS filter save projects immediately, coalesces persistence and skips proxy work for display/screening-only changes');

const sheet = fs.readFileSync('entry/src/main/ets/ui/proxy/SubscriptionSheet.ets', 'utf8');
const toggleStart = sheet.indexOf('  private onPoolToggle(');
const armStart = sheet.indexOf('  private armPoolOptimisticTimer(', toggleStart);
const armEnd = sheet.indexOf('\n  /**', armStart);
assert.ok(toggleStart >= 0 && armStart > toggleStart && armEnd > armStart);
const toggle = sheet.slice(toggleStart, armStart);
const arm = sheet.slice(armStart, armEnd);
assert.match(sheet, /const POOL_OPTIMISTIC_TIMEOUT_MS: number = 2000;/);
assert.match(toggle, /this\.armPoolOptimisticTimer\(\);\s*this\.onToggleSubscriptionEnabled\(/,
  'the pool tap arms a safety timer before notifying the host');
assert.match(arm, /this\.disposed \|\| epoch !== this\.lifecycleEpoch[\s\S]*this\.poolSelectionLocal = false[\s\S]*this\.poolEnabledIds = \[\][\s\S]*POOL_OPTIMISTIC_TIMEOUT_MS/,
  'an unanswered pool flip reverts to the host list after 2 s');
assert.match(sheet, /private onEnabledIdsChanged\(\): void \{\s*this\.clearPoolOptimisticTimer\(\);/,
  'a host echo retires the safety timer');
const enabledStart = app.indexOf('  async setSubscriptionEnabled(');
const enabledEnd = app.indexOf('\n  // ----', enabledStart);
const enabledBody = app.slice(enabledStart, enabledEnd);
assert.match(enabledBody, /const rejected: boolean = failed \|\|[\s\S]*ProxyTransitionOutcome\.BUSY[\s\S]*ProxyTransitionOutcome\.FAILED/);
assert.match(enabledBody, /if \(rejected\) \{[\s\S]*this\.enabledSubscriptionIds = this\.enabledSubscriptionIds\.slice\(\);[\s\S]*\}\s*this\.publish\(\);/,
  'BUSY/FAILED republishes a fresh host array so the sheet @Watch fires');
console.log('PASS chained-pool toggle reverts on BUSY/FAILED via fresh host array and 2 s safety timer');

// Execute the production methods with fake timers and a BUSY/FAILED queue.
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
function members(source, signatures) {
  return signatures.map((signature) => {
    const begin = source.indexOf(signature);
    assert.ok(begin >= 0, 'production method exists: ' + signature);
    const parsed = ts.createSourceFile('m.ts', 'class H {\n' + source.slice(begin), ts.ScriptTarget.Latest, true);
    return parsed.statements[0].members[0].getText(parsed);
  });
}
function build(name, methods, bindings) {
  const js = ts.transpileModule('class ' + name + ' {\n' + methods.join('\n') + '\n}',
    { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText;
  return new Function(...Object.keys(bindings), js + '\nreturn ' + name + ';')(...Object.values(bindings));
}
const timers = new Map();
let timerSeq = 0;
const Sheet = build('Sheet', members(sheet, ['  private armPoolOptimisticTimer(',
  '  private clearPoolOptimisticTimer(', '  private onEnabledIdsChanged(']), {
  POOL_OPTIMISTIC_TIMEOUT_MS: 2000,
  setTimeout: (fn, ms) => { timers.set(++timerSeq, { fn, ms }); return timerSeq; },
  clearTimeout: (id) => { timers.delete(id); }
});
const view = Object.assign(new Sheet(), { disposed: false, lifecycleEpoch: 1, poolOptimisticTimer: -1,
  poolSelectionLocal: true, poolEnabledIds: ['a', 'b'] });
view.armPoolOptimisticTimer();
assert.equal(timers.size, 1);
assert.equal([...timers.values()][0].ms, 2000);
[...timers.values()][0].fn();
assert.equal(view.poolSelectionLocal, false, 'timeout retires the optimistic pool copy');
assert.deepEqual(view.poolEnabledIds, []);
assert.equal(view.poolOptimisticTimer, -1);
timers.clear();
Object.assign(view, { poolSelectionLocal: true, poolEnabledIds: ['a'] });
view.armPoolOptimisticTimer();
view.onEnabledIdsChanged();
assert.equal(timers.size, 0, 'host echo clears the pending safety timer');
assert.equal(view.poolSelectionLocal, false);
view.armPoolOptimisticTimer();
view.lifecycleEpoch++;
Object.assign(view, { poolSelectionLocal: true });
[...timers.values()][0].fn();
assert.equal(view.poolSelectionLocal, true, 'a stale lifecycle epoch never mutates state');

const outcome = { DONE: 'done', BUSY: 'busy', FAILED: 'failed', SUPERSEDED: 'superseded' };
const Coordinator = build('Coordinator', members(app, ['  async setSubscriptionEnabled(']), {
  PROXY_LANE_SUBSCRIPTION_ENABLED: 'sub-enabled:', TAG: 'test', ProxyTransitionOutcome: outcome,
  proxyTransitionDone: () => ({ outcome: outcome.DONE, error: '' }),
  proxyTransitionBusy: () => ({ outcome: outcome.BUSY, error: '' }),
  proxyTransitionFailed: (error) => ({ outcome: outcome.FAILED, error }),
  CoreServices: { logger: { warn() {} } }, toUserFacingProxyError: (text) => text
});
(async () => {
  for (const [label, busy, throws] of [['BUSY', true, false], ['FAILED', false, true]]) {
    const hostIds = ['a'];
    const published = [];
    const toasts = [];
    const c = Object.assign(new Coordinator(), {
      disposed: false, enabledSubscriptionIds: hostIds,
      lifecycleQueue: {
        enqueue: async (lane, tag, task) => ({ seq: 1, result: await task(1) }),
        isSupersededInLane: () => false
      },
      proxyManager: {
        isBusy: () => busy, getSnapshot: () => ({ lastError: '' }),
        setSubscriptionEnabled: async () => { if (throws) throw new Error('persist'); }
      },
      refreshProxyData() {}, toast: (text) => toasts.push(text),
      publish() { published.push(this.enabledSubscriptionIds); }
    });
    await c.setSubscriptionEnabled('b', true);
    assert.equal(toasts.length, 1, label + ' surfaces one toast');
    assert.notEqual(c.enabledSubscriptionIds, hostIds, label + ' publishes a fresh array identity');
    assert.deepEqual(c.enabledSubscriptionIds, ['a'], label + ' keeps the host membership unchanged');
    assert.equal(published[published.length - 1], c.enabledSubscriptionIds);
  }
  console.log('PASS runtime: pool safety timer, host echo, stale epoch and BUSY/FAILED fresh-array revert');
})().catch((err) => { console.error(err); process.exitCode = 1; });
