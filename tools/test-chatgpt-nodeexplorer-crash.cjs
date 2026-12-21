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

function compileNodeDataSource() {
  const rowStart = source.indexOf('@Observed\nclass NodeExplorerRowModel {');
  const rowEnd = source.indexOf('\n@Component\nstruct NodeExplorerLazyRow', rowStart);
  const sourceStart = source.indexOf('export class NodeExplorerDataSource implements IDataSource {');
  const sourceEnd = source.indexOf('\nexport function nodePoolSummary', sourceStart);
  assert.ok(rowStart >= 0 && rowEnd > rowStart, 'observed row model bounds found');
  assert.ok(sourceStart >= 0 && sourceEnd > sourceStart, 'data source bounds found');
  const declarations = source.slice(rowStart, rowEnd).replace('@Observed\n', '') + '\n' +
    source.slice(sourceStart, sourceEnd).replace('export class NodeExplorerDataSource',
      'class NodeExplorerDataSource');
  const output = ts.transpileModule(declarations + '\nreturn NodeExplorerDataSource;', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  return Function(output)();
}

function compileNodePartition() {
  const modelFile = path.resolve(__dirname,
    '../entry/src/main/ets/ui/proxy/NodeListModel.ets');
  const modelSource = fs.readFileSync(modelFile, 'utf8').replace(/\r/g, '');
  const start = modelSource.indexOf('export function partitionNodeRows(');
  const end = modelSource.indexOf('\n}', start) + 2;
  assert.ok(start >= 0 && end > start, 'node partition helper bounds found');
  const declaration = modelSource.slice(start, end)
    .replace('export function partitionNodeRows', 'function partitionNodeRows');
  const output = ts.transpileModule(declaration + '\nreturn partitionNodeRows;', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  return Function('compareNodeNames', output)((left, right) => left.localeCompare(right));
}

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
const NodeExplorerDataSource = compileNodeDataSource();
const partitionNodeRows = compileNodePartition();

{
  const filtered = Array.from({ length: 221 }, (_, index) => ({
    name: 'node-' + index.toString().padStart(3, '0'), delayMs: -1
  }));
  const partition = partitionNodeRows(filtered, false);
  assert.equal(partition.primaryRows.length, 221, 'filtered primary count remains independent of page size');
  const firstPage = partition.primaryRows.slice(0, 40).map((node, index) => ({
    nodeName: node.name,
    sourceName: node.name,
    delayText: index.toString() + ' ms',
    badgeText: 'US',
    active: false
  }));
  const preloaded = new NodeExplorerDataSource();
  preloaded.replaceAll(firstPage);
  let lateReloads = 0;
  preloaded.registerDataChangeListener({
    onDataReloaded: () => { lateReloads++; },
    onDataAdd: () => {},
    onDataDelete: () => {},
    onDataChange: () => {}
  });
  assert.equal(preloaded.totalCount(), 40, 'a source populated before List mount exposes its first page');
  assert.equal(lateReloads, 0, 'mounting after publication does not rely on a missed reload callback');
}

{
  const dataSource = new NodeExplorerDataSource();
  let reloads = 0;
  dataSource.registerDataChangeListener({
    onDataReloaded: () => { reloads++; },
    onDataAdd: () => {},
    onDataDelete: () => {},
    onDataChange: () => {}
  });
  const rows = Array.from({ length: 222 }, (_, index) => ({
    nodeName: 'node-' + index.toString(),
    sourceName: 'Region ' + index.toString(),
    delayText: index.toString() + ' ms',
    badgeText: 'US',
    active: index === 0
  }));
  dataSource.replaceAll(rows);
  assert.equal(dataSource.totalCount(), 222, 'all 222 rows publish into LazyForEach');
  assert.equal(reloads, 1, 'bulk publication reloads the registered LazyForEach listener');
  for (let index = 0; index < rows.length; index++) {
    assert.equal(dataSource.getData(index), rows[index], 'row ' + index.toString() + ' remains addressable');
  }
  assert.equal(dataSource.getData(999), rows[221], 'late out-of-range request resolves to a populated row');
  assert.equal(dataSource.getData(-1), rows[0], 'negative transient index resolves to a populated row');
  assert.match(source, /LazyForEach\(this\.primarySource,[\s\S]*?ListItem\(\)\s*\{\s*NodeExplorerLazyRow\(\{/,
    'the primary LazyForEach mounts its row component directly under ListItem');
  assert.doesNotMatch(source, /this\.nodeRow\(model\)/,
    'the LazyForEach item tree does not route through a parent Builder');
  assert.match(source, /height\(Math\.min\(420, this\.visibleRows\.length \* 60\)\)/,
    'the primary List viewport follows the published row window');
  assert.match(source, /height\(Math\.min\(360, this\.visibleTimedOutRows\.length \* 60\)\)/,
    'the timed-out List viewport follows its published row window');
  for (const field of ['badgeText', 'displayName', 'delayText', 'active']) {
    assert.match(source, new RegExp('this\\.model\\.' + field),
      'node row renders the ' + field + ' visual field');
  }
}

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
