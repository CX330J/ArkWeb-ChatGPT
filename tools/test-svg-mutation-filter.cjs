// Browser regression of the emitted production script. This is a code-level
// check; emulator acceptance still uses the real ChatGPT page.
const assert = require('node:assert/strict');
const cp = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const { pathToFileURL } = require('node:url');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/component/WebRenderingFixes.ets'), 'utf8');
const mod = { exports: {} };
vm.runInNewContext(ts.transpileModule(source, {
  compilerOptions: { module: ts.ModuleKind.CommonJS }
}).outputText, { exports: mod.exports });
const script = mod.exports.SVG_EVENODD_FIX_JS;
new vm.Script(script);
const checks = async function () {
  const tick = () => new Promise(resolve => setTimeout(resolve, 80));
  const drainFrames = async function () {
    for (let i = 0; i < 32; i++) {
      const ids = [...(window.pendingSvgFrames?.keys() || [])];
      if (ids.length) {
        window.flushSvgFrame(ids[0]);
        await Promise.resolve();
        continue;
      }
      await tick();
      if (!window.pendingSvgFrames?.size) return;
    }
    throw Error('SVG frame queue did not drain');
  };
  const check = (condition, label) => {
    if (!condition) throw Error(label);
    passed.push(label);
  };
  const passed = [];
  await tick();
  const icon = document.querySelector('#icon');
  check(window.svgFrameIds[0] === 0, 'the first SVG scan frame may legally use request id zero');
  window.dispatchEvent(new PageTransitionEvent('pagehide', { persisted: true }));
  check(window.cancelledSvgFrames.includes(0), 'pause cancels the first zero-valued frame');
  window.dispatchEvent(new PageTransitionEvent('pageshow', { persisted: true }));
  await drainFrames();
  const inline = () => icon.nextElementSibling;
  check(inline()?.getAttribute('data-ohos-inline') === 'one', 'initial external icon renders');
  check(inline().querySelector('path').getAttribute('fill-rule') === 'nonzero', 'evenodd path is repaired');
  const originalQuery = document.querySelectorAll.bind(document);
  let fullScans = 0;
  document.querySelectorAll = function (selector) {
    if (selector === 'use') fullScans++;
    return originalQuery(selector);
  };
  const originalElementQuery = Element.prototype.querySelectorAll;
  let subtreeIconScans = 0;
  Element.prototype.querySelectorAll = function (selector) {
    if (selector === 'use') subtreeIconScans++;
    return originalElementQuery.call(this, selector);
  };
  let inAnimationFrame = false;
  const originalAnimationFrame = window.requestAnimationFrame.bind(window);
  window.requestAnimationFrame = callback => originalAnimationFrame(time => {
    inAnimationFrame = true;
    try { callback(time); } finally { inAnimationFrame = false; }
  });
  const originalTreeWalker = document.createTreeWalker.bind(document);
  const subtreeWalkerFrames = [];
  document.createTreeWalker = function (root, ...args) {
    if (root.id === 'large-icon-subtree') subtreeWalkerFrames.push(inAnimationFrame);
    return originalTreeWalker(root, ...args);
  };
  const article = document.querySelector('article');
  for (let turn = 0; turn < 5; turn++) {
    const fragment = document.createDocumentFragment();
    for (let i = 0; i < 400; i++) {
      const paragraph = document.createElement('p');
      paragraph.textContent = 'Streaming text ' + i;
      fragment.appendChild(paragraph);
    }
    article.appendChild(fragment);
    await tick();
  }
  check(fullScans === 0, '2,000 streamed paragraphs cause zero document-wide icon scans');
  article.firstElementChild.remove();
  article.appendChild(document.createTextNode('another streamed token'));
  await tick();
  check(fullScans === 0, 'text insertion and removal cause zero document-wide icon scans');
  const holder = document.createElement('section');
  holder.id = 'large-icon-subtree';
  holder.innerHTML = '<svg><use href="/icons.svg#two"></use></svg>';
  article.appendChild(holder);
  await drainFrames();
  const added = holder.querySelector('use');
  check(added.nextElementSibling?.getAttribute('data-ohos-inline') === 'two', 'new nested external icon renders');
  check(subtreeWalkerFrames.length === 1 && subtreeWalkerFrames[0] === true,
    'new subtree traversal starts inside the frame-budgeted queue');
  check(subtreeIconScans === 0, 'mutation callback performs no subtree querySelectorAll("use") scan');
  check(fullScans === 0, 'repairing an added icon never schedules a document scan');
  icon.setAttribute('href', '/icons.svg#two');
  await drainFrames();
  check(inline()?.getAttribute('data-ohos-inline') === 'two', 'href change updates the icon');
  check(document.querySelectorAll('#initial [data-ohos-inline]').length === 1, 'href change replaces the old copy');
  check(fullScans === 0, 'href change re-materializes without rescanning the document');
  added.remove();
  await tick();
  check(fullScans === 0, 'removing an icon does not rescan remaining icons');
  window.eval(window.productionScript);
  check(document.querySelectorAll('#ohos-svg-evenodd').length === 1, 'reinjection remains idempotent');
  return { passed, fullScans, streamedParagraphs: 2000 };
};
const setup = `
window.svgFrameIds = [];
let nextSvgFrame = 0;
window.requestAnimationFrame = callback => {
  const id = nextSvgFrame++; window.svgFrameIds.push(id);
  window.pendingSvgFrames ??= new Map(); window.pendingSvgFrames.set(id, callback); return id;
};
window.cancelAnimationFrame = id => { window.cancelledSvgFrames ??= []; window.cancelledSvgFrames.push(id); window.pendingSvgFrames?.delete(id); };
window.flushSvgFrame = id => { const callback=window.pendingSvgFrames?.get(id); if(!callback)return; window.pendingSvgFrames.delete(id); callback(performance.now()); };
window.cancelledSvgFrames = [];
window.fetch = async () => ({ text: async () => '<svg><symbol id="one" viewBox="0 0 10 10"><path fill-rule="evenodd" d="M0 0h10v10z"/></symbol><symbol id="two" viewBox="0 0 20 20"><path fill-rule="evenodd" d="M0 0h20v20z"/></symbol></svg>' });
window.productionScript = ${JSON.stringify(script)};
window.eval(window.productionScript);
window.addEventListener('load', async () => {
  try { document.querySelector('#result').textContent = JSON.stringify(await (${checks.toString()})()); }
  catch (error) { document.querySelector('#result').textContent = JSON.stringify({ error: error.message }); }
});`;
const root = fs.mkdtempSync(path.join(os.tmpdir(), 'chatgpt-svg-check-'));
const html = path.join(root, 'check.html');
fs.writeFileSync(html, '<!doctype html><body><div id="initial"><svg><use id="icon" href="/icons.svg#one"></use></svg></div><article></article><pre id="result">PENDING</pre><script>' +
  setup.replace(/<\/script/gi, '<\\/script') + '</script>');
const chrome = process.env.CHROME_EXECUTABLE || 'C:/Program Files/Google/Chrome/Application/chrome.exe';
const run = cp.spawnSync(chrome, ['--headless=new', '--disable-gpu', '--no-first-run',
  '--no-default-browser-check', '--disable-background-networking',
  '--user-data-dir=' + path.join(root, 'profile'), '--virtual-time-budget=5000', '--dump-dom',
  pathToFileURL(html).href], { encoding: 'utf8', windowsHide: true, timeout: 30000 });
assert.equal(run.status, 0, 'browser exited successfully: ' + run.stderr.slice(-1000));
const found = run.stdout.match(/<pre id="result">([^<]+)<\/pre>/);
assert.ok(found, 'browser returned a result');
const result = JSON.parse(found[1].replace(/&quot;/g, '"').replace(/&amp;/g, '&'));
assert.ok(!result.error, result.error);
assert.ok(result.passed.length >= 10, 'all browser checks completed');
console.log(JSON.stringify(result));
console.log('PASS SVG rendering and incremental mutation filter');
