'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const source = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/component/OAuthSheet.ets'), 'utf8');
const compilerOptions = { compilerOptions: { target: ts.ScriptTarget.ES2021 } };

function extractBlock(text, signature) {
  const start = text.indexOf(signature);
  assert.ok(start >= 0, 'source block exists: ' + signature);
  const open = text.indexOf('{', start);
  assert.ok(open > start, 'source block has a body: ' + signature);
  let depth = 0;
  for (let index = open; index < text.length; index++) {
    if (text[index] === '{') {
      depth++;
    } else if (text[index] === '}') {
      depth--;
      if (depth === 0) {
        return text.slice(start, index + 1);
      }
    }
  }
  throw new Error('unterminated source block: ' + signature);
}

function loadClass(classSource, globals) {
  const compiled = ts.transpileModule(classSource, compilerOptions).outputText;
  return new Function(...Object.keys(globals), compiled + '\nreturn OAuthSheetHarness;')(
    ...Object.values(globals));
}

const warnings = [];
const logger = { warn: (_tag, message) => warnings.push(message) };
const webview = {
  BackForwardCacheOptions: class BackForwardCacheOptions {
    size = -1;
    timeToLive = -1;
  }
};
const stopPage = extractBlock(source, 'private stopPage(): void');
const teardown = extractBlock(source, 'aboutToDisappear(): void');
const TeardownHarness = loadClass(
  `class OAuthSheetHarness {
    ${stopPage}
    ${teardown}
  }`,
  { appLogger: logger, webview }
);

function createSheet(attached, failures = {}) {
  const calls = [];
  const sheet = new TeardownHarness();
  sheet.attached = attached;
  sheet.disposed = false;
  sheet.unsubscribe = () => calls.push('unsubscribe');
  sheet.onSheetClosed = () => calls.push('closed');
  sheet.controller = {
    stop() {
      calls.push('stop');
      if (failures.stop) throw new Error('stop failed');
    },
    setBackForwardCacheOptions(options) {
      calls.push('cache:' + options.size + ':' + options.timeToLive);
      if (failures.cache) throw new Error('cache setup failed');
    },
    loadUrl(url) {
      calls.push('load:' + url);
      if (failures.blank) throw new Error('blank navigation failed');
    }
  };
  return { sheet, calls };
}

warnings.length = 0;
let state = createSheet(true);
state.sheet.aboutToDisappear();
assert.deepEqual(state.calls, [
  'unsubscribe', 'stop', 'cache:0:0', 'load:about:blank', 'closed'
], 'teardown stops the attached controller, disables BFCache, and clears its document');
assert.equal(state.sheet.disposed, true, 'teardown blocks late callbacks');
assert.equal(state.sheet.attached, false, 'teardown clears attached state');

for (const failures of [{ stop: true }, { cache: true }, { blank: true }]) {
  warnings.length = 0;
  state = createSheet(true, failures);
  assert.doesNotThrow(() => state.sheet.aboutToDisappear(), 'teardown absorbs controller errors');
  assert.ok(state.calls.includes('stop'), 'teardown attempts stop');
  assert.ok(state.calls.includes('cache:0:0'), 'teardown attempts to disable BFCache');
  assert.ok(state.calls.includes('load:about:blank'), 'teardown attempts blank navigation');
  assert.equal(state.calls.at(-1), 'closed', 'teardown closes the sheet after controller errors');
  assert.equal(warnings.length, Object.keys(failures).length, 'each failure is logged once');
}

warnings.length = 0;
state = createSheet(false);
state.sheet.aboutToDisappear();
assert.deepEqual(state.calls, ['unsubscribe', 'closed'],
  'teardown does not touch a detached controller');

const interceptBlock = extractBlock(source, '.onLoadIntercept((event) =>');
const interceptBody = interceptBlock.slice(interceptBlock.indexOf('{') + 1, interceptBlock.lastIndexOf('}'));
const InterceptHarness = loadClass(
  `class OAuthSheetHarness {
    disposed = false;
    pendingUrl = '';
    gateReady = true;
    loadable = true;
    canLoad() { return this.loadable; }
    handle(event) { ${interceptBody} }
  }`,
  { strictHttpsHost: url => url.startsWith('https://') ? 'example.com' : '' }
);

const intercept = new InterceptHarness();
intercept.disposed = true;
assert.equal(intercept.handle({ data: { getRequestUrl: () => 'about:blank' } }), false,
  'teardown allows only the blank navigation needed to clear the sheet');
assert.equal(intercept.handle({ data: { getRequestUrl: () => 'https://auth.example.com/' } }), true,
  'teardown still blocks all non-blank navigations');
assert.equal(intercept.handle({ data: { getRequestUrl: () => { throw new Error('released'); } } }), true,
  'intercept errors fail closed during teardown');

const windowNewBlock = extractBlock(source, '.onWindowNew((event) =>');
const windowNewBody = windowNewBlock.slice(windowNewBlock.indexOf('{') + 1, windowNewBlock.lastIndexOf('}'));
const PopupHarness = loadClass(
  `class OAuthSheetHarness {
    loadTarget(target) { this.loaded.push(target); }
    loaded = [];
    handle(event) { ${windowNewBody} }
  }`,
  { appLogger: logger }
);

warnings.length = 0;
const popup = new PopupHarness();
assert.doesNotThrow(() => popup.handle({
  targetUrl: 'https://auth.example.com/continue',
  handler: { setWebController: () => { throw new Error('handler already released'); } }
}), 'released nested popup handler does not escape the ArkUI callback');
assert.deepEqual(popup.loaded, ['https://auth.example.com/continue'],
  'nested popup target is still routed after handler release failure');
assert.equal(warnings.length, 1, 'nested handler release failure is logged');

console.log('PASS ChatGPT OAuth popup teardown and controller cleanup');
