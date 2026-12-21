const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
function load(relative, mocks = {}) {
  const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets', relative + '.ets'), 'utf8');
  const js = ts.transpileModule(source, { compilerOptions: { target: ts.ScriptTarget.ES2021,
    module: ts.ModuleKind.CommonJS } }).outputText;
  const module = { exports: {} };
  Function('require', 'module', 'exports', js)(name => {
    assert.ok(Object.hasOwn(mocks, name), 'unexpected dependency: ' + name);
    return mocks[name];
  }, module, module.exports);
  return module.exports;
}
const policy = load('app/WebSecurityPolicy');
const appConfig = load('core/constants/AppConfig', { '../../app/WebSecurityPolicy': policy });
const notifications = load('core/notifications/NotificationModels', { '../constants/AppConfig': appConfig });
const entryAbility = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/entryability/EntryAbility.ets'), 'utf8');
const indexSource = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/pages/Index.ets'), 'utf8');
const stageSource = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/application/MyAbilityStage.ets'), 'utf8');
const capsuleSource = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/core/backup/CapsuleBackupCodec.ets'), 'utf8');
const coordinatorSource = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/app/AppCoordinator.ets'), 'utf8');
const downloadSource = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/app/WebDownloadService.ets'), 'utf8');
assert.match(entryAbility, /const host: string = strictHttpsHost\(uri\);/);
assert.match(entryAbility, /host\.length > 0 && ALLOWED_DEEP_LINK_HOSTS\.includes\(host\)/);
assert.match(indexSource, /\.fileAccess\(false\)/);
assert.match(indexSource, /\.mixedMode\(MixedMode\.None\)/);
const interceptStart = indexSource.indexOf('.onInterceptRequest(() => {');
assert.ok(interceptStart >= 0, 'subresource interception handler exists');
const interceptBodyStart = indexSource.indexOf('{', interceptStart) + 1;
const interceptBodyEnd = indexSource.indexOf('\n            })', interceptBodyStart);
assert.ok(interceptBodyEnd > interceptBodyStart, 'subresource interception handler closes');
const interceptBody = indexSource.slice(interceptBodyStart, interceptBodyEnd);
assert.doesNotMatch(interceptBody, /getRequestUrl\s*\(/,
  'intercept handler must not read or parse a URL on either fast path or closed-gate path');
assert.match(interceptBody, /this\.ui\.proxyGateReady\s*&&\s*WebEgressGate\.isOpen\(\)\)\s*\{\s*return null;\s*\}/);
assert.match(interceptBody, /WebEgressGate\.isWaitingForRoute\(\)\)\s*\{\s*return null;\s*\}/);
assert.match(interceptBody, /return this\.blockedWebResponse\(\);/);
assert.match(indexSource, /private blockedWebResponse\(\): WebResourceResponse \{[\s\S]*?response\.setResponseCode\(403\)/,
  'closed-gate response remains HTTP 403');
const interceptGate = { open: false, waiting: false, openChecks: 0, waitingChecks: 0,
  isOpen() { this.openChecks++; return this.open; },
  isWaitingForRoute() { this.waitingChecks++; return this.waiting; } };
const interceptFactory = Function('WebEgressGate', 'return () => {' + interceptBody + '\n};');
let interceptedUrlReads = 0;
const interceptedEvent = { request: { getRequestUrl() { interceptedUrlReads++; return 'https://example.test/'; } } };
const blockedResponse = { responseCode: 403 };
let blockedResponseCalls = 0;
const interceptContext = { ui: { proxyGateReady: true }, blockedWebResponse() {
  blockedResponseCalls++;
  return blockedResponse;
} };
const interceptHandler = interceptFactory.call(interceptContext, interceptGate);
interceptGate.open = true;
assert.equal(interceptHandler(interceptedEvent), null, 'ready open gate passes through');
assert.equal(interceptGate.openChecks, 1, 'open fast path checks the gate once');
assert.equal(interceptGate.waitingChecks, 0, 'open fast path skips waiting-state query');
assert.equal(interceptedUrlReads, 0, 'open fast path performs zero URL bridge reads');
assert.equal(blockedResponseCalls, 0, 'open fast path allocates no blocked response');
interceptGate.open = false;
interceptGate.waiting = true;
assert.equal(interceptHandler(interceptedEvent), null, 'protected route-waiting ingress passes through');
assert.equal(interceptedUrlReads, 0, 'route-waiting fast path performs zero URL bridge reads');
assert.equal(blockedResponseCalls, 0, 'route-waiting fast path allocates no blocked response');
interceptGate.waiting = false;
assert.equal(interceptHandler(), blockedResponse, 'ready but closed gate is blocked');
assert.equal(blockedResponseCalls, 1, 'closed gate creates one blocked response');
interceptGate.open = true;
interceptContext.ui.proxyGateReady = false;
assert.equal(interceptHandler(), blockedResponse, 'open ingress is blocked until the UI gate is ready');
assert.equal(interceptHandler(interceptedEvent), blockedResponse, 'closed or unready gate is blocked');
assert.equal(blockedResponse.responseCode, 403, 'closed gate returns the 403 response');
assert.equal(interceptedUrlReads, 0, 'closed-gate block does not need a URL read');
assert.equal(blockedResponseCalls, 3, 'closed or unready gate returns a blocked response each time');
assert.match(indexSource, /event\.data\.isMainFrame\(\)/);
assert.match(indexSource, /lastUserGestureAtMs/);
assert.match(indexSource, /event\.data\.isRequestGesture\(\)/);
assert.match(indexSource, /isProfileSwitchActive\(this\.ui\.switchProgress\.stage\)/);
assert.match(stageSource, /disableServiceWorker:\s*true/);
assert.match(stageSource, /try \{\s*webview\.WebviewController\.setWebDebuggingAccess\(false\)/);
assert.match(capsuleSource, /MAX_CAPSULE_SUBSCRIPTIONS: number = 1024/);
assert.match(capsuleSource, /snapshot\.subscriptions\.length > MAX_CAPSULE_SUBSCRIPTIONS/);
assert.match(capsuleSource, /subscriptions: detachedSubscriptions/);
assert.match(downloadSource, /requestUrl\.length === 0 \|\| !WebEgressGate\.isOpen\(\)/);
assert.match(downloadSource, /this\.proxyRequired\(\) && !this\.proxyGateReady\(\)/);
const closedGateLoad = coordinatorSource.slice(coordinatorSource.indexOf('if (!this.proxyGateReady && /^https?:/'),
  coordinatorSource.indexOf('const controller: webview.WebviewController | null = this.controller;',
    coordinatorSource.indexOf('if (!this.proxyGateReady && /^https?:/')));
assert.match(closedGateLoad, /if \(safeTarget\.length > 0\) \{[\s\S]*?this\.pendingNotificationUrl = safeTarget;\s*\}\s*return;/);
assert.doesNotMatch(closedGateLoad, /controller\.loadUrl/);
for (const relative of ['entryability/EntryAbility.ets', 'pages/Index.ets',
  'delegate/IWebDownloadFile.ets', 'proxy/subscription/SubscriptionUpdater.ets']) {
  const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets', relative), 'utf8');
  assert.doesNotMatch(source, /console\.(?:log|info|warn|error|debug)\s*\(/, 'raw console sink: ' + relative);
  assert.doesNotMatch(source, /hilog\.(?:info|warn|error|debug)\s*\(/, 'raw hilog sink: ' + relative);
}
const deepLinkHosts = ['chatgpt.com', 'auth.openai.com', 'chat.openai.com', 'ab.chatgpt.com'];
function acceptsDeepLink(url) {
  const host = policy.strictHttpsHost(url);
  return host.length > 0 && deepLinkHosts.includes(host);
}
assert.equal(acceptsDeepLink('https://chatgpt.com/path'), true);
for (const url of ['https://evil.example?@chatgpt.com/', 'https://evil.example#@chatgpt.com/',
  'https://evil.example\\@chatgpt.com/', 'https://evil.example\\\\@chatgpt.com/',
  'https://evil.example%5c@chatgpt.com/']) {
  assert.equal(acceptsDeepLink(url), false, 'deep-link parser must reject ' + JSON.stringify(url));
}
for (const url of ['https://chatgpt.com', 'HTTPS://AUTH.OPENAI.COM:443/login', 'https://a.chatgpt.com/path?q=1']) {
  assert.equal(policy.isTrustedChatGptOrigin(url), true, url);
}
for (const url of ['https://chatgpt.com\\@evil.com', 'https://evil.com\\.chatgpt.com/x',
  'https://evil.com\\@chatgpt.com', 'https://user@chatgpt.com', 'https://chatgpt.com%5cevil.com',
  'https://chatgpt.com\n.evil.com', ' https://chatgpt.com', 'https://chatgpt.com%0d',
  'https://chatgpt.com.', 'https://-bad.chatgpt.com', 'https://a..chatgpt.com',
  'https://chatgpt.com:444', 'https://[::1]', 'http://chatgpt.com', 'https://chatgpt.com.evil.com']) {
  assert.equal(policy.isTrustedChatGptOrigin(url), false, JSON.stringify(url));
}
for (const url of ['https://chatgpt.com/path', 'https://a.chatgpt.com:443/path',
  'https://auth.openai.com/login', 'https://cdn.oaistatic.com/app.js']) {
  assert.equal(appConfig.isAllowedChatGptHost(url), true, 'allowed ChatGPT surface: ' + url);
}
for (const url of ['https://evil.com\\.chatgpt.com/x', 'https://evil.com\\@chatgpt.com/x',
  'https://evil.com%5c.chatgpt.com/x', 'https://user@chatgpt.com/x', 'https://chatgpt.com:444/x',
  'https://chatgpt.com%00/x', 'https://chatgpt.com /x', ' https://chatgpt.com']) {
  assert.equal(appConfig.isAllowedChatGptHost(url), false, 'strict allowlist must reject ' + JSON.stringify(url));
  assert.equal(notifications.sanitizeNotificationTargetUrl(url), '', 'notification sanitizer must reject ' + JSON.stringify(url));
  assert.equal(notifications.parseNotificationRoute(JSON.stringify({ url })), null,
    'notification route parser must reject ' + JSON.stringify(url));
}
assert.equal(notifications.sanitizeNotificationTargetUrl('https://chatgpt.com/path?thread=abc#/chat/abc'),
  'https://chatgpt.com/path?thread=abc#/chat/abc');
assert.match(fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/profiles/SessionIsolator.ets'), 'utf8'),
  /return isAllowedChatGptHost\(origin\);/);
const calls = [];
const hilog = Object.fromEntries(['debug', 'info', 'warn', 'error'].map(level => [level, (...args) => calls.push(args)]));
const { redactSensitiveText, SafeLogger } = load('core/logging/SafeLogger', {
  '@kit.PerformanceAnalysisKit': { hilog }, '../../core/constants/AppConfig': {},
  '../constants/AppConfig': { APP_LOG_DOMAIN: 1 }
});
const secrets = ['Cookie: a=short; b=second', 'Set-Cookie: ' + 'x'.repeat(2200) + '; tail=private',
  'Bearer abc', '{"username":"private-person","full_name":"private-person"}',
  'cookie=a=short; b=second', '{"cookie":"a=short; b=second"}',
  'https://example.com/?prompt=private&x=short#access_token=fragment',
  'https://example.com/#state=12345678',
  'email=person@example.test phone=12345678', 'Bearer shortToken',
  '{"id_token":"shortSecret","session":"sessionSecret"}', 'eyJhbGciOiJIUzI1NiJ9.payload.signature'];
for (const input of secrets) {
  const result = redactSensitiveText(input);
  for (const value of ['second', 'private', 'shortSecret', 'sessionSecret', 'fragment', 'person@example.test',
    '12345678', 'shortToken', 'abc', 'eyJhbGciOiJIUzI1NiJ9', 'x'.repeat(40)]) {
    assert.ok(!result.includes(value), 'redaction leak for fixture');
  }
  assert.equal(redactSensitiveText(result), result, 'redaction must be idempotent');
}
const logger = new SafeLogger(1, 4096);
for (const level of ['debug', 'info', 'warn', 'error']) logger[level]('person@example.test', secrets.join('\n'));
logger.errorObject('person@example.test', 'Cookie: secret=value', { email: 'person@example.test', token: 'shortSecret' });
const cyclic = {}; cyclic.self = cyclic;
logger.errorObject('tag', 'cycle', cyclic);
assert.equal(calls.length, 6);
assert.ok(!JSON.stringify(calls).includes('person@example.test'));
assert.ok(!JSON.stringify(calls).includes('shortSecret'));
console.log('PASS intercept gate fast paths, closed-gate 403, strict origin hostile-input matrix, and logger redaction');
