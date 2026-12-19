'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.ARKWEB_TYPESCRIPT ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript');

const file = path.resolve(__dirname,
  '../entry/src/main/ets/ui/proxy/NodeExplorerView.ets');
const source = fs.readFileSync(file, 'utf8').replace(/\r/g, '');
const proxyTab = fs.readFileSync(path.resolve(__dirname,
  '../entry/src/main/ets/ui/proxy/ProxyTabView.ets'), 'utf8').replace(/\r/g, '');

function methodBody(start, end) {
  const from = source.indexOf(start);
  const to = source.indexOf(end, from + start.length);
  assert.ok(from >= 0 && to > from, 'method bounds found: ' + start);
  return source.slice(from, to);
}

function compilePublish() {
  const method = methodBody('private publishVisibleWindows(): void {',
    'private updateRowModels(')
    .replace('private publishVisibleWindows(): void {',
      'function publishVisibleWindows() {');
  const output = ts.transpileModule(method + '\nreturn publishVisibleWindows;', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  return Function('sliceVisibleWindow', output)((rows, count) =>
    count <= 0 ? [] : rows.slice(0, count));
}

function baseView() {
  return {
    primaryRowsAll: [],
    visibleCount: 1,
    timedOutRows: [],
    timedOutVisibleCount: 1,
    visibleRowsKeys: [],
    visibleTimedOutRowsKeys: [],
    visibleRows: undefined,
    visibleTimedOutRows: undefined,
    rowModels: new Map(),
    windowRowIdentities: () => [],
    windowRowKeys: () => [],
    windowKeysEqual: () => false,
    updateRowModels: () => undefined
  };
}

const publishVisibleWindows = compilePublish();

assert.match(source, /return this\.primarySource\?\.snapshot\(\) \?\? \[\]/,
  'primary source snapshot has an empty-array fallback');
assert.match(source, /return this\.timeoutSource\?\.snapshot\(\) \?\? \[\]/,
  'timed-out source snapshot has an empty-array fallback');
assert.match(source, /const visibleRows: Array<NodeExplorerRowModel> = this\.visibleRows \?\? \[\]/,
  'publish path guards an undefined primary window');
assert.match(source,
  /const visibleTimedOutRows: Array<NodeExplorerRowModel> = this\.visibleTimedOutRows \?\? \[\]/,
  'publish path guards an undefined timed-out window');

assert.doesNotThrow(() => publishVisibleWindows.call(baseView()),
  'first publish tolerates undefined visible windows');

const duplicateView = baseView();
duplicateView.primaryRowsAll = [{ name: 'same' }, { name: 'same' }];
duplicateView.windowRowIdentities = () => ['same', 'same'];
duplicateView.windowRowKeys = (_rows, prefix) => [prefix + 'same', prefix + 'same-1'];
duplicateView.updateRowModels = () => [
  { nodeName: 'same' },
  { nodeName: '$#1:same' }
];
duplicateView.rowModels.set('same', { nodeName: 'same' });
duplicateView.rowModels.set('$#1:same', { nodeName: '$#1:same' });
duplicateView.rowModels.set('stale', { nodeName: 'stale' });
publishVisibleWindows.call(duplicateView);
assert.deepEqual([...duplicateView.rowModels.keys()].sort(), ['$#1:same', 'same'],
  'retention uses the stable model key stored in nodeName');

assert.match(source, /if \(model\.nodeName !== key\) \{ model\.nodeName = key; \}/,
  'row model stores the same identity key used by the retention pass');

function extractMethod(text, start, end) {
  const from = text.indexOf(start);
  const to = text.indexOf(end, from + start.length);
  assert.ok(from >= 0 && to > from, 'method bounds found: ' + start);
  return text.slice(from, to);
}

const heroMethod = extractMethod(proxyTab, '  private heroCardModel(): HeroCardModel {',
  '\n  @Builder\n  subscriptionBar()')
  .replace('  private heroCardModel(): HeroCardModel {', 'function heroCardModel() {');
const heroDependencies = {
  ProxyRuntimeState: { IDLE: 'idle', STARTING: 'starting', RUNNING: 'running', STOPPING: 'stopping' },
  ProxyMode: { DIRECT: 'direct', STANDARD: 'standard', CHAINED: 'chained' },
  hasVerifiedProxyRoute: snapshot => snapshot.verifiedExitReady === true,
  isProxyStatusTransitional: () => false,
  ProxyUiColors: { neutralSurfaceAlt: () => '', neutralText: () => '', danger: () => '' },
  resolveHeroProxyStateText: () => '', heroModeLabel: () => '', heroNodeText: (_mode, node) => node,
  formatDelayText: () => '', delayStatusFill: () => '', readableForegroundOn: () => '',
  formatByteSize: bytes => bytes === 0 ? '0 B' : bytes.toString() + ' B',
  stripInvisibleTwFlag: value => value, toUserFacingProxyError: value => value,
  heroStateColor: () => '', SELECTION_BUSY_ERROR: 'busy'
};
const heroFactory = Function(...Object.keys(heroDependencies),
  ts.transpileModule(heroMethod + '\nreturn heroCardModel;', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText)(...Object.values(heroDependencies));
const hero = Object.assign({}, {
  snapshot: {
    state: 'idle', mode: 'standard', activeNode: 'manual-node', activeDelayMs: 0,
    traffic: { uploadBytes: 198500, downloadBytes: 52200, activeConnections: 20 },
    lastError: ''
  },
  darkMode: false, nodes: [], subscriptions: [], batchTesting: false, autoSelecting: false,
  chainConfigured: false, isChainedMode: false, landingDisplayName: '', batchResumeText: '',
  batchTestStatusText: '', heroChainedConfigured: () => false, progressStatusText: () => '',
  formatDelayText: () => ''
});
const projectHero = heroFactory.bind(hero);
function assertCounters(state, traffic, connections, nodeText) {
  hero.snapshot.state = state;
  const model = projectHero();
  assert.equal(model.trafficText, traffic, state + ' traffic projection');
  assert.equal(model.connectionsText, connections, state + ' connection projection');
  assert.equal(model.nodeText, nodeText, state + ' keeps selected-node display');
}
assertCounters('idle', '↑ 0 B  ↓ 0 B', '0 连接', 'manual-node');
assertCounters('stopping', '↑ 0 B  ↓ 0 B', '0 连接', 'manual-node');
assertCounters('starting', '↑ 198500 B  ↓ 52200 B', '20 连接', 'manual-node');
assertCounters('running', '↑ 198500 B  ↓ 52200 B', '20 连接', 'manual-node');
assert.match(proxyTab, /const showLiveCounters: boolean = running \|\| snapshot\.state === ProxyRuntimeState\.STARTING;/);
console.log('PASS NodeExplorer first-open/duplicate-key retention and stopped-session counters');
