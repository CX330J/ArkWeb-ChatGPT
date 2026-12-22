/* Regression checks for single IME avoidance and the composer tap fast path. */
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = rel => fs.readFileSync(path.join(root, rel), 'utf8');
const entry = read('entryability/EntryAbility.ets');
const index = read('pages/Index.ets');
const pill = read('ui/shell/EdgeControlPill.ets');
const anr = read('web/RenderAnrPolicy.ets');

function scripts(file) {
  const exports = {};
  const { outputText } = ts.transpileModule(read('component/' + file), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  });
  vm.runInNewContext(outputText, { exports });
  return exports;
}
const interaction = scripts('WebInteractionScripts.ets');
const perf = scripts('WebPerformanceScripts.ets');

// Require exactly one owner for each setting, including any later overrides.
assert.deepEqual([...entry.matchAll(/\.setKeyboardAvoidMode\s*\(([^)]+)\)/g)].map(m => m[1].trim()),
  ['KeyboardAvoidMode.NONE']);
assert.deepEqual([...index.matchAll(/\.keyboardAvoidMode\s*\(([^)]+)\)/g)].map(m => m[1].trim()),
  ['WebKeyboardAvoidMode.RESIZE_VISUAL']);
assert.match(entry, /setKeyboardAvoidMode\(KeyboardAvoidMode\.NONE\)/);
assert.match(index, /keep the layout viewport stable; only the visual viewport follows the IME/i);
assert.match(index, /\.padding\(\{ top: this\.statusBarTopVp\(\) \}\)/);
assert.doesNotMatch(index, /@Storage(?:Prop|Link)\(['"]ime\.heightPx['"]\)/);
assert.doesNotMatch(index, /keyboardAvoidMode\s*:\s*SheetKeyboardAvoidMode\.NONE/);

const listeners = {};
let now = 10000;
let lookups = 0;
let blurCalls = 0;
class FakeElement {
  constructor(match, parent = null) {
    this.match = match;
    this.parent = parent;
  }

  closest(selector) {
    lookups++;
    const selectors = selector.split(',');
    for (let node = this; node; node = node.parent) {
      if (selectors.includes(node.match)) return node;
    }
    return null;
  }

  blur() {
    blurCalls++;
    document.activeElement = null;
  }

  focus() {
    document.activeElement = this;
  }
}
const document = {
  activeElement: null,
  addEventListener(name, listener, options) {
    if (name === 'pointerdown') assert.ok(options.capture && options.passive);
    listeners[name] = listener;
  }
};
const window = { performance: { now: () => now } };
vm.runInNewContext(interaction.CHAT_INPUT_FOCUS_JS, {
  window, performance: window.performance, document, HTMLElement: FakeElement, Date: { now: () => now }
});
const tap = (target, isTrusted = true) => listeners.pointerdown({ target, isTrusted });
const composer = new FakeElement('[contenteditable]:not([contenteditable=false])');
const text = new FakeElement('span', composer);
const other = new FakeElement('textarea');

tap(text, false);
composer.focus();
assert.equal(document.activeElement, null, 'untrusted events cannot authorize focus');
assert.equal(window.__ohosInteractionAt, undefined);
for (const initial of [null, composer, new FakeElement('body'), text]) {
  document.activeElement = initial;
  now += 2000;
  lookups = 0;
  tap(text);
  const expected = initial === null || initial === composer ? 1 : 2;
  assert.equal(lookups, expected, 'resolve only the target and any distinct active element');
  assert.equal(window.__ohosInteractionAt, now, 'keep the render pause timestamp current');
  composer.focus();
  listeners.focusin({ target: composer });
  other.focus();
  assert.equal(document.activeElement, composer, 'only the tapped field can take focus');
}

for (const selector of ['button', '[aria-haspopup]', '[role=menuitem]', 'label',
  '[data-radix-collection-item]', '[data-radix-popper-content-wrapper]', '[data-radix-portal]']) {
  tap(new FakeElement('span', new FakeElement(selector)));
  assert.equal(blurCalls, 0, selector + ' must keep focus through pointerdown');
}
other.focus();
assert.equal(document.activeElement, other, 'a menu action may focus its new editor');
now += 801;
composer.focus();
assert.equal(document.activeElement, other, 'temporary focus permission expires');
tap(text);
assert.equal(blurCalls, 1, 'switching between editors blurs the previous one');
composer.focus();
tap(new FakeElement('main'));
assert.equal(blurCalls, 2, 'tapping blank space still dismisses the keyboard');
listeners.focusin({ target: composer });
assert.equal(blurCalls, 3, 'native autofocus without intent is rejected');

// Check registrations rather than imports, which can survive an accidental removal.
for (const name of ['PASSIVE_ROOT_LISTENERS_JS', 'CHAT_INPUT_FOCUS_JS', 'MEASURED_RENDER_JS',
  'SCROLL_PERF_JS', 'HAS_INVALIDATION_GUARD_JS']) {
  assert.ok(index.includes('{ script: ' + name + ','), name + ' must remain injected');
  assert.ok((perf[name] || interaction[name]).length > 0);
}
for (const event of ['window.addEventListener("focusin"', 'window.addEventListener("resize"',
  'window.visualViewport.addEventListener("resize"']) {
  assert.ok(perf.MEASURED_RENDER_JS.includes(event + ',markImeInteraction,'));
}
assert.match(perf.MEASURED_RENDER_JS, /t<interactionUntil/);
assert.doesNotMatch([index, ...Object.values(interaction), ...Object.values(perf)].join('\n'),
  /contain\s*:\s*layout\b/i);
// Web 120Hz boost arms on touch Down (no movement threshold); Up/Cancel extend it for the fling.
assert.match(index, /private readonly frameBoostIdleMs: number = 600/);
assert.match(index, /if \(kind === TOUCH_KIND_DOWN\) \{[\s\S]*?this\.frameBoostGestureActive = true;[\s\S]*?this\.armFrameRateBoost\(kind\);\s*return;\s*\}\s*if \(kind === TOUCH_KIND_MOVE\)/);
assert.match(index, /isFrameBoostReleaseTouch\(touchKind\)\s*\?\s*FRAME_BOOST_FLING_MS\s*:\s*this\.frameBoostIdleMs/);
assert.doesNotMatch(index, /frameBoostStartDistanceVp/);
assert.match(pill, /@StorageProp\('ime\.heightPx'\) @Watch\('onImeHeightChanged'\)/);
assert.match(pill, /visible !== this\.imeWasVisible[\s\S]*?new DisplaySync120HzBooster\(\)[\s\S]*?boostFor\(450\)/);
assert.match(anr, /ANR_GRACE_PERIOD_MS: number = 15000/);
assert.match(index, /}, ANR_GRACE_PERIOD_MS\)/);
assert.match(index, /\.enableDrag\(false\)/);
assert.match(index, /this\.coordinator\.handlePermissionRequest\(event\)/);
assert.match(read('app/AppCoordinator.ets'), /import \{ WebPermissionCoordinator \} from '\.\/WebPermissions'/);
assert.match(index, /from '\.\.\/app\/WebSecurityPolicy'/);
assert.match(index, /shouldBlockUnsafeTopLevelNavigation\(requestUrl\)/);
assert.doesNotMatch(index, /\.bypassVsyncCondition\s*\(/);

console.log('PASS single keyboard avoidance, composer focus fast path and high-load invariants');
