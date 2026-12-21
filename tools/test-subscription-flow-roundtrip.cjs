'use strict';

// Synthetic fixtures only. Run from any directory:
//   node tools/test-subscription-flow-roundtrip.cjs
// Optional: SOURCE_COMMIT=<full SHA> selects ALL loaded ETS sources via git show.
// TYPESCRIPT_PATH and PYTHON select an installed TypeScript module / Python executable.
// No fixture files, device, network, native core, or private cache are used.
const fs = require('node:fs');
const path = require('node:path');
const cp = require('node:child_process');
const Module = require('node:module');
const root = path.resolve(__dirname, '..');
const etsRoot = path.join(root, 'entry/src/main/ets');
const sourceCommit = process.env.SOURCE_COMMIT || '';
const baselineCommit = 'dc0e26f60d43d756eea79f2178a5531359b71b39';
const expectRed = process.argv.includes('--expect-red');
if (sourceCommit && !/^[0-9a-f]{40}$/i.test(sourceCommit)) {
  throw Error('SOURCE_COMMIT must be a full 40-character commit SHA.');
}
if (expectRed && sourceCommit !== baselineCommit) {
  throw Error(`--expect-red requires SOURCE_COMMIT=${baselineCommit}.`);
}
let ts;
for (const candidate of [
  process.env.TYPESCRIPT_PATH, 'typescript',
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js'
].filter(Boolean)) {
  try { ts = require(candidate); break; } catch (error) {
    if (candidate === process.env.TYPESCRIPT_PATH) throw error;
  }
}
if (!ts) throw Error('TypeScript is required; install it or set TYPESCRIPT_PATH.');
const loadedSources = new Set();
function readSource(filename) {
  const relative = path.relative(root, filename).replaceAll('\\', '/');
  if (relative.startsWith('../') || path.isAbsolute(relative)) {
    throw Error('The production source loader must stay inside the repository.');
  }
  loadedSources.add(relative);
  return sourceCommit ? cp.execFileSync('git', ['show', `${sourceCommit}:${relative}`], {
    cwd: root, encoding: 'utf8', windowsHide: true, maxBuffer: 8 * 1024 * 1024
  }) : fs.readFileSync(filename, 'utf8');
}
function transpile(source) {
  return ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
}
const previousEtsLoader = require.extensions['.ets'];
const previousModuleLoad = Module._load;
require.extensions['.ets'] = (loadedModule, filename) => {
  loadedModule._compile(transpile(readSource(filename)), filename);
};
const nativeStub = {
  normalizeSubscription() { throw Error('Synthetic regression: native unavailable'); },
  async normalizeSubscriptionAsync() { throw Error('Synthetic regression: native unavailable'); }
};
Module._load = function (name, parent, main) {
  if (name === '@kit.NetworkKit') return { http: {
    createHttp() { throw Error('Network is forbidden in this synthetic regression'); },
    RequestMethod: { GET: 'GET' }, HttpDataType: { STRING: 'string' }
  } };
  if (name === '@kit.PerformanceAnalysisKit') {
    return { hilog: { info() {}, debug() {}, warn() {}, error() {} } };
  }
  if (name === '@kit.ArkTS') return { taskpool: {} };
  if (name.endsWith('/MihomoCore')) return { MihomoCore: nativeStub };
  if (name === 'libmihomo.so') throw Error('Native loading is forbidden in this regression');
  return previousModuleLoad.call(this, name, parent, main);
};

// Extract exact production declarations through the TS AST. The cache module's
// I/O-bearing imports and manager class are deliberately never evaluated.
function loadCacheHelpers() {
  const filename = path.join(etsRoot, 'proxy/subscription/Subscriptions.ets');
  const source = readSource(filename);
  const tree = ts.createSourceFile(filename, source, ts.ScriptTarget.Latest, true);
  const wanted = new Set([
    'PARSED_CACHE_SCHEMA_VERSION', 'computeSubscriptionYamlFingerprint',
    'ParsedSubscriptionCacheEnvelope', 'serializeParsedSubscriptionCache',
    'isPlainJsonObject', 'tryDeserializeParsedSubscriptionCache', 'isStringArray'
  ]);
  const declarations = [];
  for (const node of tree.statements) {
    const names = ts.isVariableStatement(node)
      ? node.declarationList.declarations.map(declaration => declaration.name.getText(tree))
      : node.name ? [node.name.getText(tree)] : [];
    if (names.some(name => wanted.has(name))) {
      declarations.push(node.getText(tree));
      names.forEach(name => wanted.delete(name));
    }
  }
  if (wanted.size) throw Error(`Production cache helpers missing: ${[...wanted].join(', ')}`);
  const extracted = new Module(filename + '.synthetic.cjs', module);
  extracted.filename = filename + '.synthetic.cjs';
  extracted._compile(transpile(declarations.join('\n')), extracted.filename);
  return extracted.exports;
}

