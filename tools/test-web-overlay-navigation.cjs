// Production browser-script/native-method regression. These controlled DOM
// checks do not replace emulator acceptance on the real online ChatGPT page.
const assert = require('node:assert/strict');
const cp = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const { pathToFileURL } = require('node:url');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/component/WebOverlayNavigation.ets'), 'utf8');
const mod = { exports: {} };
vm.runInNewContext(ts.transpileModule(source, {
  compilerOptions: { module: ts.ModuleKind.CommonJS }
}).outputText, { exports: mod.exports });
const script = mod.exports.WEB_OVERLAY_NAVIGATION_JS;
new vm.Script(script);
const index = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/pages/Index.ets'), 'utf8');
function method(name, visibility = 'private ') {
  const start = index.indexOf('  ' + visibility + name + '(');
  assert.ok(start >= 0, 'production method exists: ' + name);
  const parsed = ts.createSourceFile('page.ts', 'class Harness {\n' + index.slice(start), ts.ScriptTarget.Latest, true);
  return parsed.statements[0].members[0].getText(parsed);
}
const compiled = ts.transpileModule('class Harness {\n' +
  [method('dismissWebOverlay'), method('onBackPress', '')].join('\n') + '\n}', {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
}).outputText;
const Harness = new Function('DISMISS_WEB_OVERLAY_JS', compiled + '\nreturn Harness;')(
  mod.exports.DISMISS_WEB_OVERLAY_JS);
function pageFixture() {
  const page = new Harness();
  Object.assign(page, {
    webAttached: true, pageDisposed: false, webOverlayOpen: false,
    showMenu: false, calls: [],
    dismissCapsuleSettings: () => false,
    hideMenu() { this.showMenu = false; this.calls.push('native-menu'); },
    controller: {
      accessStep: () => false,
      backward() { page.calls.push('backward'); },
      runJavaScript(code, callback) {
        assert.equal(code, mod.exports.DISMISS_WEB_OVERLAY_JS);
        page.calls.push('web-overlay'); callback(null, 'true');
      }
    }
  });
  return page;
}
let page = pageFixture();
assert.equal(page.onBackPress(), false, 'closed webpage retains system exit behavior');
page.webOverlayOpen = true;
assert.equal(page.onBackPress(), true, 'open webpage overlay consumes system Back');
assert.deepEqual(page.calls, ['web-overlay']);
page = pageFixture(); page.webOverlayOpen = true; page.hubVisible = true;
assert.equal(page.onBackPress(), true); assert.equal(page.hubVisible, false);
assert.deepEqual(page.calls, [], 'native sheets take priority over webpage overlays');
page = pageFixture(); page.showMenu = true; page.webOverlayOpen = true;
assert.equal(page.onBackPress(), true); assert.deepEqual(page.calls, ['native-menu']);
page = pageFixture(); page.webOverlayOpen = true;
page.controller.runJavaScript = (_, callback) => callback(null, 'false');
assert.equal(page.onBackPress(), true); assert.equal(page.webOverlayOpen, false);
page = pageFixture(); page.webOverlayOpen = true;
page.controller.runJavaScript = () => { throw Error('detached'); };
page.controller.accessStep = () => true;
assert.equal(page.onBackPress(), true); assert.deepEqual(page.calls, ['backward']);
assert.equal(page.webOverlayOpen, false);
page = pageFixture(); page.controller.accessStep = () => true;
assert.equal(page.onBackPress(), true); assert.deepEqual(page.calls, ['backward']);
page = pageFixture(); page.webOverlayOpen = true; page.pageDisposed = true;
assert.equal(page.dismissWebOverlay(), false); assert.deepEqual(page.calls, []);
console.log('PASS native Back priorities, normal history/exit and stale/error/disposed guards');

