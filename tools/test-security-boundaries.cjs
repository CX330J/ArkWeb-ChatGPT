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
const egressGateSource = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/proxy/core/WebEgressGate.ets'), 'utf8');
const proxyManagerSource = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/proxy/core/ProxyManager.ets'), 'utf8');
const nativeEgressSource = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/cpp/web_egress_gate.cpp'), 'utf8');
const oauthSource = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/component/OAuthSheet.ets'), 'utf8');
const stageSource = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/application/MyAbilityStage.ets'), 'utf8');
const capsuleSource = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/core/backup/CapsuleBackupCodec.ets'), 'utf8');
const coordinatorSource = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/app/AppCoordinator.ets'), 'utf8');
const downloadSource = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/app/WebDownloadService.ets'), 'utf8');
assert.match(entryAbility, /const host: string = strictHttpsHost\(uri\);/);
assert.match(entryAbility, /host\.length > 0 && ALLOWED_DEEP_LINK_HOSTS\.includes\(host\)/);
assert.match(indexSource, /\.fileAccess\(false\)/);
assert.match(indexSource, /\.mixedMode\(MixedMode\.None\)/);
assert.doesNotMatch(indexSource, /\.onInterceptRequest\s*\(/,
  'primary Web must not synchronously marshal subresource requests through ArkTS');
assert.match(indexSource, /\.onLoadIntercept\s*\(/, 'top-level navigation gate remains installed');
const loadInterceptStart = indexSource.indexOf('.onLoadIntercept((event) => {');
assert.ok(loadInterceptStart >= 0, 'primary top-level navigation gate exists');
const loadInterceptEnd = indexSource.indexOf('\n            })', loadInterceptStart);
assert.ok(loadInterceptEnd > loadInterceptStart, 'top-level navigation gate closes');
const loadInterceptBody = indexSource.slice(loadInterceptStart, loadInterceptEnd);
assert.match(loadInterceptBody,
  /if \(shouldBlockUrlForProxyGate\(requestUrl,\s*this\.ui\.proxyGateReady\s*&&\s*WebEgressGate\.isOpen\(\)\)\) \{\s*return true;/,
  'HTTP(S) navigation is blocked unless both UI and native proxy gates are open');
const proxyGatePolicy = indexSource.match(/function shouldBlockUrlForProxyGate\([\s\S]*?\n\}/);
assert.ok(proxyGatePolicy, 'fail-closed navigation policy exists');
const compiledGatePolicy = ts.transpileModule(proxyGatePolicy[0] + '\nreturn shouldBlockUrlForProxyGate;', {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
}).outputText;
const shouldBlockUrlForProxyGate = Function(compiledGatePolicy)();
assert.equal(shouldBlockUrlForProxyGate('https://chatgpt.com', false), true,
  'closed gate blocks HTTPS navigation');
assert.equal(shouldBlockUrlForProxyGate('http://chatgpt.com', false), true,
  'closed gate blocks HTTP navigation');
assert.equal(shouldBlockUrlForProxyGate('https://chatgpt.com', true), false,
  'open gate allows HTTPS navigation');
assert.equal(shouldBlockUrlForProxyGate('about:blank', false), false,
  'local non-network documents remain available');
assert.match(egressGateSource, /config\.clearImplicitRules\(\)/,
  'ArkWeb implicit proxy bypass rules are cleared');
assert.match(egressGateSource,
  /config\.insertProxyRule\('http:\/\/127\.0\.0\.1:' \+ port\.toString\(\)\)/,
  'ArkWeb installs only the native loopback ingress proxy');
assert.equal((egressGateSource.match(/\.insertProxyRule\s*\(/g) || []).length, 1,
  'loopback ingress is the sole proxy rule, with no DIRECT fallback');
assert.match(egressGateSource, /webview\.ProxyController\.applyProxyOverride\(config,/);
assert.doesNotMatch(egressGateSource, /\.(?:insertDirectRule|insertBypassRule|bypassHostnamesWithoutPeriod|enableReverseBypass)\s*\(/,
  'loopback ingress must not install a DIRECT fallback or bypass rules');
assert.doesNotMatch(egressGateSource + proxyManagerSource, /\.removeProxyOverride\s*\(/,
  'handoff and kernel failure must never remove the loopback override');
assert.match(egressGateSource, /if \(!WebEgressGate\.ingressApplied\) \{\s*return false;\s*\}/,
  'native ingress must be applied before any route opens');
assert.match(egressGateSource, /if \(proxyRequired && !WebEgressGate\.advancedSecurityReady\) \{\s*WebEgressGate\.block\(\)/,
  'proxy-required route remains blocked when ArkWeb hardening is unavailable');
assert.match(nativeEgressSource,
  /gate\.route\.upstreamPort >= 0 \|\| gate\.waitingForRoute[\s\S]*?if \(!accepted\) \{[\s\S]*?close\(client\);/,
  'closed native ingress closes accepted clients without a route');
assert.match(nativeEgressSource,
  /void BlockLocked\(Gate &gate\)\s*\{[\s\S]*?gate\.route\.upstreamPort = -1;[\s\S]*?shutdown\(fd, SHUT_RDWR\);[\s\S]*?close\(pending\);/,
  'blocking native ingress closes active sockets and drains queued clients');
assert.match(oauthSource, /\.onInterceptRequest\s*\(/,
  'separate OAuth sheet keeps its own protected resource interception');
assert.match(oauthSource, /isProtected\(\)\s*&&\s*WebEgressGate\.isOpen\(\)/,
  'OAuth sheet remains gated by protected and open native ingress');
assert.match(indexSource, /event\.data\.isMainFrame\(\)/);
assert.match(indexSource, /lastUserGestureAtMs/);
assert.match(indexSource, /event\.data\.isRequestGesture\(\)/);
assert.match(indexSource, /isProfileSwitchActive\(this\.ui\.switchProgress\.stage\)/);
assert.match(stageSource, /disableServiceWorker:\s*true/);
assert.match(stageSource, /try \{\s*webview\.WebviewController\.setWebDebuggingAccess\(false\)/);
assert.match(capsuleSource, /MAX_CAPSULE_SUBSCRIPTIONS: number = 1024/);
assert.match(capsuleSource, /snapshot\.subscriptions\.length > MAX_CAPSULE_SUBSCRIPTIONS/);
assert.match(capsuleSource, /subscriptions: detachedSubscriptions/);
const admission = downloadSource.slice(downloadSource.indexOf('this.delegate.onBeforeDownload('),
  downloadSource.indexOf('item.start(this.currentTempPath)'));
assert.match(admission, /requestUrl\.length > 0 && WebEgressGate\.isOpen\(\) &&\s*\(!this\.proxyRequired\(\) \|\| this\.proxyGateReady\(\)\)/);
assert.match(admission, /if \(!accepted\) \{\s*this\.refuseDownload\([^;]+;\s*return;/,
  'reject unsupported URLs, closed ingress and unverified required proxies before starting downloads');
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
console.log('PASS primary subresource-hop removal, fail-closed navigation and native ingress guards, OAuth protection, strict origin hostile-input matrix, and logger redaction');
