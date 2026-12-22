// Real settings and timer callbacks, with a deterministic clock and preferences.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const read = file => fs.readFileSync(path.join(__dirname, '../entry/src/main/ets', file + '.ets'), 'utf8');
const policy = read('core/storage/PillFadeSettings');
const shell = read('ui/shell/EdgeControlPill');
const card = read('ui/hub/PillFadeCard');

const ringScript = shell.match(/export function pillRingColor\([^]*?\n}/)[0].replace('export ', '');
const runRing = Function('ProxyRuntimeState', 'ProxyMode', ts.transpileModule(ringScript +
  '\nreturn pillRingColor;', {compilerOptions:{target:ts.ScriptTarget.ES2021}}).outputText)(
  { IDLE:'idle', RUNNING:'running', STARTING:'starting', STOPPING:'stopping', ERROR:'error' },
  { DIRECT:'direct', STANDARD:'standard', CHAINED:'chained' });
assert.equal(runRing('idle','direct'), '#00000000');
assert.equal(runRing('running','direct'), '#00000000');
assert.equal(runRing('idle','direct',false,true), '#F59E0B');
assert.equal(runRing('running','chained',false), '#F59E0B');
assert.equal(runRing('running','standard',true), '#22C55E');
assert.notEqual(runRing('running','chained',true), '#00000000');
assert.equal(runRing('error','direct'), '#EF4444');
assert.doesNotMatch(shell, /\.shadow\(/);
assert.doesNotMatch(read('ui/proxy/ProxyTabView'), /链式待启/);
if (shell.includes('private badgeCircle(')) {
  assert.match(shell, /\.backgroundColor\(this\.expanded \? this\.pillSurfaceColor\(\) : Color\.Transparent\)/);
  const surface = shell.slice(shell.indexOf('.width(this.capsuleWidthVp())'));
  assert.doesNotMatch(surface.slice(0,surface.indexOf('.position(this.dockPosition())')), /\.border\(/);
} else {
  assert.match(shell, /sys\.symbol\.gearshape[\s\S]*?\.fontColor\(\[Color\.White\]\)[\s\S]*?\.backgroundColor\(this\.palette\(\)\.accentSolid\)/);
  assert.match(shell, /\.width\(BUBBLE_SIZE_VP\)\.height\(BUBBLE_SIZE_VP\).padding\(0\)\s*\.backgroundColor\(Color\.Transparent\)/);
}

const extract = (source, names) => names.map(name => {
  const start = source.search(new RegExp('^  private (?:async )?' + name + '\\(', 'm'));
  assert.ok(start >= 0, name);
  return source.slice(start, source.indexOf('\n  }', start) + 4);
}).join('\n');
const js = ts.transpileModule(policy.replace(/^export /gm, '') + '\n' +
  card.match(/enum FadeField [^\n]+/)[0] + '\n' +
  'const PILL_WIDTH_VP = 34; const PILL_TOUCH_BOOST_MS = 600; const FRAME_BOOST_FLING_MS = 1600;\n' +
  'class Pill { ' +
  'touchPointForEvent(event) { return event.touches && event.touches.length > 0 ? event.touches[0] : { id: 0, windowX: 0, windowY: 0 }; } ' +
  'armPillTouchBoost() {} clearAutoCollapse() {} finishDrag() {} cancelDrag() {} ' +
  extract(shell, ['onPillTouch', 'cancelPillFade', 'onPillFadeChanged', 'syncPillFade']) + ' }\n' +
  'class Card { ' + extract(card, ['save', 'change', 'reload']) + ' }\n' +
  'return { readPillFade, pillFadeOptions, pillOpacityFor, Pill, Card, FadeField, PILL_FADE_KEY };',
  { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText;
let seq = 0;
const timers = new Map();
const writes = [], published = [];
const TouchType = { Down: 0, Move: 1, Up: 2, Cancel: 3 };
const modes = { Begin: 0, Moving: 1, End: 2, Click: 3 };
const { readPillFade, pillFadeOptions, pillOpacityFor, Pill, Card, FadeField, PILL_FADE_KEY } =
  Function('setTimeout', 'clearTimeout', 'TouchType', 'Curve', 'PILL_ANIM_MS', 'FRAME_RATE_120HZ',
    'SliderChangeMode', 'CoreServices', 'AppStorage', js)(
    (fn, ms) => { timers.set(++seq, { fn, ms }); return seq; }, id => timers.delete(id),
    TouchType, {}, 180, {}, modes,
    { prefs: { putStringDurable: (key, raw) => new Promise((resolve, reject) =>
      writes.push({ key, raw, resolve, reject })) } },
    { setOrCreate: (key, raw) => published.push([key, raw]) });
const defaults = { enabled: true, docked: 25, idle: 60, seconds: 6 };
for (const malformed of ['', '[]', 'null', 'x', '{"docked":"x","seconds":null}']) {
  assert.deepEqual(readPillFade(malformed), defaults);
}
for (const edge of [-5, 0, 20, 80, 90, NaN]) {
  for (const idle of [-1, 0, 35, 80, 150, Infinity]) {
    const config = pillFadeOptions(true, edge, idle, 0);
    assert.ok(config.docked >= 0 && config.docked <= config.idle && config.idle <= 80);
    assert.equal(pillOpacityFor(config, true, true), 1);
    assert.ok(pillOpacityFor(config, false, true) >= 0.2);
    assert.equal(config.seconds, 1);
  }
}
const p = Object.assign(new Pill(), { touching: false, expanded: false, dragging: false, lifecycleEpoch: 1,
  fadeTimer: -1, fadeRevision: 0, fadeRaw: '', disposed: false, pillOpacity: 1,
  getUIContext: () => ({ animateTo: (_, fn) => fn() }) });
function onlyTimer(ms) {
  assert.equal(timers.size, 1);
  const item = timers.get(p.fadeTimer);
  assert.equal(item.ms, ms);
  return item.fn;
}
function elapse(ms) {
  const fn = onlyTimer(ms);
  timers.delete(p.fadeTimer);
  fn();
}
p.onPillFadeChanged();
assert.equal(p.pillOpacity, 0.75);
const stale = onlyTimer(6000);
p.onPillTouch({ type: TouchType.Down });
assert.equal(p.pillOpacity, 1);
assert.equal(timers.size, 0);
p.onPillTouch({ type: TouchType.Up, touches: [{ id: 0 }] });
stale();
assert.equal(p.pillOpacity, 0.75);
elapse(6000);
assert.equal(p.pillOpacity, 0.4);
p.onPillTouch({ type: TouchType.Down });
p.dragging = true;
p.syncPillFade();
p.onPillTouch({ type: TouchType.Cancel });
assert.equal(p.pillOpacity, 1);
assert.equal(timers.size, 0);
p.dragging = false;
p.syncPillFade();
const old = onlyTimer(6000);
p.expanded = true;
p.syncPillFade();
old();
assert.equal(p.pillOpacity, 1);
assert.equal(timers.size, 0);
p.expanded = false;
p.fadeRaw = JSON.stringify(pillFadeOptions(true, 10, 75, 99));
p.onPillFadeChanged();
assert.equal(p.pillOpacity, 0.9);
let render;
p.getUIContext = () => ({ animateTo: (_, fn) => { render = fn; } });
elapse(60000);
p.onPillTouch({ type: TouchType.Down });
render();
assert.equal(p.pillOpacity, 1);
p.onPillTouch({ type: TouchType.Up, touches: [] });
const beforeDispose = onlyTimer(60000);
p.cancelPillFade();
p.lifecycleEpoch++;
beforeDispose();
assert.equal(timers.size, 0);
for (const config of [pillFadeOptions(false), pillFadeOptions(true, 50, 50)]) {
  p.fadeRaw = JSON.stringify(config);
  p.onPillFadeChanged();
  assert.equal(p.pillOpacity, config.enabled ? 0.5 : 1);
  assert.equal(timers.size, 0);
}
assert.match(shell, /\.opacity\(this\.pillOpacity\)\s*\.onTouch\(/);
assert.match(shell, /@Watch\('syncPillFade'\) (?:private )?expanded:/);
assert.match(shell, /@Watch\('syncPillFade'\) private dragging:/);
assert.match(shell, /aboutToDisappear\(\): void \{\s*this\.cancelPillFade\(\)/);
assert.match(read('ui/hub/CapsuleBackupPanel'), /PillFadeCard\([\s\S]*this\.diagnosticsCard\(\)/);
assert.match(read(fs.existsSync(path.join(__dirname, '../entry/src/main/ets/app/GeminiCoordinator.ets')) ?
  'app/GeminiCoordinator' : 'app/AppCoordinator'), /PILL_FADE_KEY, prefs\.getString\(PILL_FADE_KEY, ''\)/);
async function settings() {
  const view = Object.assign(new Card(), { draft: pillFadeOptions(), disposed: false,
    lifecycleEpoch: 1, revision: 0, pending: false, failed: false, editing: false, raw: '' });
  for (let i = 0; i < 100; i++) view.change(FadeField.Docked, i % 40, modes.Moving);
  assert.equal(writes.length, 0);
  view.change(FadeField.Docked, 30, modes.End);
  assert.equal(writes.length, 1);
  assert.equal(writes[0].key, PILL_FADE_KEY);
  assert.equal(published.length, 0);
  writes[0].reject(new Error('disk full'));
  await Promise.resolve();
  assert.equal(view.failed, true);
  assert.deepEqual(view.draft, defaults);
  assert.equal(published.length, 0);
  view.change(FadeField.Seconds, 3, modes.Click);
  view.change(FadeField.Idle, 75, modes.Click);
  writes[1].resolve();
  await Promise.resolve();
  assert.equal(view.pending, true);
  assert.equal(view.draft.idle, 75);
  view.disposed = true;
  view.lifecycleEpoch++;
  writes[2].resolve();
  await Promise.resolve();
  assert.equal(published.length, 2);
  assert.deepEqual(readPillFade(published[1][1]), { ...defaults, seconds: 3, idle: 75 });
  console.log('PASS pill fade, touch/drag/expand races, bounded idle, durable sliders and remount');
}
settings().catch(err => { console.error(err); process.exitCode = 1; });
