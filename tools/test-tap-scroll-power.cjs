/* Focused regression checks for tap dispatch, idle UI work and long-page markers. */
const assert = require('node:assert/strict');
const cp = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (module, filename) => module._compile(ts.transpileModule(
  fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);

const root = path.join(__dirname, '../entry/src/main/ets');
const indexSource = fs.readFileSync(path.join(root, 'pages/Index.ets'), 'utf8');
const interaction = require(path.join(root, 'component/WebInteractionScripts.ets'));

// Keep the single-tap path free of page-wide zoom/gesture overrides. The Web SDK
// default zoom recognizer remains enabled for pinch-zoom; control-level CSS owns the
// double-tap latency reduction instead.
assert.equal(/\.zoomAccess\s*\(/.test(indexSource), false,
  'Web leaves zoomAccess at the pinch-zoom-preserving SDK default');
assert.equal(/\.bypassVsyncCondition\s*\(/.test(indexSource), false,
  'Web keeps the API-26 bypass-vsync crash path disabled');
assert.equal(/\.(?:PanGesture|TapGesture|LongPressGesture)\s*\(/.test(indexSource), false,
  'Web has no competing high-level gesture recognizer on ordinary taps');
assert.ok(indexSource.includes('.enableDrag(false)'),
  'ArkUI drag recognizer is disabled on the Web host');
assert.match(interaction.TOUCH_RESPONSE_CSS, /button/,
  'interactive controls receive the touch-action fast path');
assert.match(interaction.TOUCH_RESPONSE_CSS, /touch-action:manipulation/,
  'control taps opt out of the double-tap delay');
assert.equal(/(?:^|,)img(?:[,\[]|\s*\{)/.test(interaction.TOUCH_RESPONSE_CSS), false,
  'image pinch-zoom is not disabled by the control CSS');

function pageMethod(name, visibility) {
  const start = indexSource.indexOf('  ' + visibility + name + '(');
  assert.ok(start >= 0, 'production page method exists: ' + name);
  const parsed = ts.createSourceFile('page.ts', 'class Harness {\n' + indexSource.slice(start),
    ts.ScriptTarget.Latest, true);
  return parsed.statements[0].members[0].getText(parsed);
}

const methods = [pageMethod('onWebTouch', 'private '), pageMethod('onPageHide', '')];
const touchHarnessSource = ts.transpileModule('class Harness {\n' + methods.join('\n') + '\n}', {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
}).outputText;
const TouchHarness = new Function('TOUCH_KIND_DOWN', 'TOUCH_KIND_UP', 'TOUCH_KIND_MOVE',
  'TOUCH_KIND_CANCEL', 'isFrameBoostReleaseTouch', touchHarnessSource + '\nreturn Harness;')(
  0, 1, 2, 3, kind => kind === 1 || kind === 3);

const tapPage = new TouchHarness();
tapPage.lastTouchDownXvp = -1;
tapPage.lastTouchDownYvp = -1;
tapPage.frameBoostGestureActive = false;
tapPage.boostKinds = [];
tapPage.armFrameRateBoost = kind => tapPage.boostKinds.push(kind);
const touch = (type, x, y) => tapPage.onWebTouch({ type, touches: [{ x, y }] });

touch(0, 100, 100);
touch(2, 102, 102);
touch(1, 102, 102);
assert.deepEqual(tapPage.boostKinds, [0, 2, 1], 'Down arms immediately and Up extends the fling tail');
tapPage.boostKinds = [];
touch(0, 100, 100);
touch(2, 107, 100);
assert.deepEqual(tapPage.boostKinds, [0, 2], 'Move extends an already active Down window without a drag threshold');
touch(2, 110, 110);
touch(3, 110, 110);
assert.deepEqual(tapPage.boostKinds, [0, 2, 2, 3], 'an active touch stays boosted through cancel');
touch(3, 110, 110);
assert.deepEqual(tapPage.boostKinds, [0, 2, 2, 3], 'an idle cancel does not wake the display-rate pump');

const hidePage = new TouchHarness();
Object.assign(hidePage, {
  perfMark() {}, pageVisible: true, frameBoostGestureActive: true,
  lastTouchDownXvp: 20, lastTouchDownYvp: 30, stopped: false,
  frameBooster: { stop() { hidePage.stopped = true; } },
  setWebActive(active) { hidePage.webActive = active; },
  handoffToast: { setVisible(value) { hidePage.toastVisible = value; } },
  coordinator: { onPageHide() { hidePage.coordinatorHidden = true; } }
});
hidePage.onPageHide();
assert.equal(hidePage.toastVisible, false, 'the page must dismiss its handoff toast before hiding');
assert.equal(hidePage.frameBoostGestureActive, false, 'background clears any in-flight gesture');
assert.deepEqual([hidePage.lastTouchDownXvp, hidePage.lastTouchDownYvp], [-1, -1],
  'background clears stale hit-test coordinates');
assert.equal(hidePage.stopped, true, 'background releases the active frame pump');
assert.equal(hidePage.webActive, false, 'background inactivates the WebView');
assert.equal(hidePage.coordinatorHidden, true, 'background preserves coordinator handoff');
console.log('PASS Down arms frame boost immediately; move/up/cancel and background lifecycle remain covered');

const overlay = require(path.join(root, 'component/WebOverlayNavigation.ets'));
const perf = require(path.join(root, 'component/WebPerformanceScripts.ets'));
assert.equal(/getComputedStyle/.test(overlay.WEB_OVERLAY_NAVIGATION_JS), false,
  'sidebar overlay reports do not force a synchronous computed-style flush');
assert.equal(/backdrop-filter/.test(overlay.WEB_OVERLAY_NAVIGATION_JS), false,
  'sidebar overlay navigation does not inject a full-screen blur on tap');
const chrome = process.env.CHROME_EXECUTABLE || 'C:/Program Files/Google/Chrome/Application/chrome.exe';
const pageScript = `
window.requestAnimationFrame = callback => {
  window.rafCalls++;
  return setTimeout(() => callback(performance.now()), 16);
};
window.rafCalls = 0;
window.reports = [];
window.ohosBridge = { onWebOverlayState(open) { window.reports.push(open); } };
window.eval(${JSON.stringify(overlay.WEB_OVERLAY_NAVIGATION_JS)});
window.addEventListener('load', async () => {
  const check = (condition, label) => { if (!condition) throw Error(label); };
  const tick = () => new Promise(resolve => setTimeout(resolve, 200));
  try {
    await tick();
    let geometryReads = 0;
    let styleReads = 0;
    const rect = Element.prototype.getClientRects;
    Element.prototype.getClientRects = function() { geometryReads++; return rect.call(this); };
    const computed = window.getComputedStyle.bind(window);
    window.getComputedStyle = function() { styleReads++; return computed.apply(window, arguments); };
    const beforeReports = window.reports.length;
    const beforeFrames = window.rafCalls;
    document.querySelector('#idle-action').click();
    await tick();
    check(window.reports.length === beforeReports, 'ordinary tap does not report overlay state');
    check(window.rafCalls === beforeFrames, 'ordinary tap does not schedule a report frame');
    check(geometryReads === 0 && styleReads === 0, 'ordinary tap triggers no layout/style reads');

    document.querySelector('#attachment-trigger').click();
    await tick();
    check(document.querySelector('#attachment-popover').matches(':popover-open') &&
      window.reports.at(-1) === true, 'attachment-menu tap is still observed through Popover toggle');
    document.querySelector('#attachment-popover').hidePopover();
    await tick();
    check(window.reports.at(-1) === false, 'closing the attachment popover restores closed state');

    const sidebar = document.querySelector('#sidebar-close');
    geometryReads = 0;
    styleReads = 0;
    let hitTests = 0;
    const elementFromPoint = document.elementFromPoint.bind(document);
    document.elementFromPoint = function() {
      hitTests++;
      return elementFromPoint.apply(document, arguments);
    };
    sidebar.setAttribute('aria-expanded', 'true');
    await tick();
    check(window.reports.at(-1) === true, 'sidebar state remains visible to native Back');
    check(geometryReads === 1 && styleReads === 0 && hitTests === 0,
      'visible sidebar candidate uses one geometry read and zero HitTests without a style flush');

    const readyWrites = [];
    const styleWrites = [];
    const originalSetAttribute = Element.prototype.setAttribute;
    Element.prototype.setAttribute = function(name, value) {
      if (this.id === 'message-0' && name === 'data-ohos-render-skip') readyWrites.push(value);
      return originalSetAttribute.call(this, name, value);
    };
    const originalSetProperty = CSSStyleDeclaration.prototype.setProperty;
    CSSStyleDeclaration.prototype.setProperty = function(name, value) {
      if (this === document.querySelector('#message-0').style && name === '--ohos-block-size') {
        styleWrites.push(value);
      }
      return originalSetProperty.call(this, name, value);
    };
    window.ResizeObserver = class FakeResizeObserver {
      constructor(callback) { this.callback = callback; window.testResizeObserver = this; }
      observe() {}
      unobserve() {}
      trigger(target, height) {
        this.callback([{ target, contentRect: { height } }]);
      }
    };
    window.eval(${JSON.stringify(perf.MEASURED_RENDER_JS)});
    const message = document.querySelector('#message-0');
    check(!!window.testResizeObserver, 'long-page instrumentation installs the size observer');
    window.testResizeObserver.trigger(message, 180);
    window.testResizeObserver.trigger(message, 260);
    window.testResizeObserver.trigger(message, 340);
    check(readyWrites.filter(value => value === 'ready').length === 1,
      'streaming height changes set the render-ready marker once');
    check(styleWrites.length === 3,
      'each real height change updates the intrinsic-size placeholder');
    window.eval(${JSON.stringify(perf.PASSIVE_ROOT_LISTENERS_JS)});
    const rootListener = EventTarget.prototype.addEventListener;
    window.eval(${JSON.stringify(perf.SCROLL_PERF_JS)});
    const controller = new AbortController();
    const target = document.createElement('div');
    const options = Object.create({ signal: controller.signal, capture: true });
    let calls = 0;
    target.addEventListener('scroll', () => calls++, options);
    target.dispatchEvent(new Event('scroll'));
    controller.abort();
    target.dispatchEvent(new Event('scroll'));
    check(calls === 1, 'scroll listener keeps its inherited AbortSignal');
    check(EventTarget.prototype.addEventListener === rootListener, 'documentEnd does not wrap listeners twice');
    document.title = 'PASS';
  } catch (error) {
    document.title = 'FAIL ' + error.message;
  }
});`;

const messages = Array.from({ length: 24 }, (_, index) =>
  '<article id="message-' + index + '">turn ' + index + '</article>').join('');
const html = '<!doctype html><html><head></head><body>' +
  '<button id="idle-action">idle</button>' +
  '<button id="attachment-trigger" popovertarget="attachment-popover">attach</button>' +
  '<div id="attachment-popover" popover="auto">attachments</div>' +
  '<button id="sidebar-close" aria-label="Close sidebar" aria-expanded="false" ' +
  'style="position:fixed;left:10px;top:10px;width:40px;height:40px">close</button>' +
  '<main>' + messages + '</main><script>' + pageScript.replace(/<\/script/gi, '<\\/script') +
  '</script></body></html>';
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'tap-scroll-power-'));
const htmlPath = path.join(temp, 'fixture.html');
try {
  fs.writeFileSync(htmlPath, html);
  const run = cp.spawnSync(chrome, [
    '--headless=new', '--disable-gpu', '--no-first-run', '--no-default-browser-check',
    '--disable-background-networking', '--run-all-compositor-stages-before-draw',
    '--user-data-dir=' + path.join(temp, 'profile'), '--virtual-time-budget=5000',
    '--dump-dom', pathToFileURL(htmlPath).href
  ], { encoding: 'utf8', windowsHide: true, timeout: 30000 });
  assert.equal(run.status, 0, 'browser exits successfully: ' + run.stderr.slice(-1000));
  const title = run.stdout.match(/<title>([^<]*)<\/title>/);
  assert.ok(title && title[1] === 'PASS', 'focused browser checks pass: ' +
    (title ? title[1] : run.stdout.slice(-500)));
  console.log('PASS ordinary-tap hot path, sidebar/attachment discovery and streamed-size marker writes');
} finally {
  fs.rmSync(temp, { recursive: true, force: true, maxRetries: 3 });
}
