'use strict';

const assert = require('node:assert/strict');
const cp = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const { pathToFileURL } = require('node:url');
let ts;
try {
  ts = require(process.env.TYPESCRIPT_MODULE ||
    'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
} catch (devEcoError) {
  try {
    ts = require('typescript');
  } catch (packageError) {
    throw new Error('TypeScript is required for the .ets syntax check. DevEco lookup failed: ' +
      devEcoError.message + '; package lookup failed: ' + packageError.message);
  }
}

const modulePath = path.resolve(__dirname,
  '../entry/src/main/ets/component/WebTurnScrollFastPath.ets');
const source = fs.readFileSync(modulePath, 'utf8');
const transpiled = ts.transpileModule(source, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 },
  reportDiagnostics: true
});
const syntaxErrors = (transpiled.diagnostics || [])
  .filter(diagnostic => diagnostic.category === ts.DiagnosticCategory.Error);
assert.equal(syntaxErrors.length, 0,
  syntaxErrors.map(diagnostic => ts.flattenDiagnosticMessageText(diagnostic.messageText, '\n')).join('\n'));
const compiled = transpiled.outputText;
const moduleContext = { exports: {} };
vm.runInNewContext(compiled, moduleContext);
const {
  ENABLE_OFFSCREEN_TURN_POINTER_FASTPATH,
  WEB_TURN_SCROLL_FASTPATH_INJECTION_JS,
  buildWebTurnScrollFastPathScript
} = moduleContext.exports;

