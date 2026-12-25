'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const ts = require(process.argv[2] || process.env.TYPESCRIPT_MODULE ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));

require.extensions['.ets'] = (mod, file) => {
  mod._compile(ts.transpileModule(fs.readFileSync(file, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, file);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const { getOrBuildDocumentStartScripts } = require(path.join(root, 'fingerprint/DocumentStartScriptCache.ets'));
const read = (rel) => fs.readFileSync(path.join(root, rel), 'utf8');
const interaction = require(path.join(root, 'component/WebInteractionScripts.ets'));
const indexSource = read('pages/Index.ets');
const coordinatorSource = read('app/AppCoordinator.ets');
const abilitySource = read('entryability/EntryAbility.ets');

// Extract only the production methods under test, without ArkUI's declarative build syntax.
function method(name, source = indexSource) {
  const start = source.search(new RegExp(`^  (?:private |async )?${name}\\(`, 'm'));
  assert.ok(start >= 0, `missing method ${name}`);
  const parsed = ts.createSourceFile('probe.ts', 'class Probe {\n' + source.slice(start), ts.ScriptTarget.Latest);
  return parsed.statements[0].members[0].getText(parsed);
}

function probe(names, mocks, source = indexSource) {
  const body = names.map(name => method(name, source)).join('\n');
  const compiled = ts.transpileModule(`class Probe {\n${body}\n}`, {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  return new Function(...Object.keys(mocks), compiled + '\nreturn new Probe();')(...Object.values(mocks));
}

function createPullHarness(initialScrollTop, interactive = false, pointer = false, fallback = false) {
  const handlers = new Map();
  const lifecycle = new Map();
  const frames = new Map();
  const counters = { scrollHeight: 0, clientHeight: 0, scrollTop: 0, computedStyle: 0 };
  const attributes = {};
  let nextFrame = -1;
  let refreshes = 0;
  let bridgeCalls = 0;
  let bridgeAccepted = true;
  let nowMs = 1000;
  let appendedBar = null;
  const arc = { setAttribute: (name, value) => { attributes[name] = value; } };
  const bar = {
    style: { cssText: '', opacity: '', transform: '' },
    innerHTML: '',
    querySelector: () => arc
  };
  const target = {
    get scrollHeight() { counters.scrollHeight++; return 1200; },
    get clientHeight() { counters.clientHeight++; return 500; },
    get scrollTop() { counters.scrollTop++; return initialScrollTop; },
    parentElement: null,
    getBoundingClientRect() { assert.fail('unexpected bounding box read'); },
    closest: () => interactive ? target : null
  };
  const body = { appendChild: (child) => { appendedBar = child; } };
  const document = {
    body,
    documentElement: { scrollTop: 0 },
    scrollingElement: {},
    activeElement: null,
    addEventListener(name, callback) {
      assert.ok(!handlers.has(name), 'duplicate ' + name);
      handlers.set(name, callback);
    },
    removeEventListener(name, callback) {
      assert.equal(handlers.get(name), callback);
      handlers.delete(name);
    },
    createElement: () => bar
  };
  const window = {
    ...(pointer ? {PointerEvent: class {}} : {ontouchstart: true}),
    addEventListener(name, callback) { lifecycle.set(name, callback); },
    scrollY: 0,
    requestAnimationFrame: (callback) => {
      const id = ++nextFrame;
      frames.set(id, callback);
      return id;
    },
    cancelAnimationFrame: (id) => { frames.delete(id); },
    ohosBridge: { onPullRefresh: () => {
      bridgeCalls++;
      if (bridgeAccepted instanceof Error) throw bridgeAccepted;
      if (bridgeAccepted === true) refreshes++;
      return bridgeAccepted;
    } }
  };
  const schedule = window.requestAnimationFrame;
  const cancel = window.cancelAnimationFrame;
  if (fallback) {
    delete window.cancelAnimationFrame;
    window.requestAnimationFrame = () => assert.fail('cannot schedule an uncancellable frame');
  }
  const context = vm.createContext({
    window,
    document,
    Math,
    Date: { now: () => nowMs },
    setTimeout: fallback ? schedule : () => assert.fail('prefer cancellable rAF'),
    clearTimeout: fallback ? cancel : () => assert.fail('cancel rAF with cancelAnimationFrame'),
    getComputedStyle: () => {
      counters.computedStyle++;
      return { overflowY: 'auto' };
    }
  });
  vm.runInContext(interaction.PULL_REFRESH_JS, context);

  const flushFrames = () => {
    const pending = Array.from(frames.values());
    frames.clear();
    for (const callback of pending) callback();
  };
  const touch = (eventName, y, x = 20, flush = true, advanceMs = 100, pointerId = 1) => {
    nowMs += advanceMs;
    const callback = handlers.get(eventName);
    assert.equal(typeof callback, 'function', 'missing listener: ' + eventName);
    const point = { clientX: x, clientY: y };
    callback(pointer ? {target, pointerId, ...point} : { target, touches: [point] });
    if (flush) flushFrames();
  };
  return {
    attributes,
    counters,
    frames,
    handlers,
    lifecycle,
    document,
    target,
    flushFrames,
    resetFrameIds() {
      assert.equal(frames.size, 0);
      nextFrame = -1;
    },
    reinject: () => vm.runInContext(interaction.PULL_REFRESH_JS, context),
    get appendedBar() { return appendedBar; },
    get refreshes() { return refreshes; },
    get bridgeCalls() { return bridgeCalls; },
    setBridgeAccepted(value) { bridgeAccepted = value; },
    touch
  };
}

// ---------------------------------------------------------------------------
// P1-2: script inputs are plain cached values, rebuilt only at real boundaries.
// ---------------------------------------------------------------------------

test('only the script revision links coordinator changes to the Web modifier', () => {
  assert.match(indexSource, /@State private webScriptsRevision: number = 0/);
  assert.match(indexSource, /^  private composedStartScriptsCache: Array<ScriptItem>/m);
  assert.match(indexSource, /\.runJavaScriptOnDocumentStart\(this\.consumeStartScripts\(this\.webScriptsRevision\)\)/);
  assert.doesNotMatch(indexSource, /\bonDidBuild\s*\(/,
    'script navigation must not depend on a lifecycle hook skipped by ArkUI V1 incremental updates');
  assert.match(method('consumeStartScripts'), /this\.renderedScriptsRevision\s*=\s*revision/);
  assert.match(method('consumeStartScripts'), /this\.pendingScriptNavigation/);
  assert.match(method('schedulePostPaintPrewarm'), /!isHttpOrHttpsUrl\(this\.currentUrl\)/);
  const pageEnd = indexSource.slice(indexSource.indexOf('.onPageEnd('), indexSource.indexOf('.onTitleReceive(', indexSource.indexOf('.onPageEnd(')));
  assert.doesNotMatch(indexSource, /private prefetchNextPage\(/,
    'homepage no longer owns an auth renderer prefetch helper');
  assert.doesNotMatch(pageEnd, /prefetchNextPage|controller\.prefetchPage\(AUTH_ORIGIN\)/,
    'homepage onPageEnd never starts an unconditional auth renderer prefetch');
  assert.match(method('warmConnections'), /prepareForPageLoad\(HOME_ORIGIN, true, 1\)/,
    'warmConnections keeps the lightweight homepage connection prewarm');
  assert.match(method('warmConnections'), /prepareForPageLoad\(AUTH_ORIGIN, true, 1\)/,
    'warmConnections keeps the delayed auth connection prewarm');
  assert.doesNotMatch(method('warmConnections'), /prefetchPage\(/,
    'connection prewarm does not allocate a renderer');
  assert.doesNotMatch(method('startScriptsForWeb') + method('composedEndScripts'), /this\.ui\b/);
  assert.match(indexSource, /this\.coordinator\.subscribe\([^{}]*\{\s*this\.syncComposedStartScripts\(snap\);\s*this\.ui = snap;/);
  assert.match(coordinatorSource, /documentStartScripts: this\.documentStartScripts,/);
  assert.match(method('rebuildDocumentStartScripts', coordinatorSource),
    /push\(fingerprintScript\)[\s\S]*push\(restoreScript\)[\s\S]*push\(defaults\[i\]\)[\s\S]*this\.documentStartScripts = scripts/);
});

function slowPull(harness) {
  harness.touch('touchstart', 100);
  for (const height of [150, 200, 250, 300]) harness.touch('touchmove', height);
  assert.equal(harness.attributes.stroke, '#0ac97f');
  harness.touch('touchend');
}

test('pull-to-refresh rejects fast downward flings even when held, while slow long pulls pass', () => {
  const fast = createPullHarness(0);
  fast.touch('touchstart', 100);
  fast.touch('touchmove', 130);
  fast.touch('touchmove', 160);
  fast.touch('touchmove', 300);
  fast.touch('touchmove', 300, 20, true, 500);
  fast.touch('touchend');
  assert.equal(fast.refreshes, 0, 'a fast fling stays rejected after a long hold');

  const slow = createPullHarness(0);
  slowPull(slow);
  assert.equal(slow.refreshes, 1, 'a deliberate slow pull held beyond the intent window refreshes');
});

function webProbe() {
  const tasks = [], loads = [];
  const page = probe(['syncComposedStartScripts', 'startScriptsForWeb', 'onBenchModeFlagChanged',
    'tryStartInitialNavigation', 'onUiChanged', 'consumeStartScripts'], {
    DOC_START_SCRIPTS: ['host'], BENCH_START_SCRIPTS: ['bench'], BENCH_PAGE_URL: 'local',
    getOrBuildDocumentStartScripts,
    BenchConsoleModifier: class {}, WebEgressGate: { isOpen: () => true }, url: 'home',
    setTimeout: callback => tasks.push(callback)
  });
  Object.assign(page, {
    syncWebTimerBackgroundBusy(snapshot) { assert.equal(snapshot, this.ui); },
    cancelWebOverlayBackRequest() { this.webOverlayOpen = false; },
    syncStatusBarContrast() {}, syncDownloadDialog() {}, webScriptsRevision: 0, renderedScriptsRevision: 0, pendingScriptNavigation: null, scriptNavigationTimerId: -1,
    webAttached: true, benchMode: false, initialNavigationStarted: false, lastWebMountKey: '',
    applyUaAndLoad() { loads.push(this.currentUrl); }, dispatchBlanklessLoad(target) { loads.push(target); },
    controller: { getUrl: () => 'about:blank', loadUrl: target => loads.push(target) },
    handoffNav: { clear() {} }, syncBlanklessBoundaries() {}, resumeWebNetworkIfSuspended() {},
    markHandoffLoadStarted() {}, perfMark() {}, hideMenu() {}
  });
  const render = () => page.consumeStartScripts(page.webScriptsRevision);
  const publish = snap => { page.syncComposedStartScripts(snap); page.ui = snap; page.onUiChanged(); };
  return { page, publish, render, loads, flush: () => tasks.splice(0).forEach(task => task()) };
}

function webProfile(id, lastUrl = id) {
  return { id, lastUrl, fingerprint: { fingerprintHash: 'fp-' + id } };
}

test('ordinary polls keep the array and version stable, each cache key independently invalidates', () => {
  const { page, render } = webProbe();
  const snapshot = { activeProfile: webProfile('a'), webMountKey: '1', documentStartScripts: ['fp', 'restore', 'defaults'] };
  page.syncComposedStartScripts(snapshot);
  const initial = render();
  assert.deepEqual(initial, ['fp', 'restore', 'defaults', 'host']);
  for (let i = 0; i < 1000; i++) {
    page.syncComposedStartScripts({ ...snapshot, activeProfile: webProfile('a'), traffic: i, screeningProgress: { i } });
  }
  assert.equal(page.webScriptsRevision, 1);
  assert.equal(render(), initial);
  for (const change of [{ documentStartScripts: ['fp', 'defaults'] }, { activeProfile: webProfile('b') }, { webMountKey: '2' }]) {
    const revision = page.webScriptsRevision, cache = render();
    page.syncComposedStartScripts(Object.assign(snapshot, change));
    assert.equal(page.webScriptsRevision, revision + 1);
    assert.notEqual(render(), cache);
    assert.deepEqual(render(), ['fp', 'defaults', 'host']);
  }
});

test('bootstrap, profile changes and bench switches apply the right scripts before navigation', () => {
  const { page, publish, render, loads, flush } = webProbe();
  publish({ activeProfile: webProfile(''), webMountKey: 'placeholder', documentStartScripts: [] });
  render();
  for (const id of ['a', 'b']) {
    publish({ activeProfile: webProfile(id), webMountKey: id, proxyGateReady: true,
      documentStartScripts: [`fp-${id}`, `restore-${id}`, 'defaults'] });
    assert.ok(!loads.includes(id));
    assert.deepEqual(render(), [`fp-${id}`, `restore-${id}`, 'defaults', 'host']);
    assert.ok(!loads.includes(id));
    flush();
    assert.equal(loads.at(-1), id);
  }
  page.benchModeFlag = true;
  page.onBenchModeFlagChanged();
  assert.deepEqual(render(), ['bench']);
  flush();
  page.benchModeFlag = false;
  page.onBenchModeFlagChanged();
  assert.deepEqual(render(), ['fp-b', 'restore-b', 'defaults', 'host']);
  flush();
  assert.deepEqual(loads, ['a', 'b', 'local', 'home']);
});

test('incremental script rerender drains pending navigation without onDidBuild', () => {
  const { page, publish, render, loads, flush } = webProbe();
  publish({ activeProfile: webProfile(''), webMountKey: 'placeholder', documentStartScripts: [] });
  render();
  publish({ activeProfile: webProfile('a', 'home'), webMountKey: 'a', proxyGateReady: true,
    documentStartScripts: ['fp-a', 'restore-a'] });
  assert.equal(page.pendingScriptNavigation !== null, true);
  assert.deepEqual(render(), ['fp-a', 'restore-a', 'host']);
  assert.deepEqual(loads, [], 'navigation waits until the modifier has handed scripts to Web');
  flush();
  assert.deepEqual(loads, ['home'], 'the modifier-side drain reaches applyUaAndLoad');
  assert.equal(page.pendingScriptNavigation, null);
});

test('an explicit first target survives bootstrap and obsolete profile loads are dropped', () => {
  const { page, publish, render, loads, flush } = webProbe();
  const snapshot = id => ({ activeProfile: webProfile(id), webMountKey: id,
    proxyGateReady: true, documentStartScripts: [`fp-${id}`] });
  publish(snapshot('boot'));
  render();
  page.coldStartUrl = page.currentUrl = 'deep-link';
  publish(snapshot('a'));
  page.tryStartInitialNavigation();
  assert.deepEqual(loads, []);
  render();
  flush();
  assert.deepEqual(loads, ['deep-link']);
  publish(snapshot('b'));
  render();
  publish(snapshot('c'));
  flush();
  assert.deepEqual(loads, ['deep-link']);
  assert.deepEqual(render(), ['fp-c', 'host']);
  flush();
  assert.deepEqual(loads, ['deep-link', 'c']);
});

// ---------------------------------------------------------------------------
// P2-2: touchmove checks scroll state once and keeps the long-pull ring working.
// ---------------------------------------------------------------------------

test('pull-to-refresh has no repeated scroll/layout reads and preserves the ring and refresh gesture', () => {
  const harness = createPullHarness(0);
  harness.touch('touchstart', 100);
  assert.equal(harness.counters.scrollTop, 0, 'touchstart remains DOM-layout free');

  harness.touch('touchmove', 130);
  assert.ok(harness.appendedBar, 'the visual ring is created for a valid downward pull');
  assert.ok(Number(harness.attributes['stroke-dashoffset']) < 113.1,
    'the ring shows pull progress');
  const readsAfterFirstEligibleMove = { ...harness.counters };

  for (let y = 131; y <= 280; y++) harness.touch('touchmove', y, 20, false);
  assert.equal(harness.frames.size, 1, 'progress writes coalesce into one frame');
  harness.touch('touchmove', 280);
  assert.equal(harness.attributes.stroke, '#0ac97f');
  assert.equal(harness.attributes['stroke-dashoffset'], '0.0');
  assert.deepEqual(harness.counters, readsAfterFirstEligibleMove,
    'later touchmoves do not re-read scrollTop, scrollHeight, clientHeight or computed style');
  harness.touch('touchend');
  assert.equal(harness.refreshes, 1, 'the existing long-pull threshold still refreshes');
  assert.equal(harness.appendedBar.style.opacity, '0');
  slowPull(harness);
  assert.equal(harness.bridgeCalls, 1, 'cooldown blocks an armed slow pull before the bridge');
  assert.equal(harness.refreshes, 1, 'cooldown suppresses consecutive refreshes');
});

test('only synchronous true from the native bridge consumes the JS pull cooldown', () => {
  for (const result of [false, undefined, 'true', Promise.resolve(true), new Error('detached')]) {
    const harness = createPullHarness(0);
    harness.setBridgeAccepted(result);
    slowPull(harness);
    assert.equal(harness.bridgeCalls, 1);
    assert.equal(harness.refreshes, 0);
    harness.setBridgeAccepted(true);
    slowPull(harness);
    assert.equal(harness.bridgeCalls, 2, 'a retry 600ms after rejection still reaches the bridge');
    assert.equal(harness.refreshes, 1);
  }
});

test('pointer fallback tracks the active pointer id', () => {
  const harness = createPullHarness(0, false, true);
  harness.touch('pointerdown', 100);
  harness.handlers.get('pointermove')({ target: harness.target, pointerId: 2, clientX: 20, clientY: 300 });
  assert.equal(harness.frames.size, 0, 'a secondary pointer cannot paint the active pull');
  harness.touch('pointermove', 150);
  const secondary = { target: harness.target, pointerId: 2, clientX: 20, clientY: 150 };
  harness.handlers.get('pointerdown')(secondary);
  harness.handlers.get('pointercancel')(secondary);
  harness.touch('pointermove', 200);
  harness.touch('pointermove', 250);
  harness.touch('pointermove', 300);
  harness.handlers.get('pointerup')(secondary);
  assert.equal(harness.bridgeCalls, 0, 'a foreign release cannot finish an armed pull');
  harness.touch('pointerup', 300);
  assert.equal(harness.refreshes, 1, 'the active pointer still completes the pull');
});

test('a non-primary pointer cannot start a pull, and pointer zero remains valid', () => {
  const harness = createPullHarness(0, false, true);
  harness.handlers.get('pointerdown')({ target: harness.target, pointerId: 2, isPrimary: false, clientX: 20, clientY: 100 });
  harness.touch('pointermove', 300, 20, true, 400, 2);
  harness.touch('pointerup', 300, 20, true, 100, 2);
  assert.equal(harness.appendedBar, null);
  harness.touch('pointerdown', 100, 20, true, 100, 0);
  harness.touch('pointermove', 300, 20, true, 400, 0);
  harness.touch('pointerup', 300, 20, true, 100, 0);
  assert.equal(harness.refreshes, 1);
});

const pullInputs = [
  ['touchstart', 'touchmove', 'touchend'],
  ['pointerdown', 'pointermove', 'pointerup']
];

test('pull-to-refresh drops pending frame zero and input listeners across hide and restore', () => {
  for (const [start, move, finish] of pullInputs) {
    const harness = createPullHarness(0, false, start === 'pointerdown');
    harness.touch(start, 100);
    harness.touch(move, 130, 20, false);
    harness.touch(move, 150, 20, false);
    assert.deepEqual([...harness.frames.keys()], [0]);
    harness.lifecycle.get('pagehide')({persisted: true});
    assert.equal(harness.frames.size, 0);
    assert.equal(harness.handlers.size, 1);
    harness.document.hidden = true;
    harness.lifecycle.get('pageshow')({persisted: true});
    assert.equal(harness.handlers.has(start), false);
    harness.document.hidden = false;
    harness.handlers.get('visibilitychange')();
    harness.lifecycle.get('pageshow')({persisted: true});
    harness.reinject();
    assert.equal(harness.handlers.size, 5);
    harness.touch(finish);
    assert.equal(harness.appendedBar, null);
    harness.touch(start, 100);
    harness.touch(move, 160);
    harness.touch(move, 220);
    harness.touch(move, 290);
    harness.touch(finish);
    assert.equal(harness.refreshes, 1);
    harness.touch(start, 100);
    harness.touch(move, 150, 20, false);
    harness.document.hidden = true;
    harness.handlers.get('visibilitychange')();
    assert.equal(harness.frames.size, 0);
    assert.equal(harness.handlers.size, 1);
  }
});

for (const fallback of [false, true]) {
  const scheduler = fallback ? 'timeout' : 'rAF';
  test(`stale ${scheduler} cannot arm a restored pull or orphan its pending frame`, () => {
    for (const [start, move, finish] of pullInputs) {
      const harness = createPullHarness(0, false, start === 'pointerdown', fallback);
      harness.touch(start, 100);
      harness.touch(move, 160, 20, false);
      const stale = harness.frames.get(0);
      harness.lifecycle.get('pagehide')({ persisted: true });
      assert.equal(harness.frames.size, 0);
      harness.resetFrameIds();
      harness.lifecycle.get('pageshow')({ persisted: true });
      harness.touch(start, 100);
      harness.touch(move, 280, 20, false, 400);
      stale();
      harness.touch(finish, 280, 20, false);
      assert.equal(harness.refreshes, 0, 'release before the new top check must not refresh');
      assert.equal(harness.counters.scrollHeight, 0);
      assert.equal(harness.appendedBar, null);
      assert.equal(harness.frames.size, 0, 'release cancels the current frame, not the stale one');
    }
  });

  test(`stale ${scheduler} cannot paint or split a new pull after visibility changes`, () => {
    for (const [start, move, finish] of pullInputs) {
      const harness = createPullHarness(0, false, start === 'pointerdown', fallback);
      const queueProgress = () => {
        harness.touch(start, 100);
        harness.touch(move, 150);
        harness.touch(move, 210, 20, false);
      };
      queueProgress();
      const [stale] = harness.frames.values();
      harness.document.hidden = true;
      harness.handlers.get('visibilitychange')();
      assert.equal(harness.frames.size, 0);
      assert.equal(harness.appendedBar.style.opacity, '0');
      harness.document.hidden = false;
      harness.handlers.get('visibilitychange')();
      queueProgress();
      const progress = harness.attributes['stroke-dashoffset'];
      stale();
      assert.equal(harness.attributes['stroke-dashoffset'], progress);
      harness.touch(move, 280, 20, false);
      assert.equal(harness.frames.size, 1);
      harness.flushFrames();
      assert.equal(harness.attributes['stroke-dashoffset'], '0.0');
      assert.equal(harness.counters.scrollTop, 2);
      harness.touch(finish);
      assert.equal(harness.refreshes, 1);
    }
  });
}

test('a hidden document rejects pull input, frames and release before visibilitychange', () => {
  for (const phase of ['start', 'move', 'sample', 'progress', 'release']) {
    const harness = createPullHarness(0);
    harness.document.hidden = phase === 'start';
    harness.touch('touchstart', 100);
    harness.document.hidden = phase === 'move';
    if (phase === 'progress') harness.touch('touchmove', 150);
    harness.touch('touchmove', 280, 20, phase === 'release', 400);
    if (phase === 'start' || phase === 'move') assert.equal(harness.frames.size, 0, phase);
    const reads = { ...harness.counters };
    const progress = { ...harness.attributes };
    harness.document.hidden = true;
    harness.flushFrames();
    assert.deepEqual(harness.counters, reads, phase);
    assert.deepEqual(harness.attributes, progress, phase);
    if (phase !== 'release') harness.document.hidden = false;
    harness.touch('touchend');
    assert.equal(harness.refreshes, 0, phase);
    assert.notEqual(harness.appendedBar?.style.opacity, '1', phase);
  }
});

test('pagehide keeps pull listeners suspended until a persisted pageshow', () => {
  const harness = createPullHarness(0);
  harness.lifecycle.get('pagehide')({ persisted: true });
  harness.document.hidden = false;
  harness.handlers.get('visibilitychange')();
  harness.lifecycle.get('pageshow')({ persisted: false });
  assert.equal(harness.handlers.size, 1);
  harness.lifecycle.get('pageshow')({ persisted: true });
  assert.equal(harness.handlers.size, 5);
});

test('a detached pull target or second finger cancels without a late layout read or refresh', () => {
  const detached = createPullHarness(0, false, false, true);
  detached.touch('touchstart', 100);
  detached.touch('touchmove', 160, 20, false);
  detached.target.isConnected = false;
  detached.flushFrames();
  assert.equal(detached.counters.scrollTop, 0);
  assert.equal(detached.appendedBar, null);
  const pinch = createPullHarness(0, false, false, true);
  pinch.touch('touchstart', 100);
  pinch.touch('touchmove', 160);
  pinch.touch('touchmove', 220);
  pinch.touch('touchmove', 290, 20, false);
  pinch.handlers.get('touchmove')({ touches: [{}, {}] });
  assert.equal(pinch.frames.size, 0);
  pinch.touch('touchend');
  assert.equal(pinch.appendedBar.style.opacity, '0');
  assert.equal(pinch.refreshes, 0);
});

test('pull-to-refresh immediately abandons a gesture that starts below the top', () => {
  const harness = createPullHarness(12);
  harness.touch('touchstart', 100);
  harness.touch('touchmove', 103);
  const readsAfterTopCheck = { ...harness.counters };
  assert.equal(readsAfterTopCheck.scrollTop, 1, 'reject a non-top start before the ring threshold');
  harness.touch('touchmove', 300);
  assert.deepEqual(harness.counters, readsAfterTopCheck,
    'the non-top path is latched and does not walk the DOM again');
  harness.touch('touchend');
  assert.equal(harness.refreshes, 0);
  assert.equal(harness.appendedBar, null, 'a non-top gesture does not create the ring');
});

test('upward, sideways and interactive starts do not walk the DOM or rearm', () => {
  for (const [y, x, interactive] of [[95, 20, false], [130, 180, false], [140, 20, true]]) {
    const harness = createPullHarness(0, interactive);
    harness.touch('touchstart', 100);
    harness.touch('touchmove', y, x);
    harness.touch('touchmove', 310);
    harness.touch('touchend');
    assert.ok(Object.values(harness.counters).every(value => value === 0));
    assert.equal(harness.appendedBar, null);
    assert.equal(harness.refreshes, 0);
  }
});

test('short, cancelled and retracted pulls leave no outstanding frame or refresh', () => {
  for (const [y, end] of [[279, 'touchend'], [300, 'touchcancel'], [110, 'touchend']]) {
    const harness = createPullHarness(0);
    harness.touch('touchstart', 100);
    harness.touch('touchmove', y === 279 ? 279 : 300, 20, true, 400);
    assert.equal(harness.appendedBar.style.opacity, '1');
    harness.touch('touchmove', y, 20, false);
    harness.touch(end);
    assert.equal(harness.frames.size, 0);
    assert.equal(harness.bridgeCalls, 0);
    assert.equal(harness.appendedBar.style.opacity, '0');
  }
});

// ---------------------------------------------------------------------------
// P2-4 / P2-5: handle transient window teardown and cap network image payloads.
// ---------------------------------------------------------------------------

test('theme sync catches rejected system-bar promises and retries after window teardown', async () => {
  const errors = [];
  let attempts = 0;
  const chromeExports = {};
  vm.runInNewContext(ts.transpileModule(read('web/WindowChromePolicy.ets'), { compilerOptions: { module: ts.ModuleKind.CommonJS } }).outputText, { exports: chromeExports });
  const storage = new Map();
  const ability = probe(['syncWindowTheme', 'applySystemBarStyle', 'applyWindowBackground'], {
    AppStorage: {
      get: key => storage.get(key),
      setOrCreate: (key, value) => storage.set(key, value)
    },
    WEB_DARK_MODE: 'web.isDark',
    STATUS_BAR_OVERLAY_COVERS_KEY: 'cover', STATUS_BAR_OVERLAY_DARK_KEY: 'coverDark',
    resolveChromeDark: chromeExports.resolveChromeDark,
    deviceInfo: { deviceType: 'phone' }
  }, abilitySource);
  const backgrounds = [];
  const makeWindow = () => ({
    setWindowSystemBarProperties: () => { attempts++; return Promise.reject({ code: 17100001, message: 'window destroyed' }); },
    setWindowBackgroundColor: value => backgrounds.push(value)
  });
  Object.assign(ability, {
    systemBarWriter: new chromeExports.SystemBarStyleQueue(),
    webTheme: 'dark', contentReady: true, mainWindow: makeWindow(),
    logError: message => errors.push(message)
  });
  ability.syncWindowTheme(true);
  for (let i = 0; i < 8; i++) await Promise.resolve();
  assert.equal(storage.get('web.isDark'), true);
  assert.deepEqual(backgrounds, ['#000000']);
  assert.equal(attempts, 1, 'the rejected system-bar IPC is caught');

  const replacement = makeWindow();
  ability.mainWindow = replacement;
  ability.syncWindowTheme(true);
  for (let i = 0; i < 8; i++) await Promise.resolve();
  assert.equal(ability.mainWindow, replacement, 'a late rejection leaves the replacement window intact');
  assert.equal(backgrounds.length, 2, 'the next theme sync applies the replacement background');
  assert.equal(attempts, 2, 'the replacement window is retried independently');

  assert.match(abilitySource, /setWindowLayoutFullScreen\(true\)\.catch\(/);
  assert.match(abilitySource, /setSpecificSystemBarEnabled\('status', true, false\)\.catch\(/);
  assert.match(read('web/WindowChromePolicy.ets'), /await target\.setWindowSystemBarProperties\(properties\)/);
  assert.match(indexSource, /eventHub\.emit\(WEB_THEME_EVENT, mode\)/);
});

test('network image request limits the buffer, preserves proxy routing and releases failed requests', async () => {
  let options, destroyed = false;
  const http = {
    RequestMethod: { GET: 'GET' }, HttpDataType: { ARRAY_BUFFER: 'buffer' },
    createHttp: () => ({
      request: async (_, opts) => { options = opts; throw new Error('response too large'); },
      destroy: () => { destroyed = true; }
    })
  };
  const page = probe(['saveNetworkImageToGallery'], {
    http,
    ProxyRuntimeState: { RUNNING: 1 },
    WebEgressGate: { isOpen: () => true, isWaitingForRoute: () => false },
    resolveImageDownloadProxy: input => input.proxyRequired && input.proxyPort === 7890
      ? { allow: true, useLocalProxy: true, proxyPort: input.proxyPort }
      : { allow: false, useLocalProxy: false, proxyPort: 0 },
    appLogger: { info() {}, warn() {}, error() {} },
    console: { error() {} }
  });
  page.ui = {
    proxyRequired: true,
    proxyGateReady: true,
    proxySnapshot: { state: 1, mixedPort: 7890 }
  };
  assert.equal(await page.saveNetworkImageToGallery('https://example.invalid/image'), false);
  assert.equal(options.expectDataType, 'buffer');
  assert.equal(options.maxLimit, 20 * 1024 * 1024);
  assert.equal(options.usingProxy.port, 7890);
  assert.equal(destroyed, true);
});

test('existing input, drag, ANR and picker-return invariants remain intact', () => {
  assert.match(indexSource, /\.keyboardAvoidMode\(WebKeyboardAvoidMode\.RESIZE_VISUAL\)/);
  assert.match(abilitySource, /setKeyboardAvoidMode\(KeyboardAvoidMode\.NONE\)/);
  assert.match(indexSource, /\.enableDrag\(false\)/);
  // 120Hz boost: Down arms 600ms at once, Move only renews an active gesture, Up/Cancel funds the fling.
  const touchStart = indexSource.indexOf('private onWebTouch(');
  const touchEnd = indexSource.indexOf('private isSidebarGesture(');
  assert.ok(touchStart >= 0 && touchEnd > touchStart, 'onWebTouch must precede isSidebarGesture');
  const webTouch = indexSource.slice(touchStart, touchEnd);
  assert.match(indexSource, /private readonly frameBoostIdleMs: number = 600;/);
  assert.match(webTouch, /if \(kind === TOUCH_KIND_DOWN\) \{\s*this\.lastUserGestureAtMs = Date\.now\(\);\s*this\.frameBoostGestureActive = true;[\s\S]*?this\.lastTouchDownYvp = t\.y;\s*\}\s*this\.armFrameRateBoost\(kind\);\s*return;\s*\}\s*if \(kind === TOUCH_KIND_MOVE\)/);
  assert.match(webTouch, /if \(kind === TOUCH_KIND_MOVE\) \{\s*if \(!this\.frameBoostGestureActive\) \{\s*return;\s*\}\s*this\.armFrameRateBoost\(kind\);\s*return;\s*\}/);
  assert.match(webTouch, /if \(isFrameBoostReleaseTouch\(kind\) && this\.frameBoostGestureActive\) \{\s*this\.frameBoostGestureActive = false;\s*this\.armFrameRateBoost\(kind\);/);
  assert.match(indexSource, /isFrameBoostReleaseTouch\(touchKind\)\s*\?\s*FRAME_BOOST_FLING_MS\s*:\s*this\.frameBoostIdleMs/);
  assert.doesNotMatch(webTouch, /Math\.abs\(|deltaX|deltaY/);
  assert.doesNotMatch(indexSource, /frameBoostStartDistanceVp/);
  assert.match(read('web/RenderAnrPolicy.ets'), /ANR_GRACE_PERIOD_MS: number = 15000/);
  assert.match(indexSource, /if \(this\.filePickerLifecycleSkipped\)/);
  assert.doesNotMatch(indexSource + abilitySource, /\.bypassVsyncCondition\s*\(/);
});
