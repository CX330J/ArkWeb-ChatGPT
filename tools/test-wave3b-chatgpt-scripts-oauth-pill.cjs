'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.join(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file + '.ets'), 'utf8');
const oauth = read('component/OAuthSheet');
function method(source, name) {
  const start = source.search(new RegExp('^  (?:private )?' + name + '\\(', 'm'));
  assert.ok(start >= 0, name);
  return source.slice(start, source.indexOf('\n  }', start) + 4);
}
const names = ['onSnapshot', 'canLoad', 'stopPage', 'loadTarget', 'blockedResponse', 'reloadPage',
  'aboutToAppear', 'aboutToDisappear', 'onTargetUrlChanged'];
const code = ts.transpileModule('class Sheet {' + names.map(name => method(oauth, name)).join('\n') +
  '} return new Sheet();', {compilerOptions: {target: ts.ScriptTarget.ES2021}}).outputText;
let snapshot = { webMountKey: 'account-1', proxyGateReady: false,
  activeProfile: { isIncognito: true, fingerprint: { userAgent: 'test', acceptLanguage: 'en-US' } } };
let gate = false, protectedGate = true, absent = false, listener, unsubscribed = false;
const coordinator = { getSnapshot: () => snapshot, subscribe(fn) {
  listener = fn; fn(snapshot); return () => { unsubscribed = true; };
} };
const app = { peekShared: () => absent ? null : coordinator };
const nativeGate = { isProtected: () => protectedGate, isOpen: () => gate };
function strictHost(url) {
  const module = { exports: {} };
  Function('exports', ts.transpileModule(read('app/WebSecurityPolicy'), {
    compilerOptions: {target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS}
  }).outputText)(module.exports);
  return module.exports.strictHttpsHost(url);
}
class Response {
  setResponseCode(x) { this.code = x; } setReasonMessage() {} setResponseMimeType() {}
  setResponseEncoding() {} setResponseData(x) { this.body = x; }
  setResponseHeader(x) { this.headers = x; } setResponseIsReady(x) { this.ready = x; }
}
let loads = [], stopped = 0, closed = 0, refreshed = 0, scriptsBuilt = 0;
const sheet = Function('AppCoordinator', 'WebEgressGate', 'appLogger', 'strictHttpsHost',
  'buildFingerprintDocumentStartScript', 'WebResourceResponse', code)(app, nativeGate, { warn() {} }, strictHost,
  () => { scriptsBuilt++; return 'identity-only'; }, Response);
Object.assign(sheet, { disposed: false, attached: false, profileKey: '', pendingUrl: '',
  targetUrl: 'https://auth.openai.com/login', controller: {
    stop() { stopped++; }, loadUrl(...args) { loads.push(args); }, refresh() { refreshed++; }
  }, onRequestClose() { closed++; }, onSheetClosed() { closed++; } });
sheet.aboutToAppear();
assert.equal(sheet.incognito, true);
assert.equal(sheet.gateReady, false);
assert.equal(sheet.host, 'auth.openai.com');
sheet.attached = true;
sheet.loadTarget('https://accounts.example/login'); assert.equal(loads.length, 0);
sheet.reloadPage(); assert.equal(refreshed, 0);
gate = true; snapshot.proxyGateReady = true; listener(snapshot);
assert.equal(loads.length, 1, 'pending popup URL replays when the proxy gate opens');
assert.equal(sheet.pendingUrl, '');
sheet.reloadPage(); assert.equal(refreshed, 1);
assert.deepEqual(loads[0][1], [{headerKey: 'Accept-Language', headerValue: 'en-US'}]);
assert.equal(scriptsBuilt, 1, 'progress snapshots do not regenerate scripts');
for (const target of ['javascript:alert(1)', 'http://evil.test', 'https://evil.com\\.openai.com', 'https://user@openai.com']) {
  sheet.loadTarget(target);
}
assert.equal(loads.length, 1);
protectedGate = false; assert.equal(sheet.canLoad(), false); protectedGate = true;
gate = false; assert.equal(sheet.canLoad(), false); gate = true;
absent = true; assert.equal(sheet.canLoad(), false); absent = false;
const resourceStart = oauth.indexOf('.onInterceptRequest(') + '.onInterceptRequest('.length;
const resourceEnd = oauth.indexOf('\n        })', resourceStart) + '\n        }'.length;
const resource = Function('return function(){return ' + oauth.slice(resourceStart, resourceEnd) + ';};')().call(sheet);
assert.equal(resource({}), null);
gate = false; const blocked = resource({}); assert.equal(blocked.code, 403); assert.equal(blocked.ready, true);
assert.equal(blocked.body, '');
listener(snapshot); assert.ok(stopped > 0); gate = true;
snapshot = {...snapshot, webMountKey: 'account-2'};
listener(snapshot); assert.equal(closed, 1); assert.equal(sheet.canLoad(), false);
sheet.aboutToDisappear(); assert.equal(unsubscribed, true); assert.equal(sheet.attached, false);
assert.match(oauth, /incognitoMode: this\.incognito/);
assert.match(oauth, /cacheMode\(this\.incognito \? CacheMode\.None : CacheMode\.Default\)/,
  'incognito OAuth sessions must disable the Web cache');
