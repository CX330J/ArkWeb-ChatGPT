// Cycle 14: UI state/timer hygiene for AccountTabView + NetworkAutomationCard,
// and strict validation / malformed-provider / overflow hardening for the
// blankless, startup-timing and handoff-navigation policies.
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));

require.extensions['.ets'] = (m, f) => {
  m._compile(ts.transpileModule(fs.readFileSync(f, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, f);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = (rel) => fs.readFileSync(path.join(root, rel), 'utf8');

const kitState = {
  capacityResult: 24,
  capacityThrows: false,
  clearThrows: false,
  infoResult: { errCode: 0, similarity: 0.8, loadingTime: 120 },
  infoThrows: false,
  enableResult: 0,
  enableThrows: false
};
const kit = {
  '@kit.BasicServicesKit': {
    SuppressWarnings: () => () => {},
    SuppressWarningsType: { SYSCAP: 'SYSCAP' }
  },
  '@kit.AbilityKit': {
    AbilityConstant: {
      MemoryLevel: {
        MEMORY_LEVEL_MODERATE: 0, MEMORY_LEVEL_LOW: 1, MEMORY_LEVEL_CRITICAL: 2,
        MEMORY_LEVEL_BACKGROUND_LOW: 3, MEMORY_LEVEL_BACKGROUND_MODERATE: 4,
        MEMORY_LEVEL_BACKGROUND_CRITICAL: 5
      }
    }
  },
  '@kit.ArkWeb': {
    webview: {
      WebviewController: {
        setBlanklessLoadingCacheCapacity: () => {
          if (kitState.capacityThrows) throw new Error('unsupported');
          return kitState.capacityResult;
        },
        clearBlanklessLoadingCache: () => {
          if (kitState.clearThrows) throw new Error('unsupported');
        }
      }
    }
  }
};
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  return Object.hasOwn(kit, name) ? kit[name] : originalLoad.call(this, name, parent, main);
};

const blankless = require(path.join(root, 'web/BlanklessLoadingPolicy.ets'));
const handoff = require(path.join(root, 'web/HandoffNavigation.ets'));
const timing = require(path.join(root, 'app/StartupTimingPolicy.ets'));
const bridge = require(path.join(root, 'app/WebHostBridge.ets'));

let passed = 0;
function test(name, body) {
  body();
  passed++;
  console.log('PASS ' + name);
}

function methodBody(source, signature, nextMarker) {
  const start = source.indexOf(signature);
  assert.ok(start >= 0, 'missing signature: ' + signature);
  const end = source.indexOf(nextMarker, start + signature.length);
  assert.ok(end > start, 'missing end marker for: ' + signature);
  return source.slice(start, end);
}

function countMatches(source, regex) {
  const matches = source.match(regex);
  return matches === null ? 0 : matches.length;
}

// ---------------------------------------------------------------------------
// UI hygiene: AccountTabView.ets
// ---------------------------------------------------------------------------

test('AccountTabView has lifecycle epoch, deterministic teardown and guarded animations', () => {
  const source = read('ui/accounts/AccountTabView.ets');
  assert.match(source, /private disposed: boolean = false;/);
  assert.match(source, /private lifecycleEpoch: number = 0;/);
  const appear = methodBody(source, 'aboutToAppear(): void {', 'aboutToDisappear(): void {');
  assert.match(appear, /this\.disposed = false;/);
  assert.match(appear, /this\.lifecycleEpoch\+\+;/);
  const disappear = methodBody(source, 'aboutToDisappear(): void {', 'private clearCreateGuardTimer(');
  assert.match(disappear, /this\.disposed = true;/);
  assert.match(disappear, /this\.lifecycleEpoch\+\+;/);
  assert.match(disappear, /this\.setGeneralSettingsOpen\(false\)/);
  assert.match(disappear, /this\.setRenamingProfileId\(''\)/);
  assert.match(disappear, /this\.setRenameDraftText\(''\)/);
  assert.match(disappear, /this\.scrollBooster\.dispose\(\)/);
  assert.match(disappear, /this\.clearCreateGuardTimer\(\)/);
  assert.match(source, /private clearCreateGuardTimer\(\): void/);
  assert.doesNotMatch(source, /renameFocusTimer|confirmTimer|clearRenameFocusTimer|clearConfirmTimer/);

  // Only the guarded helper calls animateAt120Hz and every timer lane checks
  // disposed + epoch; only the same-tick creation guard remains timer-backed.
  assert.equal(countMatches(source, /animateAt120Hz\(/g), 1);
  const anim = methodBody(source, 'private animateGuarded(', 'private handleCreateProfile(');
  assert.match(anim, /curves\.responsiveSpringMotion\(0\.3, 0\.9\)/);
  assert.match(anim, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
  assert.ok(countMatches(source, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/g) >= 2,
    'animation and asynchronous menu handoff must check disposed and epoch');
  assert.match(source, /if \(this\.createGuardTimer !== timerId\)/);

  // Rendered state writes are equality-guarded through setters.
  for (const [field, setter] of [
    ['renamingProfileId', 'setRenamingProfileId'],
    ['renameDraftText', 'setRenameDraftText'],
    ['generalSettingsOpen', 'setGeneralSettingsOpen']
  ]) {
    assert.match(source, new RegExp('private ' + setter + '\\('));
    assert.equal(countMatches(source, new RegExp('this\\.' + field + '\\s*=', 'g')), 1,
      field + ' must only be assigned inside its guarded setter');
  }
});

test('AccountTabView preserves accessibility labels and placement constraints', () => {
  const source = read('ui/accounts/AccountTabView.ets');
  for (const label of [
    '新建独立美区账号', '打开无痕会话', '打开通用设置', '隔离防护状态，',
    '重命名输入框', '取消重命名', '保存重命名', '切换进度 '
  ]) {
    assert.ok(source.includes(label), 'missing accessibility label ' + label);
  }
  assert.equal(/\.bypassVsyncCondition\s*\(/.test(source), false);
  assert.equal(source.includes('本地诊断日志'), false);
});

// ---------------------------------------------------------------------------
// UI hygiene: NetworkAutomationCard.ets
// ---------------------------------------------------------------------------

test('NetworkAutomationCard guards lifecycle, animations and rendered state writes', () => {
  const source = read('ui/proxy/NetworkAutomationCard.ets');
  assert.match(source, /private disposed: boolean = false;/);
  assert.match(source, /private lifecycleEpoch: number = 0;/);
  const appear = methodBody(source, 'aboutToAppear(): void {', 'aboutToDisappear(): void {');
  assert.match(appear, /this\.disposed = false;/);
  assert.match(appear, /this\.lifecycleEpoch\+\+;/);
  const disappear = methodBody(source, 'aboutToDisappear(): void {', 'private setExpanded(');
  assert.match(disappear, /this\.disposed = true;/);
  assert.match(disappear, /this\.lifecycleEpoch\+\+;/);
  for (const setter of [
    'setExpanded', 'setRulesExpanded', 'setFormVisible', 'setEditingRuleId', 'setFormPattern',
    'setFormMatchMode', 'setFormAction', 'setFormNote', 'setFormError'
  ]) {
    assert.match(source, new RegExp('private ' + setter + '\\('));
  }
  for (const [field, setter] of [
    ['expanded', 'setExpanded'],
    ['rulesExpanded', 'setRulesExpanded'],
    ['formVisible', 'setFormVisible'],
    ['editingRuleId', 'setEditingRuleId'],
    ['formPattern', 'setFormPattern'],
    ['formMatchMode', 'setFormMatchMode'],
    ['formAction', 'setFormAction'],
    ['formNote', 'setFormNote'],
    ['formError', 'setFormError']
  ]) {
    const body = methodBody(source, 'private ' + setter + '(', 'private ');
    assert.match(body, new RegExp('if \\(this\\.' + field + ' !== value\\)'));
    assert.equal(countMatches(source, new RegExp('this\\.' + field + '\\s*=[^=]', 'g')), 1,
      field + ' must only be assigned inside its guarded setter');
  }
  assert.equal(countMatches(source, /animateAt120Hz\(/g), 1);
  const anim = methodBody(source, 'private animateGuarded(', 'private actionColorFor(');
  assert.match(anim, /curves\.responsiveSpringMotion\(0\.3, 0\.9\)/);
  assert.match(anim, /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
  const confirm = methodBody(source, 'private confirmDeleteRule(', '@Builder');
  assert.match(confirm, /!this\.disposed && epoch === this\.lifecycleEpoch/);
  assert.match(source, /curves\.responsiveSpringMotion\(0\.3, 0\.9\)/);
});

test('NetworkAutomationCard preserves accessibility labels and predicate placement', () => {
  const source = read('ui/proxy/NetworkAutomationCard.ets');
  for (const label of [
    '网络自动切换总开关', '网络切换状态 ', '展开网络自动切换规则',
    '收起网络自动切换设置', '添加当前 Wi-Fi 为直连规则', '新建 Wi-Fi 规则', '自定义 Wi-Fi 规则', '收起规则编辑',
    '删除规则 ', '规则备注', 'Wi-Fi 名称或通配符', '手动操作优先', '立即执行一次'
  ]) {
    assert.ok(source.includes(label), 'missing accessibility label ' + label);
  }
  assert.equal(/\.bypassVsyncCondition\s*\(/.test(source), false);
  assert.equal(source.includes('本地诊断日志'), false);
  assert.ok(read('ui/hub/CapsuleBackupPanel.ets').includes('本地诊断日志'),
    'diagnostic log must remain in 通用设置');
});

test('settings expose Ethernet and persisted proxy preferences with restart guidance', () => {
  const network = read('ui/proxy/NetworkAutomationCard.ets');
  assert.match(network, /Text\('以太网'\)[\s\S]*selectedValue: this\.state\.ethernetAction/);
  assert.match(network, /onBaseActionChange\('ethernet', toAutoAction\(value\)\)/);
  const proxy = read('ui/proxy/ProxyTabView.ets');
  assert.match(proxy, /Text\('切换后刷新网页'\)/);
  assert.match(proxy, /Text\('启动时自动选优'\)/);
  assert.match(proxy, /onRefreshAfterSwitchChange/);
  assert.match(proxy, /onAutoSelectOnStartChange/);
  assert.match(read('ui/hub/ListenerPortCard.ets'), /保存后将重启应用生效/);
  const settings = read('proxy/core/ProxySettings.ets');
  assert.match(settings, /ethernetAction: parseAutoAction/);
  assert.match(settings, /const payload: string = JSON\.stringify\(cfg\)/);
});

// ---------------------------------------------------------------------------
// BlanklessLoadingPolicy runtime hardening
// ---------------------------------------------------------------------------

test('blankless route/host validation rejects malformed URLs and enforces DNS syntax', () => {
  assert.equal(blankless.normalizeChatGptRoute(null), '');
  assert.equal(blankless.normalizeChatGptRoute(undefined), '');
  assert.equal(blankless.normalizeChatGptRoute(42), '');
  assert.equal(blankless.normalizeChatGptRoute('https://CHATGPT.COM/chat/1?x=1#frag'),
    'https://chatgpt.com/chat/1');
  assert.equal(blankless.normalizeChatGptRoute('https://sub.chatgpt.com/a'),
    'https://sub.chatgpt.com/a');
  for (const bad of [
    '', 'http://chatgpt.com/a', 'ftp://chatgpt.com/a', 'https://', 'https:///a',
    'https://user@chatgpt.com/a', 'https://chatgpt.com:443/a',
    'https://chatgpt.com\\evil/a', 'https://chat gpt.com/a',
    'https://a..chatgpt.com/a', 'https://-bad.chatgpt.com/a',
    'https://bad-.chatgpt.com/a', 'https://bad_host.chatgpt.com/a',
    'https://chatgpt.com./a', 'https://evilchatgpt.com/a',
    'https://chatgpt.com/%2e%2e/a', 'https://chatgpt.com/../a',
    'https://chatgpt.com/a%20b'
  ]) {
    assert.equal(blankless.normalizeChatGptRoute(bad), '', 'must reject ' + bad);
  }
});

test('blankless key/eligibility guards epoch overflow, malformed fields and similarity range', () => {
  assert.match(blankless.fnv1a32Hex(''), /^[0-9a-f]{8}$/);
  assert.equal(blankless.fnv1a32Hex(null).length, 8);
  assert.equal(blankless.fnv1a32Hex(undefined).length, 8);
  for (const epoch of [0, -1, 1.5, NaN, Infinity, Number.MAX_SAFE_INTEGER + 2]) {
    assert.equal(blankless.buildBlanklessKey('p1', epoch, 'https://chatgpt.com/', false, 'v1'), '',
      'invalid epoch ' + String(epoch));
  }
  assert.equal(blankless.buildBlanklessKey(null, 1, 'https://chatgpt.com/', false, 'v1'), '');
  assert.equal(blankless.buildBlanklessKey('p1', 1, null, false, 'v1'), '');
  assert.equal(blankless.buildBlanklessKey('p1', 1, 'https://chatgpt.com/', false, null), '');
  const key = blankless.buildBlanklessKey('p1', 1, 'https://chatgpt.com/', false, 'v1');
  assert.ok(key.length > 0 && key.length <= blankless.BLANKLESS_MAX_KEY_LENGTH);

  assert.equal(blankless.evaluateBlanklessEligibility(null).allowed, false);
  assert.equal(blankless.evaluateBlanklessEligibility('nope').allowed, false);
  const base = {
    enabledByFeatureFlag: true, isIncognito: false, proxyGateReady: true,
    profileId: 'p1', sessionEpoch: 1, targetUrl: 'https://chatgpt.com/',
    isDark: false, visualRevision: 'v1'
  };
  assert.equal(blankless.evaluateBlanklessEligibility(base).allowed, true);
  assert.equal(blankless.evaluateBlanklessEligibility(Object.assign({}, base,
    { enabledByFeatureFlag: 1 })).reason, blankless.BLANKLESS_REASON_DISABLED);
  assert.equal(blankless.evaluateBlanklessEligibility(Object.assign({}, base,
    { proxyGateReady: 1 })).reason, blankless.BLANKLESS_REASON_GATE_CLOSED);

  assert.equal(blankless.shouldActivateBlanklessFromInfo(null), false);
  assert.equal(blankless.shouldActivateBlanklessFromInfo({ errCode: 0, similarity: 2, loadingTime: 1 }), false);
  assert.equal(blankless.shouldActivateBlanklessFromInfo({ errCode: 0, similarity: NaN, loadingTime: 1 }), false);
  assert.equal(blankless.shouldActivateBlanklessFromInfo({ errCode: 0, similarity: 0.5, loadingTime: 1 }), true);
  const sanitized = blankless.sanitizeBlanklessInfo({ errCode: 0, similarity: 9, loadingTime: -5 });
  assert.equal(sanitized.errCode, 0);
  assert.equal(sanitized.similarity, 0);
  assert.equal(sanitized.loadingTime, 0);
  assert.equal(blankless.sanitizeBlanklessInfo(null).errCode, blankless.BLANKLESS_ERR_UNKNOWN);
});

test('blankless session survives null/malformed providers and generation overflow', () => {
  const controller = new blankless.BlanklessSessionController();
  const input = {
    enabledByFeatureFlag: true, isIncognito: false, proxyGateReady: true,
    profileId: 'p1', sessionEpoch: 1, targetUrl: 'https://chatgpt.com/',
    isDark: false, visualRevision: 'v1'
  };
  const nullPrepare = controller.prepareBeforeLoad(input, () => null);
  assert.equal(nullPrepare.prepared, true);
  assert.equal(nullPrepare.info.errCode, blankless.BLANKLESS_ERR_UNKNOWN);
  assert.equal(nullPrepare.activateOnCommit, false);
  let calls = 0;
  const commit = controller.commitAfterLoad(nullPrepare.generation, () => {
    calls++;
    return 0;
  });
  assert.equal(calls, 0, 'failed get must skip the paired setter');
  assert.equal(commit.activated, false);

  const fuzz = controller.prepareBeforeLoad(input,
    () => ({ errCode: 0, similarity: NaN, loadingTime: Infinity }));
  assert.equal(fuzz.activateOnCommit, false);
  assert.equal(fuzz.info.similarity, 0);
  assert.equal(fuzz.info.loadingTime, 0);
  const fuzzCommit = controller.commitAfterLoad(fuzz.generation, (key, isStart) => {
    calls++;
    assert.equal(isStart, false);
    return 0;
  });
  assert.equal(calls, 1);
  assert.equal(fuzzCommit.committed, true);

  const throwing = controller.prepareBeforeLoad(input, () => { throw new Error('boom'); });
  assert.equal(throwing.prepared, true);
  assert.equal(throwing.info.errCode, blankless.BLANKLESS_ERR_UNKNOWN);

  controller.generation = Number.MAX_SAFE_INTEGER;
  assert.equal(controller.invalidateOnTransition('test', () => {}).generation, 1);
  controller.generation = NaN;
  assert.equal(controller.prepareBeforeLoad(input, () => blankless.emptyBlanklessInfo()).generation, 1);
  assert.equal(controller.commitAfterLoad(NaN, () => 0).committed, false);
});

test('blankless SDK wrappers reject null controllers, malformed returns and bad keys', () => {
  assert.equal(blankless.resolveBlanklessCacheCapacity(NaN), -1);
  assert.equal(blankless.resolveBlanklessCacheCapacity(Infinity), -1);
  assert.equal(blankless.resolveBlanklessCacheCapacity(-0.1), 0);
  assert.equal(Object.is(blankless.resolveBlanklessCacheCapacity(-0.1), -0), false);
  assert.equal(blankless.resolveBlanklessCacheCapacity(1e308), 100);

  kitState.capacityResult = 24;
  assert.equal(blankless.configureBlanklessCacheCapacitySafe(24), 24);
  kitState.capacityResult = 1.5;
  assert.equal(blankless.configureBlanklessCacheCapacitySafe(24), -1);
  kitState.capacityResult = -1;
  assert.equal(blankless.configureBlanklessCacheCapacitySafe(24), -1);
  kitState.capacityResult = 101;
  assert.equal(blankless.configureBlanklessCacheCapacitySafe(24), -1);
  kitState.capacityThrows = true;
  assert.equal(blankless.configureBlanklessCacheCapacitySafe(24), -1);
  kitState.capacityThrows = false;

  assert.equal(blankless.queryBlanklessInfoSafe(null, 'k').errCode, blankless.BLANKLESS_ERR_UNKNOWN);
  assert.equal(blankless.queryBlanklessInfoSafe({}, null).errCode, blankless.BLANKLESS_ERR_UNKNOWN);
  assert.equal(blankless.queryBlanklessInfoSafe({}, '').errCode, blankless.BLANKLESS_ERR_UNKNOWN);
  const malformedController = {
    getBlanklessInfoWithKey: () => ({ errCode: NaN, similarity: Infinity, loadingTime: -3 }),
    setBlanklessLoadingWithKey: () => NaN
  };
  assert.equal(blankless.queryBlanklessInfoSafe(malformedController, 'k').errCode,
    blankless.BLANKLESS_ERR_UNKNOWN);
  assert.equal(blankless.enableBlanklessLoadingSafe(malformedController, 'k'), blankless.BLANKLESS_ERR_UNKNOWN);
  assert.equal(blankless.enableBlanklessLoadingSafe(null, 'k'),
    blankless.BLANKLESS_ERR_CONTROLLER_NOT_INITED);
  assert.equal(blankless.enableBlanklessLoadingSafe(undefined, 'k'),
    blankless.BLANKLESS_ERR_CONTROLLER_NOT_INITED);
  assert.equal(blankless.enableBlanklessLoadingSafe({}, null),
    blankless.BLANKLESS_ERR_INVALID_PARAM);
  const goodController = { setBlanklessLoadingWithKey: () => 0 };
  assert.equal(blankless.enableBlanklessLoadingSafe(goodController, 'k'), 0);
  const throwingController = { setBlanklessLoadingWithKey: () => { throw new Error('x'); } };
  assert.equal(blankless.enableBlanklessLoadingSafe(throwingController, 'k'),
    blankless.BLANKLESS_ERR_UNKNOWN);
  kitState.clearThrows = true;
  assert.equal(blankless.clearAllBlanklessCacheSafe(), false);
  kitState.clearThrows = false;
  assert.equal(blankless.clearAllBlanklessCacheSafe(), true);
});

// ---------------------------------------------------------------------------
// HandoffNavigation runtime hardening
// ---------------------------------------------------------------------------

test('handoff URL validation rejects malformed inputs and canonicalizes valid URLs', () => {
  const nav = new handoff.HandoffNavigation();
  const u = 'https://example.invalid/a';
  for (const bad of [null, undefined, 42, '', 'javascript:alert(1)', 'https://',
    'https:///a', 'https://u@example.invalid/a', 'https://example.invalid\\a',
    'https://example invalid/a', 'https://example.invalid/a b',
    'https://example..invalid/a', 'https://-bad.example.invalid/a',
    'https://example.invalid:abc/a', 'https://example.invalid:70000/a']) {
    nav.request(bad, 1);
    assert.equal(nav.requestedUrl(), '', 'bad URL accepted: ' + String(bad));
  }
  nav.request(u, 1);
  assert.equal(nav.requestedUrl(), u);
  assert.equal(nav.matches('https://EXAMPLE.INVALID/a#frag'), true);
  const queryNav = new handoff.HandoffNavigation();
  queryNav.request('https://example.invalid?x=1', 1);
  assert.equal(queryNav.matches('https://example.invalid/?x=1'), true);
  assert.equal(nav.matches('https://example.invalid/a'), true);
  assert.equal(nav.matches(null), false);
});

test('handoff epoch and request-object validation fails closed', () => {
  const nav = new handoff.HandoffNavigation();
  const u = 'https://example.invalid/a';
  for (const epoch of [NaN, Infinity, -1, 1.5, Number.MAX_SAFE_INTEGER + 2]) {
    nav.request(u, epoch);
    assert.equal(nav.requestedUrl(), '', 'invalid epoch accepted: ' + String(epoch));
  }
  nav.request(u, 0);
  assert.equal(nav.matches(u), true, 'epoch 0 is valid');
  nav.clear();

  nav.request(u, 1, null);
  assert.equal(nav.requestedUrl(), '', 'null request must fail closed');
  nav.request(u, 1, 7);
  assert.equal(nav.requestedUrl(), '', 'primitive request must fail closed');
  const malformed = { getRequestMethod: () => null };
  nav.request(u, 1, malformed);
  assert.equal(nav.canReplay(), false, 'non-string method degrades to non-GET');
  nav.clear();
  const good = { getRequestMethod: () => 'GET' };
  nav.request(u, 1, good);
  nav.begin(u, 1);
  assert.equal(nav.acceptsError(u, 1, good), true);
  assert.equal(nav.acceptsError(u, 1, null), false);
  assert.equal(nav.acceptsError(u, 1, 7), false);
  assert.equal(nav.acceptsError(u, NaN, good), false);
  assert.equal(nav.acceptsError(null, 1, good), false);
});

test('rapid consecutive handoffs stay clean and stale requests never leak', () => {
  const nav = new handoff.HandoffNavigation();
  const a = 'https://example.invalid/a';
  const b = 'https://example.invalid/b';
  const oldRequest = { getRequestMethod: () => 'GET' };
  const newRequest = { getRequestMethod: () => 'GET' };

  nav.request(a, 1, oldRequest);
  nav.begin(a, 1);
  nav.present(a);
  assert.equal(nav.hasContent, true);
  nav.clear();
  assert.equal(nav.hasContent, false);
  assert.equal(nav.requestedUrl(), '');
  const revAfterClear = nav.revision();

  nav.request(b, 2, newRequest);
  assert.ok(nav.revision() > revAfterClear);
  nav.begin(b, 2);
  assert.equal(nav.acceptsError(b, 2, oldRequest), false);
  assert.equal(nav.acceptsError(b, 2, newRequest), true);
  nav.present(b);
  assert.equal(nav.hasContent, true);
  nav.clear();
  nav.clear();
  assert.equal(nav.hasContent, false);
  assert.equal(nav.requestedUrl(), '');

  // Revision overflow wraps to a safe positive value and old request refs
  // still mismatch the new revision.
  nav.request(a, 3, oldRequest);
  nav.serial = Number.MAX_SAFE_INTEGER;
  nav.clear();
  assert.equal(nav.revision(), 1);
  assert.ok(Number.isSafeInteger(nav.revision()));
  assert.equal(nav.acceptsError(a, 3, oldRequest), false);

  // Unreachable/legacy document URL and non-http(s) present remain inert.
  nav.request('resource://rawfile/web_error.html', 4);
  assert.equal(nav.requestedUrl(), '');
  nav.present(null);
  assert.equal(nav.hasContent, false);
});

test('handoff pure policies are strict-boolean and NaN/overflow safe', () => {
  assert.equal(handoff.shouldPreserveDocumentAcrossHandoff(true, true), true);
  assert.equal(handoff.shouldPreserveDocumentAcrossHandoff('yes', true), false);
  assert.equal(handoff.shouldPreserveDocumentAcrossHandoff(true, 1), false);
  assert.equal(handoff.shouldReloadOnGateOpen(true, false, false), true);
  assert.equal(handoff.shouldReloadOnGateOpen('yes', false, false), false);
  assert.equal(handoff.shouldReloadOnGateOpen(true, 'no', false), true);
  assert.equal(handoff.shouldPublishWebNetworkOffline(true, false), true);
  assert.equal(handoff.shouldPublishWebNetworkOffline(true, 'no'), true);
  assert.equal(handoff.shouldPublishWebNetworkOffline('yes', false), false);

  const base = [false, 0, false, true, true, false, false];
  assert.equal(handoff.shouldShowStartupLoading(...base), false);
  assert.equal(handoff.shouldShowStartupLoading(false, 1, false, true, true, false, false), false);
  assert.equal(handoff.shouldShowStartupLoading(false, NaN, false, true, true, false, false), false);
  assert.equal(handoff.shouldShowStartupLoading(false, -3, false, true, true, false, false), false);
  assert.equal(handoff.shouldShowStartupLoading(false, Infinity, false, true, true, false, false), false);
  assert.equal(handoff.shouldShowStartupLoading(false, '1', false, true, true, false, false), false);
  assert.equal(handoff.shouldShowStartupLoading(false, 0, true, false, true, false, false), false);
  assert.equal(handoff.shouldShowStartupLoading(false, 0, false, false, true, false, false), false);
  assert.equal(handoff.shouldShowStartupLoading(false, 0, false, true, false, false, false), true);
  assert.equal(handoff.shouldShowStartupLoading(false, 0, false, true, true, false, 'yes'), false);
  assert.equal(handoff.shouldShowStartupLoading('yes', 0, false, false, true, false, false), false);
});

// ---------------------------------------------------------------------------
// StartupTimingPolicy runtime hardening
// ---------------------------------------------------------------------------

test('startup timeline rejects invalid phases/timestamps and overflowing arithmetic', () => {
  const tracker = new timing.StartupTimelineTracker(1000);
  assert.equal(tracker.mark(NaN, 1100), false);
  assert.equal(tracker.mark(99, 1100), false);
  assert.equal(tracker.mark(timing.StartupPhase.ATTACH, NaN), false);
  assert.equal(tracker.mark(timing.StartupPhase.ATTACH, Infinity), false);
  assert.equal(tracker.mark(timing.StartupPhase.ATTACH, -5), false);
  assert.equal(tracker.mark(timing.StartupPhase.ATTACH, Number.MAX_SAFE_INTEGER + 2), false);
  assert.equal(tracker.mark(timing.StartupPhase.PAGE_BEGIN, 2000), true);
  assert.equal(tracker.markFcpRelative(NaN), false);
  assert.equal(tracker.markFcpRelative(-1), false);
  assert.equal(tracker.markFcpRelative(Number.MAX_SAFE_INTEGER), false);
  assert.equal(tracker.hasPhase(timing.StartupPhase.FCP), false);
  assert.equal(tracker.markFcpRelative(250), true);
  const summary = tracker.snapshot();
  assert.equal(summary.pageBeginToFcpMs, 250);
  assert.equal(summary.launchToInteractiveMs, timing.STARTUP_UNAVAILABLE_MS);
  assert.match(tracker.formatLog(), /^startup /);

  // Backwards deltas fail closed.
  const backwards = new timing.StartupTimelineTracker(5000);
  backwards.mark(timing.StartupPhase.STAGE, 1000);
  assert.equal(backwards.snapshot().launchToStageMs, timing.STARTUP_UNAVAILABLE_MS);
  const invalidTracker = new timing.StartupTimelineTracker(NaN);
  assert.equal(invalidTracker.snapshot().launchToStageMs, timing.STARTUP_UNAVAILABLE_MS);
});

test('startup mount and visible-frame milestones are anchored at real Web callbacks', () => {
  const index = read('pages/Index.ets');
  const coordinator = read('app/AppCoordinator.ets');
  assert.doesNotMatch(coordinator, /getBundleInfoForSelfSync\(/,
    'startup bundle metadata lookup stays asynchronous');
  assert.match(coordinator, /private async readInstalledVersionNameAsync\(\): Promise<string>/);
  assert.match(coordinator, /await bundleManager\.getBundleInfoForSelf\(/);
  assert.match(coordinator, /installedVersionReady\s*\]/,
    'installed version lookup overlaps the other cold-start branches');
  const attached = methodBody(index, '.onControllerAttached(() => {', '.onTitleReceive((event) => {');
  const fcp = methodBody(index, '.onFirstContentfulPaint((event) => {', '.onFirstMeaningfulPaint((event) => {');
  assert.match(attached, /markStartupPhase\(StartupPhase\.WEB_MOUNT\)/);
  assert.match(attached, /markStartupPhase\(StartupPhase\.ATTACH\)/);
  assert.doesNotMatch(coordinator, /remountWebHost\(\);\s*this\.startupTimeline\.mark\(StartupPhase\.WEB_MOUNT/);
  assert.match(fcp, /markStartupPhase\(StartupPhase\.OVERLAY_RETIRED\)/);
  assert.match(fcp, /markStartupPhase\(StartupPhase\.INTERACTIVE\)/);
  assert.match(index, /if \(!timeline\.hasPhase\(phase\)\)/);
});

test('cookie marker parse/serialize/evaluate guard malformed, unsafe and null inputs', () => {
  assert.equal(timing.parseCookieJarMarker(null), null);
  assert.equal(timing.parseCookieJarMarker(undefined), null);
  assert.equal(timing.parseCookieJarMarker(42), null);
  assert.equal(timing.parseCookieJarMarker(''), null);
  assert.equal(timing.parseCookieJarMarker('{"ownerProfileId":"p","clean":true,"jarEpoch":1e20,"updatedAtMs":0}'), null);
  assert.equal(timing.parseCookieJarMarker('{"ownerProfileId":"p","clean":true,"jarEpoch":1.5,"updatedAtMs":0}'), null);
  assert.equal(timing.parseCookieJarMarker('{"ownerProfileId":"p","clean":true,"jarEpoch":1,"updatedAtMs":-1}'), null);
  const parsed = timing.parseCookieJarMarker(
    '{"ownerProfileId":"p","clean":true,"jarEpoch":2,"updatedAtMs":10}');
  assert.equal(parsed.ownerProfileId, 'p');
  assert.equal(parsed.clean, true);
  assert.equal(parsed.jarEpoch, 2);

  const emptySerialized = JSON.parse(timing.serializeCookieJarMarker(null));
  assert.equal(emptySerialized.ownerProfileId, '');
  assert.equal(emptySerialized.clean, false);
  const badNumbers = JSON.parse(timing.serializeCookieJarMarker({
    ownerProfileId: null, clean: true, jarEpoch: 1e20, updatedAtMs: Infinity
  }));
  assert.equal(badNumbers.ownerProfileId, '');
  assert.equal(badNumbers.jarEpoch, 0);
  assert.equal(badNumbers.updatedAtMs, 0);
  const rounded = JSON.parse(timing.serializeCookieJarMarker({
    ownerProfileId: 'p', clean: true, jarEpoch: 2.4, updatedAtMs: 9.6
  }));
  assert.equal(rounded.jarEpoch, 2);
  assert.equal(rounded.updatedAtMs, 10);

  assert.equal(timing.evaluateColdCookieRestorePolicy(null, 'p', false, 2).shouldSkipRestore, false);
  assert.equal(timing.evaluateColdCookieRestorePolicy(undefined, 'p', false, 2).shouldSkipRestore, false);
  assert.equal(timing.evaluateColdCookieRestorePolicy(parsed, null, false, 2).shouldSkipRestore, false);
  assert.equal(timing.evaluateColdCookieRestorePolicy(parsed, 'p', true, 2).reason,
    timing.COOKIE_RESTORE_REASON_INCOGNITO);
  assert.equal(timing.evaluateColdCookieRestorePolicy(parsed, 'p', false, Number.MAX_SAFE_INTEGER + 2).reason,
    timing.COOKIE_RESTORE_REASON_INVALID_INPUT);
  assert.equal(timing.evaluateColdCookieRestorePolicy(parsed, 'p', false, 2).shouldSkipRestore, true);

  assert.equal(timing.evaluateColdCookieRestoreWithLiveJar(parsed, 'p', false, 2, NaN, false)
    .shouldSkipRestore, true);
  assert.equal(timing.evaluateColdCookieRestoreWithLiveJar(parsed, 'p', false, 2, -5, false)
    .shouldSkipRestore, true);
  assert.equal(timing.evaluateColdCookieRestoreWithLiveJar(parsed, 'p', false, 2, 3, false).reason,
    timing.COOKIE_RESTORE_REASON_JAR_EMPTY_MISMATCH);
  assert.equal(timing.evaluateColdCookieRestoreWithLiveJar(parsed, 'p', false, 2, 3, true)
    .shouldSkipRestore, true);
});

test('web host bridge rejects malformed hosts and delegates capacity policy to the web layer', () => {
  assert.equal(bridge.resolveBlanklessCacheCapacity, undefined);
  assert.equal(bridge.configureBlanklessCacheCapacitySafe, undefined);
  assert.equal(bridge.BLANKLESS_CACHE_CAPACITY_MB, undefined);

  for (const good of ['https://chatgpt.com/', 'https://chatgpt.com/c/1',
    'https://auth.openai.com/x', 'HTTPS://SUB.CHATGPT.COM:443/a']) {
    assert.equal(bridge.isChatGptOrigin(good), true, 'must accept ' + good);
  }
  for (const bad of [null, undefined, 42, '', 'http://chatgpt.com/',
    'https://.chatgpt.com/', 'https://a..chatgpt.com/', 'https://-x.chatgpt.com/',
    'https://user@chatgpt.com/', 'https://chatgpt.com.evil/', 'https://chatgpt.com:0/',
    'https://chatgpt.com:70000/', 'https://chatgpt.com:abc/', 'https://chatgpt.com\\x/',
    'https://chat gpt.com/', 'https://chatgpt.com /']) {
    assert.equal(bridge.isChatGptOrigin(bad), false, 'must reject ' + String(bad));
  }
});

test('script byte measurement handles malformed entries and UTF-8 boundaries', () => {
  assert.equal(timing.utf8ByteLength(null), 0);
  assert.equal(timing.utf8ByteLength(undefined), 0);
  assert.equal(timing.utf8ByteLength('abc'), 3);
  assert.equal(timing.utf8ByteLength('é'), 2);
  assert.equal(timing.utf8ByteLength('中'), 3);
  assert.equal(timing.utf8ByteLength('😀'), 4);
  assert.equal(timing.utf8ByteLength('\uD800'), 3);

  const empty = timing.measureScriptBundleBytes(null);
  assert.deepEqual(empty, { entries: [], totalBytes: 0 });
  const report = timing.measureScriptBundleBytes([
    { label: 'A', script: 'abc' },
    null,
    { label: 'B', script: null },
    { label: '中', script: '中😀' }
  ]);
  assert.equal(report.entries.length, 3);
  assert.equal(report.entries[0].label, 'A');
  assert.equal(report.entries[0].utf8Bytes, 3);
  assert.equal(report.entries[1].label, 'B');
  assert.equal(report.entries[1].utf8Bytes, 0);
  assert.equal(report.entries[2].utf8Bytes, 7);
  assert.equal(report.totalBytes, 10);
});

console.log('Cycle 14 startup/account hygiene: ' + passed + ' tests passed.');
