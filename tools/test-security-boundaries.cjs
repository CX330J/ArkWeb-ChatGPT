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
assert.match(entryAbility, /const host: string = strictHttpsHost\(uri\);/);
assert.match(entryAbility, /host\.length > 0 && ALLOWED_DEEP_LINK_HOSTS\.includes\(host\)/);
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
console.log('PASS strict origin hostile-input matrix and logger redaction at every hilog sink');