assert.equal(ENABLE_OFFSCREEN_TURN_POINTER_FASTPATH, false, 'production switch stays off');
assert.equal(WEB_TURN_SCROLL_FASTPATH_INJECTION_JS, buildWebTurnScrollFastPathScript(false));
assert.match(WEB_TURN_SCROLL_FASTPATH_INJECTION_JS, /\)\(false\);$/);
assert.match(buildWebTurnScrollFastPathScript(true), /\)\(true\);/);
assert.doesNotMatch(source, /getBoundingClientRect\s*\(/, 'fast path must not read geometry');
assert.doesNotMatch(source, /documentElement\.setAttribute|documentElement\.toggleAttribute|html\[.*scroll/i,
  'fast path must not toggle a document-wide scrolling selector');
assert.match(source, /observerMargin=Math\.round\(initialViewportHeight\*2\)/);
assert.match(source, /setProperty\("pointer-events","none","important"\)/);
assert.match(source, /getPropertyPriority\("pointer-events"\)/);
assert.match(source, /host!=="chatgpt\.com"/);
assert.match(source, /Math\.abs\([^;]*\)>=8/);
assert.match(source, /setTimeout\(endGesture,140\)/);
assert.match(source, /turns\.has\(entries\[j\]\.target\)&&!entries\[j\]\.isIntersecting/,
  'the IO callback second loop must skip unregistered targets');

class MiniEventTarget {
  constructor() {
    this.handlers = new Map();
  }

  addEventListener(type, listener) {
    const entries = this.handlers.get(type) || [];
    entries.push(listener);
    this.handlers.set(type, entries);
  }

  removeEventListener(type, listener) {
    const entries = this.handlers.get(type) || [];
    this.handlers.set(type, entries.filter(entry => entry !== listener));
  }

  dispatchEvent(event) {
    if (!event.target) event.target = this;
    event.currentTarget = this;
    for (const listener of [...(this.handlers.get(event.type) || [])]) listener(event);
    return true;
  }
}

class MiniStyle {
  constructor() {
    this.values = new Map();
  }

  getPropertyValue(name) {
    return this.values.has(name) ? this.values.get(name).value : '';
  }

  getPropertyPriority(name) {
    return this.values.has(name) ? this.values.get(name).priority : '';
  }

  setProperty(name, value, priority) {
    this.values.set(name, { value: String(value), priority: priority || '' });
  }

  removeProperty(name) {
    const old = this.getPropertyValue(name);
    this.values.delete(name);
    return old;
  }
}

function splitSelectors(selector) {
  const output = [];
  let start = 0;
  let square = 0;
  let round = 0;
  let quote = '';
  for (let i = 0; i < selector.length; i++) {
    const char = selector[i];
    if (quote) {
      if (char === quote && selector[i - 1] !== '\\') quote = '';
    } else if (char === '"' || char === "'") {
      quote = char;
    } else if (char === '[') {
      square++;
    } else if (char === ']') {
      square--;
    } else if (char === '(') {
      round++;
    } else if (char === ')') {
      round--;
    } else if (char === ',' && square === 0 && round === 0) {
      output.push(selector.slice(start, i).trim());
      start = i + 1;
    }
  }
  output.push(selector.slice(start).trim());
  return output.filter(Boolean);
}

function splitDescendantSelectors(selector) {
  const parts = [];
  let start = 0;
  let square = 0;
  let round = 0;
  let quote = '';
  for (let i = 0; i < selector.length; i++) {
    const char = selector[i];
    if (quote) {
      if (char === quote && selector[i - 1] !== '\\') quote = '';
    } else if (char === '"' || char === "'") {
      quote = char;
    } else if (char === '[') {
      square++;
    } else if (char === ']') {
      square--;
    } else if (char === '(') {
      round++;
    } else if (char === ')') {
      round--;
    } else if (/\s/.test(char) && square === 0 && round === 0) {
      const part = selector.slice(start, i).trim();
      if (part) parts.push(part);
      start = i + 1;
    }
  }
  const tail = selector.slice(start).trim();
  if (tail) parts.push(tail);
  return parts;
}

function simpleMatches(element, selector) {
  let expression = selector.trim();
  if (!expression) return false;

  const focused = expression.includes(':focus-within');
  expression = expression.replace(':focus-within', '');
  const negativeAttributes = [];
  expression = expression.replace(/:not\((\[[^\]]+\])\)/g, (_all, attrSelector) => {
    negativeAttributes.push(attrSelector);
    return '';
  });

  const tag = expression.match(/^[a-zA-Z][\w-]*/);
  if (tag && element.tagName.toLowerCase() !== tag[0].toLowerCase()) return false;
  const attributes = [...expression.matchAll(/\[([^\]=]+)(?:=(?:"([^"]*)"|'([^']*)'|([^\]]+)))?\]/g)];
  for (const match of attributes) {
    const name = match[1].trim();
    if (!element.hasAttribute(name)) return false;
    const value = match[2] ?? match[3] ?? match[4];
    if (value !== undefined && element.getAttribute(name) !== value.trim()) return false;
  }
  for (const negative of negativeAttributes) {
    const match = negative.match(/^\[([^\]=]+)(?:=["']([^"']*)["'])?\]$/);
    if (match && element.hasAttribute(match[1]) &&
      (match[2] === undefined || element.getAttribute(match[1]) === match[2])) return false;
  }
  if (focused && element.ownerDocument.activeElement &&
      element !== element.ownerDocument.activeElement &&
      !element.contains(element.ownerDocument.activeElement)) return false;
  return true;
}

function complexMatches(element, selector) {
  const parts = splitDescendantSelectors(selector);
  if (!parts.length || !simpleMatches(element, parts[parts.length - 1])) return false;
  let ancestor = element.parentElement;
  for (let i = parts.length - 2; i >= 0; i--) {
    while (ancestor && !simpleMatches(ancestor, parts[i])) ancestor = ancestor.parentElement;
    if (!ancestor) return false;
    ancestor = ancestor.parentElement;
  }
  return true;
}

class MiniElement extends MiniEventTarget {
  constructor(tagName, ownerDocument) {
    super();
    this.nodeType = 1;
    this.tagName = tagName.toUpperCase();
    this.ownerDocument = ownerDocument;
    this.parentElement = null;
    this.children = [];
    this.attributes = new Map();
    this.style = new MiniStyle();
    this.scrollTop = 0;
    this.rectReads = 0;
  }

  get isConnected() {
    return !!this.ownerDocument.documentElement &&
      this.ownerDocument.documentElement.contains(this);
  }

  appendChild(child) {
    if (child.parentElement) {
      child.parentElement.children = child.parentElement.children.filter(item => item !== child);
    }
    child.parentElement = this;
    this.children.push(child);
    return child;
  }

  removeChild(child) {
    this.children = this.children.filter(item => item !== child);
    child.parentElement = null;
    return child;
  }

  contains(node) {
    if (node === this) return true;
    for (const child of this.children) {
      if (child.contains(node)) return true;
    }
    return false;
  }

  hasAttribute(name) {
    return this.attributes.has(name);
  }

  getAttribute(name) {
    return this.attributes.has(name) ? this.attributes.get(name) : null;
  }

  setAttribute(name, value) {
    this.attributes.set(name, String(value));
  }

  removeAttribute(name) {
    this.attributes.delete(name);
  }

  matches(selector) {
    return splitSelectors(selector).some(part => complexMatches(this, part));
  }

  closest(selector) {
    let current = this;
    while (current) {
      if (current.matches(selector)) return current;
      current = current.parentElement;
    }
    return null;
  }

  querySelectorAll(selector) {
    const results = [];
    const visit = element => {
      for (const child of element.children) {
        if (child.matches(selector)) results.push(child);
        visit(child);
      }
    };
    visit(this);
    return results;
  }

  querySelector(selector) {
    return this.querySelectorAll(selector)[0] || null;
  }

  compareDocumentPosition(other) {
    const all = this.ownerDocument.documentElement.querySelectorAll('*');
    const order = [this.ownerDocument.documentElement, ...all];
    return order.indexOf(other) > order.indexOf(this) ? 4 : 2;
  }

  getBoundingClientRect() {
    this.rectReads++;
    this.ownerDocument.rectReads++;
    return { top: 0, left: 0, right: 0, bottom: 0, width: 0, height: 0 };
  }
}

class MiniDocument extends MiniEventTarget {
  constructor() {
    super();
    this.nodeType = 9;
    this.rectReads = 0;
    this.fullScanCount = 0;
    this.activeElement = null;
    this.visibilityState = 'visible';
    this.selection = { isCollapsed: true };
    this.documentElement = new MiniElement('html', this);
    this.body = new MiniElement('body', this);
    this.documentElement.appendChild(this.body);
    this.activeElement = this.body;
    this.scrollingElement = { scrollTop: 0 };
    this.documentElement.contains = this.documentElement.contains.bind(this.documentElement);
  }

  createElement(tagName) {
    return new MiniElement(tagName, this);
  }

  querySelectorAll(selector) {
    this.fullScanCount++;
    return this.documentElement.querySelectorAll(selector);
  }

  querySelector(selector) {
    return this.documentElement.querySelector(selector);
  }

  getSelection() {
    return this.selection;
  }
}

class MiniIntersectionObserver {
  constructor(callback, options, env) {
    this.callback = callback;
    this.options = options;
    this.env = env;
    this.targets = new Set();
    this.disconnected = false;
  }

  observe(target) {
    if (this.env.failObserve) throw new Error('observe failed');
    this.targets.add(target);
  }

  unobserve(target) {
    this.targets.delete(target);
  }

  disconnect() {
    this.disconnected = true;
    this.targets.clear();
  }

  emit(activeTargets) {
    const active = new Set(activeTargets);
    this.callback([...this.targets].map(target => ({
      target,
      isIntersecting: active.has(target)
    })));
  }
}

class MiniMutationObserver {
  constructor(callback, env) {
    this.callback = callback;
    this.env = env;
    this.disconnected = false;
    env.mutationObserver = this;
  }

  observe(target, options) {
    this.target = target;
    this.options = options;
  }

  disconnect() {
    this.disconnected = true;
  }

  emit(records) {
    this.callback(records);
  }
}

function makeHarness(options = {}) {
  const doc = new MiniDocument();
  const main = options.noMain ? null : doc.createElement('main');
  if (main) doc.body.appendChild(main);
  const turns = [];
  const total = options.turnCount === undefined ? 6 : options.turnCount;
  for (let i = 0; i < total; i++) {
    const turn = doc.createElement('article');
    turn.setAttribute('data-message-id', 'turn-' + i);
    if (i === options.liveTurn) turn.setAttribute('data-ohos-live-turn', '');
    if (i === options.skipTurn) turn.setAttribute('data-ohos-render-skip', 'pending');
    if (i === options.readyTurn) turn.setAttribute('data-ohos-render-skip', 'ready');
    if (i === options.hiddenTurn) turn.setAttribute('aria-hidden', 'true');
    if (i === options.busyTurn) turn.setAttribute('aria-busy', 'true');
    if (i === options.inlineTurn) turn.style.setProperty('pointer-events', 'auto', 'important');
    if (i === options.editorTurn) turn.appendChild(doc.createElement('textarea'));
    if (main) main.appendChild(turn);
    turns.push(turn);
    if (i === options.focusedTurn) doc.activeElement = turn;
  }
  if (options.nestedCandidate !== false && turns.length) {
    const nested = doc.createElement('div');
    nested.setAttribute('data-message-id', 'nested');
    turns[0].appendChild(nested);
  }
  if (options.overlay) {
    const dialog = doc.createElement('dialog');
    dialog.setAttribute('open', '');
    if (main) main.appendChild(dialog);
  }
  if (options.beforeInjection) options.beforeInjection({ doc, main, turns });

  let now = 0;
  let timerId = 0;
  const timers = new Map();
  const env = {
    failObserve: !!options.failObserve,
    io: null,
    observers: [],
    mutationObserver: null,
    tick(ms) {
      now += ms;
      while (true) {
        const due = [...timers.entries()].find(([, timer]) => timer.at <= now);
        if (!due) break;
        timers.delete(due[0]);
        due[1].fn();
      }
    }
  };
  const window = new MiniEventTarget();
  window.innerHeight = 800;
  window.location = { hostname: options.hostname || 'chatgpt.com' };
  window.IntersectionObserver = class extends MiniIntersectionObserver {
    constructor(callback, observerOptions) {
      super(callback, observerOptions, env);
      env.io = this;
      env.observers.push(this);
    }
  };
  window.MutationObserver = class extends MiniMutationObserver {
    constructor(callback) {
      super(callback, env);
    }
  };
  window.setTimeout = (fn, delay) => {
    const id = ++timerId;
    timers.set(id, { fn, at: now + Number(delay || 0) });
    return id;
  };
  window.clearTimeout = id => timers.delete(id);
  const context = {
    window,
    document: doc,
    location: window.location,
    IntersectionObserver: window.IntersectionObserver,
    MutationObserver: window.MutationObserver,
    setTimeout: window.setTimeout,
    clearTimeout: window.clearTimeout
  };
  vm.runInNewContext(options.script || buildWebTurnScrollFastPathScript(true), context, { timeout: 3000 });
  return { doc, main, turns, env, window, timers };
}

function emitScroll(harness, nextTop) {
  harness.doc.scrollingElement.scrollTop = nextTop;
  harness.doc.dispatchEvent({ type: 'scroll', target: harness.doc.scrollingElement });
}

function beginWheelScroll(harness, start, end) {
  harness.doc.scrollingElement.scrollTop = start;
  harness.doc.dispatchEvent({ type: 'wheel', deltaY: 24, target: harness.doc.body });
  emitScroll(harness, end);
}

function makeTurn(doc, id, attributes = {}) {
  const turn = doc.createElement('article');
  turn.setAttribute('data-message-id', 'turn-' + id);
  for (const [name, value] of Object.entries(attributes)) turn.setAttribute(name, value);
  return turn;
}

function appendDecorativeFormula(doc, turn) {
  const katex = doc.createElement('span');
  katex.setAttribute('class', 'katex');
  const mathml = doc.createElement('span');
  mathml.setAttribute('class', 'katex-mathml');
  mathml.appendChild(doc.createElement('math'));
  const html = doc.createElement('span');
  html.setAttribute('class', 'katex-html');
  html.setAttribute('aria-hidden', 'true');
  katex.appendChild(mathml);
  katex.appendChild(html);
  const icon = doc.createElement('svg');
  icon.setAttribute('aria-hidden', 'true');
  turn.appendChild(katex);
  turn.appendChild(icon);
  return { katex, html, icon };
}

function emitAttributeMutation(harness, target, attributeName) {
  harness.env.mutationObserver.emit([{ type: 'attributes', target, attributeName }]);
}

function assertRestored(turn, expectedValue, expectedPriority) {
  assert.equal(turn.style.getPropertyValue('pointer-events'), expectedValue);
  assert.equal(turn.style.getPropertyPriority('pointer-events'), expectedPriority);
}

function testDefaultOffAndRegistration() {
  const disabled = makeHarness({ script: WEB_TURN_SCROLL_FASTPATH_INJECTION_JS });
  assert.equal(disabled.env.io, null, 'default payload must not construct an observer');
  assert.equal(disabled.doc.handlers.get('scroll'), undefined, 'default payload must not install listeners');

  const harness = makeHarness({
    turnCount: 8, inlineTurn: 1, liveTurn: 2, hiddenTurn: 0,
    editorTurn: 3, focusedTurn: 4, busyTurn: 5, readyTurn: 1, skipTurn: 6
  });
  assert.ok(harness.env.io, 'enabled test payload should create its one observer');
  assert.equal(harness.env.io.options.rootMargin, '1600px 0px 1600px 0px');
  assert.equal(harness.env.io.targets.size, 8, 'only outer turns should be observed');
  assert.equal(harness.turns[1].getAttribute('data-ohos-render-skip'), 'ready');
  assert.equal(harness.turns[6].getAttribute('data-ohos-render-skip'), 'pending');
  harness.env.io.emit([harness.turns[0]]);
  assert.equal(harness.doc.fullScanCount, 1, 'initial registration is the only whole-document scan');

  beginWheelScroll(harness, 0, 20);
  assertRestored(harness.turns[0], '', '');
  assertRestored(harness.turns[1], 'none', 'important');
  assertRestored(harness.turns[2], '', '');
  assertRestored(harness.turns[3], '', '');
  assertRestored(harness.turns[4], '', '');
  assertRestored(harness.turns[5], '', '');
  assertRestored(harness.turns[6], '', '');
  assert.equal(harness.turns[1].style.getPropertyValue('pointer-events'), 'none');
  assert.equal(harness.turns[1].style.getPropertyPriority('pointer-events'), 'important');
  assert.equal(harness.doc.rectReads, 0, 'scroll entry must not read element geometry');
  assert.equal(harness.doc.fullScanCount, 1, 'scroll entry must not repeat full-page registration');

  harness.doc.dispatchEvent({ type: 'scrollend' });
  assertRestored(harness.turns[1], 'auto', 'important');
  assert.equal(harness.doc.rectReads, 0, 'scroll exit must not read element geometry');

  const dynamic = makeHarness({ turnCount: 6 });
  dynamic.env.io.emit([dynamic.turns[0]]);
  const tail = dynamic.doc.createElement('article');
  tail.setAttribute('data-turn-id', 'turn-6');
  dynamic.main.appendChild(tail);
  dynamic.env.mutationObserver.emit([{
    type: 'childList', addedNodes: [tail], removedNodes: []
  }]);
  assert.ok(dynamic.env.io.targets.has(tail), 'new turns are registered incrementally');
  dynamic.env.io.emit([dynamic.turns[0], tail]);
  beginWheelScroll(dynamic, 20, 40);
  assert.equal(dynamic.turns[3].style.getPropertyValue('pointer-events'), 'none',
    'a turn that ages out of the latest-three window can be pruned');
  assert.equal(tail.style.getPropertyValue('pointer-events'), '',
    'the newest dynamically registered turn stays protected');
  dynamic.doc.dispatchEvent({ type: 'scrollend' });
}

function testImmediateSemanticGuards() {
  const guards = [
    ['selectstart', () => ({ type: 'selectstart' })],
    ['copy', () => ({ type: 'copy' })],
    ['contextmenu', () => ({ type: 'contextmenu' })],
    ['selectionchange', harness => {
      harness.doc.selection.isCollapsed = false;
      return { type: 'selectionchange' };
    }],
    ['focusin', harness => ({ type: 'focusin', target: harness.turns[1] })],
    ['active touch in a pruned candidate', harness => ({
      type: 'touchstart',
      target: harness.turns[1],
      touches: [{ clientY: 100 }]
    })]
  ];

  for (const [name, makeEvent] of guards) {
    const harness = makeHarness({ turnCount: 8, inlineTurn: 1 });
    harness.env.io.emit([harness.turns[0]]);
    beginWheelScroll(harness, 0, 20);
    assert.equal(harness.turns[1].style.getPropertyValue('pointer-events'), 'none',
      name + ': expected an active pruning state before the guard');
    harness.doc.dispatchEvent(makeEvent(harness));
    for (const turn of harness.turns) {
      assert.notEqual(turn.style.getPropertyValue('pointer-events'), 'none',
        name + ': guard must immediately restore every candidate');
    }
    emitScroll(harness, 40);
    assert.equal(harness.turns[1].style.getPropertyValue('pointer-events'), 'auto',
      name + ': pruning stays locked for the current gesture');
    assert.equal(harness.doc.fullScanCount, 1, name + ': guard must not cause a full-page rescan');
  }
}

function testTouchCancelNavigationAndIdle() {
  for (const eventName of ['touchcancel', 'popstate', 'hashchange', 'pagehide']) {
    const harness = makeHarness({ turnCount: 8, inlineTurn: 1 });
    harness.env.io.emit([harness.turns[0]]);
    beginWheelScroll(harness, 0, 20);
    const event = { type: eventName };
    if (eventName !== 'touchcancel') harness.window.dispatchEvent(event);
    else harness.doc.dispatchEvent(event);
    assertRestored(harness.turns[1], 'auto', 'important');
    emitScroll(harness, 40);
    assertRestored(harness.turns[1], 'auto', 'important');
  }

  const idle = makeHarness({ turnCount: 8 });
  idle.env.io.emit([idle.turns[0]]);
  beginWheelScroll(idle, 0, 20);
  assert.equal(idle.turns[1].style.getPropertyValue('pointer-events'), 'none');
  idle.env.tick(140);
  assertRestored(idle.turns[1], '', '');

  const resized = makeHarness({ turnCount: 8 });
  resized.env.io.emit([resized.turns[0]]);
  beginWheelScroll(resized, 0, 20);
  const firstObserver = resized.env.io;
  resized.window.innerHeight = 600;
  resized.window.dispatchEvent({ type: 'resize' });
  assertRestored(resized.turns[1], '', '');
  assert.equal(resized.env.io.disconnected, false, 'resize suspends immediately without killing registration');
  resized.env.tick(180);
  assert.ok(firstObserver.disconnected, 'the old fixed-pixel observer is replaced safely');
  assert.notEqual(resized.env.io, firstObserver, 'viewport changes rebuild the overscan observer');
  assert.equal(resized.env.io.options.rootMargin, '1200px 0px 1200px 0px');
  resized.env.io.emit([resized.turns[0]]);
  beginWheelScroll(resized, 20, 40);
  assert.equal(resized.turns[1].style.getPropertyValue('pointer-events'), 'none',
    'pruning can resume after the viewport observer is re-evaluated');
}

function testDomainOverlayAndObservationFailure() {
  const wrongDomain = makeHarness({ hostname: 'chatgpt.com.evil.test' });
  assert.equal(wrongDomain.env.io, null, 'suffix lookalikes are not allowlisted');
  const allowedSubdomain = makeHarness({ hostname: 'app.chatgpt.com' });
  assert.ok(allowedSubdomain.env.io, 'ChatGPT subdomains stay within the explicit allowlist');

  const overlay = makeHarness({ overlay: true });
  assert.equal(overlay.env.io, null, 'an active overlay defers registration');
  const dialog = overlay.main.children[overlay.main.children.length - 1];
  overlay.main.removeChild(dialog);
  overlay.env.mutationObserver.emit([{
    type: 'childList', target: overlay.main, addedNodes: [], removedNodes: [dialog]
  }]);
  assert.ok(overlay.env.io, 'registration resumes once the initial overlay closes');

  const failedObserver = makeHarness({ failObserve: true, inlineTurn: 1 });
  assert.ok(failedObserver.env.io.disconnected, 'unstable IO observation must clean up');
  assertRestored(failedObserver.turns[1], 'auto', 'important');
  assert.equal(failedObserver.doc.handlers.get('scroll').length, 0,
    'failed observation removes installed hot-path listeners');

  const unstable = makeHarness();
  unstable.env.tick(1200);
  assert.ok(unstable.env.io.disconnected, 'missing stable IO callbacks abort after the watchdog');
}

function testDeferredRegistrationAndCleanup() {
  const deferred = makeHarness({ turnCount: 0, noMain: true });
  assert.equal(deferred.env.io, null, 'document-end injection waits for the SPA main');
  assert.ok(deferred.window.__ohosTurnScrollFastPath, 'pending registration blocks duplicate injection');

  const main = deferred.doc.createElement('main');
  for (let i = 0; i < 4; i++) main.appendChild(makeTurn(deferred.doc, 'spa-' + i));
  deferred.doc.body.appendChild(main);
  deferred.main = main;
  deferred.env.mutationObserver.emit([{
    type: 'childList', target: deferred.doc.body, addedNodes: [main], removedNodes: []
  }]);
  assert.ok(deferred.env.io, 'the bounded observer registers after four SPA turns appear');
  assert.equal(deferred.env.io.targets.size, 4);
  assert.equal(deferred.window.__ohosTurnScrollFastPath, 1);

  const timedOut = makeHarness({ turnCount: 0, noMain: true });
  timedOut.env.tick(8000);
  assert.equal(timedOut.window.__ohosTurnScrollFastPath, 0,
    'failed bounded registration tears down and clears its re-entrancy guard');
  assert.ok(timedOut.env.mutationObserver.disconnected, 'registration timeout disconnects its observer');

  const hiddenBeforeRegistration = makeHarness({ turnCount: 0, noMain: true });
  hiddenBeforeRegistration.window.dispatchEvent({ type: 'pagehide' });
  assert.equal(hiddenBeforeRegistration.window.__ohosTurnScrollFastPath, 0,
    'pagehide clears the pending re-entrancy guard');
  assert.ok(hiddenBeforeRegistration.env.mutationObserver.disconnected,
    'pagehide tears down the deferred registration observer');
}

function testProductionMarkersAndRemoval() {
  const harness = makeHarness({ turnCount: 8, readyTurn: 1, skipTurn: 2, inlineTurn: 1 });
  harness.env.io.emit([harness.turns[0]]);
  beginWheelScroll(harness, 0, 20);
  assert.equal(harness.turns[1].style.getPropertyValue('pointer-events'), 'none',
    'completed render-skip=ready turns may be pruned');
  assert.equal(harness.turns[2].style.getPropertyValue('pointer-events'), '',
    'render-skip=pending turns remain protected');
  harness.doc.dispatchEvent({ type: 'scrollend' });
  assertRestored(harness.turns[1], 'auto', 'important');

  beginWheelScroll(harness, 20, 40);
  assert.equal(harness.turns[1].style.getPropertyValue('pointer-events'), 'none');
  harness.turns[1].setAttribute('data-ohos-live-turn', '');
  emitAttributeMutation(harness, harness.turns[1], 'data-ohos-live-turn');
  assertRestored(harness.turns[1], 'auto', 'important',
    'becoming a live turn restores its previously pruned pointer state immediately');
  assert.equal(harness.env.io.disconnected, false, 'live-turn churn must not abort the fast path');
  assert.ok(harness.doc.handlers.get('scroll').length > 0, 'live-turn churn keeps listeners installed');
  harness.turns[1].removeAttribute('data-ohos-live-turn');
  emitAttributeMutation(harness, harness.turns[1], 'data-ohos-live-turn');
  assert.equal(harness.env.io.disconnected, false, 'removing a live marker also stays incremental');

  harness.doc.dispatchEvent({ type: 'scrollend' });
  beginWheelScroll(harness, 40, 60);
  assert.equal(harness.turns[1].style.getPropertyValue('pointer-events'), 'none',
    'a completed turn can re-enter pruning after its live marker is removed');
  harness.main.removeChild(harness.turns[1]);
  harness.env.mutationObserver.emit([{
    type: 'childList', target: harness.main, addedNodes: [], removedNodes: [harness.turns[1]]
  }]);
  assertRestored(harness.turns[1], 'auto', 'important',
    'removing a pruned turn restores its original inline declaration');
  assert.equal(harness.env.io.targets.has(harness.turns[1]), false,
    'removed turns are unregistered from IntersectionObserver');

  const measured = makeHarness({ turnCount: 8, skipTurn: 1 });
  measured.env.io.emit([measured.turns[0]]);
  beginWheelScroll(measured, 0, 20);
  assert.equal(measured.turns[1].style.getPropertyValue('pointer-events'), '',
    'render-skip=pending remains unsafe');
  measured.turns[1].setAttribute('data-ohos-render-skip', 'ready');
  emitAttributeMutation(measured, measured.turns[1], 'data-ohos-render-skip');
  assert.equal(measured.env.io.disconnected, false,
    'the production pending-to-ready transition updates without aborting');
  measured.doc.dispatchEvent({ type: 'scrollend' });
  beginWheelScroll(measured, 20, 40);
  assert.equal(measured.turns[1].style.getPropertyValue('pointer-events'), 'none',
    'the newly measured ready turn can enter the fast path on a later gesture');
}

function testWheelLifecycleAndTouchFallback() {
  const noScroll = makeHarness({ turnCount: 8 });
  noScroll.env.io.emit([noScroll.turns[0]]);
  noScroll.doc.dispatchEvent({ type: 'wheel', deltaY: 24, target: noScroll.doc.body });
  noScroll.env.tick(140);
  emitScroll(noScroll, 20);
  assert.equal(noScroll.turns[1].style.getPropertyValue('pointer-events'), '',
    'a no-scroll wheel gesture expires before a later programmatic scroll');

  const resetLock = makeHarness({ turnCount: 8 });
  resetLock.env.io.emit([resetLock.turns[0]]);
  resetLock.doc.dispatchEvent({ type: 'wheel', deltaY: 24, target: resetLock.doc.body });
  resetLock.doc.dispatchEvent({ type: 'selectstart' });
  resetLock.doc.selection.isCollapsed = true;
  resetLock.doc.dispatchEvent({
    type: 'touchstart', target: resetLock.doc.body, touches: [{ clientY: 100 }]
  });
  resetLock.doc.dispatchEvent({
    type: 'touchmove', target: resetLock.doc.body, touches: [{ clientY: 90 }]
  });
  emitScroll(resetLock, 20);
  assert.equal(resetLock.turns[1].style.getPropertyValue('pointer-events'), 'none',
    'a new touch gesture clears a stale semantic lock from an earlier wheel gesture');

  const fallback = makeHarness({ turnCount: 8 });
  fallback.env.io.emit([fallback.turns[0]]);
  fallback.doc.dispatchEvent({
    type: 'touchmove', target: fallback.turns[1], touches: [{ clientY: 200 }]
  });
  fallback.doc.dispatchEvent({
    type: 'touchmove', target: fallback.doc.body, touches: [{ clientY: 180 }]
  });
  emitScroll(fallback, 20);
  assert.equal(fallback.turns[1].style.getPropertyValue('pointer-events'), '',
    'touchmove fallback protects the active touch turn');

  const activeTurn = makeHarness({ turnCount: 8 });
  activeTurn.env.io.emit([activeTurn.turns[0]]);
  activeTurn.doc.dispatchEvent({
    type: 'touchstart', target: activeTurn.turns[0], touches: [{ clientY: 100 }]
  });
  activeTurn.doc.dispatchEvent({
    type: 'touchmove', target: activeTurn.doc.body, touches: [{ clientY: 80 }]
  });
  emitScroll(activeTurn, 20);
  assert.equal(activeTurn.turns[1].style.getPropertyValue('pointer-events'), '',
    'a touch that starts inside any registered turn locks pruning for the gesture');

  const noStartOutsideTurn = makeHarness({ turnCount: 8 });
  noStartOutsideTurn.env.io.emit([noStartOutsideTurn.turns[0]]);
  noStartOutsideTurn.doc.dispatchEvent({
    type: 'touchmove', target: noStartOutsideTurn.doc.body, touches: [{ clientY: 200 }]
  });
  noStartOutsideTurn.doc.dispatchEvent({
    type: 'touchmove', target: noStartOutsideTurn.doc.body, touches: [{ clientY: 180 }]
  });
  emitScroll(noStartOutsideTurn, 20);
  assert.equal(noStartOutsideTurn.turns[1].style.getPropertyValue('pointer-events'), 'none',
    'touchmove fallback initializes its vertical baseline and can detect a later delta');

  for (const input of ['wheel', 'touchstart', 'multi-touch']) {
    const selected = makeHarness({ turnCount: 8 });
    selected.env.io.emit([selected.turns[0]]);
    selected.doc.selection.isCollapsed = false;
    if (input === 'wheel') {
      selected.doc.dispatchEvent({ type: 'wheel', deltaY: 24, target: selected.doc.body });
      emitScroll(selected, 20);
    } else if (input === 'touchstart') {
      selected.doc.dispatchEvent({
        type: 'touchstart', target: selected.doc.body, touches: [{ clientY: 100 }]
      });
      selected.doc.dispatchEvent({
        type: 'touchmove', target: selected.doc.body, touches: [{ clientY: 80 }]
      });
      emitScroll(selected, 20);
    } else {
      selected.doc.dispatchEvent({
        type: 'touchstart', target: selected.doc.body,
        touches: [{ clientY: 100 }, { clientY: 110 }]
      });
      selected.doc.dispatchEvent({
        type: 'touchmove', target: selected.doc.body, touches: [{ clientY: 80 }]
      });
      emitScroll(selected, 20);
    }
    assert.equal(selected.turns[1].style.getPropertyValue('pointer-events'), '',
      input + ': selection or multi-touch locks pruning for the gesture');
  }
}

function testOverlayAndObserverMembershipGuards() {
  const harness = makeHarness({ turnCount: 8, inlineTurn: 1 });
  harness.env.io.emit([harness.turns[0]]);
  beginWheelScroll(harness, 0, 20);
  const tooltip = harness.doc.createElement('div');
  tooltip.setAttribute('role', 'tooltip');
  tooltip.setAttribute('data-state', 'open');
  harness.doc.body.appendChild(tooltip);
  harness.env.mutationObserver.emit([{
    type: 'childList', target: harness.doc.body, addedNodes: [tooltip], removedNodes: []
  }]);
  assertRestored(harness.turns[1], 'auto', 'important',
    'an open transient Radix tooltip restores candidates immediately');
  assert.equal(harness.env.io.disconnected, false, 'a transient tooltip suspends rather than aborts');
  harness.doc.body.removeChild(tooltip);
  harness.env.mutationObserver.emit([{
    type: 'childList', target: harness.doc.body, addedNodes: [], removedNodes: [tooltip]
  }]);
  harness.doc.dispatchEvent({ type: 'scrollend' });
  beginWheelScroll(harness, 20, 40);
  assert.equal(harness.turns[1].style.getPropertyValue('pointer-events'), 'none',
    'pruning resumes after the transient overlay closes');

  const wrapperHarness = makeHarness({ turnCount: 8 });
  wrapperHarness.env.io.emit([wrapperHarness.turns[0]]);
  beginWheelScroll(wrapperHarness, 0, 20);
  const wrapper = wrapperHarness.doc.createElement('div');
  wrapper.setAttribute('data-radix-popper-content-wrapper', '');
  const content = wrapperHarness.doc.createElement('div');
  content.setAttribute('data-state', 'open');
  wrapper.appendChild(content);
  wrapperHarness.doc.body.appendChild(wrapper);
  wrapperHarness.env.mutationObserver.emit([{
    type: 'childList', target: wrapperHarness.doc.body, addedNodes: [wrapper], removedNodes: []
  }]);
  assert.notEqual(wrapperHarness.turns[1].style.getPropertyValue('pointer-events'), 'none',
    'Radix popover wrapper descendants are recognized as active overlays');

  const membership = makeHarness({ turnCount: 8 });
  membership.env.io.emit([membership.turns[0]]);
  beginWheelScroll(membership, 0, 20);
  const rogue = makeTurn(membership.doc, 'not-observed');
  membership.main.appendChild(rogue);
  membership.env.io.callback([{ target: rogue, isIntersecting: false }], membership.env.io);
  assert.equal(rogue.style.getPropertyValue('pointer-events'), '',
    'the IO callback second loop never prunes a target outside the registration set');
}

function testSafetyMutationsAndVisibilityResume() {
  for (const [attributeName, value] of [
    ['aria-hidden', 'true'],
    ['aria-busy', 'true'],
    ['contenteditable', 'true']
  ]) {
    const guarded = makeHarness({ turnCount: 8, inlineTurn: 1 });
    guarded.env.io.emit([guarded.turns[0]]);
    beginWheelScroll(guarded, 0, 20);
    guarded.turns[1].setAttribute(attributeName, value);
    emitAttributeMutation(guarded, guarded.turns[1], attributeName);
    assertRestored(guarded.turns[1], 'auto', 'important',
      attributeName + ' mutations restore pointer styles immediately');
    assert.equal(guarded.env.io.disconnected, false,
      attributeName + ' mutations keep the observer recoverable');
  }

  const harness = makeHarness({ turnCount: 8, inlineTurn: 1 });
  harness.env.io.emit([harness.turns[0]]);
  beginWheelScroll(harness, 0, 20);
  harness.turns[1].setAttribute('aria-hidden', 'true');
  emitAttributeMutation(harness, harness.turns[1], 'aria-hidden');
  assertRestored(harness.turns[1], 'auto', 'important',
    'aria-hidden mutations restore all touched pointer styles immediately');
  assert.equal(harness.env.io.disconnected, false, 'recoverable semantic mutations do not kill registration');
  harness.doc.dispatchEvent({ type: 'scrollend' });
  harness.turns[1].removeAttribute('aria-hidden');
  emitAttributeMutation(harness, harness.turns[1], 'aria-hidden');

  beginWheelScroll(harness, 20, 40);
  harness.doc.visibilityState = 'hidden';
  harness.doc.dispatchEvent({ type: 'visibilitychange' });
  assertRestored(harness.turns[1], 'auto', 'important',
    'visibility loss restores the active fast path immediately');
  harness.doc.visibilityState = 'visible';
  harness.doc.dispatchEvent({ type: 'visibilitychange' });
  assert.equal(harness.env.io.disconnected, false, 'visibility changes re-evaluate without permanent abort');
  beginWheelScroll(harness, 40, 60);
  assert.equal(harness.turns[1].style.getPropertyValue('pointer-events'), 'none',
    'pruning resumes after the document becomes visible again');
}

function testAriaHiddenDescendantScope() {
  let formula;
  const harness = makeHarness({
    turnCount: 8, readyTurn: 1, inlineTurn: 1,
    beforeInjection({ doc, turns }) {
      formula = appendDecorativeFormula(doc, turns[1]);
    }
  });
  harness.env.io.emit([harness.turns[0]]);
  beginWheelScroll(harness, 0, 20);
  assert.equal(harness.turns[1].style.getPropertyValue('pointer-events'), 'none',
    'a completed turn with aria-hidden KaTeX visual output and SVG icons must prune');
  for (const descendant of [formula.html, formula.icon]) {
    for (const value of ['false', 'true']) {
      descendant.setAttribute('aria-hidden', value);
      emitAttributeMutation(harness, descendant, 'aria-hidden');
      assertRestored(harness.turns[1], 'none', 'important');
      harness.env.io.emit([harness.turns[0], harness.turns[1]]);
      assertRestored(harness.turns[1], 'auto', 'important');
      harness.env.io.emit([harness.turns[0]]);
      assert.equal(harness.turns[1].style.getPropertyValue('pointer-events'), 'none',
        'descendant aria-hidden mutations must not lock the current gesture');
    }
  }
  for (const node of [formula.katex, formula.html, formula.icon]) assertRestored(node, '', '');
  harness.doc.dispatchEvent({ type: 'scrollend' });
  assertRestored(harness.turns[1], 'auto', 'important');

  const runtime = makeHarness({ turnCount: 8, readyTurn: 1, inlineTurn: 1 });
  runtime.env.io.emit([runtime.turns[0]]);
  beginWheelScroll(runtime, 0, 20);
  const added = appendDecorativeFormula(runtime.doc, runtime.turns[1]);
  runtime.env.mutationObserver.emit([{
    type: 'childList', target: runtime.turns[1],
    addedNodes: [added.katex, added.icon], removedNodes: []
  }]);
  assert.equal(runtime.turns[1].style.getPropertyValue('pointer-events'), 'none',
    'adding decorative aria-hidden descendants does not restore or poison the outer turn');
  runtime.doc.dispatchEvent({ type: 'scrollend' });
  beginWheelScroll(runtime, 20, 40);
  assertRestored(runtime.turns[1], 'none', 'important');

  const wrapper = runtime.doc.createElement('section');
  const richTurn = makeTurn(runtime.doc, 'runtime-formula', { 'data-ohos-render-skip': 'ready' });
  appendDecorativeFormula(runtime.doc, richTurn);
  wrapper.appendChild(richTurn);
  for (let i = 0; i < 3; i++) wrapper.appendChild(makeTurn(runtime.doc, 'tail-' + i));
  runtime.main.appendChild(wrapper);
  runtime.env.mutationObserver.emit([{
    type: 'childList', target: runtime.main, addedNodes: [wrapper], removedNodes: []
  }]);
  assert.ok(runtime.env.io.targets.has(richTurn), 'a new formula turn is registered incrementally');
  runtime.env.io.emit([runtime.turns[0]]);
  assert.equal(richTurn.style.getPropertyValue('pointer-events'), 'none',
    'runtime-added formula turns with aria-hidden descendants must also prune');
  assert.equal(runtime.doc.fullScanCount, 1, 'formula updates never rescan the whole document');
  assert.equal(runtime.doc.rectReads + harness.doc.rectReads, 0);
}

function testAriaHiddenTurnAndAncestors() {
  for (const scope of ['turn', 'wrapper', 'main', 'body', 'html']) {
    let target;
    const harness = makeHarness({
      turnCount: 8, inlineTurn: 1,
      beforeInjection({ doc, main, turns }) {
        if (scope === 'wrapper') {
          target = doc.createElement('section');
          main.appendChild(target);
          for (const turn of turns) target.appendChild(turn);
        } else {
          target = { turn: turns[1], main, body: doc.body, html: doc.documentElement }[scope];
        }
        target.setAttribute('aria-hidden', 'true');
      }
    });
    harness.env.io.emit([harness.turns[0]]);
    beginWheelScroll(harness, 0, 20);
    assert.equal(harness.turns[1].style.getPropertyValue('pointer-events'), 'auto',
      scope + ': initially hidden turn/ancestor prevents pruning');

    target.removeAttribute('aria-hidden');
    emitAttributeMutation(harness, target, 'aria-hidden');
    harness.doc.dispatchEvent({ type: 'scrollend' });
    beginWheelScroll(harness, 20, 40);
    assert.equal(harness.turns[1].style.getPropertyValue('pointer-events'), 'none',
      scope + ': pruning resumes on a later gesture after hidden state is removed');

    target.setAttribute('aria-hidden', 'true');
    emitAttributeMutation(harness, target, 'aria-hidden');
    assertRestored(harness.turns[1], 'auto', 'important');
    for (const turn of harness.turns) assert.notEqual(turn.style.getPropertyValue('pointer-events'), 'none',
      scope + ': a turn/ancestor visibility mutation immediately restores all pruned turns');
    target.removeAttribute('aria-hidden');
    emitAttributeMutation(harness, target, 'aria-hidden');
    emitScroll(harness, 60);
    harness.env.io.emit([harness.turns[0]]);
    assert.equal(harness.turns[1].style.getPropertyValue('pointer-events'), 'auto',
      scope + ': visibility changes keep the same gesture locked even after becoming visible');
    harness.doc.dispatchEvent({ type: 'scrollend' });
    beginWheelScroll(harness, 60, 80);
    assertRestored(harness.turns[1], 'none', 'important');
    assert.equal(harness.env.io.disconnected, false, scope + ': hidden state does not abort registration');
    assert.equal(harness.doc.rectReads, 0);
  }
}

function testMainMembershipAfterRemoval() {
  function appendStrays(doc, id) {
    const wrapper = doc.createElement('aside');
    const strays = ['article', 'div', 'section', 'article', 'div'].map((tag, i) => {
      const node = doc.createElement(tag);
      node.setAttribute(i % 2 ? 'data-turn-id' : 'data-message-id', id + '-' + i);
      wrapper.appendChild(node);
      return node;
    });
    doc.body.appendChild(wrapper);
    return { wrapper, strays };
  }

  let initial;
  const harness = makeHarness({
    turnCount: 8, inlineTurn: 1,
    beforeInjection({ doc }) { initial = appendStrays(doc, 'initial'); }
  });
  assert.equal(harness.env.io.targets.size, 8, 'bootstrap never registers outside-main lookalikes');
  const present = appendStrays(harness.doc, 'main-present');
  harness.env.mutationObserver.emit([{
    type: 'childList', target: harness.doc.body, addedNodes: [present.wrapper], removedNodes: []
  }]);
  assert.equal(harness.env.io.targets.size, 8, 'runtime insertion outside an existing main is ignored');
  harness.env.io.emit([harness.turns[0]]);
  beginWheelScroll(harness, 0, 20);
  assertRestored(harness.turns[1], 'none', 'important');
  harness.doc.body.removeChild(harness.main);
  harness.env.mutationObserver.emit([{
    type: 'childList', target: harness.doc.body, addedNodes: [], removedNodes: [harness.main]
  }]);
  assertRestored(harness.turns[1], 'auto', 'important');
  assert.equal(harness.env.io.targets.size, 0, 'removing main unobserves its turns');

  const absent = appendStrays(harness.doc, 'main-absent');
  harness.env.mutationObserver.emit([{
    type: 'childList', target: harness.doc.body, addedNodes: [absent.wrapper], removedNodes: []
  }]);
  assert.equal(harness.env.io.targets.size, 0,
    'null main never registers turn-like nodes outside main through null equality');
  harness.env.io.emit([]);
  harness.doc.dispatchEvent({ type: 'scrollend' });
  beginWheelScroll(harness, 20, 40);
  for (const node of [...initial.strays, ...present.strays, ...absent.strays]) assertRestored(node, '', '');

  const replacement = harness.doc.createElement('main');
  const replacementTurns = Array.from({ length: 6 }, (_value, i) => makeTurn(harness.doc, 'new-' + i));
  for (const node of replacementTurns) replacement.appendChild(node);
  harness.doc.body.appendChild(replacement);
  harness.env.mutationObserver.emit([{
    type: 'childList', target: harness.doc.body, addedNodes: [replacement], removedNodes: []
  }]);
  assert.equal(harness.env.io.targets.size, 6, 'a connected replacement main registers normally');
  harness.env.io.emit([replacementTurns[0]]);
  harness.doc.dispatchEvent({ type: 'scrollend' });
  beginWheelScroll(harness, 40, 60);
  assertRestored(replacementTurns[1], 'none', 'important');
  assert.equal(harness.doc.rectReads, 0);

  // Exercise safeToPrune while move-removal records for old turns are still queued.
  const moved = makeHarness({ turnCount: 8 });
  moved.env.io.emit([]);
  moved.doc.body.removeChild(moved.main);
  const outsideTurns = moved.turns.slice(0, 5);
  for (const node of outsideTurns) moved.doc.body.appendChild(node);
  beginWheelScroll(moved, 0, 20);
  for (const node of outsideTurns) assertRestored(node, '', '');
  moved.env.mutationObserver.emit([{
    type: 'childList', target: moved.doc.body, addedNodes: [], removedNodes: [moved.main]
  }]);
  moved.doc.dispatchEvent({ type: 'scrollend' });
  beginWheelScroll(moved, 20, 40);
  for (const node of outsideTurns) assert.equal(node.style.getPropertyValue('pointer-events'), '',
    'a previously registered turn moved outside main cannot prune when main becomes null');
  moved.env.mutationObserver.emit([{
    type: 'childList', target: moved.main, addedNodes: [], removedNodes: outsideTurns
  }]);
  assert.equal(moved.env.io.targets.size, 0, 'queued turn removals finish unregistering moved turns');
}

function test(){
  testDefaultOffAndRegistration();
  testImmediateSemanticGuards();
  testTouchCancelNavigationAndIdle();
  testDomainOverlayAndObservationFailure();
  testDeferredRegistrationAndCleanup();
  testProductionMarkersAndRemoval();
  testWheelLifecycleAndTouchFallback();
  testOverlayAndObserverMembershipGuards();
  testSafetyMutationsAndVisibilityResume();
  testAriaHiddenDescendantScope();
  testAriaHiddenTurnAndAncestors();
  testMainMembershipAfterRemoval();
}

function findBrowser() {
  const candidates = [
    process.env.CHROME_EXECUTABLE,
    process.env.EDGE_EXECUTABLE,
    'C:/Program Files/Google/Chrome/Application/chrome.exe',
    'C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe',
    'C:/Program Files/Microsoft/Edge/Application/msedge.exe'
  ].filter(Boolean);
  return candidates.find(candidate => fs.existsSync(candidate));
}

function benchmarkHtml(enabledScript) {
  const injection = JSON.stringify(enabledScript);
  return `<!doctype html><html><head><meta charset="utf-8"><title>boot</title>
<style>
html,body{margin:0;padding:0}article{display:block;height:80px;overflow:hidden}
.math-scroll{width:120px;height:24px;overflow-x:auto;overflow-y:hidden}
.katex-mathml{position:absolute;clip:rect(1px,1px,1px,1px);width:1px;height:1px;overflow:hidden}
.katex-html{display:block;width:500px;white-space:nowrap}
</style></head><body><script>
(function(){
  try{
    const fail=message=>{throw new Error(message);};
    const main=document.createElement('main');
    document.body.appendChild(main);
    for(let i=0;i<1000;i++){
      const turn=document.createElement('article');
      turn.dataset.turnId='turn-'+i;
      turn.dataset.messageId='message-'+i;
      turn.id='turn-'+i;
      if(i===0)turn.setAttribute('data-ohos-render-skip','ready');
      if(i===1)turn.setAttribute('data-ohos-render-skip','pending');
      if(i===2)turn.setAttribute('data-ohos-live-turn','');
      const content=document.createElement('div');
      turn.appendChild(content);
      if(i<800){
        const scroller=document.createElement('div');
        scroller.className='math-scroll';
        const katex=document.createElement('span');
        katex.className='katex';
        const mathml=document.createElement('span');
        mathml.className='katex-mathml';
        const math=document.createElementNS('http://www.w3.org/1998/Math/MathML','math');
        const identifier=document.createElementNS(math.namespaceURI,'mi');
        identifier.textContent='x';
        math.appendChild(identifier);
        mathml.appendChild(math);
        const html=document.createElement('span');
        html.className='katex-html';
        html.setAttribute('aria-hidden','true');
        html.textContent='formula-'+i+' '+'x'.repeat(120);
        katex.appendChild(mathml);
        katex.appendChild(html);
        scroller.appendChild(katex);
        content.appendChild(scroller);
        const icon=document.createElementNS('http://www.w3.org/2000/svg','svg');
        icon.setAttribute('aria-hidden','true');
        icon.setAttribute('width','12');
        icon.setAttribute('height','12');
        icon.appendChild(document.createElementNS(icon.namespaceURI,'path'));
        content.appendChild(icon);
        for(let j=0;j<49;j++)content.appendChild(document.createElement('span'));
      }else{
        for(let j=0;j<57;j++)content.appendChild(document.createElement('span'));
      }
      main.appendChild(turn);
    }
    const beforeFill=document.getElementsByTagName('*').length;
    for(let i=beforeFill;i<60000;i++)main.appendChild(document.createElement('i'));
    const domCount=document.getElementsByTagName('*').length;
    if(domCount!==60000)fail('expected exactly 60000 elements, got '+domCount);
    if(document.querySelectorAll('.katex').length!==800)fail('expected 800 KaTeX nodes');
    if(document.querySelectorAll('.katex-html[aria-hidden="true"]').length!==800)
      fail('expected 800 aria-hidden KaTeX visual layers');
    if(document.querySelectorAll('svg[aria-hidden="true"]').length!==800)
      fail('expected 800 aria-hidden inline SVG icons');
    if(document.querySelectorAll('article').length!==1000)fail('expected 1000 outer turns');

    const formulaScroller=document.querySelector('.math-scroll');
    const formulaHtml=formulaScroller.querySelector('.katex-html');
    formulaScroller.scrollLeft=45;
    const horizontalBefore=formulaScroller.scrollLeft;
    if(horizontalBefore<1)fail('formula horizontal scroll fixture is not scrollable');
    const range=document.createRange();
    range.selectNodeContents(formulaHtml);
    const selection=window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    const selectionTextBefore=selection.toString();
    const selectionBoxBefore=document.createElement('div');
    selectionBoxBefore.appendChild(selection.getRangeAt(0).cloneContents());
    const selectionHtmlBefore=selectionBoxBefore.innerHTML;
    selection.removeAllRanges();

    const scrollRoot=document.scrollingElement;
    scrollRoot.scrollTop=0;

    let rectReads=0;
    const originalRect=Element.prototype.getBoundingClientRect;
    Element.prototype.getBoundingClientRect=function(){
      rectReads++;
      return originalRect.call(this);
    };
    // --dump-dom does not reliably pump IntersectionObserver; drive its
    // callbacks from actual layout geometry, outside the scroll hot path.
    window.IntersectionObserver=class{
      constructor(callback,options){
        this.callback=callback;
        this.options=options;
        this.targets=new Set();
        window.__fastpathObserver=this;
      }
      observe(target){this.targets.add(target);}
      unobserve(target){this.targets.delete(target);}
      disconnect(){this.targets.clear();}
      flush(){
        const margin=window.innerHeight*2;
        const entries=[];
        for(const target of this.targets){
          const rect=target.getBoundingClientRect();
          entries.push({target,isIntersecting:rect.bottom>=-margin&&rect.top<=window.innerHeight+margin});
        }
        this.callback(entries,this);
      }
    };
    const t0=document.getElementById('turn-0');
    const near=document.getElementById('turn-490');
    const far=document.getElementById('turn-450');
    const anchor=document.getElementById('turn-500');
    scrollRoot.scrollTop=anchor.offsetTop;
    anchor.getBoundingClientRect();
    rectReads=0;

    new Function('location',${injection})({hostname:'chatgpt.com'});
    if(!window.__ohosTurnScrollFastPath)fail('runtime allowlist/bootstrap did not activate');
    const expectedMargin=Math.round(window.innerHeight*2)+'px 0px '+Math.round(window.innerHeight*2)+'px 0px';
    if(window.__fastpathObserver.options.rootMargin!==expectedMargin)fail('observer overscan does not equal two viewport heights');
    window.__fastpathObserver.flush();
    rectReads=0;
    document.dispatchEvent(new WheelEvent('wheel',{deltaY:24,bubbles:true}));
    scrollRoot.scrollTop+=20;
    window.__fastpathObserver.flush();
    const anchorBaseline=anchor.getBoundingClientRect().top;
    rectReads=0;
    document.dispatchEvent(new Event('scroll'));
    const scrollRectReads=rectReads;
    if(scrollRectReads!==0)fail('scroll enter read getBoundingClientRect '+scrollRectReads+' times');
    if(getComputedStyle(t0).pointerEvents!=='none')fail('distant turn did not enter the fast path');
    const prunedCount=Array.from(document.querySelectorAll('.katex')).filter(node=>
      node.closest('article').style.getPropertyValue('pointer-events')==='none').length;
    if(prunedCount===0)fail('no offscreen KaTeX turns were pruned');
    if(getComputedStyle(document.getElementById('turn-1')).pointerEvents==='none')
      fail('render-skip=pending turn was pruned');
    if(getComputedStyle(document.getElementById('turn-2')).pointerEvents==='none')
      fail('live-turn marker was pruned');
    if(getComputedStyle(near).pointerEvents==='none')fail('plus/minus 2 viewport overscan turn was pruned');
    if(getComputedStyle(far).pointerEvents!=='none')fail('outside-overscan turn was not pruned');
    for(let i=997;i<1000;i++)
      if(getComputedStyle(document.getElementById('turn-'+i)).pointerEvents==='none')fail('latest three turns were pruned');
    if(t0.querySelector('[style*="pointer-events"]'))fail('formula descendants were styled directly');
    const anchorDelta=Math.abs(anchor.getBoundingClientRect().top-anchorBaseline);
    if(anchorDelta>1)fail('scroll anchor moved '+anchorDelta+' CSS px');
    if(formulaScroller.scrollLeft!==horizontalBefore)fail('formula horizontal scroll position changed');
    if(getComputedStyle(formulaScroller).overflowX!=='auto')fail('formula horizontal overflow changed');

    selection.removeAllRanges();
    selection.addRange(range);
    const selectionTextAfter=selection.toString();
    const selectionBoxAfter=document.createElement('div');
    selectionBoxAfter.appendChild(selection.getRangeAt(0).cloneContents());
    const selectionHtmlAfter=selectionBoxAfter.innerHTML;
    let copyPayload='';
    document.addEventListener('copy',function(){
      const copyBox=document.createElement('div');
      if(selection.rangeCount)copyBox.appendChild(selection.getRangeAt(0).cloneContents());
      copyPayload=selection.toString()+'|'+copyBox.innerHTML;
    });
    document.dispatchEvent(new Event('copy',{bubbles:true,cancelable:true}));
    if(selectionTextAfter!==selectionTextBefore||selectionHtmlAfter!==selectionHtmlBefore)
      fail('selection range/text changed during pruning');
    if(copyPayload!==selectionTextBefore+'|'+selectionHtmlBefore)
      fail('copy text/html payload parity failed');
    if(getComputedStyle(t0).pointerEvents==='none')fail('selection/copy guard did not restore formula turn');
    if(formulaScroller.scrollLeft!==horizontalBefore)fail('formula horizontal scrolling regressed');
    rectReads=0;
    document.dispatchEvent(new Event('scrollend'));
    const exitRectReads=rectReads;
    if(exitRectReads!==0)fail('scroll exit read getBoundingClientRect '+exitRectReads+' times');

    const report='PASS DOM='+domCount+' turns=1000 katex=800 prunedCount='+prunedCount+' overscan=ok markers=ready_pending_live semantic=ok anchorDelta='+anchorDelta.toFixed(3)
      +'px io=deterministic rectReadsInScroll='+scrollRectReads+' rectReadsAtExit='+exitRectReads
      +' measurement=DOM_semantic_only horizontal=programmatic_only nativeHitTest=notMeasured';
    document.title=report;
    document.body.replaceChildren(Object.assign(document.createElement('pre'),{textContent:report}));
  }catch(error){
    document.title='FAIL '+String(error&&error.stack||error).slice(0,500);
    document.body.replaceChildren(Object.assign(document.createElement('pre'),{textContent:document.title}));
  }
}());
</script></body></html>`;
}

async function runBrowserBenchmark() {
  const browser = findBrowser();
  if (!browser) {
    console.log('SKIP browser benchmark: no local Chrome/Edge/Chromium executable found; pure unit tests passed.');
    return;
  }
  console.log('BROWSER FOUND: ' + browser);
  const tempRoot = fs.realpathSync(os.tmpdir());
  const tempDir = fs.mkdtempSync(path.join(tempRoot, 'turn-scroll-fastpath-'));
  const html = benchmarkHtml(buildWebTurnScrollFastPathScript(true));

  try {
    const fixture = path.join(tempDir, 'fixture.html');
    fs.writeFileSync(fixture, html);
    const result = cp.spawnSync(browser, [
      '--headless=new',
      '--no-first-run',
      '--disable-gpu',
      '--disable-background-networking',
      '--disable-default-apps',
      '--no-default-browser-check',
      '--user-data-dir=' + path.join(tempDir, 'profile'),
      '--dump-dom',
      pathToFileURL(fixture).href
    ], { windowsHide: true, timeout: 120000, encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 });
    if (result.error) throw result.error;
    assert.equal(result.status, 0, 'headless browser process failed: ' + result.stderr);
    const title = result.stdout.match(/<title>([\s\S]*?)<\/title>/i);
    assert.ok(title, 'headless browser did not emit a report title; stdout=' +
      result.stdout.slice(-2000) + '; stderr=' + result.stderr.slice(-1000));
    assert.match(title[1], /^PASS DOM=60000 turns=1000 katex=800 /,
      'offline browser regression failed: ' + title[1]);
    console.log('PASS browser 60k-DOM / 800-KaTeX DOM-level semantic regression: ' + title[1]);
  } finally {
    const resolved = fs.realpathSync(tempDir);
    assert.equal(path.dirname(resolved), tempRoot, 'temporary benchmark escaped OS temp root');
    assert.match(path.basename(resolved), /^turn-scroll-fastpath-[A-Za-z0-9]+$/);
    fs.rmSync(resolved, { recursive: true, force: true, maxRetries: 3 });
  }
}

async function main() {
  test();
  console.log('PASS unit state machine: default-off, deferred registration, latest-3, plus/minus 2 overscan, marker updates, semantic guards, wheel/touch lifecycle, restoration, overlays, aria-hidden scope, main membership and no-layout-read');
  await runBrowserBenchmark();
}

main().catch(error => {
  console.error(error && error.stack || error);
  process.exitCode = 1;
});
