// Exercise the production gesture callbacks with a deterministic ArkUI timer and geometry.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/ui/shell/EdgeControlPill.ets'), 'utf8');
const methods = ['capsuleRadius', 'clearAutoCollapse', 'scheduleAutoCollapse'].map(name => {
  const start = source.indexOf('  private ' + name + '(');
  assert.ok(start >= 0);
  return source.slice(start, source.indexOf('\n  }', start) + 4);
});
const pan = source.slice(source.lastIndexOf('PanGesture({'), source.lastIndexOf('\n    )'));
const constants = [...source.matchAll(/^(?:export )?const (?:PILL_(?:WIDTH_VP|EXPANDED_HEIGHT_VP|SIDE_LEFT|SIDE_RIGHT|ANIM_MS|DOCK_RADIUS_VP|PAN_DISTANCE_VP)|AUTO_COLLAPSE_MS): [^=]+ = [^;]+;/gm)]
  .map(m => m[0].replace('export ', '')).join('\n');
const body = `${constants}
class Pill { ${methods.join('\n')} bind(){ return ${pan}; } }
return new Pill();`;
const code = ts.transpileModule(body, { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText;
let timer, committed;
const handlers = {};
const gesture = {};
for (const name of ['Start', 'Update', 'End', 'Cancel']) {
  gesture['onAction' + name] = fn => { handlers[name] = fn; return gesture; };
}
const pill = Function('PanGesture','PanDirection','setTimeout','clearTimeout','curves','FRAME_RATE_120HZ',
  'snapPillSide','clampPillYRatio', code)(() => gesture, {}, (fn, ms) => {
    assert.equal(ms, 3500); timer = fn; return 1;
  }, () => { timer = undefined; }, { responsiveSpringMotion() {} }, {},
  (x, width) => x < width / 2 ? 'left' : 'right', x => x);
Object.assign(pill, { expanded:true, dockSide:'right', screenWidthVp:360, screenHeightVp:800,
  displayTopVp:210, autoCollapseTimer:-1, capsuleWidthVp:() => 110, clampTop:x => x,
  renderedTop:x => x, onPositionCommitted:side => { committed = side; },
  getUIContext:() => ({ animateTo:(_, fn) => fn() }) });
pill.bind();
for (const finish of ['End','Cancel']) {
  pill.expanded = true; pill.dockSide = 'right'; committed = undefined;
  pill.scheduleAutoCollapse(); handlers.Start({}); assert.equal(timer, undefined);
  handlers.Update({offsetX:-400, offsetY:30}); assert.equal(pill.dragDxVp,-250);
  assert.deepEqual(Object.values(pill.capsuleRadius()), [21,21,21,21]);
  handlers[finish]({offsetX:-250}); assert.equal(pill.dragDxVp,0);
  assert.equal(committed, finish === 'End' ? 'left' : undefined);
  assert.equal(typeof timer,'function'); timer(); assert.equal(pill.expanded,false);
}
handlers.Start({}); handlers.Cancel(); assert.equal(pill.autoCollapseTimer,-1);
console.log('PASS drag bounds, four rounded corners, release, cancel, 3.5s collapse and collapsed drag');
