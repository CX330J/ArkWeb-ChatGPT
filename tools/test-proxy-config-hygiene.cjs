// Wave 8 proxy config-generation / screening / HTTP hygiene tests.
// Pure Node execution over the real ArkTS modules with mocked Kit boundaries:
// no device, no network, no credentials.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

let createdHandles = 0;
let destroyedHandles = 0;
let destroyThrows = false;
let requestOptions = [];
let httpResponder = null;
const httpMock = {
  RequestMethod: { GET: 'GET' },
  HttpDataType: { STRING: 'string' },
  createHttp() {
    createdHandles++;
    return {
      request(url, options) {
        requestOptions.push({ url, options });
        return Promise.resolve().then(() => httpResponder(url, options));
      },
      destroy() {
        destroyedHandles++;
        if (destroyThrows) {
          throw new Error('destroy failed');
        }
      }
    };
  }
};
const kit = {
  '@kit.NetworkKit': { connection: {}, http: httpMock },
  '@kit.PerformanceAnalysisKit': { hilog: { info() {}, debug() {}, warn() {}, error() {} } }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.prototype.hasOwnProperty.call(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const {
  ConfigBuilder,
  AUTO_GROUP,
  STANDARD_EXIT_GROUP,
  filterRealProxyNodes,
  q
} = require(path.join(root, 'proxy/config/ConfigBuilder.ets'));
const { isValidBypassHost } = require(path.join(root, 'proxy/chain/ChainBuilder.ets'));
const {
  applyStaticFilters,
  defaultFilterConfig,
  isHarmonyChainCompatible,
  isMetadataNode,
  REASON_DUPLICATE,
  REASON_METADATA,
  REASON_PROTOCOL
} = require(path.join(root, 'proxy/filter/FilterEngine.ets'));
const {
  computeChainHealthScore,
  computeCompositeScore,
  emptyChainStats
} = require(path.join(root, 'proxy/filter/SmartScorer.ets'));
const {
  DEFAULT_CONCURRENCY,
  ScreeningPipeline
} = require(path.join(root, 'proxy/filter/ScreeningPipeline.ets'));
const {
  PURITY_MAX_BODY_CHARS,
  REASON_PURITY_BODY_TOO_LARGE,
  REASON_PURITY_INVALID_JSON,
  parseIPureResponse,
  parseIpceceResponse
} = require(path.join(root, 'proxy/filter/PurityClient.ets'));
const {
  fetchLatestGitHubRelease,
  readResponseBody,
  sanitizeTimeoutMs,
  UPDATE_CHECK_MAX_TIMEOUT_MS,
  UPDATE_CHECK_TIMEOUT_MS,
  UPDATE_RESPONSE_MAX_BYTES
} = require(path.join(root, 'core/update/GitHubUpdateChecker.ets'));
const { UpdateCheckStatus } = require(path.join(root, 'contracts/UpdateContracts.ets'));
const { ProxyMode, RegionTier } = require(path.join(root, 'contracts/ProxyContracts.ets'));

function makeNode(name, type, server, port, lines) {
  return {
    name: name,
    type: type,
    server: server,
    port: port,
    lines: lines !== undefined ? lines : [],
    airport: 'test-airport',
    regionCode: '',
    regionLabel: '',
    regionTier: RegionTier.UNKNOWN,
    isNativeTag: false,
    delayMs: 0,
    alive: false
  };
}

function nodeLines(name, type, server, port, extra) {
  const lines = [
    '- name: "' + name + '"',
    '  type: ' + type,
    '  server: ' + server,
    '  port: ' + String(port)
  ];
  if (extra !== undefined) {
    for (const line of extra) {
      lines.push(line);
    }
  }
  return lines;
}

function groupBlock(yaml, name) {
  const lines = yaml.split('\n');
  const header = '  - name: ' + q(name);
  const start = lines.indexOf(header);
  if (start < 0) {
    return null;
  }
  const out = [];
  for (let i = start; i < lines.length; i++) {
    if (i > start && lines[i].startsWith('  - name: ')) {
      break;
    }
    out.push(lines[i]);
  }
  return out;
}

function proxyMemberLines(block) {
  return block.filter((line) => line.startsWith('      - '));
}

let count = 0;
async function test(name, body) {
  await body();
  count++;
  console.log('PASS ' + name);
}

(async () => {
  assert.equal(isValidBypassHost('8.8.8.8'), true);
  assert.equal(isValidBypassHost('127.0.0.1'), false);
  assert.equal(isValidBypassHost('192.168.1.1'), false);
  assert.equal(isValidBypassHost('169.254.1.1'), false);
  assert.equal(isValidBypassHost('2001:4860:4860::8888'), true);
  assert.equal(isValidBypassHost('fe80::1'), false);
  assert.equal(isValidBypassHost('fc00::1'), false);
  assert.equal(isValidBypassHost('::1'), false);
  assert.equal(isValidBypassHost('2001:db8::1'), false);
  // ------------------------------------------------------------------ ConfigBuilder
  await test('q fast path and escaping stay identical', () => {
    assert.equal(q('plain-node'), '"plain-node"');
    assert.equal(q('香港 · 节点'), '"香港 · 节点"');
    assert.equal(
      q('a"b\\c\nd\te\r\x01\x7f'),
      '"a\\"b\\\\c\\nd\\te\\r\\x01\\x7f"'
    );
  });

  await test('filterRealProxyNodes avoids copying clean lists and keeps safe fallback', () => {
    const a = makeNode('Node A', 'vless', '203.0.113.1', 443, nodeLines('Node A', 'vless', '203.0.113.1', 443));
    const b = makeNode('Node B', 'vless', '203.0.113.2', 443, nodeLines('Node B', 'vless', '203.0.113.2', 443));
    const clean = [a, b];
    assert.equal(filterRealProxyNodes(clean), clean);

    const junk = makeNode('剩余流量', 'vless', '203.0.113.9', 443, []);
    const mixed = [a, junk, b];
    const filtered = filterRealProxyNodes(mixed);
    assert.notEqual(filtered, mixed);
    assert.deepEqual(filtered.map((n) => n.name), ['Node A', 'Node B']);
    assert.equal(mixed.length, 3);

    const allJunk = [
      makeNode('剩余流量', 'vless', '203.0.113.9', 443, []),
      makeNode('公告', 'vless', '', 0, [])
    ];
    const fallback = filterRealProxyNodes(allJunk);
    assert.deepEqual(fallback.map((n) => n.name), ['剩余流量']);
  });

  await test('standard config sanitizes dialer-proxy, groups, and quoted rules', () => {
    const nodeA = makeNode('Node A', 'vless', '203.0.113.1', 443,
      nodeLines('Node A', 'vless', '203.0.113.1', 443, ['  dialer-proxy: "MissingDialer"']));
    const nodeB = makeNode('Node B', 'trojan', '203.0.113.2', 443,
      nodeLines('Node B', 'trojan', '203.0.113.2', 443, ['  dialer-proxy: "Node A"']));
    const junk = makeNode('剩余流量', 'vless', '203.0.113.9', 443,
      nodeLines('剩余流量', 'vless', '203.0.113.9', 443));
    const input = {
      mixedPort: 7890,
      controllerPort: 9090,
      controllerSecret: 'test-secret',
      filesDir: '/data/files',
      parsed: {
        proxies: [nodeA, junk, nodeB],
        groups: [{
          name: 'Airport',
          type: 'select',
          members: ['Node A', 'Node B', 'Node A', 'Airport', 'DIRECT', 'Missing', 'REJECT'],
          now: 'Node A'
        }],
        ruleProviders: [],
        rules: [
          'DOMAIN-SUFFIX,ads.example.com,DIRECT',
          'DOMAIN,pass.example.com,PASS',
          "DOMAIN,quoted.example.com,'Node A',no-resolve",
          'IP-CIDR,198.51.100.0/24,"Node B"',
          'MATCH,DIRECT',
          'GEOIP,US,DIRECT',
          'DOMAIN,short'
        ]
      },
      groupSelections: new Map(),
      mode: ProxyMode.STANDARD
    };
    const yaml = ConfigBuilder.buildMihomoConfig(input);

    assert.ok(yaml.includes('  - name: "Node A"'));
    assert.ok(yaml.includes('  - name: "Node B"'));
    assert.ok(!yaml.includes('剩余流量'));
    assert.ok(!yaml.includes('dialer-proxy: "MissingDialer"'));
    assert.ok(yaml.includes('  dialer-proxy: "Node A"'));

    const exitBlock = groupBlock(yaml, STANDARD_EXIT_GROUP);
    assert.deepEqual(proxyMemberLines(exitBlock), [
      '      - "Node A"',
      '      - "Node B"',
      '      - "Airport"'
    ]);
    const airportBlock = groupBlock(yaml, 'Airport');
    assert.deepEqual(proxyMemberLines(airportBlock), [
      '      - "Node A"',
      '      - "Node B"',
      '      - "REJECT"'
    ]);

    assert.ok(!yaml.includes('ads.example.com'));
    assert.ok(!yaml.includes('pass.example.com'));
    assert.ok(!yaml.includes('GEOIP'));
    assert.ok(!yaml.includes('MATCH,DIRECT'));
    assert.ok(yaml.includes('  - "DOMAIN,quoted.example.com,ChatGPT · 出口,no-resolve"'));
    assert.ok(yaml.includes('  - "IP-CIDR,198.51.100.0/24,ChatGPT · 出口"'));
    assert.ok(yaml.includes('  - "MATCH,ChatGPT · 出口"'));
  });

  await test('persisted selections hoist in standard groups', () => {
    const nodeA = makeNode('Node A', 'vless', '203.0.113.1', 443,
      nodeLines('Node A', 'vless', '203.0.113.1', 443));
    const nodeB = makeNode('Node B', 'vless', '203.0.113.2', 443,
      nodeLines('Node B', 'vless', '203.0.113.2', 443));
    const input = {
      mixedPort: 7890,
      controllerPort: 9090,
      controllerSecret: 'test-secret',
      filesDir: '/data/files',
      parsed: {
        proxies: [nodeA, nodeB],
        groups: [{ name: 'Airport', type: 'select', members: ['Node A', 'Node B'], now: 'Node A' }],
        ruleProviders: [],
        rules: []
      },
      groupSelections: new Map([
        [STANDARD_EXIT_GROUP, 'Node B'],
        ['Airport', 'Node B']
      ]),
      mode: ProxyMode.STANDARD
    };
    const yaml = ConfigBuilder.buildMihomoConfig(input);
    assert.deepEqual(proxyMemberLines(groupBlock(yaml, STANDARD_EXIT_GROUP)), [
      '      - "Node B"',
      '      - "Node A"',
      '      - "Airport"'
    ]);
    assert.deepEqual(proxyMemberLines(groupBlock(yaml, 'Airport')), [
      '      - "Node B"',
      '      - "Node A"'
    ]);
  });

  await test('chained config dedupes exit group, strips DIRECT, and honors chain selection', () => {
    const plain = makeNode('Transit A', 'vless', '203.0.113.30', 443,
      nodeLines('Transit A', 'vless', '203.0.113.30', 443));
    const nodeC = makeNode('Node C', 'vless', '203.0.113.3', 443,
      nodeLines('Node C', 'vless', '203.0.113.3', 443));
    const extraGroupsYaml = [
      '- name: "ChatGPT · 链式出口"',
      '  type: select',
      '  proxies: ["DIRECT", "自动容灾优选", "邻近优选池", "远端备用池"]',
      '- name: "自动容灾优选"',
      '  type: select',
      '  disable-udp: true',
      '  proxies: ["Landing A"]',
      '- name: "邻近优选池"',
      '  type: select',
      '  disable-udp: true',
      '  proxies: ["Landing A"]',
      '- name: "远端备用池"',
      '  type: select',
      '  disable-udp: true',
      '  proxies: ["Landing A"]'
    ];
    const makeChainInput = (selection) => ({
      mixedPort: 7890,
      controllerPort: 9090,
      controllerSecret: 'test-secret',
      filesDir: '/data/files',
      parsed: {
        proxies: [plain, nodeC],
        groups: [],
        ruleProviders: [],
        rules: []
      },
      groupSelections: new Map([['ChatGPT · 链式出口', selection]]),
      mode: ProxyMode.CHAINED,
      chainInjection: {
        enabled: true,
        extraProxiesYaml: [
          '- name: "Transit A"',
          '  type: vless',
          '  server: 203.0.113.10',
          '  port: 443',
          '- name: "Landing A"',
          '  type: trojan',
          '  server: 203.0.113.11',
          '  port: 443',
          '  dialer-proxy: "Transit A"'
        ],
        extraGroupsYaml: extraGroupsYaml,
        primaryExitGroupName: 'ChatGPT · 链式出口',
        airportBypassDomains: ['transit.example.com'],
        rejectOverseasQuic: true
      }
    });

    const yaml = ConfigBuilder.buildMihomoConfig(makeChainInput('邻近优选池'));
    const exitHeaders = yaml.split('\n').filter((line) => line === '  - name: "ChatGPT · 链式出口"');
    assert.equal(exitHeaders.length, 1);
    assert.ok(yaml.includes('    proxies: ["邻近优选池", "自动容灾优选", "远端备用池"]'));
    assert.ok(yaml.includes('  - name: "Transit A"'));
    assert.ok(yaml.includes('  - name: "Landing A"'));
    // The plain subscription node named "Transit A" collides with the
    // pre-rendered chain proxy and must not be emitted a second time.
    assert.equal(yaml.split('\n').filter((line) => line === '  - name: "Transit A"').length, 1);
    assert.ok(!yaml.includes('  - DOMAIN,transit.example.com,DIRECT'));
    assert.ok(yaml.includes('  - name: "ChatGPT · 自动选择"'));
    const auto = groupBlock(yaml, AUTO_GROUP);
    assert.ok(auto.some(line => line.trim() === 'type: select'));
    assert.deepEqual(proxyMemberLines(auto), ['      - "ChatGPT · 链式出口"']);
    assert.ok(!yaml.includes('    type: url-test'));
    assert.ok(!yaml.includes('      - "Node C"'));

    const staleYaml = ConfigBuilder.buildMihomoConfig(makeChainInput('Node C'));
    assert.ok(staleYaml.includes('    proxies: ["自动容灾优选", "邻近优选池", "远端备用池"]'));
  });

  await test('220-node config build emits each node and member once', () => {
    const nodes = [];
    const members = [];
    for (let i = 0; i < 220; i++) {
      const name = 'Node ' + String(i);
      nodes.push(makeNode(name, 'vless', '198.51.100.' + String((i % 250) + 1), 443,
        nodeLines(name, 'vless', '198.51.100.' + String((i % 250) + 1), 443)));
      members.push(name);
    }
    const input = {
      mixedPort: 7890,
      controllerPort: 9090,
      controllerSecret: 'test-secret',
      filesDir: '/data/files',
      parsed: {
        proxies: nodes,
        groups: [{ name: 'Big', type: 'select', members: members, now: 'Node 0' }],
        ruleProviders: [],
        rules: []
      },
      groupSelections: new Map(),
      mode: ProxyMode.STANDARD
    };
    const yaml = ConfigBuilder.buildMihomoConfig(input);
    const lines = yaml.split('\n');
    assert.equal(lines.filter((line) => /^  - name: "Node \d+"$/.test(line)).length, 220);
    assert.equal(lines.filter((line) => /^      - "Node \d+"$/.test(line)).length, 440);
    assert.ok(!yaml.includes('undefined'));
    assert.ok(yaml.trimEnd().endsWith('"MATCH,ChatGPT · 出口"'));
  });

  // ------------------------------------------------------------------ FilterEngine
  await test('metadata matching, harmony compatibility, and dedupe modes', () => {
    assert.equal(isMetadataNode('  📢 剩余流量 100GB'), true);
    assert.equal(isMetadataNode('  ℹ️ 官网'), true);
    assert.equal(isMetadataNode('群 测试'), true);
    assert.equal(isMetadataNode('测试交流群'), true);
    assert.equal(isMetadataNode('🇭🇰 HK 01'), false);
    assert.equal(isMetadataNode('Node A'), false);

    const reality = makeNode('R', 'vless', '203.0.113.1', 443,
      ['- name: R', '  type: vless', '  server: 203.0.113.1', '  port: 443', '  reality-opts:', '    public-key: x']);
    const vlessWs = makeNode('W', 'vless', '203.0.113.2', 443,
      ['- name: W', '  type: vless', '  tls: true', '  network: ws']);
    const vlessPlain = makeNode('P', 'vless', '203.0.113.3', 443,
      ['- name: P', '  type: vless']);
    const trojanWs = makeNode('T', 'trojan', '203.0.113.4', 443,
      ['- name: T', '  type: trojan', '  network: ws']);
    const trojanGrpc = makeNode('G', 'trojan', '203.0.113.5', 443,
      ['- name: G', '  type: trojan', '  network: grpc']);
    const vmessWs = makeNode('M', 'vmess', '203.0.113.6', 443,
      ['- name: M', '  type: vmess', '  network: ws']);
    const vmessTcp = makeNode('V', 'vmess', '203.0.113.7', 443,
      ['- name: V', '  type: vmess', '  network: tcp']);
    assert.equal(isHarmonyChainCompatible(reality), true);
    assert.equal(isHarmonyChainCompatible(vlessWs), true);
    assert.equal(isHarmonyChainCompatible(vlessPlain), false);
    assert.equal(isHarmonyChainCompatible(trojanWs), true);
    assert.equal(isHarmonyChainCompatible(trojanGrpc), false);
    assert.equal(isHarmonyChainCompatible(vmessWs), true);
    assert.equal(isHarmonyChainCompatible(vmessTcp), false);

    const cfgName = defaultFilterConfig();
    const nameNodes = [
      makeNode('Node A', 'vless', '203.0.113.1', 443),
      makeNode('Node B', 'vless', '203.0.113.1', 443),
      makeNode('Node A', 'vless', '203.0.113.2', 443),
      makeNode('剩余流量', 'vless', '203.0.113.3', 443),
      makeNode('Proto X', 'ftp', '203.0.113.4', 443)
    ];
    const nameReport = applyStaticFilters(nameNodes, cfgName);
    assert.deepEqual(nameReport.kept.map((n) => n.name + '@' + n.server), [
      'Node A@203.0.113.1',
      'Node B@203.0.113.1'
    ]);
    assert.deepEqual(nameReport.rejected.map((r) => r.reason), [
      REASON_DUPLICATE,
      REASON_METADATA,
      REASON_PROTOCOL
    ]);

    const cfgEndpoint = defaultFilterConfig();
    cfgEndpoint.dedupeMode = 'server_port';
    const endpointNodes = [
      makeNode('Node A', 'vless', '203.0.113.1', 443),
      makeNode('Node B', 'vless', '203.0.113.1', 443),
      makeNode('Node A', 'vless', '203.0.113.2', 443)
    ];
    const endpointReport = applyStaticFilters(endpointNodes, cfgEndpoint);
    assert.deepEqual(endpointReport.kept.map((n) => n.name + '@' + n.server), [
      'Node A@203.0.113.1',
      'Node A@203.0.113.2'
    ]);
    assert.deepEqual(endpointReport.rejected.map((r) => r.reason), [REASON_DUPLICATE]);
  });

  // ------------------------------------------------------------------ SmartScorer
  await test('health and composite score formulas stay unchanged', () => {
    const empty = emptyChainStats();
    assert.equal(computeChainHealthScore(empty), 2780);

    const stats = {
      total: 10,
      ok: 8,
      medianDelayMs: 100,
      jitterMs: 500,
      ewmaFail: 0.2,
      hostEwmaFail: 0.1,
      lastDelayMs: 120,
      successRate: 0.8,
      aiDelayMs: 2000,
      kbPerSec: 50,
      tlsMs: 1000
    };
    const health = computeChainHealthScore(stats, 100, 100);
    assert.ok(Math.abs(health - 1107.857142857143) < 1e-9, 'health=' + health);

    const input = {
      avgDelayMs: 0,
      reliability: 0.9,
      ipurePurity: 80,
      ipcecePurity: 0,
      ipureComplete: true,
      ipceceComplete: false,
      ai: 100,
      social: 0,
      streaming: 0,
      gaming: 0,
      ecommerce: 0,
      email: 0
    };
    const weights = { ai: 40, ipure: 35, quality: 20, ipcece: 5, social: 0, streaming: 0, gaming: 0, ecommerce: 0, email: 0 };
    const composite = computeCompositeScore(input, weights, false);
    assert.ok(Math.abs(composite.score - 76.87910447761195) < 1e-9, 'score=' + composite.score);
    assert.equal(composite.estimated, true);
    assert.equal(composite.riskBand, 4);

    const strictInput = Object.assign({}, input, { ipureComplete: false });
    const strict = computeCompositeScore(strictInput, weights, true);
    assert.ok(Math.abs(strict.score - 71.62910447761195) < 1e-9, 'strict=' + strict.score);
    assert.equal(strict.riskBand, 5);
  });

  // ------------------------------------------------------------------ ScreeningPipeline
  await test('screening pipeline sanitizes invalid concurrency and slots', async () => {
    const nodes = ['Node A', 'Node B', 'Node C'].map((name) =>
      makeNode(name, 'vless', '203.0.113.1', 443, nodeLines(name, 'vless', '203.0.113.1', 443)));
    let probes = 0;
    const pipeline = new ScreeningPipeline(defaultFilterConfig(), async () => {
      probes++;
      return 50;
    }, undefined, undefined, undefined, undefined, Number.NaN, 0);
    const report = await pipeline.run(nodes, []);
    assert.equal(probes, 3);
    assert.equal(report.evaluated.length, 3);
    assert.deepEqual(report.evaluated.map((v) => v.node.name), ['Node A', 'Node B', 'Node C']);
    assert.equal(report.preservedPrevious, false);

    const many = [];
    for (let i = 0; i < 12; i++) {
      const name = 'Node ' + String(i);
      many.push(makeNode(name, 'vless', '203.0.113.1', 443, nodeLines(name, 'vless', '203.0.113.1', 443)));
    }
    const limited = new ScreeningPipeline(defaultFilterConfig(), async () => 20,
      undefined, undefined, undefined, undefined, Number.NaN, 0);
    const limitedReport = await limited.run(many, []);
    assert.equal(limitedReport.evaluated.length, 10);
    assert.equal(DEFAULT_CONCURRENCY, 2);
  });

  await test('screening pipeline bounds probe concurrency', async () => {
    const nodes = [];
    for (let i = 0; i < 4; i++) {
      const name = 'Node ' + String(i);
      nodes.push(makeNode(name, 'vless', '203.0.113.1', 443, nodeLines(name, 'vless', '203.0.113.1', 443)));
    }
    let active = 0;
    let maxActive = 0;
    const probeDelay = async () => {
      active++;
      if (active > maxActive) {
        maxActive = active;
      }
      await new Promise((resolve) => setTimeout(resolve, 0));
      active--;
      return 20;
    };
    const pipeline = new ScreeningPipeline(defaultFilterConfig(), probeDelay,
      undefined, undefined, undefined, undefined, 5, 1);
    const report = await pipeline.run(nodes, []);
    assert.equal(report.evaluated.length, 4);
    assert.equal(maxActive, 1);
  });

  await test('screening pipeline starts ChatGPT and purity verification concurrently', async () => {
    const node = makeNode('Node A', 'vless', '203.0.113.1', 443,
      nodeLines('Node A', 'vless', '203.0.113.1', 443));
    let chatgptStarted = false;
    let purityStarted = false;
    let releaseGate;
    const gate = new Promise((resolve) => {
      releaseGate = resolve;
    });
    const probeChatGpt = async () => {
      chatgptStarted = true;
      await gate;
      return true;
    };
    const fetchPurity = async () => {
      purityStarted = true;
      await gate;
      return null;
    };
    const pipeline = new ScreeningPipeline(defaultFilterConfig(), async () => 30,
      undefined, probeChatGpt, fetchPurity);
    const runPromise = pipeline.run([node], []);
    await new Promise((resolve) => setTimeout(resolve, 0));
    assert.equal(chatgptStarted, true);
    assert.equal(purityStarted, true);
    releaseGate();
    const report = await runPromise;
    assert.equal(report.evaluated.length, 1);
    assert.equal(report.evaluated[0].status, 'qualified');
  });

  // ------------------------------------------------------------------ PurityClient
  await test('purity parsers cap oversized bodies and reject malformed JSON', () => {
    const now = 1700000000;
    const oversize = 'x'.repeat(PURITY_MAX_BODY_CHARS + 1);
    const ipureBig = parseIPureResponse(oversize, '203.0.113.5', now);
    assert.equal(ipureBig.usableForRanking, false);
    assert.equal(ipureBig.rejectReason, REASON_PURITY_BODY_TOO_LARGE);
    assert.equal(ipureBig.sample.ip, '');
    assert.equal(ipureBig.sample.estimated, true);
    assert.equal(ipureBig.sample.checkedAt, now);

    const ipceceBig = parseIpceceResponse(oversize, '203.0.113.5', now);
    assert.equal(ipceceBig.usableForRanking, false);
    assert.equal(ipceceBig.rejectReason, REASON_PURITY_BODY_TOO_LARGE);
    assert.equal(ipceceBig.sample.estimated, true);

    for (const bad of ['', '{not json', '[]', 'null', '"str"']) {
      const ipureBad = parseIPureResponse(bad, '203.0.113.5', now);
      assert.equal(ipureBad.usableForRanking, false);
      assert.equal(ipureBad.rejectReason, REASON_PURITY_INVALID_JSON);
      assert.equal(ipureBad.sample.estimated, true);
      const ipceceBad = parseIpceceResponse(bad, '203.0.113.5', now);
      assert.equal(ipceceBad.usableForRanking, false);
      assert.equal(ipceceBad.rejectReason, REASON_PURITY_INVALID_JSON);
    }

    const ipureOk = parseIPureResponse(JSON.stringify({
      ip: '203.0.113.5',
      purity: 88,
      confidence: 'high',
      checked_at: now - 100,
      generated_at: now - 100,
      isTor: false,
      abuseConfidenceScore: 0
    }), '203.0.113.5', now);
    assert.equal(ipureOk.usableForRanking, true);
    assert.equal(ipureOk.rejectReason, '');
    assert.equal(ipureOk.sample.purity, 88);
    assert.equal(ipureOk.sample.complete, true);
    assert.equal(ipureOk.sample.estimated, false);

    const ipceceOk = parseIpceceResponse(JSON.stringify({
      ip: '203.0.113.5',
      checked_at: now - 100,
      flags: {
        type: 'residential',
        hosting: false,
        proxy: true,
        vpn: false,
        tor: false,
        abuser: false,
        bogon: false
      },
      blacklist_checked: 2,
      blacklist_listed: 0
    }), '203.0.113.5', now);
    assert.equal(ipceceOk.usableForRanking, true);
    assert.equal(ipceceOk.sample.purity, 70);
    assert.equal(ipceceOk.sample.complete, true);
    assert.equal(ipceceOk.sample.riskFlag, true);
    assert.equal(ipceceOk.sample.hardVeto, false);
  });

  // ------------------------------------------------------------------ GitHubUpdateChecker
  await test('update timeout and response body bounds are enforced', () => {
    assert.equal(sanitizeTimeoutMs(0), UPDATE_CHECK_TIMEOUT_MS);
    assert.equal(sanitizeTimeoutMs(-1), UPDATE_CHECK_TIMEOUT_MS);
    assert.equal(sanitizeTimeoutMs(Number.NaN), UPDATE_CHECK_TIMEOUT_MS);
    assert.equal(sanitizeTimeoutMs(Number.POSITIVE_INFINITY), UPDATE_CHECK_TIMEOUT_MS);
    assert.equal(sanitizeTimeoutMs(999999), UPDATE_CHECK_MAX_TIMEOUT_MS);
    assert.equal(sanitizeTimeoutMs(2500.9), 2500);
    assert.equal(sanitizeTimeoutMs(1), 1);

    assert.equal(readResponseBody('{"a":1}'), '{"a":1}');
    assert.equal(readResponseBody({ a: 1 }), '{"a":1}');
    assert.equal(readResponseBody('x'.repeat(UPDATE_RESPONSE_MAX_BYTES + 1)), '');
    assert.equal(readResponseBody({ blob: 'x'.repeat(UPDATE_RESPONSE_MAX_BYTES + 1) }), '');
  });

  await test('update fetch destroys handles, clamps timeout, and sets maxLimit', async () => {
    createdHandles = 0;
    destroyedHandles = 0;
    destroyThrows = false;
    requestOptions = [];
    httpResponder = () => ({
      responseCode: 200,
      result: '{"version":"1.2.0","tagName":"v1.2.0","title":"ChatGPT 1.2.0"}'
    });
    const state = await fetchLatestGitHubRelease('1.0.0', 0, false, true, 999999);
    assert.equal(state.status, UpdateCheckStatus.AVAILABLE);
    assert.equal(state.release.version, '1.2.0');
    assert.equal(createdHandles, 1);
    assert.equal(destroyedHandles, 1);
    assert.equal(requestOptions.length, 1);
    const options = requestOptions[0].options;
    assert.equal(options.method, 'GET');
    assert.equal(options.connectTimeout, UPDATE_CHECK_MAX_TIMEOUT_MS);
    assert.equal(options.readTimeout, UPDATE_CHECK_MAX_TIMEOUT_MS);
    assert.equal(options.maxLimit, UPDATE_RESPONSE_MAX_BYTES);
    assert.equal(options.usingProxy, false);
    assert.equal(options.usingCache, false);
    assert.equal(options.reuseConnections, false);

    // A throwing destroy() must not mask the successful result.
    createdHandles = 0;
    destroyedHandles = 0;
    destroyThrows = true;
    requestOptions = [];
    const resilient = await fetchLatestGitHubRelease('1.0.0', 0, false, true, 1000);
    assert.equal(resilient.status, UpdateCheckStatus.AVAILABLE);
    assert.equal(createdHandles, 1);
    assert.equal(destroyedHandles, 1);
    destroyThrows = false;
  });

  await test('update fetch destroys handles on transport failures and oversized bodies', async () => {
    createdHandles = 0;
    destroyedHandles = 0;
    requestOptions = [];
    httpResponder = () => {
      throw new Error('transport down');
    };
    const failed = await fetchLatestGitHubRelease('1.0.0', 0, false, true, 0);
    assert.equal(failed.status, UpdateCheckStatus.ERROR);
    assert.equal(createdHandles, 5);
    assert.equal(destroyedHandles, 5);
    assert.equal(requestOptions.length, 5);
    for (const entry of requestOptions) {
      assert.equal(entry.options.connectTimeout, UPDATE_CHECK_TIMEOUT_MS);
      assert.equal(entry.options.readTimeout, UPDATE_CHECK_TIMEOUT_MS);
      assert.equal(entry.options.maxLimit, UPDATE_RESPONSE_MAX_BYTES);
    }

    createdHandles = 0;
    destroyedHandles = 0;
    requestOptions = [];
    httpResponder = () => ({
      responseCode: 200,
      result: 'x'.repeat(UPDATE_RESPONSE_MAX_BYTES + 1)
    });
    const oversized = await fetchLatestGitHubRelease('1.0.0', 0, false, true, 1000);
    assert.equal(oversized.status, UpdateCheckStatus.ERROR);
    assert.equal(createdHandles, 5);
    assert.equal(destroyedHandles, 5);
  });

  console.log('All ' + String(count) + ' proxy-config hygiene tests passed');
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
