const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.join(__dirname, '../entry/src/main/ets');
function methodFrom(relative, name) {
  const source = fs.readFileSync(path.join(root, relative), 'utf8');
  const file = ts.createSourceFile(relative, source, ts.ScriptTarget.Latest, true, ts.ScriptKind.TS);
  let found;
  function visit(node) {
    if (ts.isMethodDeclaration(node) && node.name.getText(file) === name) found = node.getText(file);
    ts.forEachChild(node, visit);
  }
  visit(file);
  assert.ok(found, 'production method exists: ' + name);
  return found;
}
function compileMethod(relative, name, globals) {
  const compiled = ts.transpileModule('class Harness { ' + methodFrom(relative, name) + ' }', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  return new Function(...Object.keys(globals), compiled + '\nreturn Harness;')(...Object.values(globals));
}
function load(relative, dependencies = {}) {
  const source = fs.readFileSync(path.join(root, relative + '.ets'), 'utf8');
  const js = ts.transpileModule(source, { compilerOptions: { target: ts.ScriptTarget.ES2021,
    module: ts.ModuleKind.CommonJS } }).outputText;
  const module = { exports: {} };
  Function('require', 'module', 'exports', js)(id => {
    assert.ok(Object.hasOwn(dependencies, id), 'unexpected dependency ' + id);
    return dependencies[id];
  }, module, module.exports);
  return module.exports;
}
const security = load('app/WebSecurityPolicy');
const appConfig = load('core/constants/AppConfig', { '../../app/WebSecurityPolicy': security });
const model = load('core/notifications/NotificationModels', { '../constants/AppConfig': appConfig });
const abilitySource = fs.readFileSync(path.join(root, 'entryability/EntryAbility.ets'), 'utf8');
const routeHarness = compileMethod('entryability/EntryAbility.ets', 'extractNotificationRoute', {
  strictHttpsHost: security.strictHttpsHost,
  ALLOWED_DEEP_LINK_HOSTS: ['chatgpt.com', 'auth.openai.com', 'chat.openai.com', 'ab.chatgpt.com'],
  MAX_NOTIFICATION_ID: 2147483647,
  MAX_SAFE_NONCE: 9007199254740991,
  NotificationRoute: undefined,
  serializeNotificationRoute: model.serializeNotificationRoute
});
const validWant = { parameters: {
  'chatgpt.profileId': 'profile-1', 'chatgpt.sessionId': 'session-1',
  'chatgpt.url': 'https://chatgpt.com/c/abc', 'chatgpt.notificationId': 123,
  'chatgpt.action': 'open', 'chatgpt.nonce': 9007199254740991
} };
const ability = new routeHarness();
const serialized = ability.extractNotificationRoute(validWant);
assert.ok(serialized.length > 0, 'valid WantAgent serializes a route');
assert.deepEqual(model.parseNotificationRoute(serialized), {
  profileId: 'profile-1', sessionId: 'session-1', url: 'https://chatgpt.com/c/abc',
  notificationId: 123, action: 'open', nonce: 9007199254740991
});
for (const [key, value] of [
  ['chatgpt.url', 'http://chatgpt.com/'], ['chatgpt.url', 'https://chatgpt.com.evil.test/'],
  ['chatgpt.action', 'delete'], ['chatgpt.nonce', 0], ['chatgpt.nonce', 9007199254740992]
]) {
  const want = { parameters: { ...validWant.parameters, [key]: value } };
  assert.equal(ability.extractNotificationRoute(want), '', 'rejects invalid ' + key + '=' + value);
}
const helper = load('app/CoordinatorHelpers', { '../contracts/ProxyContracts': {} });
const coordinatorHarness = compileMethod('app/AppCoordinator.ets', 'handleNotificationRoute', {
  parseNotificationRoute: model.parseNotificationRoute,
  resolveNotificationTargetProfile: helper.resolveNotificationTargetProfile,
  TAG: 'test'
});
const coordinator = new coordinatorHarness();
Object.assign(coordinator, {
  switching: false,
  initialized: true,
  profiles: [{ id: 'active', name: 'Active', color: '', lastUrl: '' }],
  activeProfile: { id: 'active' },
  toast(message) { this.toasts.push(message); }, toasts: [],
  pendingRouteUrl: '', pendingNotificationUrl: '',
  context: {}, calls: [],
  notificationService: { clearProfileNotifications(id) { coordinator.calls.push(['clear', id]); return Promise.resolve(); } },
  applyPendingNotificationUrl(url) { this.calls.push(['url', url]); }
});
(async () => {
  await coordinator.handleNotificationRoute(serialized.replace('profile-1', 'deleted-profile'));
  assert.deepEqual(coordinator.calls, [], 'missing profile neither applies URL nor clears active notifications');
  assert.equal(coordinator.toasts.length, 1);
  console.log('PASS notification WantAgent to serialized route validation and missing-target early return');
})().catch(error => { console.error(error); process.exitCode = 1; });