assert.match(oauth, /mixedMode\(MixedMode\.None\)/);
assert.match(oauth, /setUserAgentMetadata\(/);
assert.match(oauth, /runJavaScriptOnDocumentStart\(this\.startScripts\)/);
assert.match(oauth, /setWebController\(null\)/);
assert.match(oauth, /\.onLoadIntercept\(/);
assert.doesNotMatch(oauth, /console\./);
assert.doesNotMatch(oauth, /#171717|#FFFFFF|MixedMode\.Compatible/);
assert.equal((oauth.match(/backgroundColor\(this\.palette\(\)\.canvasBg\)/g) || []).length, 2);
console.log('PASS OAuth fail-closed gate, isolated identity, popup policy, profile disposal and palette parity');

const pill = read('ui/shell/EdgeControlPill');
const subtitleJs = ts.transpileModule('class Pill {' + method(pill, 'currentModeSubtitle') +
  '} return new Pill();', {compilerOptions: {target: ts.ScriptTarget.ES2021}}).outputText;
const pillState = Function('pillModeSubtitle', subtitleJs)(() => 'mode fallback');
for (const text of ['', 'connecting', 'verifying exit']) {
  pillState.operationText = text;
  assert.equal(pillState.currentModeSubtitle(), text || 'mode fallback');
}
assert.match(pill, /Text\(this\.currentModeSubtitle\(\)\)/);
assert.equal((pill.match(/pillModeSubtitle\(this\.proxyMode\)/g) || []).length, 1,
  'render, sizing and accessibility share the operation-aware subtitle');
console.log('PASS pill operation feedback, fallback, visible text and accessibility parity');

const vm = require('node:vm');
function loadScript(file) {
  const exports = {};
  vm.runInNewContext(ts.transpileModule(read(file), {
    compilerOptions: {module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021}
  }).outputText, {exports});
  return exports;
}
const perf = loadScript('component/WebPerformanceScripts');
const interaction = loadScript('component/WebInteractionScripts');
for (const script of [...Object.values(perf), ...Object.values(interaction)].filter(x => typeof x === 'string')) {
  assert.doesNotMatch(script, /\bsetInterval\s*\(|\.offset(?:Height|Width)\b/);
}
assert.doesNotMatch(perf.MEASURED_RENDER_JS, /\.scrollHeight\b/);
assert.doesNotMatch(perf.HAS_INVALIDATION_GUARD_JS, /documentElement,\{childList:true,subtree:true\}/);
assert.match(perf.HAS_INVALIDATION_GUARD_JS, /document.head,\{childList:true,subtree:true\}/);
assert.doesNotMatch(perf.OFFSCREEN_MEDIA_JS, /attributes:true|characterData:true|getBoundingClientRect|getComputedStyle/);
assert.ok(perf.SCROLL_PERF_JS.includes(perf.OFFSCREEN_MEDIA_JS), 'media script is injected through existing export');
const events = {}, frames = new Map(), observers = [], watched = new Set();
let frameId = 0;
function media(options = {}) {
  return Object.assign({ nodeType: 1, tagName: 'VIDEO', isConnected: true, muted: true, autoplay: true, loop: true,
    controls: false, paused: false, ended: false, turns: false, decorative: true, pauses: 0, plays: 0,
    closest(selector) { return selector.startsWith('article,') ? this.turns ? this : null : this; },
    matches(selector) { return selector.startsWith('article,') ? this.turns : this.decorative; },
    pause() { this.pauses++; this.paused = true; },
    play() { this.plays++; this.paused = false; return Promise.resolve(); },
    getAnimations() { return this.animations || []; }
  }, options);
}
const looping = { playState: 'running', effect: {getTiming: () => ({iterations: Infinity})},
  pause() { this.playState = 'paused'; }, play() { this.playState = 'running'; } };
const finite = {...looping, effect: {getTiming: () => ({iterations: 1})}};
const video = media(), paused = media({paused: true}), controlled = media({controls: true});
const turn = media({turns: true}), animation = media({tagName: 'IMG', animations: [looping, finite]});
const overflow = Array.from({length: 160}, () => media());
const all = [video, paused, controlled, turn, animation, ...overflow];
const documentRoot = media({tagName: 'HTML', decorative: false});
const document = {documentElement: documentRoot, hidden: false,
  addEventListener(name, fn) { events[name] = fn; },
  createTreeWalker(root, type, filter) {
    let i = 0;
    return { root, nextNode() { while (i < all.length) { const node = all[i++];
      if (filter.acceptNode(node) === 1) return node; } return null; } };
  }
};
class IO {
  constructor(fn) { this.fn = fn; observers.push(this); }
  observe(el) { watched.add(el); } unobserve(el) { watched.delete(el); } disconnect() { watched.clear(); }
}
class MO {
  constructor(fn) { this.fn = fn; observers.push(this); }
  observe(root, options) { assert.equal(options.attributes, undefined); this.active = true; }
  disconnect() { this.active = false; }
}
const window = {IntersectionObserver: IO, MutationObserver: MO, performance: {now: () => 0},
  requestAnimationFrame(fn) { frames.set(++frameId, fn); return frameId; },
  cancelAnimationFrame(id) { frames.delete(id); }, addEventListener(name, fn) { events[name] = fn; }
};
const context = vm.createContext({window, document, IntersectionObserver: IO, MutationObserver: MO});
vm.runInContext(perf.OFFSCREEN_MEDIA_JS, context);
const drain = () => { let limit = 10; while (frames.size && --limit) {
  const pending = [...frames.values()]; frames.clear(); pending.forEach(fn => fn());
} assert.ok(limit > 0, 'no endless scan'); };
drain();
assert.equal(watched.size, 96, 'bounded intersection observers');
assert.ok(!watched.has(turn)); assert.ok(!watched.has(controlled));
const io = observers[0], mo = observers[1];
io.fn([video, paused, turn, controlled, animation].map(target => ({target, isIntersecting: false})));
assert.equal(video.pauses, 1); assert.equal(turn.pauses, 0); assert.equal(controlled.pauses, 0);
assert.equal(looping.playState, 'paused'); assert.equal(finite.playState, 'running');
io.fn([video, paused, animation].map(target => ({target, isIntersecting: true})));
assert.equal(video.plays, 1); assert.equal(paused.plays, 0); assert.equal(looping.playState, 'running');
io.fn([{target: video, isIntersecting: false}]);
events.pointerdown({target: video}); drain();
assert.ok(!watched.has(video)); const pauseCount = video.pauses;
io.fn([{target: video, isIntersecting: false}]); assert.equal(video.pauses, pauseCount);
mo.fn(Array.from({length: 2000}, () => ({target: turn, removedNodes: [media()], addedNodes: [media()]})));
assert.equal(frames.size, 0, 'streaming turn churn queues no scans');
vm.runInContext(perf.OFFSCREEN_MEDIA_JS, context); assert.equal(observers.length, 2, 'idempotent injection');
events.visibilitychange(); events.pagehide();
assert.equal(watched.size, 0); assert.equal(frames.size, 0); assert.equal(mo.active, false);
events.pageshow({persisted: true}); drain(); assert.equal(watched.size, 96);
events.pagehide();
console.log('PASS media observer bounds, offscreen pause/resume, manual playback, streaming isolation, animations and BFCache cleanup');