const fields = 'type: trojan, server: 203.0.113.10, port: 443, password: fixture-only';
const inline = (name, tail = fields) => `proxies:\n  - {name: ${name}, ${tail}}\n`;
const block = (name, password = 'fixture-only') =>
  `proxies:\n  - name: ${name}\n    type: trojan\n    server: 203.0.113.10\n    port: 443\n    password: ${password}\n`;
const escapedName = 'Synthetic "A, B" \\ tail';
const wsRaw = inline('Synthetic WS',
  'type: vless, server: 203.0.113.10, port: 443, uuid: "00000000-0000-4000-8000-000000000000", tls: true, network: ws, ws-opts: {path: /synthetic, headers: {Host: edge.invalid}}');
const positives = [
  ['simple-inline', inline('Synthetic A')],
  ['quoted-comma-name', inline('"Synthetic, A"')],
  ['nested-flow-ws', wsRaw],
  ['inline-flow-array', inline('Synthetic TLS', fields + ', alpn: [h2, http/1.1]')],
  ['block-with-flow-opts', 'proxies:\n  - name: Synthetic Block\n    type: vless\n    server: 203.0.113.10\n    port: 443\n    uuid: "00000000-0000-4000-8000-000000000000"\n    tls: true\n    network: ws\n    ws-opts: {path: /synthetic, headers: {Host: edge.invalid}}\n'],
  ['single-quoted-comma', inline("'Synthetic, B'")],
  ['quoted-colon-comma-value', inline('Synthetic Value', fields.replace('fixture-only', '"fixture:a,b"'))],
  ['block-comma-name', block('"Synthetic, A"')],
  ['double-escaped-name-comma', inline(JSON.stringify(escapedName))],
  ['double-escaped-name-control', inline(JSON.stringify('Synthetic "A" \\ tail'))],
  ['single-doubled-name-comma', inline("'Synthetic O''Brien, C'")],
  ['single-doubled-name-control', inline("'Synthetic O''Brien'")],
  ['bare-apostrophe-control', inline("Synthetic O'Brien")],
  ['quoted-hash-control', inline('"Synthetic # hash"', fields.replace('fixture-only', '"fixture#literal"'))],
  ['group-single-doubled-comma', block('"Synthetic O\'Brien, C"') +
    "proxy-groups:\n  - name: Synthetic Group\n    type: select\n    proxies: ['Synthetic O''Brien, C']\n"],
  ['group-double-escaped-control', block(JSON.stringify(escapedName)) +
    `proxy-groups:\n  - name: Synthetic Group\n    type: select\n    proxies: [${JSON.stringify(escapedName)}]\n`],
  ['block-outside-comment-control', block('"Synthetic # data" # outside comment', '"fixture#literal" # outside comment')],
  ['nested-mixed-collections', inline('Synthetic Mixed', fields +
    ', ws-opts: {path: "/synthetic,[]{}", headers: {Host: edge.invalid, X-Fixture: "a,b:c"}}, alpn: [h2, "http/1.1"]')],
  ['single-doubled-password', inline('Synthetic Password',
    fields.replace('fixture-only', "'fixture O''Brien, : [literal] {data}'"))],
  ['double-escaped-password', inline('Synthetic Escaped',
    fields.replace('fixture-only', JSON.stringify('fixture "a,b" \\ [x] {y}:z')))],
  ['trailing-comma', inline('Synthetic Trailing', fields + ',')]
];
// Some malformed mapping entries are legal YAML null keys. They are nevertheless
// outside the strict proxy flow-conversion contract and must not yield half a node.
const invalids = [
  ['unclosed-nested-map', inline('Synthetic Bad', fields + ', ws-opts: {path: /fixture')],
  ['unclosed-nested-list', inline('Synthetic Bad', fields + ', alpn: [h2, http/1.1')],
  ['mismatched-closer', inline('Synthetic Bad', fields + ', ws-opts: {path: /fixture]')],
  ['extra-closer', inline('Synthetic Bad', fields + ', alpn: [h2]]')],
  ['unclosed-double-quote', inline('Synthetic Bad', fields.replace('fixture-only', '"fixture'))],
  ['unclosed-single-quote', inline('Synthetic Bad', fields.replace('fixture-only', "'fixture"))],
  ['dangling-double-escape', inline('Synthetic Bad', fields.replace('fixture-only', '"fixture\\'))],
  ['missing-entry-colon', inline('Synthetic Bad', fields + ', orphan')],
  ['empty-entry-key', inline('Synthetic Bad', fields + ', : ignored')],
  ['empty-middle-entry', inline('Synthetic Bad', fields + ', , tls: true')]
];
const boundaries = [
  ['inline-trailing-comment', inline('Synthetic Comment').trimEnd() + ' # synthetic\n', 'unsupported-flow'],
  ['multiline-flow', 'proxies:\n  - {name: Synthetic Multiline,\n     type: trojan, server: 203.0.113.10,\n     port: 443, password: fixture-only}\n', 'unsupported-flow'],
  ['block-scalar-name-boundary', block('|-').replace('    type:', '      Synthetic Block Scalar\n    type:'), 'block-scalar'],
  ['block-scalar-blank-boundary', block('Synthetic Block Blank', '|-\n      fixture-one\n\n      fixture-two'), 'block-scalar'],
  ['block-scalar-keywords-boundary', block('Synthetic Block Keywords', '|-\n      fixture-start\n      name: scalar-data\n      ech-opts: scalar-data'), 'block-scalar']
];

