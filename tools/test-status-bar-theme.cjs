const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const { EventEmitter } = require('node:events');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const read = name => fs.readFileSync(__dirname + '/../entry/src/main/ets/' + name + '.ets', 'utf8');
const index = read('pages/Index');
const ability = read('entryability/EntryAbility');
const script = index.split('const THEME_JS: string = `')[1].split('`;')[0];
const storage = new Map();
const eventHub = new EventEmitter();
const ink = [], bg = [];
const ctx = {
  AppStorage: { get: key => storage.get(key), setOrCreate: (key, value) => storage.set(key, value) },
  WEB_THEME_EVENT: 'theme', WEB_DARK_MODE: 'web', ConfigurationConstant: {
    ColorMode: { COLOR_MODE_DARK: 0, COLOR_MODE_LIGHT: 1 }
  },
  hilog: { info() {} }, appLogger: { info() {}, warn() {}, error() {} },
  DOMAIN: 0, TAG: 'test', deviceInfo: { deviceType: 'phone' },
  isTrustedChatGptOrigin: url => url === 'https://chatgpt.com/'
};
const chromeExports = {};
vm.runInNewContext(ts.transpileModule(read('web/WindowChromePolicy'), {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText, { exports: chromeExports });
Object.assign(ctx, { resolveChromeDark: chromeExports.resolveChromeDark,
  STATUS_BAR_OVERLAY_COVERS_KEY: 'cover', STATUS_BAR_OVERLAY_DARK_KEY: 'coverDark' });
const methods = ['onWebTheme', 'onConfigurationUpdate', 'syncWindowTheme',
  'queueWindowChromeReapply', 'reapplyWindowChrome',
  'applySystemBarStyle', 'applyWindowBackground'];
const ast = ts.createSourceFile('ability.ts', ability, ts.ScriptTarget.Latest, true);
const members = ast.statements.find(ts.isClassDeclaration).members
  .filter(m => methods.includes(m.name.getText(ast))).map(m => m.getText(ast));
assert.equal(members.length, methods.length);
const bridge = index.slice(index.indexOf('class OhosBridge {'), index.indexOf('// 图片/视频扩展名集合'));
vm.runInNewContext(ts.transpileModule(bridge + '\nclass Ability {\n' + members.join('\n') +
  '\n}\nglobalThis.Ability = Ability; globalThis.Bridge = OhosBridge;', {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
}).outputText, ctx);
const a = Object.assign(new ctx.Ability(), {
  systemBarWriter: new chromeExports.SystemBarStyleQueue(),
  chromeEpoch: 0,
  webTheme: 'system', contentReady: true, mainWindow: {
    setWindowBackgroundColor(value) { bg.push(value); },
    setWindowSystemBarProperties(p) { ink.push(p.statusBarContentColor); return Promise.resolve(); }
  }
});
eventHub.on('theme', a.onWebTheme);
let url = 'https://chatgpt.com/';
let frame = url;
const b = new ctx.Bridge({ eventHub }, { getUrl: () => url, getLastJavascriptProxyCallingFrameUrl: () => frame });
b.active = true;
let mode = null, observed, restored, retry, reports = 0;
const root = { getAttribute: key => key === 'data-theme' ? mode : null };
const page = {
  document: { documentElement: root },
  MutationObserver: class {
    constructor(fn) { observed = fn; }
    observe(target, options) {
      assert.equal(target, root);
      assert.deepEqual([...options.attributeFilter], ['data-theme']);
      assert.ok(!options.subtree);
    }
  },
  setTimeout(fn) { retry = fn; return 1; }, clearTimeout() {},
  addEventListener(name, fn) { if (name === 'pageshow') restored = fn; }
};
page.window = page.top = page;
async function expect(dark) {
  for (let i = 0; i < 8; i++) await Promise.resolve();
  assert.equal(storage.get('web'), dark);
  assert.equal(ink.at(-1), dark ? '#FFFFFF' : '#000000');
  assert.equal(bg.at(-1), dark ? '#000000' : '#FFFFFF');
}
(async () => {
a.onConfigurationUpdate({ colorMode: 1 });
await expect(false);
vm.runInNewContext(script, page);
page.ohosBridge = { onWebTheme(value) { reports++; return b.onWebTheme(value); } };
mode = 'dark'; retry(); await expect(true);
for (let i = 0; i < 1000; i++) observed();
assert.equal(reports, 1);
assert.equal(ink.length, 2);
a.onConfigurationUpdate({ colorMode: 0 });
a.onConfigurationUpdate({ colorMode: 0 }); await expect(true);
assert.ok(ink.length >= 2, 'unchanged system mode still rewrites status bar content color');
a.chromeEpoch = 2;
const writesBeforeStale = ink.length;
a.reapplyWindowChrome(1);
assert.equal(ink.length, writesBeforeStale, 'stale chrome epoch is dropped');
a.onConfigurationUpdate({ colorMode: 1 }); await expect(true);
mode = 'light'; observed(); await expect(false);
a.onConfigurationUpdate({ colorMode: 0 }); await expect(false);
mode = null; observed(); await expect(true);
a.onConfigurationUpdate({}); a.onConfigurationUpdate({ colorMode: -1 }); await expect(true);
a.onConfigurationUpdate({ colorMode: 1 }); await expect(false);
mode = 'dark'; observed(); await expect(true);
b.onNavigation('about:blank'); await expect(false);
restored({ persisted: true }); await expect(true);
url = 'https://other.invalid/';
assert.equal(b.onWebTheme('light'), false);
b.onNavigation(url); await expect(false);
url = 'https://chatgpt.com/';
frame = 'https://other.invalid/';
assert.equal(b.onWebTheme('dark'), false, 'an unrelated caller cannot borrow a trusted top-level URL');
let pullCalls = 0;
b.onPullRefreshRequest = () => { pullCalls++; return true; };
assert.equal(b.onPullRefresh(), false);
assert.equal(pullCalls, 0);
const signals = [];
b.onWebTimerActivityChanged = busy => signals.push(busy);
b.onWebTimerActivity(false);
frame = url;
assert.equal(b.onPullRefresh(), true);
assert.equal(pullCalls, 1);
b.onPullRefreshRequest = () => false;
assert.equal(b.onPullRefresh(), false);
b.onPullRefreshRequest = () => { throw Error('refresh unavailable'); };
assert.equal(b.onPullRefresh(), false);
b.onWebTimerActivity(null);
b.onWebTimerActivity(0);
b.onWebTimerActivity(false);
assert.deepEqual(signals, [true, true, true, false], 'only literal false from a trusted frame permits idle');
const unavailable = new ctx.Bridge({eventHub}, {getUrl: () => url,
  getLastJavascriptProxyCallingFrameUrl() { throw Error('no attached frame'); }});
unavailable.active = true;
assert.equal(unavailable.onWebTheme('dark'), false);
const detach = index.match(/  private releaseWebBridge\(\): void \{[\s\S]*?\n  \}/)[0];
const Owner = new Function('appLogger', ts.transpileModule('class Owner {\n' + detach + '\n}', {
  compilerOptions: {target: ts.ScriptTarget.ES2021}
}).outputText + '\nreturn Owner;')(ctx.appLogger);
assert.match(index.match(/  aboutToDisappear\(\): void \{[\s\S]*?\n  \}/)[0], /this\.releaseWebBridge\(\);/);
assert.doesNotMatch(index.match(/  onPageHide\(\): void \{[\s\S]*?\n  \}/)[0], /releaseWebBridge\(/);
for (const state of ['attached', 'detached', 'throws']) {
  let deletions = 0, callbacks = 0, lookups = 0;
  const controller = {
    getUrl() { lookups++; return url; },
    getLastJavascriptProxyCallingFrameUrl() { lookups++; return frame; },
    deleteJavaScriptRegister(name) {
      assert.equal(name, 'ohosBridge');
      deletions++;
      if (state === 'throws') throw Error('controller already detached');
    }
  };
  const bridgeObject = new ctx.Bridge({eventHub}, controller);
  const owner = Object.assign(new Owner(), {controller, jsBridge: bridgeObject, webAttached: state !== 'detached',
    jsProxyConfig: {name: 'ohosBridge'}});
  bridgeObject.active = true;
  const retained = () => { callbacks++; };
  bridgeObject.onPullRefreshRequest = bridgeObject.onWebOverlayChanged = bridgeObject.onWebTimerActivityChanged = retained;
  owner.releaseWebBridge(); owner.releaseWebBridge();
  assert.equal(bridgeObject.onPullRefresh(), false);
  bridgeObject.onWebOverlayState(true); bridgeObject.onWebTimerActivity(false);
  assert.equal(bridgeObject.onWebTheme('dark'), false);
  assert.notEqual(bridgeObject.onPullRefreshRequest, retained);
  assert.notEqual(bridgeObject.onWebOverlayChanged, retained);
  assert.notEqual(bridgeObject.onWebTimerActivityChanged, retained);
  assert.deepEqual([deletions, callbacks, lookups], [state === 'detached' ? 0 : 1, 0, 0]);
}
b.active = false;
assert.equal(b.onWebTheme('dark'), false);
assert.equal((index.match(/\.backgroundColor\(this\.webIsDark \?/g) || []).length, 5);
console.log('PASS status bar, reactive backgrounds, explicit / system themes, retries, deduplication, navigation and trust');

})().catch(error => { console.error(error); process.exitCode = 1; });
