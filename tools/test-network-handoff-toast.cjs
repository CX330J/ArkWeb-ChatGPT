'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const source = name => fs.readFileSync(path.join(root, name + '.ets'), 'utf8');
let capability = 'supported';
class ImmersiveMaterial {
  constructor(config) {
    if (capability === 'constructor-error') throw Error('platform unavailable');
    assert.deepEqual(Object.keys(config), ['style']);
    this.style = config.style;
  }
}
const uiMaterial = { ImmersiveMaterial, ImmersiveStyle: { THICK: 3 },
  isImmersiveMaterialSupported() {
    if (capability === 'error') throw Error('missing system service');
    return capability !== 'unsupported';
  }
};
const system = { exports: {}, require(name) { assert.equal(name, '@kit.ArkUI'); return {uiMaterial}; } };
vm.runInNewContext(ts.transpileModule(source('ui/shell/SystemToast'), {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText, system);
const optionsFor = system.exports.systemToastOptions;
for (capability of ['unsupported', 'error', 'constructor-error']) {
  const ordinary = optionsFor('test');
  assert.deepEqual(Object.keys(ordinary), ['message']);
  assert.equal(ordinary.message, 'test');
  assert.deepEqual(Object.keys(optionsFor('test', 2000)).sort(), ['duration', 'message']);
}
capability = 'supported';
assert.equal(optionsFor('test', 2000).duration, 2000);
assert.equal(optionsFor('test').systemMaterial.style, uiMaterial.ImmersiveStyle.THICK);
const ctx = { exports: {}, require(name) { assert.equal(name, './SystemToast'); return system.exports; } };
const script = ts.transpileModule(source('ui/shell/NetworkHandoffToast'), {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;
vm.runInNewContext(script, ctx);
const page = source('pages/Index');
assert.equal(page.match(/new NetworkHandoffToast\(\)/g)?.length, 1);
assert.match(page, /coordinator\.subscribe\(\(snap:[^{]+{\s*this\.syncComposedStartScripts\(snap\);\s*this\.ui = snap;\s*this\.handoffToast\.update\([\s\S]*?snap\.proxySnapshot\.networkTransitionPending === true/);
assert.match(page, /onPageShow\(\): void {\s*this\.handoffToast\.setVisible\(true\);/);
assert.match(page, /onPageHide\(\): void {\s*this\.handoffToast\.setVisible\(false\);/);
assert.match(page, /aboutToDisappear\(\): void {\s*this\.handoffToast\.dispose\(\);/);
const surfaces = [page];
for (const f of ['web/GeminiWebHost', 'web/MuseWebHost']) {
  if (fs.existsSync(path.join(root, f + '.ets'))) surfaces.push(source(f));
}
for (const surface of surfaces) assert.doesNotMatch(surface, /Text\('正在切换网络/);
assert.doesNotMatch(page.slice(page.indexOf('Column() {', page.indexOf('build()')),
  page.indexOf("Web({ src: '', controller: this.controller")), /网络暂停 · 重试/,
  'transient network handoffs must not add a retry banner to Column layout');
assert.match(page, /!this\.ui\.proxyGateReady && !this\.benchMode && this\.retainedNetworkDocument &&\s*!this\.hubVisible && this\.ui\.proxyGateError\.length > 0\)\s*\{\s*Column\(\)\s*\{\s*Button\('网络暂停 · 重试'\)/,
  'manual retry pill must only be shown for a retained document with a proxy gate error');
if (fs.existsSync(path.join(root, 'web/GeminiWebHost.ets'))) {
  assert.match(source('web/GeminiWebHost'), /else if \(!this\.proxyGateReady && !this\.benchMode && !this\.retainedNetworkDocument\)/);
}
for (const sourceFile of ['ui/shell/NetworkHandoffToast', 'ui/hub/CapsuleBackupPanel', 'app/AppCoordinator', 'pages/Index', 'delegate/WebDownloadFileImpl']) {
  assert.match(source(sourceFile), /\.(?:openToast|showToast)\(systemToastOptions\(/);
}
const opened = [], closed = [];
const prompt = {
  openToast(options) {
    assert.deepEqual(Object.keys(options).sort(), ['duration', 'message', 'systemMaterial']);
    assert.ok(options.systemMaterial instanceof ImmersiveMaterial);
    assert.equal(options.systemMaterial.style, uiMaterial.ImmersiveStyle.THICK);
    assert.equal(options.message, '正在切换网络…');
    assert.equal(options.duration, 3000);
    return new Promise((resolve, reject) => opened.push({ resolve, reject }));
  },
  closeToast(id) { closed.push(id); if (id === 4) throw Error('timed out'); }
};
const context = { getPromptAction: () => prompt };
const notice = new ctx.exports.NetworkHandoffToast();
const ready = () => notice.update(context, true, false, false);
const pending = () => notice.update(context, false, true, false);
const failed = () => notice.update(context, false, true, true);
const flush = () => new Promise(resolve => setImmediate(resolve));
(async () => {
  notice.setVisible(true); pending(); pending();
  assert.equal(opened.length, 0, 'cold boot is not a network switch');
  ready(); pending(); pending(); pending();
  assert.equal(opened.length, 1, 'one toast across all hosts and repeated snapshots');
  opened[0].resolve(1); await flush(); ready(); ready();
  assert.deepEqual(closed, [1]);
  pending(); failed(); opened[1].resolve(2); await flush();
  assert.deepEqual(closed, [1, 2], 'a late toast must not cover retry UI');
  ready(); notice.setVisible(false); pending(); notice.setVisible(true); pending();
  assert.equal(opened.length, 2, 'no delayed background toast');
  ready(); pending(); notice.setVisible(false); notice.setVisible(true); ready(); pending();
  opened[3].resolve(4); opened[2].resolve(3); await flush();
  assert.deepEqual(closed, [1, 2, 3], 'old callback does not dismiss the new toast');
  ready(); assert.deepEqual(closed, [1, 2, 3, 4]);
  pending(); notice.dispose(); opened[4].resolve(5); await flush();
  assert.deepEqual(closed, [1, 2, 3, 4, 5]);
  notice.setVisible(true); pending(); assert.equal(opened.length, 5);
  ready(); pending(); opened[5].reject(Error('context detached')); await flush();
  ready(); notice.update({ getPromptAction() { throw Error('context lost'); } }, false, true, false);
  ready(); pending(); opened[6].resolve(7); await flush(); notice.dispose();
  assert.equal(closed.at(-1), 7);
  console.log('PASS official immersive toast, plain fallback, handoff lifecycle, late completion, background, recovery and retained layout');
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
