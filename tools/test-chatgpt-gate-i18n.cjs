const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const proxyManager = fs.readFileSync(
  path.join(root, 'entry/src/main/ets/proxy/core/ProxyManager.ets'), 'utf8');
const indexPage = fs.readFileSync(
  path.join(root, 'entry/src/main/ets/pages/Index.ets'), 'utf8');
const appConfig = fs.readFileSync(path.join(root, 'AppScope/app.json5'), 'utf8');

const loadFailureStart = proxyManager.indexOf('if (load === null || !load.ok)');
const loadFailureEnd = proxyManager.indexOf('\n    const configStartedAt', loadFailureStart);
assert.ok(loadFailureStart >= 0 && loadFailureEnd > loadFailureStart,
  'kernel load failure branch is present');
const loadFailure = proxyManager.slice(loadFailureStart, loadFailureEnd);
assert.match(loadFailure, /appLogger\.error\(TAG, 'kernel load failed: ' \+ loadError\)/,
  'raw native load error is sent through the redacted appLogger');
assert.doesNotMatch(loadFailure, /failEnable\([^)]*loadError/,
  'raw native load error is not surfaced through failEnable');
assert.match(loadFailure, /indexOf\('libmihomo_core\.so'\) >= 0/,
  'missing mihomo library is classified for the emulator message');
assert.match(loadFailure, /indexOf\('dlopen'\) >= 0/,
  'dlopen failures are classified for the emulator message');
assert.match(loadFailure, /当前设备未提供 mihomo 内核（x86_64 模拟器常见），无法开启代理/,
  'missing native kernel gets the localized emulator message');
assert.match(loadFailure, /代理内核加载失败，已阻止联网，请重试/,
  'other native load failures get the localized fail-closed message');

const gateStart = indexPage.indexOf("if (!this.ui.proxyGateReady && !this.benchMode)");
assert.ok(gateStart >= 0, 'full-screen proxy gate is present');
const gate = indexPage.slice(gateStart);
const titleIndex = gate.indexOf("Text('代理不可用')");
const errorIndex = gate.indexOf('Text(this.ui.proxyGateError)');
assert.ok(titleIndex >= 0, 'proxy gate renders the localized unavailable title');
assert.ok(errorIndex > titleIndex, 'proxy unavailable title renders above the error message');

const versionCodeMatch = appConfig.match(/"versionCode":\s*(\d+)/);
assert.ok(versionCodeMatch, 'versionCode is present');
assert.ok(Number(versionCodeMatch[1]) >= 8000062, 'versionCode is Debug n+1 or newer');
console.log('PASS chatgpt gate i18n regression assertions');
