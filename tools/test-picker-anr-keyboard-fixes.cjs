/* Regression checks for picker lifecycle, renderer ANR recovery and IME work. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.join(__dirname, '../entry/src/main/ets');
const index = fs.readFileSync(path.join(root, 'pages/Index.ets'), 'utf8');
const pill = fs.readFileSync(path.join(root, 'ui/shell/EdgeControlPill.ets'), 'utf8');
const perf = fs.readFileSync(path.join(root, 'component/WebPerformanceScripts.ets'), 'utf8');
const policySource = fs.readFileSync(path.join(root, 'web/RenderAnrPolicy.ets'), 'utf8');

assert.match(index, /filePickerActiveCount/);
assert.match(index, /filePickerSafetyTimeoutMs: number = 120000/);
assert.match(index, /if \(pickerHop\)[\s\S]*?filePickerLifecycleSkipped = true/);
assert.match(index, /getCurrentNetworkKey\(\) === pickerNetworkKey/,
  'a picker return checks the live network before skipping coordinator foreground work');
assert.match(index, /!this\.ui\.proxyGateReady \|\| !WebEgressGate\.isOpen\(\)/,
  'a picker return still resumes coordinator recovery if the egress gate is closed');
assert.match(index, /if \(this\.filePickerActiveCount > 0 \|\| this\.pageDisposed \|\| !this\.pageVisible\)/);
assert.match(index, /result\.resultCode === 0 && result\.resultUri[\s\S]*?notifyFileSelectorAbort\(event\)/,
  'camera cancellation aborts the pending web file input');
assert.match(index, /photoUris\.length > 0/);
assert.match(index, /uris\.length > 0/);
assert.match(index, /filePickerActiveCount === 0/);
assert.equal((index.match(/@StorageProp\('ime\.heightPx'\)/g) || []).length, 0,
  'the root Web component no longer subscribes to IME height');
assert.match(index, /onRenderProcessNotResponding[\s\S]*?filePickerActiveCount > 0/);
assert.match(index, /onRenderExited[\s\S]*?filePickerActiveCount > 0[\s\S]*?needReloadWhenVisible = true/);
assert.match(index, /reloadDeferredRenderExit\(\)[\s\S]*?filePickerActiveCount > 0/);
assert.match(index, /ANR_GRACE_PERIOD_MS/);

assert.match(policySource, /ANR_GRACE_PERIOD_MS: number = 15000/);
const policyJs = ts.transpileModule(policySource, {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText;
const policyModule = { exports: {} };
new Function('require', 'module', 'exports', policyJs)(require, policyModule, policyModule.exports);
const policy = new policyModule.exports.RenderAnrPolicy();
assert.equal(policyModule.exports.ANR_GRACE_PERIOD_MS, 15000);
assert.equal(policy.onNotResponding(1, 1000), true);
assert.equal(policy.onGraceElapsed(14999), false, '15s grace has not elapsed early');
assert.equal(policy.onGraceElapsed(16000), true, '15s grace recovers a continuously wedged renderer');

assert.match(pill, /@StorageProp\('ime\.heightPx'\)/);
assert.match(pill, /DisplaySync120HzBooster/);
assert.match(pill, /imeWasVisible/);
assert.match(pill, /boostFor\(450\)/);
assert.match(pill, /imeBooster\?\.dispose\(\)/);
assert.match(perf, /IME_INTERACTION_GATE=400/);
assert.match(perf, /focusin/);
assert.match(perf, /visualViewport[\s\S]*?resize/);
assert.match(perf, /t<interactionUntil/);
assert.match(perf, /resizePending\.indexOf\(el\)<0/,
  'ResizeObserver entries deferred during keyboard resize are retained');
assert.match(perf, /resize\.unobserve\(pendingEl\);resize\.observe\(pendingEl\)/,
  'deferred measurements are re-queued after the interaction gate');
assert.doesNotMatch(index, /bypassVsyncCondition\s*\(/);
assert.match(index, /\.enableDrag\(false\)/);
console.log('PASS picker cancellation/lifecycle, 15s ANR grace + suppression, local IME subscription/boost and resize gate');