const checks = async function () {
  const tick = () => new Promise(resolve => setTimeout(resolve, 100));
  const passed = [];
  const check = (condition, label) => {
    if (!condition) throw Error(label);
    passed.push(label);
  };
  await tick();
  check(JSON.stringify(window.reports) === '[false]', 'initial hidden mobile/desktop sidebars report closed');
  const tooltip = document.querySelector('#oai-tooltip-1');
  tooltip.showPopover(); await tick();
  check(window.reports.length === 1 && window.__ohosDismissWebOverlay() === false,
    'noninteractive tooltip never consumes Back');
  const attachment = document.querySelector('#octane-mobile-composer-actions-popover');
  attachment.showPopover(); await tick();
  check(window.reports.at(-1) === true, 'real HTML popover opening reports an active overlay');
  check(window.__ohosDismissWebOverlay() === true && !attachment.matches(':popover-open'),
    'Back uses hidePopover to close the attachment menu');
  await tick();
  check(window.reports.at(-1) === false && tooltip.matches(':popover-open'),
    'attachment dismissal clears state without dismissing tooltips');
  const backdrop = document.querySelector('#backdrop');
  backdrop.classList.add('open'); await tick();
  check(window.reports.at(-1) === true, 'preexisting sidebar class changes report opening');
  check(window.__ohosDismissWebOverlay() === true && window.sidebarClicks === 1,
    'Back clicks the visible sidebar backdrop instead of the hidden duplicate');
  await tick();
  check(window.reports.at(-1) === false, 'closing sidebar clears native overlay state');
  const original = document.querySelectorAll.bind(document);
  let fullScans = 0;
  document.querySelectorAll = function (selector) { fullScans++; return original(selector); };
  const fragment = document.createDocumentFragment();
  for (let i = 0; i < 2000; i++) {
    const p = document.createElement('p'); p.textContent = 'streamed paragraph ' + i; fragment.appendChild(p);
  }
  document.querySelector('article').appendChild(fragment); await tick();
  check(fullScans === 0, '2,000 streamed paragraphs cause zero full-document overlay scans');
  document.querySelector('article').firstChild.remove(); await tick();
  check(fullScans === 0, 'streamed-text removal does not scan or report overlays');
  for (let i = 0; i < 100; i++) document.dispatchEvent(new KeyboardEvent('keydown', { key: 'a', bubbles: true }));
  await tick();
  check(fullScans === 0, 'ordinary typing causes no full-document overlay scans');
  const holder = document.createElement('section');
  holder.innerHTML = '<button aria-label="Close sidebar" style="position:fixed;inset:0">close</button>';
  holder.firstChild.onclick = () => holder.remove(); document.body.appendChild(holder); await tick();
  check(window.reports.at(-1) === true, 'newly mounted English sidebar controls are discovered');
  window.__ohosDismissWebOverlay(); await tick();
  check(window.reports.at(-1) === false, 'removing the active sidebar clears its state');
  attachment.showPopover(); await tick(); attachment.remove(); await tick();
  check(window.reports.at(-1) === false, 'removing an open popover clears its state');
  const count = window.reports.length; window.eval(window.productionScript); await tick();
  check(window.reports.length === count, 'reinjection installs no duplicate observers or reports');
  return { passed, streamedParagraphs: 2000 };
};
const setup = `
// dump-dom virtual time does not advance compositor frames consistently.
// Keep production DOM/Popover APIs while advancing its scheduled frame work.
window.requestAnimationFrame = callback => setTimeout(() => callback(performance.now()), 16);
window.reports = []; window.sidebarClicks = 0;
window.ohosBridge = { onWebOverlayState(open) { window.reports.push(open); } };
document.querySelector('#backdrop').onclick = function () { window.sidebarClicks++; this.classList.remove('open'); };
document.querySelector('#hidden-close').onclick = function () { throw Error('hidden duplicate clicked'); };
window.productionScript = ${JSON.stringify(script)};
window.eval(window.productionScript);
window.addEventListener('load', async () => {
  try { document.querySelector('#result').textContent = JSON.stringify(await (${checks.toString()})()); }
  catch (error) { document.querySelector('#result').textContent = JSON.stringify({ error: error.message, reports: window.reports }); }
});`;
const root = fs.mkdtempSync(path.join(os.tmpdir(), 'chatgpt-overlay-check-'));
const html = path.join(root, 'check.html');
fs.writeFileSync(html, '<!doctype html><style>#backdrop{position:fixed;inset:0;visibility:hidden}#backdrop.open{visibility:visible}</style><body>' +
  '<button id="backdrop" aria-label="关闭边栏"></button><aside hidden><button id="hidden-close" aria-label="关闭边栏"></button></aside>' +
  '<div id="oai-tooltip-1" popover="manual">tooltip</div><div id="octane-mobile-composer-actions-popover" popover="auto"><nav aria-label="添加附件操作">相机 照片 文件</nav></div>' +
  '<article></article><pre id="result">PENDING</pre><script>' + setup.replace(/<\/script/gi, '<\\/script') + '</script>');
const chrome = process.env.CHROME_EXECUTABLE || 'C:/Program Files/Google/Chrome/Application/chrome.exe';
const run = cp.spawnSync(chrome, ['--headless=new', '--disable-gpu', '--no-first-run',
  '--no-default-browser-check', '--disable-background-networking', '--run-all-compositor-stages-before-draw',
  '--user-data-dir=' + path.join(root, 'profile'), '--virtual-time-budget=6000', '--dump-dom',
  pathToFileURL(html).href], { encoding: 'utf8', windowsHide: true, timeout: 30000 });
assert.equal(run.status, 0, 'browser exited successfully: ' + run.stderr.slice(-1000));
const found = run.stdout.match(/<pre id="result">([^<]+)<\/pre>/);
assert.ok(found, 'browser returned a result');
const result = JSON.parse(found[1].replace(/&quot;/g, '"').replace(/&amp;/g, '&'));
assert.ok(!result.error, JSON.stringify(result));
assert.equal(result.passed.length, 15, 'all browser checks completed');
console.log(JSON.stringify(result));
console.log('PASS production overlay discovery, actual Popover API and incremental streaming filter');
