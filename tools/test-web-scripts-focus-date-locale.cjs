// Regression coverage for the injected focus gate (P1-4) and the fingerprint
// Date/Intl fixes (P1-2 local-time setters, P1-3 toLocale* options). The
// generated page JavaScript runs in node:vm realms; the virtualized Date is
// compared with native V8 running in the persona zone (child process TZ=...).
'use strict';
// The host zone must differ from every persona zone so host/persona mixing is
// observable. Set before any Date work; V8 re-reads TZ when it changes.
process.env.TZ = 'Asia/Shanghai';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const { execFileSync } = require('node:child_process');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.resolve(__dirname, '../entry/src/main/ets');
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
const { CHAT_INPUT_FOCUS_JS } = require(path.join(root, 'component/WebInteractionScripts.ets'));
const { buildFingerprintDocumentStartScript } =
  require(path.join(root, 'fingerprint/FingerprintScriptBuilder.ets'));

assert.equal(new Date(0).getTimezoneOffset(), -480, 'host zone is Asia/Shanghai for the whole run');

const fingerprint = {
  fingerprintHash: 'focus-date-locale-test',
  userAgent: 'Mozilla/5.0 (Linux; Android 15) Chrome/130 Mobile',
  brands: [], isMobile: true, deviceModel: 'Pixel', platform: 'Android', platformVersion: '15',
  chromeFullVersion: '130.0.6723.58', maxTouchPoints: 5, hardwareConcurrency: 8,
  deviceMemory: 8, screenWidth: 400, screenHeight: 800, devicePixelRatio: 2,
  timezone: 'America/New_York', timezoneOffsetMinutes: 300, locale: 'en-US', languages: ['en-US', 'en'],
  seed: 12345, canvasNoiseEnabled: false, webglNoiseEnabled: false, audioNoiseEnabled: false,
  clientRectsNoiseEnabled: false, webrtcProtectionEnabled: false, hideWebViewArtifacts: false,
  webglVendor: 'Google Inc.', webglRenderer: 'ANGLE'
};

// ---------------------------------------------------------------------------
// P1-4 focus gate
// ---------------------------------------------------------------------------
function focusHarness(hostname) {
  let now = 50000;
  const listeners = {};
  const log = { blurs: 0 };
  class El {
    constructor(tags, parent = null, tagName = 'DIV', type = '') {
      this.tags = tags; this.parentElement = parent; this.tagName = tagName; this.type = type;
    }
    closest(selector) {
      const wanted = selector.split(',');
      for (let node = this; node; node = node.parentElement) {
        if (node.tags.some(tag => wanted.includes(tag))) return node;
      }
      return null;
    }
    contains(other) {
      for (let node = other; node; node = node.parentElement) if (node === this) return true;
      return false;
    }
    blur() {
      log.blurs++;
      if (document.activeElement === this) document.activeElement = null;
    }
  }
  const html = new El(['html']);
  const body = new El(['body'], html);
  const form = new El(['form'], body);
  const fieldA = new El(['input'], form, 'INPUT', 'text');
  const fieldB = new El(['input'], form, 'INPUT', 'text');
  const outside = new El(['input'], body, 'INPUT', 'text');
  const document = {
    body, documentElement: html, activeElement: null,
    addEventListener(name, listener) { (listeners[name] ||= []).push(listener); }
  };
  const HTMLElement = function() {};
  HTMLElement.prototype.focus = function() { document.activeElement = this; };
  const performance = { now: () => now };
  const window = { location: { hostname }, performance };
  vm.runInNewContext(CHAT_INPUT_FOCUS_JS, { window, document, HTMLElement, performance });
  return {
    fieldA, fieldB, outside, document, log,
    dispatch(name, target, properties = {}) {
      const event = { isTrusted: true, target, ...properties };
      for (const listener of listeners[name] || []) listener(event);
    },
    focus(field) { return HTMLElement.prototype.focus.call(field); },
    advance(ms) { now += ms; }
  };
}

const personaScript = buildFingerprintDocumentStartScript(fingerprint);
const personaContext = { window: null };
personaContext.window = personaContext;
vm.createContext(personaContext);
vm.runInContext(personaScript, personaContext);

