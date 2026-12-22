// Cycle 19 R2 P0/P1 regression coverage. Runs production ArkTS through the
// TypeScript transpiler with mocked platform boundaries; it never uses a device.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const vm = require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const originalLoad = Module._load;
let ingressCallback;
let httpResponse;
let httpError;
let normalizeSubscription = () => { throw Error('native bridge unavailable; use fallback'); };
let destroyedRequests = 0;
let requestCalls = 0;
let mutateOnRequest = null;
const prefs = new Map();
let persistedPrefs = new Map();
const flushGates = [];
let flushCalls = 0;
let activeFlushes = 0;
let maxActiveFlushes = 0;
const logger = { info() {}, debug() {}, warn() {}, error() {}, fatal() {}, errorObject() {} };
class ProxyConfig {
  clearImplicitRules() { this.implicitCleared = true; }
  insertProxyRule(rule) { this.rule = rule; }
}
const http = {
  RequestMethod: { GET: 'GET' }, HttpDataType: { STRING: 'string' },
  createHttp() {
    return {
      request: async (_url, options) => {
        requestCalls++;
        http.lastOptions = options;
        if (httpError) throw httpError;
        if (mutateOnRequest) { mutateOnRequest(); mutateOnRequest = null; }
        return httpResponse;
      },
      destroy() { destroyedRequests++; }
    };
  }
};
http.lastOptions = null;
let nativePort = 31999;
const native = { webEgressPort: () => nativePort, webEgressBlock() {}, webEgressRoute: () => true };
const webview = { ProxyConfig, ProxyController: {
  applyProxyOverride(_config, callback) { ingressCallback = callback; }
} };
Module._load = function (name, parent, main) {
  const parentPath = parent ? parent.filename.replace(/\\/g, '/') : '';
  if (name === '@kit.ArkWeb') return { webview };
  if (name === '@kit.BasicServicesKit') return { BusinessError: Error, hilog: logger };
  if (name === '@kit.PerformanceAnalysisKit') return { hilog: logger };
  if (name === '@kit.NetworkKit') return { http, connection: {} };
  if (name === '@kit.ArkData') return { preferences: {
    getPreferencesSync: () => ({
      getSync: (key, fallback) => prefs.has(key) ? prefs.get(key) : fallback,
      putSync: (key, value) => prefs.set(key, value),
      deleteSync: key => prefs.delete(key),
      flush: async () => {
        flushCalls++;
        activeFlushes++;
        maxActiveFlushes = Math.max(maxActiveFlushes, activeFlushes);
        const snapshot = new Map(prefs);
        try {
          const gate = flushGates.length > 0 ? flushGates.shift() : null;
          if (gate) await gate.promise;
          persistedPrefs = snapshot;
        } finally {
          activeFlushes--;
        }
      }
    })
  } };
  if (name === '@kit.AbilityKit') return { common: {} };
  if (name === '@kit.CoreFileKit') return { fileIo: {}, picker: {} };
  if (name === '@kit.ArkTS') return { util: {} };
  if (name === 'libmihomo.so') return { default: native };
  if (parentPath.endsWith('/proxy/subscription/SubscriptionLoader.ets')) {
    if (name.endsWith('/core/MihomoCore')) {
      return { MihomoCore: { normalizeSubscription: value => normalizeSubscription(value) } };
    }
    if (name.endsWith('/filter/RegionDict')) return { classifyNodeRegion: () => ({ code: '', label: '', tier: 0 }) };
    if (name.endsWith('/config/ConfigBuilder')) return {
      q: value => String(value),
      blockScalarNameOf: () => null,
      YamlBlockScalarTracker: class { isPayload() { return false; } }
    };
  }
  if (parentPath.endsWith('/proxy/subscription/Subscriptions.ets')) {
    if (name.endsWith('/chain/ChainModel')) return { decodeYamlUnicodeEscapes: value => value };
    if (name.endsWith('/chain/ChainBuilder')) return {
      GROUP_FALLBACK: 'Fallback', GROUP_NEAR: 'Near', GROUP_PRIMARY: 'Primary', GROUP_REMOTE: 'Remote'
    };
    if (name.endsWith('/config/ConfigBuilder')) return {
      AUTO_GROUP: 'Auto', STANDARD_EXIT_GROUP: 'Exit', q: value => String(value),
      isInfoOrJunkNode: () => false
    };
    if (name.endsWith('/filter/RegionDict')) return { classifyNodeRegion: () => ({ code: '', label: '', tier: 0 }) };
    if (name.endsWith('/proxy/subscription/SubscriptionLoader')) return { SubscriptionLoader: {} };
  }
  if (parentPath.endsWith('/app/WebDownloadService.ets')) {
    if (name.endsWith('/core/CoreServices')) return { CoreServices: { logger } };
    if (name.endsWith('/WebErrorText')) return { describeCatchError: error => String(error.message || error) };
  }
  return originalLoad.call(this, name, parent, main);
};

