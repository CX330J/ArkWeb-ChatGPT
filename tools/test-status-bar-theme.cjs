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
  hilog: { info() {} }, DOMAIN: 0, TAG: 'test', deviceInfo: { deviceType: 'phone' },
  isTrustedChatGptOrigin: url => url === 'https://chatgpt.com/'
};
const methods = ['onWebTheme', 'onConfigurationUpdate', 'syncWindowTheme',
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
  webTheme: 'system', contentReady: true, mainWindow: {
    setWindowBackgroundColor(value) { bg.push(value); },
    setWindowSystemBarProperties(p) { ink.push(p.statusBarContentColor); return Promise.resolve(); }
  }
});
eventHub.on('theme', a.onWebTheme);
let url = 'https://chatgpt.com/';
const b = new ctx.Bridge({ eventHub }, { getUrl: () => url });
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
function expect(dark) {
  assert.equal(storage.get('web'), dark);
  assert.equal(ink.at(-1), dark ? '#FFFFFF' : '#000000');
  assert.equal(bg.at(-1), dark ? '#000000' : '#FFFFFF');
}
a.onConfigurationUpdate({ colorMode: 1 });
expect(false);
vm.runInNewContext(script, page);
page.ohosBridge = { onWebTheme(value) { reports++; return b.onWebTheme(value); } };
mode = 'dark'; retry(); expect(true);
for (let i = 0; i < 1000; i++) observed();
assert.equal(reports, 1);
assert.equal(ink.length, 2);
a.onConfigurationUpdate({ colorMode: 0 });
a.onConfigurationUpdate({ colorMode: 1 }); expect(true);
mode = 'light'; observed(); expect(false);
a.onConfigurationUpdate({ colorMode: 0 }); expect(false);
mode = null; observed(); expect(true);
a.onConfigurationUpdate({}); a.onConfigurationUpdate({ colorMode: -1 }); expect(true);
a.onConfigurationUpdate({ colorMode: 1 }); expect(false);
mode = 'dark'; observed(); expect(true);
b.onNavigation('about:blank'); expect(false);
restored({ persisted: true }); expect(true);
url = 'https://other.invalid/';
assert.equal(b.onWebTheme('light'), false);
b.onNavigation(url); expect(false);
url = 'https://chatgpt.com/';
b.active = false;
assert.equal(b.onWebTheme('dark'), false);
assert.equal((index.match(/\.backgroundColor\(this\.webIsDark \?/g) || []).length, 2);
console.log('PASS status bar, reactive backgrounds, explicit / system themes, retries, deduplication, navigation and trust');
