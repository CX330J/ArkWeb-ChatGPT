'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.join(__dirname, '../entry/src/main/ets');

function load(relative) {
  const source = fs.readFileSync(path.join(root, relative + '.ets'), 'utf8');
  const js = ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const module = { exports: {} };
  Function('module', 'exports', js)(module, module.exports);
  return module.exports;
}

const policy = load('app/ChatGptUploadPopupPolicy');
for (const [hasImage, hasVideo, hasOther, expected] of [
  [true, false, false, true],
  [false, true, false, true],
  [true, true, false, true],
  [true, false, true, false],
  [false, true, true, false],
  [false, false, true, false],
  [false, false, false, false]
]) {
  assert.equal(policy.shouldUsePhotoViewPicker(hasImage, hasVideo, hasOther), expected,
    'mixed or document accept lists must not use PhotoViewPicker');
}

for (const target of ['', 'about:blank']) {
  assert.equal(policy.isBlankPopupTarget(target), true, 'blank popup target is allowed: ' + JSON.stringify(target));
}
for (const target of ['about:blank#fragment', 'about:srcdoc', ' https://auth.openai.com/login',
  'https://auth.openai.com/login', 'javascript:alert(1)']) {
  assert.equal(policy.isBlankPopupTarget(target), false,
    'only the exact blank popup targets bypass the initial URL check: ' + JSON.stringify(target));
}

const index = fs.readFileSync(path.join(root, 'pages/Index.ets'), 'utf8');
const popupStart = index.indexOf('.onWindowNew((event) => {');
const popupEnd = index.indexOf('.onShowFileSelector((event) => {', popupStart);
assert.ok(popupStart >= 0 && popupEnd > popupStart, 'ChatGPT popup handler is present');
const popup = index.slice(popupStart, popupEnd);
assert.match(popup, /isBlankPopupTarget\(targetUrl\)/);
assert.match(popup, /!blankPopupTarget && strictHttpsHost\(targetUrl\)\.length === 0/,
  'blank popup targets bypass only the initial HTTPS-host requirement');
assert.match(popup, /shouldBlockUnsafeTopLevelNavigation\(targetUrl\)/,
  'blank popup targets remain behind the existing navigation safety guard');
assert.match(popup, /event\.handler\.setWebController\(controller\)/,
  'accepted popups remain bound to the in-app OAuth sheet controller');

const pickerStart = index.indexOf('.onShowFileSelector((event) => {');
const pickerEnd = index.indexOf('.onVisibleAreaChange', pickerStart);
assert.ok(pickerStart >= 0 && pickerEnd > pickerStart, 'ChatGPT file selector handler is present');
const picker = index.slice(pickerStart, pickerEnd);
assert.match(picker, /shouldUsePhotoViewPicker\(hasImage, hasVideo, hasOther\)/,
  'file picker route considers non-media accept types before selecting PhotoViewPicker');
assert.match(picker, /const docPicker = new picker\.DocumentViewPicker\(\)/,
  'document picker remains available for mixed and document accept lists');

console.log('PASS ChatGPT P1 mixed accept routing and blank popup admission');
