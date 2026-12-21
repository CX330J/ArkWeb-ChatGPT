/* Verify the 120Hz scroll boost releases promptly on scroll stop / hidden
 * surface / app background, and that a continuous scroll keeps one pump alive.
 * Usage: node tools/test-scroll-boost-hygiene.cjs [path/to/typescript.js]
 */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
const originalLoad = Module._load;
Module._load = function (name, parent, isMain) {
  if (name === '@kit.ArkGraphics2D') return { displaySync: { create: () => { throw new Error('unused'); } } };
  if (name === '@kit.ArkUI') return { UIContext: class {} };
  return originalLoad.call(this, name, parent, isMain);
};
const root = path.resolve(__dirname, '../entry/src/main/ets');
const {
  DisplaySync120HzBooster,
  FRAME_BOOST_SCROLL_MS,
  FRAME_BOOST_SCROLL_COALESCE_MS,
  shouldAllowScrollBoost
} = require(path.join(root, 'core/performance/FrameRateHelper.ets'));

let passed = 0;
function test(name, body) {
  body();
  passed++;
  console.log('PASS ' + name);
}

class FakeTimerHost {
  constructor() {
    this.nowValue = 1000;
    this.seq = 0;
    this.timers = new Map();
  }
  nowMs() { return this.nowValue; }
  armTimeout(callback, delayMs) {
    const id = ++this.seq;
    this.timers.set(id, { callback, at: this.nowValue + delayMs, delayMs });
    return id;
  }
  clearTimeout(id) { this.timers.delete(id); }
  advanceTo(nowMs) { this.nowValue = nowMs; }
  pendingCount() { return this.timers.size; }
  fireDue(nowMs) {
    let fired = false;
    while (true) {
      let nextId = -1;
      let next = null;
      for (const [id, timer] of this.timers) {
        if (timer.at <= nowMs && (next === null || timer.at < next.at)) {
          nextId = id;
          next = timer;
        }
      }
      if (next === null) break;
      this.timers.delete(nextId);
      this.nowValue = next.at;
      next.callback();
      fired = true;
    }
    this.nowValue = nowMs;
    return fired;
  }
  firePending() {
    const pending = [...this.timers.values()];
    this.timers.clear();
    for (const timer of pending) timer.callback();
  }
}

class FakePump {
  constructor() {
    this.startCount = 0;
    this.stopCount = 0;
    this.offCount = 0;
    this.onCount = 0;
    this.handler = null;
    this.range = null;
  }
  setFrameRateRange(range) { this.range = range; }
  onFrame(handler) { this.onCount++; this.handler = handler; }
  offFrame(handler) { this.offCount++; if (this.handler === handler) this.handler = null; }
  start() { this.startCount++; }
  stop() { this.stopCount++; }
}

class FakePumpFactory {
  constructor() {
    this.pumps = [];
  }
  create() {
    const pump = new FakePump();
    this.pumps.push(pump);
    return pump;
  }
  get last() { return this.pumps[this.pumps.length - 1] || null; }
}

function makeBooster(host, factory) {
  return new DisplaySync120HzBooster(undefined, host, () => factory.create());
}

function makeBoosterWithListener(host, factory) {
  return new DisplaySync120HzBooster(() => {}, host, () => factory.create());
}

test('scroll boost constants keep the coalesce gap below the idle window', () => {
  assert.equal(FRAME_BOOST_SCROLL_MS, 120);
  assert.equal(FRAME_BOOST_SCROLL_COALESCE_MS, 100);
  assert.ok(FRAME_BOOST_SCROLL_COALESCE_MS < FRAME_BOOST_SCROLL_MS);
});

test('shouldAllowScrollBoost requires foreground and a positive visible ratio', () => {
  assert.equal(shouldAllowScrollBoost(true, 1), true);
  assert.equal(shouldAllowScrollBoost(true, 0.5), true);
  assert.equal(shouldAllowScrollBoost(true, 0), false);
  assert.equal(shouldAllowScrollBoost(true, -0.1), false);
  assert.equal(shouldAllowScrollBoost(true, Number.NaN), false);
  assert.equal(shouldAllowScrollBoost(true, Number.POSITIVE_INFINITY), false);
  assert.equal(shouldAllowScrollBoost(false, 1), false);
  assert.equal(shouldAllowScrollBoost(false, 0), false);
});

test('empty displaySync boost keeps the 120Hz range without a frame callback', () => {
  const host = new FakeTimerHost();
  const factory = new FakePumpFactory();
  const booster = makeBooster(host, factory);
  booster.boostFor(FRAME_BOOST_SCROLL_MS);
  assert.equal(factory.last.onCount, 0, 'empty boost does not subscribe a UI-thread frame callback');
  assert.equal(factory.last.range.expected, 120);
  assert.equal(factory.last.range.min, 60);
  assert.equal(factory.last.range.max, 120);
  booster.stop();
  assert.equal(factory.last.offCount, 0, 'empty boost does not detach a callback it never subscribed');
});

test('displaySync boost still subscribes and detaches when a frame listener is supplied', () => {
  const host = new FakeTimerHost();
  const factory = new FakePumpFactory();
  const booster = makeBoosterWithListener(host, factory);
  booster.boostFor(FRAME_BOOST_SCROLL_MS);
  assert.equal(factory.last.onCount, 1);
  booster.stop();
  assert.equal(factory.last.offCount, 1);
});

