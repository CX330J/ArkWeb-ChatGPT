// Node regression tests for the ArkWeb origin/resource security boundary.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (module, filename) => {
  const source = fs.readFileSync(filename, 'utf8').replace(/import lazy /g, 'import ');
  module._compile(ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

const kit = {
  '@kit.AbilityKit': { Permissions: {}, common: {}, abilityAccessCtrl: {} },
  '@kit.ArkUI': { promptAction: {} },
  '@kit.BasicServicesKit': {},
  '@kit.PerformanceAnalysisKit': { hilog: { error() {}, warn() {}, info() {} } }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.hasOwn(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const policy = require(path.join(root, 'app/WebSecurityPolicy.ets'));
const permissions = require(path.join(root, 'app/WebPermissions.ets'));

function requestFixture(origin, resources) {
  const state = { granted: null, denied: 0 };
  return {
    state,
    event: {
      request: {
        getOrigin: () => origin,
        getAccessibleResource: () => resources,
        grant: value => { state.granted = value; },
        deny: () => { state.denied++; }
      }
    }
  };
}

async function main() {
  assert.equal(policy.isTrustedChatGptOrigin('https://chatgpt.com'), true);
  assert.equal(policy.isTrustedChatGptOrigin('https://auth.openai.com/login'), true);
  assert.equal(policy.isTrustedChatGptOrigin('http://chatgpt.com'), false);
  assert.equal(policy.isTrustedChatGptOrigin('https://chatgpt.com.attacker.example'), false);
  assert.equal(policy.isTrustedChatGptOrigin('https://attacker.example'), false);

  // Top-level WebView routing is fail-closed for executable/local/unknown
  // schemes, while normal ChatGPT auth, blob downloads and known hand-offs
  // remain valid.
  for (const unsafe of [
    'javascript:alert(1)', '  javascript:alert(1)', 'file:///etc/passwd',
    'data:text/html,<script>alert(1)</script>', 'vbscript:msgbox(1)',
    'custom-protocol://host/path', 'httpsx://chatgpt.com'
  ]) {
    assert.equal(policy.shouldBlockUnsafeTopLevelNavigation(unsafe), true,
      'unsafe top-level scheme must be blocked: ' + unsafe);
  }
  for (const safe of [
    'https://chatgpt.com/', 'https://auth.openai.com/login',
    'resource://rawfile/web_error.html', 'about:blank',
    'blob:https://chatgpt.com/fixture', 'mailto:user@example.com',
    'tel:123456789', 'sms:123456789'
  ]) {
    assert.equal(policy.shouldBlockUnsafeTopLevelNavigation(safe), false,
      'legitimate navigation must remain allowed: ' + safe);
  }

  const permissionJson = JSON.parse(policy.buildChatGptBridgePermission());
  const rules = permissionJson.javascriptProxyPermission.urlPermissionList;
  assert.ok(rules.some(rule => rule.scheme === 'https' && rule.host === 'chatgpt.com'));
  assert.ok(rules.every(rule => rule.scheme === 'https'));
  assert.ok(!JSON.stringify(permissionJson).includes('http://'));

  assert.deepEqual(
    permissions.filterGrantableWebResources(['TYPE_AUDIO_CAPTURE', 'TYPE_AUDIO_CAPTURE', 'TYPE_VIDEO_CAPTURE']),
    ['TYPE_AUDIO_CAPTURE', 'TYPE_VIDEO_CAPTURE']);
  assert.equal(permissions.containsUnknownWebResource(['TYPE_PROTECTED_MEDIA_ID']), true);
  assert.equal(permissions.containsUnknownWebResource(['TYPE_AUDIO_CAPTURE']), false);

  const coordinator = new permissions.WebPermissionCoordinator();
  coordinator.grantForOrigin('https://chatgpt.com', [permissions.PERM_MICROPHONE]);

  const hostile = requestFixture('https://attacker.example', ['TYPE_AUDIO_CAPTURE']);
  await coordinator.handlePermissionRequest(hostile.event, {}, {});
  assert.equal(hostile.state.granted, null, 'hostile origin must not inherit a prior first-party grant');
  assert.equal(hostile.state.denied, 1);

  const smuggled = requestFixture('https://chatgpt.com', ['TYPE_AUDIO_CAPTURE', 'TYPE_PROTECTED_MEDIA_ID']);
  await coordinator.handlePermissionRequest(smuggled.event, {}, {});
  assert.equal(smuggled.state.granted, null, 'unknown resource must fail closed');
  assert.equal(smuggled.state.denied, 1);

  const indexSource = fs.readFileSync(path.join(root, 'pages/Index.ets'), 'utf8');
  assert.equal(indexSource.includes('permissionsGranted'), false);
  assert.ok(indexSource.includes('this.coordinator.handlePermissionRequest(event)'));
  assert.ok((indexSource.match(/if \(!this\.isTrustedPage\(\)\)/g) || []).length >= 3);
  assert.ok(indexSource.includes('permission: buildChatGptBridgePermission()'));
  assert.ok(indexSource.includes('shouldBlockUnsafeTopLevelNavigation(requestUrl)'));
  assert.ok(indexSource.includes('const mainFrame: boolean = event.data.isMainFrame()'));
  console.log('PASS web permission origin/resource filtering and ohosBridge origin guard');
}

main().finally(() => { Module._load = originalLoad; });
