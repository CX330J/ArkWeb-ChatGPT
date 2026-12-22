'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const shell = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/ui/shell/EdgeControlPill.ets'), 'utf8').replace(/\r/g, '');
const PILL_SIDE_LEFT = 'left';
const PILL_SIDE_RIGHT = 'right';

assert.doesNotMatch(shell, /\.gesture\(\s*PanGesture/,
  'the capsule does not let PanGesture compete with native click recognition');
assert.doesNotMatch(shell, /PILL_PAN_DISTANCE_VP/,
  'the old PanGesture distance threshold is removed');
assert.match(shell, /\.onTouch\([\s\S]*?\.onClick\(/,
  'touch tracking and the native click path are both bound on the capsule');
assert.match(shell, /if \(this\.suppressNextClick\) \{[\s\S]*?return;[\s\S]*?\}/,
  'a drag release cannot trigger an accidental click action');
assert.match(shell, /this\.dragging \? this\.dragTopVp : this\.displayTopVp/,
  'drag frames render from a dedicated visible top state');
assert.match(shell, /coalescedBoostFor\(durationMs, FRAME_BOOST_REARM_COALESCE_MS\)/,
  'move samples coalesce their 120Hz booster re-arms');
assert.match(shell, /this\.imeBooster\?\.dispose\(\)/,
  'the interaction booster is disposed with the capsule');

function methodBody(name) {
  const start = shell.indexOf('  private ' + name + '(');
  assert.ok(start >= 0, 'method exists: ' + name);
  const end = shell.indexOf('\n  private ', start + name.length + 12);
  assert.ok(end > start, 'method boundary exists: ' + name);
  return shell.slice(start, end);
}

const touchHandler = methodBody('onPillTouch');
assert.doesNotMatch(touchHandler, /this\.fabTopVp\s*=|this\.displayTopVp\s*=/,
  'drag frames do not rewrite docked and rendered tops independently');

const sourceMethods = [
  methodBody('touchPointForEvent'),
  methodBody('clampDragTop'),
  methodBody('horizontalDragOffset'),
  methodBody('finishDrag'),
  methodBody('cancelDrag'),
  touchHandler
].join('\n');
const runtimeSource = `
const PILL_WIDTH_VP = 34;
const PILL_SIDE_LEFT = 'left';
const PILL_SIDE_RIGHT = 'right';
const PILL_DRAG_THRESHOLD_VP = 4;
const PILL_TOUCH_BOOST_MS = 600;
const FRAME_BOOST_FLING_MS = 1600;
const FRAME_BOOST_REARM_COALESCE_MS = 250;
const FRAME_RATE_120HZ = {};
const curves = { responsiveSpringMotion: () => ({}) };
class Pill {
  syncPillFade() { this.fadeSyncs = (this.fadeSyncs || 0) + 1; }
  clearAutoCollapse() { this.clearCalls = (this.clearCalls || 0) + 1; }
  scheduleAutoCollapse() { this.autoCollapseArmed = true; }
  armPillTouchBoost(durationMs, coalesced) {
    this.boosts.push({ durationMs, coalesced });
  }
  ${sourceMethods}
}
return Pill;
`;
const transpiled = ts.transpileModule(runtimeSource, {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
}).outputText;
const Pill = Function('TouchType', 'snapPillSide', 'clampPillYRatio', transpiled)(
  { Down: 0, Move: 1, Up: 2, Cancel: 3 },
  (centerX, screenWidthVp) => centerX < screenWidthVp / 2 ? PILL_SIDE_LEFT : PILL_SIDE_RIGHT,
  value => value
);
const TouchType = { Down: 0, Move: 1, Up: 2, Cancel: 3 };

function touch(type, id, windowX, windowY) {
  const point = { id, windowX, windowY };
  return { type, changedTouches: [point], touches: [point] };
}

const commits = [];
const pill = Object.assign(new Pill(), {
  disposed: false,
  lifecycleEpoch: 1,
  touching: false,
  dragging: false,
  expanded: false,
  dragTouchId: -1,
  displayTopVp: 200,
  dragTopVp: 200,
  dragDxVp: 0,
  dockSide: PILL_SIDE_RIGHT,
  dragStartSide: PILL_SIDE_RIGHT,
  dragStartTopVp: 200,
  screenWidthVp: 360,
  screenHeightVp: 800,
  pillWidthVp: 34,
  autoCollapseTimer: -1,
  boosts: [],
  clampTop: value => value,
  renderedTop: value => value,
  capsuleWidthVp: () => 110,
  getUIContext: () => ({ animateTo: (_options, callback) => callback() }),
  onPositionCommitted: (side, yRatio) => commits.push({ side, yRatio })
});

pill.onPillTouch(touch(TouchType.Down, 7, 100, 200));
assert.equal(pill.touching, true, 'touch-down keeps the capsule active immediately');
assert.deepEqual(pill.boosts[0], { durationMs: 600, coalesced: false },
  'touch-down arms the 120Hz interaction window without waiting for movement');
pill.onPillTouch(touch(TouchType.Move, 7, 102, 202));
assert.equal(pill.dragging, false, 'small finger jitter remains a tap');
pill.onPillTouch(touch(TouchType.Move, 7, -120, 240));
assert.equal(pill.dragging, true, 'crossing the threshold starts the manual drag');
assert.equal(pill.dragTopVp, 240, 'vertical drag follows window coordinates without a PanGesture jump');
assert.equal(pill.dragDxVp, -220, 'horizontal drag is clamped from the dock edge');
assert.ok(pill.clearCalls > 0, 'dragging cancels the pending auto-collapse timer');
assert.deepEqual(pill.boosts.at(-1), { durationMs: 600, coalesced: true },
  'move samples use the coalesced 120Hz path');
pill.onPillTouch(touch(TouchType.Up, 7, -120, 240));
assert.equal(pill.dragging, false, 'release settles the drag state');
assert.equal(pill.displayTopVp, 240, 'release preserves the visible top with no post-drag vertical jump');
assert.equal(commits.length, 1, 'release commits exactly once');
assert.equal(commits[0].side, PILL_SIDE_LEFT, 'release snaps from the live horizontal center');
assert.deepEqual(pill.boosts.at(-1), { durationMs: 1600, coalesced: false },
  'release arms the fling tail window');

const commitCount = commits.length;
pill.onPillTouch(touch(TouchType.Down, 8, 100, 240));
pill.onPillTouch(touch(TouchType.Up, 8, 101, 241));
assert.equal(commits.length, commitCount, 'a tap does not enter the drag commit path');

console.log('PASS capsule tap responsiveness, manual drag, zero-jump release, and 120Hz booster coverage');