// PyYAML is independent of the production splitter. Fail explicitly when Python
// or PyYAML is missing; validation is never silently skipped.
const pythonValidator = String.raw`
import json, sys
try:
    import yaml
except ImportError:
    raise SystemExit("PyYAML is required: install it for the selected PYTHON interpreter")
class UniqueLoader(yaml.SafeLoader):
    def construct_mapping(self, node, deep=False):
        self.flatten_mapping(node)
        result = {}
        for key_node, value_node in node.value:
            key = self.construct_object(key_node, deep=deep)
            if key in result:
                raise yaml.constructor.ConstructorError(
                    "mapping", node.start_mark, "duplicate key", key_node.start_mark)
            result[key] = self.construct_object(value_node, deep=deep)
        return result
def load(text):
    try:
        return yaml.load(text, Loader=UniqueLoader), True
    except yaml.YAMLError:
        return None, False
def validate(case):
    source, input_ok = load(case["input"])
    output, output_ok = load(case["output"])
    chain, chain_ok = load(case["chain"])
    nodes = (source or {}).get("proxies") or []
    out_nodes = (output or {}).get("proxies") or []
    chain_nodes = (chain or {}).get("proxies") or []
    source_groups = {g["name"]: g.get("proxies") or []
                     for g in (source or {}).get("proxy-groups") or []}
    parsed_groups = {g["name"]: g.get("members") or [] for g in case["parsedGroups"]}
    output_groups = {g["name"]: g.get("proxies") or []
                     for g in (output or {}).get("proxy-groups") or []}
    names = {n["name"] for n in out_nodes} | set(output_groups)
    builtins = {"DIRECT", "REJECT", "REJECT-DROP", "PASS", "GLOBAL", "COMPATIBLE"}
    expected_transit = dict(nodes[0], name="Synthetic Transit") if nodes else None
    return {
        "id": case["id"], "inputValid": input_ok, "outputValid": output_ok,
        "nodeCountPreserved": case["parsedCount"] == len(nodes),
        "valuesPreserved": output_ok and nodes == out_nodes,
        "modelNamesPreserved": [n["name"] for n in case["parsed"]] == [n["name"] for n in nodes],
        "groupMembersPreserved": source_groups == parsed_groups and all(
            output_groups.get(name) == members for name, members in source_groups.items()),
        "groupReferencesResolve": output_ok and all(
            m in names or m in builtins for members in output_groups.values() for m in members),
        "chainValid": chain_ok,
        "transitValuesPreserved": chain_ok and bool(chain_nodes) and chain_nodes[0] == expected_transit,
        "landingPasswordPreserved": chain_ok and len(chain_nodes) == 2
            and chain_nodes[1].get("password") == 'fixture "landing,a" \\ # : b'
    }
payload = json.load(sys.stdin)
print(json.dumps({"validator": "PyYAML " + yaml.__version__ + " SafeLoader; duplicate keys rejected",
                  "results": [validate(case) for case in payload]}, ensure_ascii=True))
`;
function independentlyValidate(cases) {
  const result = cp.spawnSync(process.env.PYTHON || 'python', ['-c', pythonValidator], {
    cwd: root, windowsHide: true, encoding: 'utf8',
    input: JSON.stringify(cases), maxBuffer: 8 * 1024 * 1024
  });
  if (result.error) throw Error(`Python/PyYAML validation is required: ${result.error.message}`);
  if (result.status !== 0) {
    throw Error(`Independent YAML validator failed (${result.status}): ${result.stderr.trim()}`);
  }
  return JSON.parse(result.stdout);
}
function modelIsSafe(validation) {
  return Object.entries(validation).every(([key, value]) => key === 'id' || value === true);
}

