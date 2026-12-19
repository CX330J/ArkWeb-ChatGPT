'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.join(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
const method = (source, name, nextName) => {
  const start = Math.max(source.indexOf(`  private ${name}(`),
    source.indexOf(`export function ${name}(`));
  assert.ok(start >= 0, `missing ${name}`);
  const end = source.indexOf(`  private ${nextName}(`, start);
  return source.slice(start, end < 0 ? source.indexOf('\n  }', start) + 4 : end);
};
const compile = (body, dependencies = {}) => Function(...Object.keys(dependencies),
  ts.transpileModule(body, { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText +
    '\nreturn Harness;')(...Object.values(dependencies));

const notifications = read('core/notifications/AppNotificationService.ets');
assert.match(notifications, /MAX_TRACKED_PROFILES: number = 32/);
assert.match(notifications, /MAX_TRACKED_IDS_PER_PROFILE: number = 64/);
assert.match(notifications, /MAX_SESSION_IDS: number = 256/);
const notifMethods = ['rememberSessionId', 'trackId'].map((name, index, list) =>
  method(notifications, name, list[index + 1] || 'errCode')).join('\n');
const NotificationHarness = compile(`const MAX_TRACKED_PROFILES = 32;
const MAX_TRACKED_IDS_PER_PROFILE = 64; const MAX_SESSION_IDS = 256;
class Harness { constructor() { this.trackedIds = new Map(); this.sessionIds = new Map(); }
${notifMethods} }`, { });
const notifier = new NotificationHarness();
for (let id = 1; id <= 65; id++) notifier.trackId('profile-0', id);
assert.equal(notifier.trackedIds.get('profile-0').length, 64);
assert.equal(notifier.trackedIds.get('profile-0')[0], 2);
for (let profile = 1; profile <= 32; profile++) notifier.trackId(`profile-${profile}`, profile);
assert.equal(notifier.trackedIds.size, 32);
assert.equal(notifier.trackedIds.has('profile-0'), false);
for (let id = 0; id < 257; id++) notifier.rememberSessionId(`session-${id}`, id);
assert.equal(notifier.sessionIds.size, 256);
assert.equal(notifier.sessionIds.has('session-0'), false);
assert.equal(notifier.sessionIds.has('session-256'), true);

const profiles = read('profiles/ProfileRepository.ets');
assert.match(profiles, /MAX_FALLBACK_FINGERPRINT_CACHE: number = 64/);
const fallback = method(profiles, 'cachedFallbackFingerprint', 'buildFallbackProfile');
const ProfileHarness = compile(`const MAX_FALLBACK_FINGERPRINT_CACHE = 64;
class Harness { constructor() { this.fallbackFingerprints = new Map(); }
${fallback} }`, { generateUniqueMobileFingerprint: () => ({ token: Math.random() }) });
const repository = new ProfileHarness();
for (let id = 0; id < 65; id++) repository.cachedFallbackFingerprint(`entry-${id}`);
assert.equal(repository.fallbackFingerprints.size, 64);
assert.equal(repository.fallbackFingerprints.has('entry-0'), false);
assert.equal(repository.fallbackFingerprints.has('entry-64'), true);

const regions = read('proxy/filter/RegionDict.ets');
const aliasMethod = method(regions, 'regionSearchAliases', 'hasStandaloneUpperToken');
const aliasCache = new Map();
const AliasHarness = compile(`class Harness { ${aliasMethod.replace('export function ', '')} }`, {
  REGION_OTHER: 'OTHER', REGION_CODE_SET: new Set(['US']),
  REGION_SEARCH_ALIAS_CACHE: aliasCache, regionLabelOf: code => code,
  ALL_COUNTRY_ALIASES: [], ALL_CITY_ALIASES: []
});
const aliases = new AliasHarness();
assert.equal(aliases.regionSearchAliases('ZZ'), '');
assert.equal(aliases.regionSearchAliases('zz'), '');
assert.equal(aliasCache.size, 0);
assert.match(aliasMethod, /!REGION_CODE_SET\.has\(upper\)/);

const coordinator = read('app/AppCoordinator.ets');
const flush = method(coordinator, 'flushPingBatch', 'findNodeByName');
assert.equal((flush.match(/applyDelaysToNodes\(/g) || []).length, 0);
assert.equal((flush.match(/this\.refreshProxyData\(\)/g) || []).length, 1);
assert.match(coordinator, /finished < names\.length && now - lastUpdate >= 200/);
assert.match(coordinator, /this\.refreshProxyData\(\);\s*this\.publish\(\);\s*if \(this\.pageVisible/);

const account = read('ui/accounts/AccountTabView.ets');
const confirm = method(account, 'showConfirm', 'confirmClearSession');
assert.match(confirm, /showAlertDialog\(params\)/);
assert.doesNotMatch(confirm, /setTimeout|250/);
const AccountHarness = compile(`class Harness { ${confirm} }`);
let shown = false;
const accountView = Object.assign(new AccountHarness(), {
  disposed: false, lifecycleEpoch: 1, palette: () => ({ danger: 'red' }),
  getUIContext: () => ({ showAlertDialog: () => { shown = true; } })
});
accountView.showConfirm('Title', 'Message', 'OK', () => {});
assert.equal(shown, true, 'confirmation is presented synchronously on tap');
assert.doesNotMatch(account, /}, 120\);|}, 250\);/);

const hub = read('ui/hub/ControlHubSheet.ets');
const selectTab = method(hub, 'selectTab', 'segmentCell');
assert.ok(selectTab.indexOf('this.markTabVisited(tab)') < selectTab.indexOf('animateAt120Hz('),
  'first-visit tab mount must not wait for the thumb animation');

console.log('PASS notification/profile FIFO caps, unknown region cache, ping flush cadence, and tap latency');
