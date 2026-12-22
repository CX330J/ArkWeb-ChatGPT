'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const index = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/pages/Index.ets'), 'utf8').replace(/\r\n/g, '\n');

const breakpoint = Number(index.match(/const PHONE_BREAKPOINT_VP: number = (\d+);/)[1]);
const dockedHub = index.slice(index.indexOf('// 平板 / 2in1：Control Hub 停靠'),
  index.indexOf('// 手机：Control Hub 半模态'));
const phoneHubStart = index.indexOf('// 手机：Control Hub 半模态');
const phoneHubEnd = index.indexOf('// 指纹详情半模态', phoneHubStart);
const phoneHub = index.slice(phoneHubStart, phoneHubEnd);

assert.match(dockedHub, /if \(this\.hubVisible && this\.screenWidthVp\(\) >= PHONE_BREAKPOINT_VP\)/,
  'the docked Control Hub remains tablet-only');
assert.match(phoneHub,
  /if \(this\.screenWidthVp\(\) < PHONE_BREAKPOINT_VP\) \{\s*Stack\(\) \{\}\s*\.width\(1\)\.height\(1\)\.opacity\(0\)\s*\.bindSheet\(\$\$this\.hubVisible/,
  'the modal Control Hub bindSheet exists only in the phone-width branch');
assert.match(phoneHub, /if \(this\.screenWidthVp\(\) < PHONE_BREAKPOINT_VP\) \{\s*this\.hubVisible = false;/,
  'sheet disappearance keeps the shared hub state while the docked layout takes over');
for (const width of [breakpoint - 1, breakpoint, breakpoint + 1, 900]) {
  const docked = width >= breakpoint;
  const modal = width < breakpoint;
  assert.equal(docked && modal, false, `only one Hub surface is active at ${width}vp`);
}

function getMethod(name, visibility = 'private ') {
  const start = index.indexOf('  ' + visibility + name + '(');
  assert.ok(start >= 0, `production method exists: ${name}`);
  const parsed = ts.createSourceFile('Index.ets', 'class Harness {\n' + index.slice(start),
    ts.ScriptTarget.Latest, true);
  return parsed.statements[0].members[0].getText(parsed);
}

const methodNames = [
  'dismissWebOverlay',
  'finishWebOverlayBackRequest',
  'cancelWebOverlayBackRequest',
  'fallbackWebOverlayBack',
  'onBackPress'
];
const compiled = ts.transpileModule('class Harness {\n' + methodNames.map(name =>
  getMethod(name, name === 'onBackPress' ? '' : 'private ')).join('\n') + '\n}', {
  reportDiagnostics: true,
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
});
assert.deepEqual(compiled.diagnostics, [], 'production Back methods transpile cleanly');

let nextTimerId = 0;
const timers = new Map();
function schedule(callback, delay) {
  const id = ++nextTimerId;
  timers.set(id, { callback, delay });
  return id;
}
function cancelTimer(id) {
  timers.delete(id);
}
const Harness = new Function('DISMISS_WEB_OVERLAY_JS', 'appLogger', 'WebNavCommand',
  'setTimeout', 'clearTimeout', compiled.outputText + '\nreturn Harness;')(
  'dismiss-web-overlay', { warn() {}, error() {} }, { HOME: 'home' }, schedule, cancelTimer);

function fixture(options = {}) {
  timers.clear();
  const page = new Harness();
  page.calls = [];
  page.webAttached = true;
  page.pageDisposed = false;
  page.webOverlayOpen = true;
  page.webOverlayBackRequestId = 0;
  page.webOverlayBackTimerId = -1;
  page.fpVisible = false;
  page.subVisible = false;
  page.hubVisible = false;
  page.oauthVisible = false;
  page.showMenu = false;
  page.dismissCapsuleSettings = () => false;
  page.selfTestBarVisible = () => false;
  page.hideMenu = () => { page.showMenu = false; };
  page.handleNavCommand = command => page.calls.push(command);
  page.controller = {
    accessStep(step) {
      page.calls.push(`accessStep:${step}`);
      return options.canGoBack === true;
    },
    backward() { page.calls.push('backward'); },
    runJavaScript(code, callback) {
      assert.equal(code, 'dismiss-web-overlay');
      page.calls.push('web-overlay');
      if (options.runJavaScript) {
        options.runJavaScript(callback, page);
      } else {
        callback(null, 'true');
      }
    }
  };
  return page;
}

let page = fixture();
assert.equal(page.onBackPress(), true, 'the active overlay consumes Back while JS is pending');
assert.deepEqual(page.calls, ['web-overlay'], 'successful dismissal does not navigate history');
assert.equal(timers.size, 0, 'a confirmed dismissal cancels its fallback timer');

page = fixture({ canGoBack: true, runJavaScript(callback) { callback(null, 'false'); } });
assert.equal(page.onBackPress(), true, 'the failed overlay close still belongs to this Back press');
assert.equal(page.webOverlayOpen, false, 'a JS false result clears stale overlay state');
assert.deepEqual(page.calls, ['web-overlay', 'accessStep:-1', 'backward'],
  'a JS false result falls through to web history on the same press');

page = fixture({ canGoBack: true, runJavaScript(callback) { callback(new Error('JS failed'), ''); } });
page.onBackPress();
assert.equal(page.webOverlayOpen, false, 'a JavaScript error clears stale overlay state');
assert.deepEqual(page.calls, ['web-overlay', 'accessStep:-1', 'backward'],
  'a JavaScript error falls through to web history');

page = fixture({ canGoBack: true, runJavaScript() { throw new Error('controller detached'); } });
page.onBackPress();
assert.deepEqual(page.calls, ['web-overlay', 'accessStep:-1', 'backward'],
  'a synchronous IPC exception uses the same fallback');

let lateCallback;
page = fixture({ canGoBack: true, runJavaScript(callback) { lateCallback = callback; } });
assert.equal(page.onBackPress(), true, 'the native event is consumed while JS dismissal is pending');
assert.equal(timers.size, 1, 'a pending dismissal arms a bounded timeout');
const [timerId, timer] = timers.entries().next().value;
assert.equal(timer.delay, 500, 'the fallback deadline is bounded');
timers.delete(timerId);
timer.callback();
assert.equal(page.webOverlayOpen, false, 'timeout clears stale overlay state');
assert.deepEqual(page.calls, ['web-overlay', 'accessStep:-1', 'backward'],
  'timeout falls through to web history');
lateCallback(null, 'false');
assert.deepEqual(page.calls, ['web-overlay', 'accessStep:-1', 'backward'],
  'a late callback cannot run the fallback twice');

page = fixture({ runJavaScript(callback) { callback(null, 'false'); } });
assert.equal(page.onBackPress(), true, 'a failed overlay close consumes only the current press');
assert.equal(page.webOverlayOpen, false, 'failure closes the stale overlay state when no history exists');
assert.equal(page.onBackPress(), false, 'the next Back is no longer swallowed by stale overlay state');

page = fixture({ runJavaScript() {} });
assert.equal(page.onBackPress(), true);
assert.equal(page.onBackPress(), true, 'a repeated Back remains consumed while the same JS request is pending');
assert.equal(page.calls.filter(call => call === 'web-overlay').length, 1,
  'pending dismissal does not enqueue duplicate JavaScript calls');

let navigationCallback;
page = fixture({ canGoBack: true, runJavaScript(callback) { navigationCallback = callback; } });
assert.equal(page.onBackPress(), true);
page.cancelWebOverlayBackRequest();
page.webOverlayOpen = false;
assert.equal(timers.size, 0, 'page navigation cancels the pending fallback timer');
navigationCallback(null, 'false');
assert.deepEqual(page.calls, ['web-overlay'], 'a stale result cannot navigate the replacement page');

console.log('PASS ChatGPT UI P1-1/P1-2: Hub width gate, overlay fallback, timeout and stale callback guards');
