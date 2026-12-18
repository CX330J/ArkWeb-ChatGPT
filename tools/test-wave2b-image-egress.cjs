'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || process.env.TYPESCRIPT_MODULE ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));

require.extensions['.ets'] = (mod, file) => {
  mod._compile(ts.transpileModule(fs.readFileSync(file, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, file);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const stateSource = fs.readFileSync(path.join(root, 'component/WebContextMenuState.ets'), 'utf8');
const indexSource = fs.readFileSync(path.join(root, 'pages/Index.ets'), 'utf8');
const { resolveImageDownloadProxy } = require(path.join(root, 'component/WebContextMenuState.ets'));

function assertDecision(input, expected) {
  assert.deepEqual(resolveImageDownloadProxy(input), expected);
}

assertDecision(
  { proxyRequired: true, proxyPort: 17894, gateOpen: false, gateWaiting: false, proxyGateReady: true },
  { allow: false, useLocalProxy: false, proxyPort: 0 });
assertDecision(
  { proxyRequired: true, proxyPort: 17894, gateOpen: true, gateWaiting: true, proxyGateReady: true },
  { allow: false, useLocalProxy: false, proxyPort: 0 });
assertDecision(
  { proxyRequired: false, proxyPort: 0, gateOpen: false, gateWaiting: false, proxyGateReady: true },
  { allow: false, useLocalProxy: false, proxyPort: 0 });
assertDecision(
  { proxyRequired: true, proxyPort: 0, gateOpen: true, gateWaiting: false, proxyGateReady: true },
  { allow: false, useLocalProxy: false, proxyPort: 0 });
assertDecision(
  { proxyRequired: true, proxyPort: 17894, gateOpen: true, gateWaiting: false, proxyGateReady: false },
  { allow: false, useLocalProxy: false, proxyPort: 0 });
assertDecision(
  { proxyRequired: true, proxyPort: 17894, gateOpen: true, gateWaiting: false, proxyGateReady: true },
  { allow: true, useLocalProxy: true, proxyPort: 17894 });
assertDecision(
  { proxyRequired: false, proxyPort: 0, gateOpen: true, gateWaiting: false, proxyGateReady: true },
  { allow: true, useLocalProxy: false, proxyPort: 0 });

assert.match(indexSource, /resolveImageDownloadProxy\(\{/);
assert.match(indexSource, /proxyRequired:\s*this\.ui\.proxyRequired/);
assert.match(indexSource, /proxyGateReady:\s*this\.ui\.proxyGateReady/);
assert.match(indexSource, /gateOpen:\s*WebEgressGate\.isOpen\(\)/);
assert.match(indexSource, /gateWaiting:\s*WebEgressGate\.isWaitingForRoute\(\)/);
assert.match(indexSource, /usingCache:\s*false/);
assert.match(indexSource, /reuseConnections:\s*false/);
assert.match(indexSource, /usingProxy:\s*decision\.useLocalProxy\s*\?/);
assert.doesNotMatch(indexSource, /usingProxy\s*:\s*undefined/);
assert.match(stateSource, /proxyRequired\s*&&[\s\S]*Number\.isInteger\(input\.proxyPort\)/);

console.log('All 8 Wave 2b image egress cases passed');