function deferred() {
  let resolve, reject;
  const promise = new Promise((done, fail) => { resolve = done; reject = fail; });
  return { promise, resolve, reject };
}
function makeNode(name) {
  return {
    name, type: 'vless', server: 'node.example.com', port: 443,
    lines: ['- name: ' + name, '  type: vless'], airport: '', regionCode: '', regionLabel: '',
    regionTier: 0, isNativeTag: false, delayMs: 0, alive: false
  };
}

async function main() {
  const { WebEgressGate } = require(path.join(root, 'proxy/core/WebEgressGate.ets'));
  const { SubscriptionLoader, isAllowedProviderUrl, MAX_SUBSCRIPTION_BODY_BYTES,
    MAX_COMBINED_PROVIDER_BYTES, MAX_PARSED_PROXY_NODES, MAX_PARSED_PROXY_GROUPS } =
    require(path.join(root, 'proxy/subscription/SubscriptionLoader.ets'));
  const { PreferencesStore } = require(path.join(root, 'core/storage/PreferencesStore.ets'));
  const { PurityCache } = require(path.join(root, 'proxy/filter/PurityClient.ets'));
  const { buildFingerprintDocumentStartScript } = require(path.join(root, 'fingerprint/FingerprintScriptBuilder.ets'));
  const { ScreeningPipeline } = require(path.join(root, 'proxy/filter/ScreeningPipeline.ets'));
  const { defaultFilterConfig } = require(path.join(root, 'proxy/filter/FilterEngine.ets'));

  // P0 ingress failures keep both protected/open state false and are retryable.
  const gateInit = WebEgressGate.initialize();
  assert.equal(typeof ingressCallback, 'function');
  ingressCallback(new Error('proxy override rejected'));
  await assert.rejects(gateInit, /保护入口配置失败/);
  assert.equal(WebEgressGate.isProtected(), false);
  assert.equal(WebEgressGate.isOpen(), false);
  assert.equal(WebEgressGate.open(true, 7890, 0), false, 'failed ingress cannot open routing');
  ingressCallback(undefined);
  assert.equal(WebEgressGate.isProtected(), false, 'late callbacks cannot resurrect a failed attempt');
  const retry = WebEgressGate.initialize();
  ingressCallback(undefined);
  await retry;
  assert.equal(WebEgressGate.isProtected(), true);
  WebEgressGate.setAdvancedSecurityReady(true);
  console.log('PASS proxy override callback errors fail closed and permit retry');

  // P0 SSRF and response bounds: reject authority confusion and local IPv6,
  // while retaining ordinary public hosts and public mapped addresses.
  for (const url of [
    'http://example.com\\@127.0.0.1/x', 'https://localhost./feed',
    'https://a.localhost./feed', 'http://[::]/', 'http://[::1]/',
    'http://[fe80::1]/', 'https://[fc00::1]/', 'https://[fd12::1]/',
    'https://[::ffff:127.0.0.1]/', 'https://[::ffff:7f00:1]/',
    'https://[::ffff:192.168.1.1]/', 'https://127.0.0.1/feed',
    'https://[0:0:0:0:0:0:0:0]/', 'https://[0:0:0:0:0:0:0:1]/',
    'https://[0:0:0:0:0:ffff:7f00:1]/', 'https://[febf::1234]/',
    'https://[fcff:0:0:0:0:0:0:1]/', 'https://[fdff::1234]/',
    'https://[::ffff:a00:1]/', 'https://[::ffff:ac10:1]/',
    'https://[::ffff:a9fe:1]/', 'https://[::ffff:c0a8:101]/',
    'https://[::ffff:0:0]/', 'https://[::ffff:fe80::1]/',
    'https://localhost%2e/feed', 'https://a.LOCALHOST./feed',
    'https://0177.0.0.1/', 'https://0x7f.0.0.1/', 'https://2130706433/',
    'https://127.1/', 'https://127.0.0.1./', 'https://[fe80::1%25eth0]/'
  ]) assert.equal(isAllowedProviderUrl(url), false, 'reject ' + url);
  for (const url of [
    'https://example.com/provider', 'http://sub.example.net:8080/feed',
    'https://[2001:4860:4860::8888]/feed', 'https://[::ffff:0808:0808]/feed',
    'https://[::ffff:8.8.8.8]/feed', 'https://sub.example.net./feed',
    'https://user:pass@sub.example.net/feed?format=clash', 'https://8.8.8.8/feed'
  ]) assert.equal(isAllowedProviderUrl(url), true, 'retain public ' + url);
  assert.equal(isAllowedProviderUrl('https://fcbarcelona.example.com/feed'), true);

  httpResponse = { responseCode: 200, header: {}, result: 'proxies:\n  - name: node\n    type: ss\n    server: node.example.com\n    port: 443' };
  const closedCalls = requestCalls;
  assert.equal((await SubscriptionLoader.fetchAndParse('https://provider.example/feed')).ok, false,
    'closed gate rejects before creating an HTTP request');
  assert.equal(requestCalls, closedCalls);
  assert.equal(WebEgressGate.open(true, 7890, 1, 'wifi:test'), true);
  const fetchResult = await SubscriptionLoader.fetchAndParse('https://provider.example/feed');
  assert.equal(fetchResult.ok, true);
  assert.equal(http.lastOptions.maxLimit, MAX_SUBSCRIPTION_BODY_BYTES);
  assert.deepEqual(http.lastOptions.usingProxy, { host: '127.0.0.1', port: 31999, exclusionList: [] });
  assert.equal(http.lastOptions.maxRedirects, 0);
  assert.equal(destroyedRequests, 1);
  WebEgressGate.beginHandoff();
  const waitingCalls = requestCalls;
  assert.equal((await SubscriptionLoader.fetchAndParse('https://provider.example/feed')).ok, false);
  assert.equal(requestCalls, waitingCalls);
  assert.equal(WebEgressGate.open(true, 7890, 1, 'wifi:test'), true);
  nativePort = 0;
  const invalidPortCalls = requestCalls;
  assert.equal((await SubscriptionLoader.fetchAndParse('https://provider.example/feed')).ok, false);
  assert.equal(requestCalls, invalidPortCalls);
  nativePort = 31999;
  mutateOnRequest = () => WebEgressGate.block();
  assert.equal((await SubscriptionLoader.fetchAndParse('https://provider.example/feed')).ok, false,
    'gate changes during request fail closed');
  assert.equal(requestCalls, invalidPortCalls + 1);
  assert.equal(WebEgressGate.open(true, 7890, 1, 'wifi:test'), true);
  httpResponse = { responseCode: 200, header: {}, result: '界'.repeat(MAX_SUBSCRIPTION_BODY_BYTES / 2 + 1) };
  const oversized = await SubscriptionLoader.fetchAndParse('https://provider.example/feed');
  assert.equal(oversized.ok, false, 'cap is measured in UTF-8 bytes');
  assert.equal(destroyedRequests, 3, 'response teardown runs after oversize rejection');
  httpResponse = { responseCode: 200, header: {}, result: '\uD800' };
  assert.equal((await SubscriptionLoader.fetchAndParse('https://provider.example/feed')).ok, false,
    'unpaired UTF-16 must not pass UTF-8 validation');
  httpResponse = { responseCode: 200, header: {}, result: {} };
  assert.equal((await SubscriptionLoader.fetchAndParse('https://provider.example/feed')).ok, false);
  httpResponse = { responseCode: 503, header: {}, result: '' };
  assert.match((await SubscriptionLoader.fetchAndParse('https://provider.example/feed')).error, /HTTP 503/);
  httpError = Error('https://provider.example/feed?token=not-for-ui');
  const requestFailure = await SubscriptionLoader.fetchAndParse('https://provider.example/feed');
  assert.equal(requestFailure.ok, false);
  assert.doesNotMatch(requestFailure.error, /not-for-ui|provider\.example/);
  httpError = null;
  assert.equal(destroyedRequests, 7, 'every HTTP success/error path destroys its request');

  const fallbackNormalizer = normalizeSubscription;
  normalizeSubscription = () => JSON.stringify({ ok: true, yaml: '', error: '', providers: [
    { name: 'one', url: 'https://provider.example/one' },
    { name: 'two', url: 'https://provider.example/two' },
    { name: 'three', url: 'https://provider.example/three' }
  ] });
  httpResponse = { responseCode: 200, header: {}, result: 'x'.repeat(Math.floor(MAX_COMBINED_PROVIDER_BYTES / 3) + 1) };
  const combined = await SubscriptionLoader.parsePasted('proxy-providers: {}', false);
  assert.equal(combined.ok, false);
  assert.match(combined.error, /combined proxy-provider bodies/);
  assert.equal(destroyedRequests, 10);
  normalizeSubscription = () => JSON.stringify({ ok: true,
    yaml: '界'.repeat(Math.floor(MAX_SUBSCRIPTION_BODY_BYTES / 3) + 1), error: '', providers: [] });
  assert.match((await SubscriptionLoader.parsePasted('proxies: []')).error, /normalized subscription/);
  normalizeSubscription = fallbackNormalizer;

  const groups = SubscriptionLoader.parseYaml('proxy-groups:\n  - name: test\n    type: select\n    proxies: [A, A, B, A]\n');
  assert.deepEqual(groups.groups[0].members, ['A', 'B']);
  const blockMembers = SubscriptionLoader.parseGroups('proxy-groups:\n  - name: test\n    type: select\n    proxies:\n      - A\n      - A\n      - B\n      - A\n');
  assert.deepEqual(blockMembers[0].members, ['A', 'B']);
  const nodeYaml = 'proxies:\n' + Array.from({ length: MAX_PARSED_PROXY_NODES + 1 }, (_, index) =>
    '  - name: node-' + index + '\n    type: ss\n    server: node.example.com\n    port: 443').join('\n');
  assert.equal(SubscriptionLoader.parseYaml(nodeYaml).proxies.length, MAX_PARSED_PROXY_NODES);
  const groupYaml = 'proxy-groups:\n' + Array.from({ length: MAX_PARSED_PROXY_GROUPS + 1 }, (_, index) =>
    '  - name: group-' + index + '\n    type: select\n    proxies: [A]').join('\n');
  assert.equal(SubscriptionLoader.parseYaml(groupYaml).groups.length, MAX_PARSED_PROXY_GROUPS);
  console.log('PASS provider SSRF filters, UTF-8 bounds, request teardown, and group dedup');

  // P1 store: a write made during a pending flush joins a trailing pass.
  const store = new PreferencesStore();
  await store.init({});
  const firstGate = deferred();
  flushGates.push(firstGate);
  const firstPut = store.putString('first', '1');
  await Promise.resolve(); await Promise.resolve();
  assert.equal(flushCalls, 1);
  const trailingPut = store.putString('trailing', '2');
  firstGate.resolve();
  await Promise.resolve(); await Promise.resolve();
  assert.equal(flushCalls, 2, 'trailing dirty pass starts before completion');
  await Promise.all([firstPut, trailingPut]);
  assert.equal(persistedPrefs.get('trailing'), '2', 'trailing write is actually persisted');
  const durableGate = deferred();
  const deleteGate = deferred();
  flushGates.push(durableGate, deleteGate);
  const durablePut = store.putStringDurable('durable', '3');
  await Promise.resolve(); await Promise.resolve();
  const remove = store.remove('first');
  const durableSibling = store.putStringDurable('durable-sibling', '4');
  let durableDone = false;
  durablePut.then(() => { durableDone = true; });
  durableGate.resolve();
  await Promise.resolve(); await Promise.resolve();
  assert.equal(durableDone, false, 'durable write also waits for trailing delete/write flush');
  deleteGate.resolve();
  await Promise.all([durablePut, remove, durableSibling]);
  assert.equal(persistedPrefs.has('first'), false);
  assert.equal(persistedPrefs.get('durable-sibling'), '4');
  assert.equal(maxActiveFlushes, 1, 'durable and non-durable writers never overlap native flushes');
  const failureGate = deferred();
  flushGates.push(failureGate);
  const durableFailure = assert.rejects(store.putStringDurable('durable-failed', '5'), /关键状态保存失败/);
  failureGate.reject(Error('disk error'));
  await durableFailure;
  await store.putStringDurable('durable-retry', '6');
  assert.equal(persistedPrefs.get('durable-retry'), '6', 'pump can restart after failure');
  const burstBefore = flushCalls;
  await Promise.all([store.putString('burst', '7'), store.putNumber('number', 8), store.putBoolean('bool', true)]);
  assert.equal(flushCalls - burstBefore, 1, 'synchronous bursts still coalesce');
  console.log('PASS preference writes during flush drain through a trailing flush');

  // P1 LRU is a Map-order touch, with no array search/move hot path.
  const purity = new PurityCache();
  const entry = ip => ({ ip, cachedAtSec: 1, notBeforeSec: 0, lastError: '' });
  for (let i = 0; i < 128; i++) purity.put(entry('ip-' + i), 1);
  purity.get('ip-0', 2);
  purity.put(entry('ip-128'), 2);
  assert.equal(purity.get('ip-0', 3).ip, 'ip-0');
  assert.equal(purity.get('ip-1', 3), undefined);
  const puritySource = fs.readFileSync(path.join(root, 'proxy/filter/PurityClient.ets'), 'utf8');
  const touchBody = puritySource.slice(puritySource.indexOf('  private touch('), puritySource.indexOf('  private evictIfNeeded('));
  assert.doesNotMatch(touchBody, /indexOf|splice/);
  console.log('PASS purity cache LRU uses constant-time Map recency updates');

  // P1 WebGL only perturbs unsigned byte views; canvas export does not obtain
  // a 2D context from the caller's source canvas.
  const fp = {
    presetId: 'test', deviceLabel: 'test', deviceModel: 'test', androidVersion: '15', buildId: 'test',
    chromeMajor: 130, chromeFullVersion: '130', isMobile: true, userAgent: 'test', brands: [], platform: 'Android',
    platformVersion: '15', screenWidth: 400, screenHeight: 800, devicePixelRatio: 2,
    hardwareConcurrency: 8, deviceMemory: 8, maxTouchPoints: 5, webglVendor: 'Vendor', webglRenderer: 'Renderer',
    timezone: 'UTC', timezoneOffsetMinutes: 0, locale: 'en-US', languages: ['en-US'], acceptLanguage: 'en-US',
    seed: 1, fingerprintHash: 'test', canvasNoiseEnabled: true, webglNoiseEnabled: true, audioNoiseEnabled: false,
    clientRectsNoiseEnabled: false, webrtcProtectionEnabled: false, hideWebViewArtifacts: false
  };
  const fingerprintScript = buildFingerprintDocumentStartScript(fp);
  assert.match(fingerprintScript, /pixels instanceof Uint8Array\|\|pixels instanceof Uint8ClampedArray/);
  assert.doesNotMatch(fingerprintScript, /source\.getContext\("2d"\)/);
  assert.match(fingerprintScript, /source instanceof HTMLCanvasElement/);
  const builderSource = fs.readFileSync(path.join(root, 'fingerprint/FingerprintScriptBuilder.ets'), 'utf8');
  const builderFile = ts.createSourceFile('builder.ts', builderSource, ts.ScriptTarget.Latest, true);
  function sectionScript(name) {
    const section = builderFile.statements.find(statement => ts.isFunctionDeclaration(statement) && statement.name.text === name);
    const output = ts.transpileModule(section.getText(builderFile), {
      compilerOptions: { target: ts.ScriptTarget.ES2021 }
    }).outputText;
    return new Function(output + '\nreturn ' + name + '();')();
  }
  class GL {
    getParameter() { return 'native'; }
    readPixels() { this.lastArgs = Array.from(arguments); return 42; }
  }
  class GL2 extends GL {}
  // Give WebGL2 independent native methods, as actual browser prototypes do.
  GL2.prototype.getParameter = GL.prototype.getParameter;
  GL2.prototype.readPixels = GL.prototype.readPixels;
  vm.runInNewContext(sectionScript('buildWebGLJs'), {
    WebGLRenderingContext: GL, WebGL2RenderingContext: GL2,
    Uint8Array, Uint8ClampedArray, CFG: {}, SEED: 1,
    mmin: Math.min, mmax: Math.max, noiseFor: () => 1, markNative() {}
  });
  for (const Context of [GL, GL2]) {
    const gl = new Context();
    for (const pixels of [new Float32Array([-1.5, 0.25, 300.125]), new Uint16Array([1024, 65535]),
      new Int8Array([-128, 1, 127]), new Int16Array([-1024, 300]), new Uint32Array([0xffffffff])]) {
      const before = Array.from(pixels);
      assert.equal(gl.readPixels(0, 0, 1, 1, 0, 0, pixels), 42);
      assert.deepEqual(Array.from(pixels), before, pixels.constructor.name + ' remains untouched');
      assert.equal(gl.lastArgs[6], pixels, 'native receives original typed array');
    }
    for (const pixels of [new Uint8Array([0, 1, 254, 255]), new Uint8ClampedArray([0, 1, 254, 255])]) {
      gl.readPixels(0, 0, 1, 1, 0, 0, pixels);
      assert.deepEqual(Array.from(pixels), [0, 2, 255, 255], 'byte-only bounded noise remains enabled');
    }
    assert.equal(gl.readPixels(0, 0, 1, 1, 0, 0, 16), 42, 'WebGL2 buffer-offset overload survives');
  }
  class Context2D {
    getImageData() { return { data: new Uint8ClampedArray(4), width: 1, height: 1 }; }
    drawImage() {}
    putImageData() {}
  }
  class Canvas {
    constructor() { this.width = 1; this.height = 1; this.contextType = ''; }
    getContext(type) { this.contextType = this.contextType || type; return this.contextType === type ? new Context2D() : null; }
    toDataURL() { if (!(this instanceof Canvas)) throw TypeError('invalid receiver'); return 'data:image/png;base64,test'; }
    toBlob(callback) { if (!(this instanceof Canvas)) throw TypeError('invalid receiver'); callback('blob'); }
  }
  class Offscreen extends Canvas {
    convertToBlob() { return Promise.resolve('blob'); }
  }
  vm.runInNewContext(sectionScript('buildCanvasNoiseJs'), {
    CanvasRenderingContext2D: Context2D, HTMLCanvasElement: Canvas, OffscreenCanvas: Offscreen,
    document: { createElement: () => new Canvas() }, SEED: 1,
    mmin: Math.min, mmax: Math.max, noiseFor: () => 1, markNative() {}
  });
  const untyped = new Canvas();
  untyped.toDataURL();
  untyped.toBlob(() => {});
  assert.equal(untyped.contextType, '', 'HTML exports never acquire a context on an untyped source');
  assert.ok(untyped.getContext('webgl'), 'a WebGL context can still be selected after export');
  const untypedOffscreen = new Offscreen();
  await untypedOffscreen.convertToBlob();
  assert.equal(untypedOffscreen.contextType, '', 'Offscreen export also leaves source untyped');
  assert.throws(() => Canvas.prototype.toDataURL.call({ width: 1, height: 1 }), /invalid receiver/);
  console.log('PASS WebGL readPixels typed-array guard and canvas export type guard');

  // P1 pool merge stays functional under repeated duplicate names and members;
  // source checks make the former linear searches explicit regression gates.
  const { mergeSubscriptionPools } = require(path.join(root, 'proxy/subscription/Subscriptions.ets'));
  const pooled = [];
  for (let subscription = 0; subscription < 3; subscription++) {
    const nodes = [];
    const members = [];
    for (let i = 0; i < 250; i++) {
      nodes.push(makeNode('node-' + i));
      members.push('node-' + i, 'node-' + i);
    }
    pooled.push({ subscriptionName: 'sub-' + subscription, data: {
      proxies: nodes, groups: [{ name: 'all', type: 'select', members, now: '' }], ruleProviders: [], rules: []
    } });
  }
  const merged = mergeSubscriptionPools(pooled);
  assert.equal(merged.proxies.length, 750);
  assert.equal(merged.groups.length, 1);
  assert.equal(merged.groups[0].members.length, 750);
  const duplicateInput = subscriptionName => ({ subscriptionName, data: {
    proxies: [makeNode('same'), makeNode('same'), makeNode('same'), makeNode('same')],
    groups: [], ruleProviders: [], rules: []
  } });
  const duplicates = mergeSubscriptionPools([duplicateInput('first'), duplicateInput('second')]);
  assert.deepEqual(duplicates.proxies.map(proxy => proxy.name), [
    'same', '[first] same', '[first #2] same', '[first #3] same',
    '[second] same', '[second #2] same', '[second #3] same', '[second #4] same'
  ], 'suffix sequence and independent subscription naming stay backward compatible');
  const manyDuplicates = duplicateInput('same-sub');
  manyDuplicates.data.proxies = Array.from({ length: 5000 }, () => makeNode('same'));
  const largeMerged = mergeSubscriptionPools([manyDuplicates]);
  assert.equal(new Set(largeMerged.proxies.map(proxy => proxy.name)).size, 5000);
  assert.equal(largeMerged.proxies[4999].name, '[same-sub #4999] same');
  const subscriptionsSource = fs.readFileSync(path.join(root, 'proxy/subscription/Subscriptions.ets'), 'utf8');
  assert.doesNotMatch(subscriptionsSource, /function findGroup\(/);
  assert.doesNotMatch(subscriptionsSource, /target\.members\.indexOf\(/);
  console.log('PASS subscription pool merge deduplicates nodes/groups with Set and Map indexes');

  // P1 screening accepts a true 0ms probe and isolates rejected probes and
  // optional secondary samplers instead of aborting the whole screening run.
  const node = makeNode('zero-ms');
  const zeroRun = await new ScreeningPipeline(defaultFilterConfig(), async () => 0).run([node], []);
  assert.equal(zeroRun.evaluated.length, 1);
  assert.equal(zeroRun.evaluated[0].node.delayMs, 0);
  const failedRun = await new ScreeningPipeline(defaultFilterConfig(), async () => { throw Error('probe'); },
    undefined, async () => { throw Error('chat probe'); }, async () => { throw Error('purity probe'); })
    .run([makeNode('failed')], []);
  assert.equal(failedRun.evaluated.length, 0);
  const secondaryFailureRun = await new ScreeningPipeline(defaultFilterConfig(), async () => 1,
    undefined, async () => { throw Error('chat probe'); }, async () => { throw Error('purity probe'); })
    .run([makeNode('healthy')], []);
  assert.equal(secondaryFailureRun.evaluated.length, 1);
  const mixedRun = await new ScreeningPipeline(defaultFilterConfig(), name => {
    if (name === 'throws-sync') throw Error('sync probe');
    if (name === 'rejects') return Promise.reject(Error('async probe'));
    return Promise.resolve(0);
  }, undefined, () => { throw Error('sync chat'); }, () => { throw Error('sync purity'); })
    .run([makeNode('throws-sync'), makeNode('rejects'), makeNode('survives')], []);
  assert.deepEqual(mixedRun.evaluated.map(verdict => verdict.node.name), ['survives']);
  const multiConfig = defaultFilterConfig();
  multiConfig.enableMultiVerify = true;
  let probeCount = 0;
  const multiRun = await new ScreeningPipeline(multiConfig, async () => {
    probeCount++;
    if (probeCount === 2) throw Error('one verify sample failed');
    return 0;
  }).run([makeNode('multi')], []);
  assert.equal(multiRun.evaluated.length, 1, 'verification sample rejection cannot abort remaining samples');
  assert.equal(probeCount, 4, 'network probe plus every verification sample executes');
  console.log('PASS screening accepts 0ms and contains probe and sampler rejections');

  // Save-picker cancel and a failed copy keep their completed temp session retriable.
  const downloadSource = fs.readFileSync(path.join(root, 'app/WebDownloadService.ets'), 'utf8');
  const downloadFile = ts.createSourceFile('download.ts', downloadSource, ts.ScriptTarget.Latest, true);
  const coordinator = downloadFile.statements.find(statement => ts.isClassDeclaration(statement) &&
    statement.name.text === 'WebDownloadCoordinator');
  const saveMethod = coordinator.members.find(member => member.name && member.name.text === 'saveCompletedFile').getText(downloadFile);
  const methodOutput = ts.transpileModule('class DownloadHarness { ' + saveMethod + ' }', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  function downloadHarness(uris, copy, remove) {
    const HarnessClass = new Function('common', 'picker', 'extractFileName', 'streamCopyFile', 'deleteQuietly',
      'CoreServices', 'describeCatchError', 'TAG', methodOutput + '\nreturn DownloadHarness;')(
      {}, { DocumentSaveOptions: class {}, DocumentViewPicker: class { async save() { return uris; } } },
      value => value.split('/').pop(), copy, remove, { logger }, error => String(error), 'test');
    const harness = new HarnessClass();
    harness.activeSavePaths = new Set();
    harness.trackActiveSavePath = p => harness.activeSavePaths.add(p);
    harness.untrackActiveSavePath = p => harness.activeSavePaths.delete(p);
    harness.currentTempPath = '/cache/finished.bin';
    harness.currentSuggestedName = '';
    harness.clearSession = () => { harness.currentTempPath = ''; };
    return harness;
  }
  let cancelDeletes = 0;
  const cancelled = downloadHarness([], async () => {}, () => { cancelDeletes++; });
  await cancelled.saveCompletedFile({});
  assert.equal(cancelDeletes, 0);
  assert.equal(cancelled.currentTempPath, '/cache/finished.bin');
  let failureDeletes = 0;
  const failed = downloadHarness(['/document/file'], async () => { throw Error('copy error'); }, () => { failureDeletes++; });
  await failed.saveCompletedFile({});
  assert.equal(failureDeletes, 0);
  assert.equal(failed.currentTempPath, '/cache/finished.bin');
  let deleted = 0;
  const succeeded = downloadHarness(['/document/file'], async () => {}, () => { deleted++; });
  await succeeded.saveCompletedFile({});
  assert.equal(deleted, 1);
  assert.equal(succeeded.currentTempPath, '');
  const replacement = downloadHarness(['/document/file'], async () => {
    replacement.currentTempPath = '/cache/replacement.bin';
  }, () => {});
  await replacement.saveCompletedFile({});
  assert.equal(replacement.currentTempPath, '/cache/replacement.bin', 'late save does not clear a replacement download');
  assert.match(methodOutput, /result\.saved && this\.currentTempPath === tempPath/,
    'only a successful save owned by the current session cleans the temp');
  console.log('PASS completed downloads preserve cancelled/failed temp files and clean successful saves');
}

main().catch(error => { console.error(error); process.exitCode = 1; })
  .finally(() => { Module._load = originalLoad; });