test('stop releases the pump and resets coalescing for the next gesture', () => {
  const host = new FakeTimerHost();
  const factory = new FakePumpFactory();
  const booster = makeBooster(host, factory);
  assert.equal(booster.coalescedBoostFor(600), true);
  assert.equal(booster.coalescedBoostFor(600), false);
  assert.equal(booster.isRunning(), true);
  assert.equal(host.pendingCount(), 1);
  booster.stop();
  assert.equal(booster.isRunning(), false);
  assert.equal(host.pendingCount(), 0);
  assert.equal(factory.last.stopCount, 1);
  // The next gesture must arm immediately, not wait out the old 250 ms gap.
  assert.equal(booster.coalescedBoostFor(600), true);
  assert.equal(booster.isRunning(), true);
  assert.equal(factory.pumps.length, 2);
  booster.dispose();
  assert.equal(host.pendingCount(), 0);
});

test('continuous scroll keeps one pump alive and scroll stop releases at once', () => {
  const host = new FakeTimerHost();
  const factory = new FakePumpFactory();
  const booster = makeBooster(host, factory);
  for (let now = 1000; now <= 2000; now += 8) {
    host.fireDue(now);
    host.advanceTo(now);
    if (shouldAllowScrollBoost(true, 1)) {
      booster.coalescedBoostFor(FRAME_BOOST_SCROLL_MS, FRAME_BOOST_SCROLL_COALESCE_MS);
    }
    assert.equal(booster.isRunning(), true, 'pump stayed alive at ' + now + 'ms');
  }
  assert.equal(factory.pumps.length, 1, 'one pump across the whole scroll');
  assert.equal(factory.last.stopCount, 0);
  assert.equal(factory.last.startCount, 1);
  // onScrollStop() path.
  booster.stop();
  assert.equal(booster.isRunning(), false);
  assert.equal(host.pendingCount(), 0);
  assert.equal(factory.last.stopCount, 1);
  assert.equal(factory.last.offCount, 0,
    'listener-less scroll boost does not detach an empty frame callback');
  booster.dispose();
});

test('background / hidden surface gate stops arming and releases an active pump', () => {
  const host = new FakeTimerHost();
  const factory = new FakePumpFactory();
  const booster = makeBooster(host, factory);
  let appForeground = true;
  let visibleRatio = 1;
  const onDidScroll = () => {
    if (shouldAllowScrollBoost(appForeground, visibleRatio)) {
      booster.coalescedBoostFor(FRAME_BOOST_SCROLL_MS, FRAME_BOOST_SCROLL_COALESCE_MS);
    }
  };
  const onSurfaceVisibility = (ratio) => {
    visibleRatio = ratio;
    if (!shouldAllowScrollBoost(appForeground, visibleRatio)) booster.stop();
  };
  const onAppForeground = (value) => {
    appForeground = value;
    if (!shouldAllowScrollBoost(appForeground, visibleRatio)) booster.stop();
  };
  onDidScroll();
  assert.equal(booster.isRunning(), true);
  // Sheet/tab hidden via Visibility.None -> visible area 0.
  onSurfaceVisibility(0);
  assert.equal(booster.isRunning(), false);
  assert.equal(host.pendingCount(), 0);
  onDidScroll();
  assert.equal(booster.isRunning(), false, 'hidden surface never re-arms');
  onSurfaceVisibility(1);
  onDidScroll();
  assert.equal(booster.isRunning(), true);
  // App backgrounded while the pump is active.
  onAppForeground(false);
  assert.equal(booster.isRunning(), false);
  assert.equal(host.pendingCount(), 0);
  onDidScroll();
  assert.equal(booster.isRunning(), false, 'backgrounded app never re-arms');
  onAppForeground(true);
  onDidScroll();
  assert.equal(booster.isRunning(), true);
  booster.dispose();
  assert.equal(booster.isDisposed(), true);
});

test('ProxyTabView wires scroll-stop, visible-area and foreground releases', () => {
  const source = fs.readFileSync(
    path.join(root, 'ui/proxy/ProxyTabView.ets'), 'utf8');
  assert.match(source, /\.onScrollStop\(\(\) => \{\s*this\.scrollBooster\.stop\(\);\s*\}\)/);
  assert.match(source, /\.onVisibleAreaChange\(\[0\.0, 0\.5, 1\.0\]/);
  assert.match(source, /onScrollSurfaceVisibilityChanged/);
  assert.match(source, /@StorageProp\(APP_FOREGROUND_KEY\) @Watch\('onAppForegroundChanged'\)/);
  assert.match(source, /this\.scrollBooster\.stop\(\);/);
  assert.match(source, /shouldAllowScrollBoost\(this\.appForeground, this\.scrollVisibleRatio\)/);
  assert.match(source, /coalescedBoostFor\(FRAME_BOOST_SCROLL_MS,\s*FRAME_BOOST_SCROLL_COALESCE_MS\)/);
  assert.match(source, /aboutToDisappear\(\): void \{\s*this\.scrollBooster\.dispose\(\);/);
});

console.log('Scroll boost hygiene: ' + passed + ' tests passed.');