async function main() {
  const { ConfigBuilder } = require(path.join(etsRoot, 'proxy/config/ConfigBuilder.ets'));
  const { SubscriptionLoader, parseSubscriptionTextFallback } =
    require(path.join(etsRoot, 'proxy/subscription/SubscriptionLoader.ets'));
  const { sanitizeTransitLinesForMobile, buildLandingProxyLines } =
    require(path.join(etsRoot, 'proxy/chain/ChainBuilder.ets'));
  const { ProxyMode, LandingProtocol } = require(path.join(etsRoot, 'contracts/ProxyContracts.ets'));
  const cache = loadCacheHelpers();
  const build = parsed => ConfigBuilder.buildMihomoConfig({
    mixedPort: 17891, controllerPort: 19091, controllerSecret: 'synthetic-not-a-secret',
    filesDir: '/synthetic/regression', parsed, groupSelections: new Map(), mode: ProxyMode.STANDARD
  });
  const checks = [];
  const cases = [];
  for (const [id, input] of [...positives, ...boundaries]) {
    const parsed = SubscriptionLoader.parseYaml(input);
    const fallback = parseSubscriptionTextFallback(input);
    const pasted = await SubscriptionLoader.parsePasted(input);
    const restored = cache.tryDeserializeParsedSubscriptionCache(
      cache.serializeParsedSubscriptionCache(input, parsed), input);
    const transit = parsed.proxies.length
      ? sanitizeTransitLinesForMobile(parsed.proxies[0].lines, 'Synthetic Transit') : [];
    const landing = buildLandingProxyLines('Synthetic Landing', 'Synthetic Transit', {
      enabled: true, name: 'Synthetic Landing', protocol: LandingProtocol.HTTP,
      server: '203.0.113.20', port: 8080, username: 'fixture-user',
      passwordEncrypted: '', tls: false
    }, 'fixture "landing,a" \\ # : b');
    const output = build(parsed);
    cases.push({
      id, input, output, parsed: parsed.proxies, parsedGroups: parsed.groups,
      parsedCount: parsed.proxies.length, fallbackAccepted: fallback.ok, pastedAccepted: pasted.ok,
      cacheRoundtrip: restored !== null && build(restored) === output,
      chain: 'proxies:\n' + [...transit, ...landing].map(line => '  ' + line).join('\n') + '\n'
    });
  }
  // Frozen original schema-1 damage: nested flow fields were split at the comma.
  // Do not create this fixture by calling the current parser.
  const legacy = {
    version: 1, fingerprint: cache.computeSubscriptionYamlFingerprint(wsRaw),
    data: { proxies: [{
      name: 'Synthetic WS', type: 'vless', server: '203.0.113.10', port: 443,
      lines: ['- name: Synthetic WS', '  type: vless', '  server: 203.0.113.10',
        '  port: 443', '  uuid: "00000000-0000-4000-8000-000000000000"',
        '  tls: true', '  network: ws', '  ws-opts: {path: /synthetic',
        '  headers: {Host: edge.invalid}}'],
      airport: '', regionCode: 'OTHER', regionLabel: '其他', regionTier: 4,
      isNativeTag: false, delayMs: -1, alive: false
    }], groups: [], ruleProviders: [], rules: [] }
  };
  const cached = cache.tryDeserializeParsedSubscriptionCache(JSON.stringify(legacy), wsRaw);
  const fresh = cases.find(test => test.id === 'nested-flow-ws');
  const recoveryOutput = build(cached ?? SubscriptionLoader.parseYaml(wsRaw));
  cases.push({ ...fresh, id: 'legacy-cache-recovery', output: recoveryOutput });
  const validation = independentlyValidate(cases);
  const byValidation = new Map(validation.results.map(result => [result.id, result]));
  for (const [id] of positives) {
    const result = cases.find(test => test.id === id);
    const yaml = byValidation.get(id);
    checks.push({
      id, pass: modelIsSafe(yaml) && result.fallbackAccepted && result.pastedAccepted && result.cacheRoundtrip,
      failedAssertions: [
        ...Object.entries(yaml).filter(([key, value]) => key !== 'id' && value !== true).map(([key]) => key),
        ...['fallbackAccepted', 'pastedAccepted', 'cacheRoundtrip'].filter(key => !result[key])
      ]
    });
  }
  checks.push({
    id: 'legacy-cache-recovery',
    pass: cached === null && recoveryOutput === fresh.output && modelIsSafe(byValidation.get('legacy-cache-recovery')),
    cacheDecision: cached === null ? 'miss; reparsed original raw YAML' : 'hit',
    currentSchema: cache.PARSED_CACHE_SCHEMA_VERSION, frozenSchema: legacy.version
  });
  for (const [id, input] of invalids) {
    const parsed = SubscriptionLoader.parseYaml(input);
    const fallback = parseSubscriptionTextFallback(input);
    const pasted = await SubscriptionLoader.parsePasted(input);
    checks.push({
      id, pass: parsed.proxies.length === 0 && !fallback.ok && !pasted.ok,
      parsedCount: parsed.proxies.length, fallbackAccepted: fallback.ok, pastedAccepted: pasted.ok
    });
  }
  const boundaryReport = boundaries.map(([id, , kind]) => {
    const result = cases.find(test => test.id === id);
    const fullyPreserved = modelIsSafe(byValidation.get(id));
    // Flow comments / multiline flow may stay rejected. If support is introduced,
    // preserving their complete models is a regression requirement.
    const safelyRejected = result.parsedCount === 0 && !result.fallbackAccepted && !result.pastedAccepted;
    if (kind === 'unsupported-flow') {
      // Rejection is recorded as a boundary, never counted as repaired support.
      if (!safelyRejected && !fullyPreserved) {
        checks.push({ id: `unsafe-new-boundary-acceptance:${id}`, pass: false });
      }
    }
    return {
      id, kind, parsedCount: result.parsedCount, fallbackAccepted: result.fallbackAccepted,
      fullyPreserved, safelyRejected, validation: byValidation.get(id),
      status: kind === 'block-scalar' ? 'inventory only; not a passed repair claim'
        : result.parsedCount === 0 ? 'explicitly unsupported' : 'accepted; must preserve values'
    };
  });
  const failed = checks.filter(check => !check.pass).map(check => check.id).sort();
  const expectedRed = [
    'quoted-comma-name', 'nested-flow-ws', 'inline-flow-array', 'single-quoted-comma',
    'quoted-colon-comma-value', 'double-escaped-name-comma', 'single-doubled-name-comma',
    'group-single-doubled-comma', 'legacy-cache-recovery', 'nested-mixed-collections',
    'single-doubled-password', 'double-escaped-password',
    'unclosed-nested-map', 'unclosed-nested-list', 'mismatched-closer', 'extra-closer',
    'unclosed-double-quote', 'unclosed-single-quote', 'dangling-double-escape',
    'missing-entry-colon', 'empty-entry-key', 'empty-middle-entry'
  ].sort();
  const expectedFailureSetMatches = JSON.stringify(failed) === JSON.stringify(expectedRed);
  console.log(JSON.stringify({
    source: sourceCommit || 'working tree', validator: validation.validator,
    checks, boundaries: boundaryReport, passed: checks.length - failed.length,
    failed: failed.length, ...(expectRed ? { expectedFailureSetMatches } : {}),
    loadedProductionSources: [...loadedSources].sort(),
    limits: 'Synthetic JS execution and independent YAML model validation only; no native core, device, network, or real subscription/cache.'
  }, null, 2));
  if (expectRed) {
    if (!expectedFailureSetMatches) {
      console.error(`Red baseline changed. Actual failures: ${failed.join(', ')}`);
      process.exitCode = 1;
    }
  } else if (failed.length) {
    process.exitCode = 1;
  }
}
main().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
}).finally(() => {
  Module._load = previousModuleLoad;
  if (previousEtsLoader) require.extensions['.ets'] = previousEtsLoader;
  else delete require.extensions['.ets'];
});