function compareWithPersonaNative(expression) {
  const actual = JSON.parse(vm.runInContext(`JSON.stringify(${expression})`, personaContext));
  const expected = JSON.parse(execFileSync(process.execPath, [
    '-e', `process.stdout.write(JSON.stringify(${expression}))`
  ], {
    encoding: 'utf8',
    env: { ...process.env, TZ: fingerprint.timezone }
  }));
  assert.deepEqual(actual, expected);
}

test('login domains keep native focus while ordinary web pages stay gated', () => {
  for (const hostname of ['auth.openai.com', 'auth0.openai.com']) {
    const harness = focusHarness(hostname);
    harness.focus(harness.fieldA);
    assert.equal(harness.document.activeElement, harness.fieldA);
    harness.dispatch('pointerdown', harness.outside);
    assert.equal(harness.log.blurs, 0);
  }

  const harness = focusHarness('chatgpt.com');
  harness.focus(harness.fieldA);
  assert.equal(harness.document.activeElement, null);
  harness.dispatch('pointerdown', harness.fieldA);
  harness.focus(harness.fieldA);
  assert.equal(harness.document.activeElement, harness.fieldA);
});

test('trusted typing grants same-group focus and pointerdown clears it', () => {
  const harness = focusHarness('chatgpt.com');
  harness.dispatch('input', harness.fieldA);
  harness.focus(harness.fieldB);
  assert.equal(harness.document.activeElement, harness.fieldB);

  harness.document.activeElement = null;
  harness.dispatch('pointerdown', harness.outside);
  harness.focus(harness.fieldA);
  assert.equal(harness.document.activeElement, null);
});

test('typing does not grant focus to an unrelated field or from an untrusted event', () => {
  const harness = focusHarness('chatgpt.com');
  harness.dispatch('input', harness.fieldA, { isTrusted: false });
  harness.focus(harness.fieldB);
  assert.equal(harness.document.activeElement, null);

  harness.dispatch('input', harness.fieldA);
  harness.focus(harness.outside);
  assert.equal(harness.document.activeElement, null);
});

test('persona local Date setters match native behavior across DST and year handling', () => {
  const operations = [
    [Date.UTC(2024, 2, 10, 6, 30), 'setHours', [2, 30, 0, 0]],
    [Date.UTC(2024, 10, 3, 5, 30), 'setHours', [1, 15, 0, 0]],
    [Date.UTC(2024, 0, 15, 17, 20, 30, 400), 'setMilliseconds', [123]],
    [Date.UTC(2024, 0, 15, 17, 20, 30, 400), 'setSeconds', [45, 678]],
    [Date.UTC(2024, 0, 15, 17, 20, 30, 400), 'setMinutes', [5, 12, 345]],
    [Date.UTC(2024, 0, 15, 17, 20, 30, 400), 'setDate', [31]],
    [Date.UTC(2024, 0, 15, 17, 20, 30, 400), 'setMonth', [2, 29]],
    [Date.UTC(2024, 0, 15, 17, 20, 30, 400), 'setFullYear', [2020, 1, 29]],
    [Date.UTC(2024, 0, 15, 17, 20, 30, 400), 'setYear', [99]]
  ];
  const expression = [
    '(function(){return ', JSON.stringify(operations),
    '.map(function(item){var date=new Date(item[0]);var result=date[item[1]].apply(date,item[2]);',
    'return [result,date.getTime(),date.getFullYear(),date.getMonth(),date.getDate(),',
    'date.getHours(),date.getTimezoneOffset()];});})()'
  ].join('');
  compareWithPersonaNative(expression);
});

test('toLocale* honors requested component options without mutating them', () => {
  const expression = [
    '(function(){var date=new Date(', Date.UTC(2024, 2, 10, 7, 30), ');',
    'var timeOptions={hour:"2-digit",minute:"2-digit"};',
    'var dateOptions={weekday:"long"};',
    'var styleOptions={dateStyle:"short"};',
    'return [date.toLocaleTimeString("en-US",timeOptions),',
    'date.toLocaleDateString("en-US",dateOptions),',
    'date.toLocaleString("en-US",styleOptions),',
    'Object.keys(timeOptions).sort(),Object.keys(dateOptions).sort(),',
    'Object.keys(styleOptions).sort()];})()'
  ].join('');
  compareWithPersonaNative(expression);
});

test('child iframe propagation includes the local Date setters', () => {
  assert.match(personaScript, /dateNames=\[[^\]]*"setHours"[^\]]*"setDate"[^\]]*"setFullYear"/);
});
