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
  [method('dismissWebOverlay'), method('finishWebOverlayBackRequest'),
    method('cancelWebOverlayBackRequest'), method('fallbackWebOverlayBack'),
    method('onBackPress', '')].join('\n') + '\n}', {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
}).outputText;
const Harness = new Function('DISMISS_WEB_OVERLAY_JS', 'appLogger', compiled + '\nreturn Harness;')(
  mod.exports.DISMISS_WEB_OVERLAY_JS, { info() {}, warn() {}, error() {} });
function pageFixture() {
  const page = new Harness();
  Object.assign(page, {
    webAttached: true, pageDisposed: false, webOverlayOpen: false,
    webOverlayBackRequestId: 0, webOverlayBackTimerId: -1,
    showMenu: false, calls: [],
    dismissCapsuleSettings: () => false,
    selfTestBarVisible: () => false,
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
page = pageFixture(); page.webOverlayOpen = true;
page.controller.accessStep = () => true;
assert.equal(page.onBackPress(), true);
assert.deepEqual(page.calls, ['web-overlay'], 'open sidebar consumes Back even when webpage history is available');
page = pageFixture(); page.webOverlayOpen = true; page.hubVisible = true;
assert.equal(page.onBackPress(), true); assert.equal(page.hubVisible, false);
assert.deepEqual(page.calls, [], 'native sheets take priority over webpage overlays');
page = pageFixture(); page.showMenu = true; page.webOverlayOpen = true;
assert.equal(page.onBackPress(), true); assert.deepEqual(page.calls, ['native-menu']);
page = pageFixture(); page.webOverlayOpen = true;
page.controller.runJavaScript = (_, callback) => callback(null, 'false');
assert.equal(page.onBackPress(), true); assert.equal(page.webOverlayOpen, false, 'failed hit clears stale bridge visibility');
assert.equal(page.onBackPress(), false); assert.deepEqual(page.calls, [],
  'failed hit allows the next Back to reach normal exit handling');
page = pageFixture(); page.webOverlayOpen = true;
page.controller.runJavaScript = (_, callback) => callback(null, 'false');
page.controller.accessStep = () => true;
assert.equal(page.onBackPress(), true);
assert.deepEqual(page.calls, ['backward'], 'failed hit falls through to web history on the same press');
page = pageFixture(); page.webOverlayOpen = true;
page.controller.runJavaScript = () => { throw Error('detached'); };
page.controller.accessStep = () => true;
assert.equal(page.onBackPress(), true); assert.deepEqual(page.calls, ['backward'],
  'IPC failure falls through to web history');
assert.equal(page.webOverlayOpen, false);
page = pageFixture(); page.controller.accessStep = () => true;
assert.equal(page.onBackPress(), true); assert.deepEqual(page.calls, ['backward']);
page = pageFixture(); page.webOverlayOpen = true; page.pageDisposed = true;
assert.equal(page.dismissWebOverlay(), false); assert.deepEqual(page.calls, []);
console.log('PASS native Back priorities, normal history/exit and stale/error/disposed guards');

const checks = async function () {
  const tick = () => new Promise(resolve => setTimeout(resolve, 200));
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
  const originalTags = document.getElementsByTagName.bind(document);
  let fullScans = 0;
  document.querySelectorAll = function (selector) { fullScans++; return original(selector); };
  document.getElementsByTagName = function (tag) { if (tag === 'button') fullScans++; return originalTags(tag); };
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
  const trigger = document.createElement('button');
  trigger.setAttribute('aria-label', '显示侧边栏');
  trigger.setAttribute('aria-expanded', 'false');
  trigger.style.cssText = 'position:fixed;left:20px;top:20px;width:48px;height:48px;z-index:10';
  let headerClicks = 0, panelClicks = 0;
  trigger.onclick = () => headerClicks++;
  document.body.appendChild(trigger); await tick();
  check(window.reports.at(-1) === false, 'visible signed-in show trigger does not report an open sidebar');
  trigger.setAttribute('aria-label', '隐藏侧边栏');
  trigger.setAttribute('aria-expanded', 'true'); await tick();
  check(window.reports.at(-1) === true, 'same signed-in trigger changing its label reports opening without a click');
  trigger.setAttribute('aria-expanded', 'false'); await tick();
  check(window.reports.at(-1) === false, 'collapsed expanded state overrides a stale hide label');
  trigger.setAttribute('aria-expanded', 'true'); await tick();
  check(window.reports.at(-1) === true, 'expanded-only changes are observed on the tracked trigger');
  const reparentedHost = document.createElement('div');
  reparentedHost.setAttribute('data-turn-id', 'reparented-container');
  document.body.appendChild(reparentedHost); reparentedHost.appendChild(trigger); await tick();
  reparentedHost.setAttribute('hidden', ''); await tick();
  check(window.reports.at(-1) === false,
    'a tracked trigger hidden after data-turn-id reparenting clears overlay state');
  reparentedHost.removeAttribute('hidden'); await tick();
  check(window.reports.at(-1) === true,
    'the same trigger reappearing after data-turn-id reparenting restores overlay state');
  const secondHost = document.createElement('div');
  secondHost.dataset.turnId = 'second-container';
  document.body.append(secondHost); await tick();
  const beforeMove = fullScans;
  secondHost.append(trigger); await tick();
  secondHost.setAttribute('inert', ''); await tick();
  check(window.reports.at(-1) === false, 'a second move between existing turn hosts observes the new inert ancestor');
  secondHost.removeAttribute('inert'); await tick();
  check(window.reports.at(-1) === true, 'the second host can rearm Back without a button mutation');
  check(fullScans === beforeMove, 'moving a tracked button between turns needs no document-wide discovery');
  const panel = document.createElement('aside');
  panel.style.cssText = 'position:fixed;inset:0;z-index:20;background:white';
  panel.innerHTML = '<button aria-label="隐藏侧边栏" aria-expanded="true" style="position:absolute;left:280px;top:20px;width:48px;height:48px"><span>关闭</span></button>';
  panel.firstChild.onclick = () => {
    panelClicks++; panel.remove();
    trigger.setAttribute('aria-label', '显示侧边栏');
    trigger.setAttribute('aria-expanded', 'false');
  };
  document.body.appendChild(panel); await tick();
  check(window.reports.at(-1) === true && !trigger.contains(document.elementFromPoint(44, 44)),
    'signed-in panel covers the earlier header trigger while keeping an exposed close control');
  attachment.showPopover(); await tick();
  check(window.__ohosDismissWebOverlay() === true && !attachment.matches(':popover-open') && panel.isConnected && panelClicks === 0,
    'attachment popover dismisses before the signed-in sidebar');
  await tick();
  check(window.reports.at(-1) === true, 'dismissing the popover retains the open sidebar state');
  const sidebarUrl = location.href, historySteps = window.nativeHistorySteps;
  check(window.nativePage.onBackPress() === true && panelClicks === 1 && headerClicks === 0,
    'Back clicks the exposed panel control instead of its covered header duplicate');
  await tick();
  check(window.nativeHistorySteps === historySteps && location.href === sidebarUrl,
    'production native Back closes the signed-in sidebar without navigating webpage history');
  check(window.reports.at(-1) === false && window.__ohosDismissWebOverlay() === false,
    'signed-in dismissal clears state and the next Back has no webpage overlay');
  trigger.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true }));
  trigger.setAttribute('aria-label', 'Hide Sidebar');
  trigger.setAttribute('aria-expanded', 'true');
  document.body.appendChild(panel);
  await Promise.resolve();
  check(window.nativePage.onBackPress() === true && panelClicks === 2 && headerClicks === 0 &&
    window.nativeHistorySteps === historySteps && !panel.isConnected,
    'native Back reaches the newly mounted drawer before deferred scans or geometry reports');
  await tick();
  check(!window.nativePage.webOverlayOpen, 'early native dismissal cancels stale opening state');
  trigger.setAttribute('aria-label', 'Hide Sidebar');
  trigger.setAttribute('aria-expanded', 'true'); await tick();
  check(window.reports.at(-1) === true, 'English signed-in hide label is recognized on the same tracked button');
  trigger.setAttribute('aria-label', 'Show sidebar'); await tick();
  check(window.reports.at(-1) === false, 'show label clears the sidebar even before expanded state catches up');
  trigger.remove(); await tick();
  const edgeBackdrop = document.createElement('button');
  edgeBackdrop.setAttribute('aria-label', 'Close Sidebar');
  edgeBackdrop.style.cssText = 'position:fixed;inset:0;z-index:30';
  const cover = document.createElement('aside');
  cover.style.cssText = 'position:fixed;left:0;top:0;bottom:0;right:8px;z-index:31;background:white';
  let edgeClicks = 0;
  edgeBackdrop.onclick = () => { edgeClicks++; edgeBackdrop.remove(); cover.remove(); };
  document.body.append(edgeBackdrop, cover); await tick();
  check(window.reports.at(-1) === true && window.__ohosDismissWebOverlay() === true && edgeClicks === 1,
    'an exposed backdrop edge remains dismissible when the panel covers its center');
  await tick();
  const composer = document.querySelector('#signed-composer');
  const setComposer = (expanded, state) => {
    composer.setAttribute('aria-expanded', expanded);
    composer.setAttribute('data-state', state);
  };
  let composerClicks = 0;
  composer.onclick = () => { composerClicks++; setComposer('false', 'closed'); };
  check(window.reports.at(-1) === false && window.__ohosDismissWebOverlay() === false,
    'closed resident composer and unrelated expanded controls never consume Back');
  setComposer('true', 'open'); await Promise.resolve();
  check(window.reports.at(-1) === true && !composer.matches(':popover-open'),
    'resident signed-in add-context trigger reports opening without a popover or DOM mount');
  const attachmentUrl = location.href, attachmentHistory = window.nativeHistorySteps;
  check(window.nativePage.onBackPress() === true && composerClicks === 1,
    'production native Back clicks the original signed-in composer toggle');
  await tick();
  check(window.reports.at(-1) === false && composer.getAttribute('aria-expanded') === 'false' &&
    window.nativeHistorySteps === attachmentHistory && location.href === attachmentUrl,
    'signed-in attachment closes without navigating available webpage history');
  setComposer('true', 'closed'); await tick();
  check(window.reports.at(-1) === true, 'composer aria-expanded-only opening is observed');
  setComposer('false', 'closed'); await tick();
  check(window.reports.at(-1) === false, 'composer aria-expanded-only closing is observed');
  setComposer('false', 'open'); await tick();
  check(window.reports.at(-1) === true, 'composer data-state-only opening is observed');
  setComposer('false', 'closed'); await tick();
  check(window.reports.at(-1) === false, 'composer data-state-only closing is observed');
  setComposer('true', 'open'); await tick();
  const composerCover = document.createElement('div');
  composerCover.style.cssText = 'position:fixed;left:20px;bottom:20px;width:48px;height:48px;z-index:50;background:white';
  document.body.appendChild(composerCover); window.dispatchEvent(new Event('resize')); await tick();
  const coveredHistory = window.nativeHistorySteps, coveredReports = window.reports.length;
  check(window.nativePage.onBackPress() === true && window.nativePage.webOverlayOpen === false && composerClicks === 1 &&
    window.nativeHistorySteps === coveredHistory + 1 && window.reports.length === coveredReports,
    'covered Back clears stale overlay state and falls through to webpage history');
  composerCover.remove(); window.dispatchEvent(new Event('resize')); await tick();
  check(window.reports.at(-1) === true && window.nativePage.onBackPress() === true && composerClicks === 1 &&
    window.nativeHistorySteps === coveredHistory + 2 && window.nativePage.webOverlayOpen === false,
    'after a failed close, subsequent Back continues through webpage history until overlay state resynchronizes');
  await tick();
  setComposer('true', 'open'); await tick();
  document.body.setAttribute('aria-hidden', 'true'); await tick();
  check(window.nativePage.webOverlayOpen === false, 'body-only attribute change schedules visibility reconciliation');
  document.body.removeAttribute('aria-hidden'); await tick();
  check(window.nativePage.webOverlayOpen === true, 'body-only recovery rearms Back');
  document.documentElement.setAttribute('inert', ''); await tick();
  check(window.nativePage.webOverlayOpen === false, 'html inert change reconciles visibility');
  document.documentElement.removeAttribute('inert'); await tick();
  check(window.nativePage.webOverlayOpen === true, 'html inert recovery rearms Back');
  const originalRects = composer.getClientRects.bind(composer), visible = originalRects()[0];
  composer.getClientRects = () => [{ width: 10, height: 10, left: -20, right: -10, top: 0, bottom: 10 }, visible];
  window.dispatchEvent(new Event('resize')); await tick();
  check(window.nativePage.webOverlayOpen === true, 'later visible rectangle is accepted when the first is offscreen');
  composer.getClientRects = originalRects; setComposer('false', 'closed'); await tick();
  const sidebarBeforeComposer = window.sidebarClicks;
  backdrop.classList.add('open'); setComposer('true', 'open'); await tick();
  attachment.showPopover(); await tick();
  check(window.__ohosDismissWebOverlay() === true && !attachment.matches(':popover-open') &&
    composerClicks === 1 && window.sidebarClicks === sidebarBeforeComposer,
    'HTML popover dismisses before both the signed-in composer menu and sidebar');
  await tick();
  check(window.nativePage.onBackPress() === true && composerClicks === 2 && backdrop.classList.contains('open') &&
    window.sidebarClicks === sidebarBeforeComposer,
    'signed-in composer dismisses before the underlying sidebar');
  await tick();
  check(window.reports.at(-1) === true && window.nativeHistorySteps === attachmentHistory + 2,
    'remaining sidebar keeps overlay state without webpage history navigation');
  check(window.nativePage.onBackPress() === true && window.sidebarClicks === sidebarBeforeComposer + 1,
    'next native Back closes the sidebar after the composer');
  await tick();
  check(window.reports.at(-1) === false && window.nativeHistorySteps === attachmentHistory + 2,
    'full attachment-sidebar dismissal restores closed state without webpage history');
  const composerScanStart = fullScans;
  const streamed = document.createDocumentFragment();
  for (let i = 0; i < 2000; i++) {
    const p = document.createElement('p'); p.textContent = 'signed-in streamed paragraph ' + i; streamed.appendChild(p);
  }
  document.querySelector('article').appendChild(streamed); await tick();
  check(fullScans === composerScanStart, 'tracking resident composer adds no full-document scan during 2,000 streamed paragraphs');
  attachment.showPopover(); await tick(); attachment.remove(); await tick();
  check(window.reports.at(-1) === false, 'removing an open popover clears its state');
  const count = window.reports.length; window.eval(window.productionScript); await tick();
  check(window.reports.length === count, 'reinjection installs no duplicate observers or reports');
  for (let cycle = 0; cycle < 2; cycle++) {
    window.dispatchEvent(new PageTransitionEvent('pagehide', { persisted: true }));
    backdrop.classList.add('open'); await tick();
    check(window.reports.at(-1) === false && !window.__ohosDismissWebOverlay(),
      'inactive document neither reports nor handles Back');
    window.dispatchEvent(new PageTransitionEvent('pageshow', { persisted: true }));
    check(window.reports.at(-1) === true, 'restore reconciles resident sidebar');
    backdrop.classList.remove('open'); await tick();
    check(window.reports.at(-1) === false, 'restored button still observes ancestor and class changes');
  }
  check(window.reports.length === count + 4, 'exactly one bridge call per state transition');
  return { passed, streamedParagraphs: 2000 };
};
const setup = `
// dump-dom virtual time does not advance compositor frames consistently.
// Keep production DOM/Popover APIs while advancing its scheduled frame work.
window.requestAnimationFrame = callback => setTimeout(() => callback(performance.now()), 16);
window.reports = []; window.sidebarClicks = 0;
window.NativeHarness = new Function('DISMISS_WEB_OVERLAY_JS', ${JSON.stringify(compiled + '\nreturn Harness;')})(${JSON.stringify(mod.exports.DISMISS_WEB_OVERLAY_JS)});
window.nativeHistorySteps = 0;
window.nativePage = new window.NativeHarness();
Object.assign(window.nativePage, {
  webAttached: true, pageDisposed: false, webOverlayOpen: false,
  webOverlayBackRequestId: 0, webOverlayBackTimerId: -1, showMenu: false,
  dismissCapsuleSettings: () => false,
  controller: {
    accessStep: () => true,
    backward() { window.nativeHistorySteps++; },
    runJavaScript(code, callback) { callback(null, String(window.eval(code))); }
  }
});
window.ohosBridge = { onWebOverlayState(open) {
  window.reports.push(open); window.nativePage.webOverlayOpen = open;
} };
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
  '<button hidden id="signed-composer-hidden" data-composer-navigation-target="add-context" aria-expanded="true" data-state="open"></button>' +
  '<button id="signed-composer" data-composer-navigation-target="add-context" aria-label="添加文件等内容" aria-expanded="false" data-state="closed" style="position:fixed;left:20px;bottom:20px;width:48px;height:48px;z-index:40">添加</button>' +
  '<button aria-expanded="true" data-state="open">unrelated expanded control</button>' +
  '<div id="oai-tooltip-1" popover="manual">tooltip</div><div id="octane-mobile-composer-actions-popover" popover="auto"><nav aria-label="添加附件操作">相机 照片 文件</nav></div>' +
  '<article></article><pre id="result">PENDING</pre><script>' + setup.replace(/<\/script/gi, '<\\/script') + '</script>');
const chrome = process.env.CHROME_EXECUTABLE || 'C:/Program Files/Google/Chrome/Application/chrome.exe';
const run = cp.spawnSync(chrome, ['--headless=new', '--disable-gpu', '--no-first-run',
  '--no-default-browser-check', '--disable-background-networking', '--run-all-compositor-stages-before-draw',
  '--user-data-dir=' + path.join(root, 'profile'), '--virtual-time-budget=18000', '--dump-dom',
  pathToFileURL(html).href], { encoding: 'utf8', windowsHide: true, timeout: 30000 });
assert.equal(run.status, 0, 'browser exited successfully: ' + run.stderr.slice(-1000));
const found = run.stdout.match(/<pre id="result">([^<]+)<\/pre>/);
assert.ok(found, 'browser returned a result');
assert.notEqual(found[1], 'PENDING', 'browser exhausted its virtual time before the overlay checks finished');
const result = JSON.parse(found[1].replace(/&quot;/g, '"').replace(/&amp;/g, '&'));
assert.ok(!result.error, JSON.stringify(result));
assert.equal(result.passed.length, 63, 'all browser checks completed');
console.log(JSON.stringify(result));
console.log('PASS production overlay discovery, actual Popover API and incremental streaming filter');
