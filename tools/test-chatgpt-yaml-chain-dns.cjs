'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
let ts;
for (const candidate of [
  process.env.TYPESCRIPT_PATH,
  'typescript',
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js'
].filter(Boolean)) {
  try {
    ts = require(candidate);
    break;
  } catch (error) {
    if (candidate === process.env.TYPESCRIPT_PATH) throw error;
  }
}
if (!ts) throw Error('TypeScript is required; set TYPESCRIPT_PATH if it is not installed locally.');

require.extensions['.ets'] = (loadedModule, filename) => {
  loadedModule._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const previousLoad = Module._load;
const nativeStub = {
  normalizeSubscription() { throw Error('Native normalization is unavailable in this test.'); },
  async normalizeSubscriptionAsync() {
    throw Error('Native normalization is unavailable in this test.');
  }
};
Module._load = function (name, parent, main) {
  if (name === '@kit.NetworkKit') {
    return { connection: {}, http: {
      createHttp() { throw Error('Network access is forbidden in this test.'); },
      RequestMethod: { GET: 'GET' },
      HttpDataType: { STRING: 'string' }
    } };
  }
  if (name === '@kit.PerformanceAnalysisKit') {
    return { hilog: { info() {}, debug() {}, warn() {}, error() {} } };
  }
  if (name === '@kit.ArkTS') return { taskpool: {} };
  if (name.endsWith('/MihomoCore')) return { MihomoCore: nativeStub };
  if (name === 'libmihomo.so') throw Error('Native loading is forbidden in this test.');
  return previousLoad.call(this, name, parent, main);
};

const etsRoot = path.resolve(__dirname, '../entry/src/main/ets');
const { ProxyMode, RegionTier } = require(path.join(etsRoot, 'contracts/ProxyContracts.ets'));
const {
  ConfigBuilder,
  blockScalarNameOf,
  decodeYamlBlockScalar,
  filterRealProxyNodes,
  q
} = require(path.join(etsRoot, 'proxy/config/ConfigBuilder.ets'));
const { SubscriptionLoader } = require(path.join(etsRoot, 'proxy/subscription/SubscriptionLoader.ets'));
const { sanitizeTransitLinesForMobile } = require(path.join(etsRoot, 'proxy/chain/ChainBuilder.ets'));

const yaml = [
  'proxies:',
  '  - name: |-',
  '      Literal',
  '',
  '      Name',
  '    type: trojan',
  '    server: 203.0.113.10',
  '    port: 443',
  '    private-key: |-',
  '      dialer-proxy: scalar-data',
  '',
  '      final-secret-line',
  '  - name: >2- # folded node name',
  '      Folded',
  '      Name',
  '    type: trojan',
  '    server: 203.0.113.11',
  '    port: 443',
  '  - name: |+',
  '      Kept',
  '',
  '    type: trojan',
  '    server: 203.0.113.12',
  '    port: 443',
  ''
].join('\n');
const parsed = SubscriptionLoader.parseYaml(yaml);
assert.equal(parsed.proxies.length, 3);
assert.equal(parsed.proxies[0].name, 'Literal\n\nName');
assert.ok(parsed.proxies[0].lines.includes(''));
assert.equal(parsed.proxies[1].name, 'Folded Name');
assert.equal(parsed.proxies[2].name, 'Kept\n\n');
assert.equal(blockScalarNameOf(parsed.proxies[0].lines), 'Literal\n\nName');
assert.equal(decodeYamlBlockScalar(['name: |+', '  Kept', ''], 0).value, 'Kept\n');
assert.equal(decodeYamlBlockScalar(['name: |+', ''], 0).value, '');
assert.equal(decodeYamlBlockScalar(['name: |-','          ', '  Kept'], 0).value, '\nKept');

const config = ConfigBuilder.buildMihomoConfig({
  mixedPort: 17891,
  controllerPort: 19091,
  controllerSecret: 'synthetic-test-secret',
  filesDir: '/synthetic/yaml-test',
  parsed,
  groupSelections: new Map(),
  mode: ProxyMode.STANDARD
});
assert.ok(config.includes('dns:\n  enable: true\n  proxy-server-nameserver:\n' +
  '    - 223.5.5.5\n    - 119.29.29.29'));
assert.ok(config.includes('  - name: |-\n      Literal\n  \n      Name'));
assert.ok(config.includes('    private-key: |-\n      dialer-proxy: scalar-data\n  \n' +
  '      final-secret-line'));
assert.ok(config.includes(q('Literal\n\nName')));
assert.ok(config.includes(q('Folded Name')));
assert.ok(config.includes('  - name: |+\n      Kept\n  \n    type: trojan'));

function makeNode(name) {
  return {
    name,
    type: 'trojan',
    server: '203.0.113.40',
    port: 443,
    lines: [],
    airport: 'synthetic',
    regionCode: 'OTHER',
    regionLabel: '其他',
    regionTier: RegionTier.UNKNOWN,
    isNativeTag: false,
    delayMs: -1,
    alive: false
  };
}
const infoNames = [
  'ios-Shadowrocket客户端',
  '若无HY节点-更换客户端即可',
  '更换客户端',
  '更新节点',
  '剩余流量 100GB',
  '到期时间 2027-01-01'
];
const nodePool = [makeNode('Synthetic Live Node'), ...infoNames.map(makeNode)];
assert.deepEqual(filterRealProxyNodes(nodePool).map(node => node.name), ['Synthetic Live Node']);

const transit = sanitizeTransitLinesForMobile([
  '- name: |- ',
  '    Original Transit',
  '    name: scalar-data',
  '    cipher: scalar-data',
  '',
  '  type: vless',
  '  cipher: auto',
  '  alterId: 0',
  '  private-key: |2- # multiline opaque payload',
  '    cipher: literal-cipher',
  '    name: literal-name',
  '    ech-opts: literal-ech-data',
  '    sni: null',
  '    alias: *literal-data',
  '    ',
  '    final-line',
  '  ech-opts:',
  '    enabled: true',
  '  support-x25519mlkem768: true',
  '  server: 203.0.113.30'
], 'Synthetic Transit');
assert.ok(transit.includes('- name: "Synthetic Transit"'));
assert.ok(!transit.some(line => line.includes('Original Transit') || line.includes('scalar-data')));
assert.ok(!transit.includes('  cipher: auto'));
assert.ok(!transit.includes('  alterId: 0'));
assert.ok(transit.includes('  private-key: |2- # multiline opaque payload'));
assert.ok(transit.includes('    cipher: literal-cipher'));
assert.ok(transit.includes('    name: literal-name'));
assert.ok(transit.includes('    ech-opts: literal-ech-data'));
assert.ok(transit.includes('    sni: null'));
assert.ok(transit.includes('    alias: *literal-data'));
assert.ok(transit.includes('    '));
assert.ok(transit.includes('    final-line'));
assert.ok(!transit.some(line => line.includes('enabled: true')));
assert.ok(!transit.some(line => line.includes('support-x25519mlkem768')));

const chainedConfig = ConfigBuilder.buildMihomoConfig({
  mixedPort: 17891,
  controllerPort: 19091,
  controllerSecret: 'synthetic-test-secret',
  filesDir: '/synthetic/yaml-test',
  parsed,
  groupSelections: new Map(),
  mode: ProxyMode.CHAINED,
  chainInjection: {
    enabled: true,
    extraProxiesYaml: transit,
    extraGroupsYaml: [],
    primaryExitGroupName: 'Synthetic Chain Exit',
    airportBypassDomains: [],
    rejectOverseasQuic: false
  }
});
assert.ok(chainedConfig.includes('    private-key: |2- # multiline opaque payload'));
assert.ok(chainedConfig.includes('      alias: *literal-data\n      \n      final-line'));

console.log('PASS YAML block-scalar names, payload preservation, placeholder filtering, and proxy DNS');
