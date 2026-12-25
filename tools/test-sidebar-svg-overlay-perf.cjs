// Offline Chromium regression of the emitted scripts, with a deterministic
// frame/timer clock. Synthetic clone cost verifies yielding, not device latency.
'use strict';
const assert = require('node:assert/strict');
const cp = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const { pathToFileURL } = require('node:url');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

function scriptFrom(file, name) {
  const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/component', file), 'utf8');
  const mod = { exports: {} };
  vm.runInNewContext(ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS }
  }).outputText, { exports: mod.exports });
  new vm.Script(mod.exports[name]);
  return mod.exports[name];
}
const svg = scriptFrom('WebRenderingFixes.ets', 'SVG_EVENODD_FIX_JS');
const overlay = scriptFrom('WebOverlayNavigation.ets', 'WEB_OVERLAY_NAVIGATION_JS');
assert.match(svg, /attributeFilter:\["href"\]/);
assert.match(svg, /observe\(d\.documentElement,\{childList:true,subtree:true,attributes:true,attributeFilter:\["href"\]\}\)/);
assert.match(svg, /cloneNode\(true\)/);
assert.match(svg, /FRAME_BUDGET=4/);
assert.match(svg, /nowMs\(\)-start>=FRAME_BUDGET/);
assert.equal((svg.match(/d\.querySelectorAll\("use"\)/g) || []).length, 1);
assert.doesNotMatch(svg.slice(svg.indexOf('function materialize'), svg.indexOf('function schedule')), /innerHTML/);
assert.doesNotMatch(overlay, /requestAnimationFrame\(report\)/);
assert.match(overlay, /REPORT_DELAY=160/);

const checks = async function () {
  const passed = [];
  const check = (condition, label) => {
    if (!condition) throw Error(label);
    passed.push(label);
  };
  const settle = async () => { for (let i = 0; i < 8; i++) await Promise.resolve(); };
  const frame = async () => {
    window.clock += 16;
    window.frameNumber++;
    const callbacks = Array.from(window.frames.values());
    window.frames.clear();
    for (const callback of callbacks) callback(window.clock);
    await settle();
  };
  const advance = async ms => {
    const end = window.clock + ms;
    for (let guard = 0; guard < 1000; guard++) {
      const next = Array.from(window.timers).filter(([, t]) => t.due <= end)
        .sort((a, b) => a[1].due - b[1].due)[0];
      if (!next) break;
      window.timers.delete(next[0]);
      window.clock = next[1].due;
      next[1].callback();
      await settle();
      if (guard === 999) throw Error('timer failed to settle');
    }
    window.clock = end;
    await settle();
  };
  const icon = document.getElementById('icon');
  const copy = u => u.nextElementSibling;
  await settle();
  check(window.useScans === 1, 'boot performs exactly one document-wide use discovery');
  const globalObservation = window.observations.find(item => item.target === document.documentElement);
  check(JSON.stringify(globalObservation.options.attributeFilter) === '["href"]',
    'whole-document SVG attribute observation is strictly href-only');
  check(!copy(icon), 'boot enqueues icons without synchronous materialization');
  await frame();
  check(window.fetchCalls === 1 && window.frames.size === 0 && !copy(icon),
    'in-flight sprite fetch suspends the frame queue without spinning');

  const holder = document.createElement('section');
  for (let i = 0; i < 150; i++) {
    const parent = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    const use = document.createElementNS(parent.namespaceURI, 'use');
    use.setAttribute('href', '/icons.svg#closed');
    parent.appendChild(use); holder.appendChild(parent);
  }
  document.body.appendChild(holder);
  const uses = Array.from(holder.querySelectorAll('use'));
  for (const u of uses) { u.setAttribute('href', '/icons.svg#open'); u.setAttribute('href', '/icons.svg#closed'); }
  await settle();
  check(window.clones === 0 && window.frames.size === 0 && window.useScans === 1,
    '150 mounted rows and duplicate href records do no synchronous SVG work or rescan while fetching');
  window.resolveSprite({ text: async () => window.sprite });
  await settle();
  check(window.clones === 0 && window.svgParses === 0 && window.frames.size === 1,
    'fetch completion defers template construction and every clone to rAF');
  await frame();
  check(window.clones === 4 && window.frames.size === 1,
    '4ms synthetic frame budget yields after four 1ms clones');
  let drained = 1;
  while (window.frames.size && drained < 100) { await frame(); drained++; }
  check(window.clones === 151 && Object.values(window.clonesPerFrame).every(n => n <= 4),
    'all 151 deduplicated icons render across budgeted frames exactly once');
  check(window.svgParses === 1, '151 rows share one lazily constructed symbol template');
  check(window.fetchCalls === 1 && window.useScans === 1,
    'batch completion neither refetches the sprite nor rescans the document');
  const fixed = copy(icon);
  check(fixed.getAttribute('viewBox') === '0 0 20 20' && fixed.getAttribute('width') === '100%' &&
    fixed.getAttribute('height') === '100%' && fixed.getAttribute('aria-hidden') === 'true' &&
    fixed.getAttribute('data-ohos-inline') === 'closed' && icon.getAttribute('data-ohos-icon') === 'closed',
    'clones preserve viewBox, scaling, accessibility and hidden-use markers');
  check(fixed.querySelector('path').getAttribute('fill-rule') === 'nonzero' &&
    fixed.querySelector('path').getAttribute('clip-rule') === 'nonzero' &&
    getComputedStyle(icon).display === 'none' &&
    getComputedStyle(document.querySelector('#inline path')).fillRule === 'nonzero',
    'external rule patching, inline evenodd CSS and original-use hiding remain intact');
  const paint = {
    fill: 'currentColor', 'fill-rule': 'nonzero', 'fill-opacity': '0.8', stroke: 'red',
    'stroke-width': '2', 'stroke-opacity': '0.7', 'stroke-linecap': 'round', 'stroke-linejoin': 'round',
    'stroke-miterlimit': '3', 'stroke-dasharray': '1 2', 'stroke-dashoffset': '1',
    color: 'blue', opacity: '0.6', class: 'folder', style: 'fill:currentColor',
    transform: 'translate(1 1)', visibility: 'visible'
  };
  for (const [name, value] of Object.entries(paint)) icon.setAttribute(name, value);
  await settle();
  check(copy(icon) === fixed, 'paint changes only enqueue work, never mutate SVGs in the observer');
  await frame();
  const paintActual = Object.fromEntries(Object.keys(paint).map(name => [name, copy(icon).getAttribute(name)]));
  check(Object.entries(paint).every(([name, value]) => paintActual[name] === value) &&
    copy(icon).querySelector('g').getAttribute('fill') === 'none',
    'every dynamic use paint attribute and symbol inheritance priority is preserved: ' + JSON.stringify(paintActual));
  icon.removeAttribute('style'); icon.removeAttribute('color');
  await settle(); await frame();
  check(!copy(icon).hasAttribute('style') && !copy(icon).hasAttribute('color'),
    'removing use paint overrides restores inheritance without stale attributes');
  for (const href of ['/icons.svg#open', '/icons.svg#closed', '#open']) {
    icon.setAttribute('href', href);
    const before = copy(icon);
    await settle();
    check(copy(icon) === before, 'folder href mutation is asynchronous: ' + href);
    await frame();
    check(copy(icon).getAttribute('data-ohos-inline') === href.split('#')[1] &&
      icon.parentNode.querySelectorAll('[data-ohos-inline]').length === 1,
      'folder toggle replaces exactly one inline copy: ' + href);
  }
  icon.removeAttribute('href');
  icon.setAttributeNS('http://www.w3.org/1999/xlink', 'xlink:href', '/icons.svg#closed');
  await settle(); await frame();
  check(copy(icon).getAttribute('data-ohos-inline') === 'closed', 'namespaced xlink href toggles remain supported');
  icon.setAttributeNS('http://www.w3.org/1999/xlink', 'xlink:href', '/icons.svg#open');
  await settle(); await frame();
  check(copy(icon).getAttribute('data-ohos-inline') === 'open' && window.svgParses === 2,
    'xlink-only changes reuse both cached templates without re-parsing');
  icon.setAttribute('href', '#local-only');
  await settle(); await frame();
  check(!copy(icon) && !icon.hasAttribute('data-ohos-icon'),
    'switching to a local symbol restores the original use instead of leaving a stale clone');
  icon.setAttribute('href', '/icons.svg#closed');
  await settle(); await frame();
  check(copy(icon)?.getAttribute('data-ohos-inline') === 'closed', 'returning to the sprite restores the patched clone');
  const warmStart = window.clones;
  const rows = document.createElement('section');
  rows.innerHTML = '<svg><use href="/icons.svg#open"></use></svg>'.repeat(150);
  document.body.appendChild(rows);
  await settle();
  check(window.clones === warmStart && window.frames.size === 1 && window.useScans === 1,
    'mounting a sidebar with a warm sprite enqueues one frame with no synchronous clones or document scan');
  await frame();
  check(window.clones === warmStart + 4 && window.frames.size === 1,
    'a warm sidebar mount also yields after 4ms of cloning');
  rows.remove(); await settle(); await frame();
  check(window.frames.size === 0 && window.clones === warmStart + 4 && window.svgParses === 2,
    'unmounting the sidebar cancels remaining clones and preserves the warm templates');
  const clonesBefore = window.clones;
  const removed = uses[0];
  removed.setAttribute('href', '/icons.svg#open'); removed.parentNode.remove();
  await settle(); await frame();
  check(window.clones === clonesBefore, 'detached queued uses are skipped');
  const unrelated = document.createElement('div'); document.body.appendChild(unrelated);
  await settle();
  const recordsBefore = window.svgRecords;
  for (let i = 0; i < 2000; i++) {
    unrelated.setAttribute('class', 'row-' + i); unrelated.style.opacity = String(i % 2);
    unrelated.setAttribute('transform', 'translateX(' + i + 'px)');
  }
  await settle();
  check(window.svgRecords === recordsBefore && window.frames.size === 0,
    '2,000 unrelated animation updates cause zero SVG observer callbacks or frames');
  check(window.observations.filter(item => item.options.attributeFilter?.includes('class'))
    .every(item => item.target.localName === 'use'), 'paint observation is isolated to materialized uses only');
  window.eval(window.svgScript); await settle();
  check(window.useScans === 1 && document.querySelectorAll('#ohos-svg-evenodd').length === 1,
    'SVG reinjection remains idempotent');

  const controls = document.createElement('section');
  controls.innerHTML = '<button id="sidebar" aria-label="Close sidebar" aria-expanded="false" style="position:fixed;inset:0">close</button>' +
    '<button id="composer" data-composer-navigation-target="add-context" aria-expanded="false" style="position:fixed;left:20px;top:20px;width:40px;height:40px;z-index:10">add</button>' +
    '<div id="menu" popover="manual">menu</div><div id="oai-tooltip-1" popover="manual">tooltip</div>';
  document.body.appendChild(controls);
  const sidebar = document.getElementById('sidebar'), composer = document.getElementById('composer');
  const menu = document.getElementById('menu'), tooltip = document.getElementById('oai-tooltip-1');
  let sidebarClicks = 0, composerClicks = 0, geometry = 0, hitTests = 0;
  sidebar.onclick = () => { sidebarClicks++; sidebar.setAttribute('aria-expanded', 'false'); };
  composer.onclick = () => { composerClicks++; composer.setAttribute('aria-expanded', 'false'); };
  const rect = Element.prototype.getClientRects;
  Element.prototype.getClientRects = function () { geometry++; return rect.call(this); };
  const hit = document.elementFromPoint.bind(document);
  document.elementFromPoint = function (...args) { hitTests++; return hit(...args); };
  window.reports = [];
  window.ohosBridge = { onWebOverlayState: open => window.reports.push(open) };
  window.eval(window.overlayScript); await settle();
  check(window.reports.at(-1) === false, 'overlay initial closed state is preserved');
  document.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true }));
  sidebar.setAttribute('aria-expanded', 'true'); await settle();
  await frame(); await advance(143);
  check(geometry === 0 && hitTests === 0 && window.reports.at(-1) === true,
    'native Back is armed without geometry reads or hit tests on frame one or during the first 159ms');
  await advance(1);
  check(window.reports.at(-1) === true && geometry === 1 && hitTests === 0,
    'quiet-time report runs at 160ms without native HitTest');
  sidebar.setAttribute('aria-expanded', 'false'); await settle(); await advance(160);
  geometry = 0; hitTests = 0;
  sidebar.setAttribute('aria-expanded', 'true'); await settle(); await advance(80);
  document.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true }));
  await advance(159);
  check(geometry === 0 && hitTests === 0, 'a new interaction debounces an already queued report beyond frame one');
  await advance(1);
  check(window.reports.at(-1) === true && geometry === 1, 'interaction debounce eventually reports without a polling loop');
  sidebar.setAttribute('aria-expanded', 'false'); await settle(); await advance(160);
  sidebar.setAttribute('aria-expanded', 'true'); await settle();
  check(window.reports.at(-1) === true && window.__ohosDismissWebOverlay() === true && sidebarClicks === 1 &&
    sidebar.getAttribute('aria-expanded') === 'false',
    'actual Back synchronously dismisses the sidebar before deferred visibility checks');
  await settle(); await advance(160);
  check(window.reports.at(-1) === false, 'pending opening report cannot resurrect a dismissed sidebar');
  sidebar.setAttribute('aria-expanded', 'true');
  composer.setAttribute('aria-expanded', 'true');
  menu.showPopover(); tooltip.showPopover();
  check(window.__ohosDismissWebOverlay() === true && !menu.matches(':popover-open') &&
    composerClicks === 0 && sidebarClicks === 1 && tooltip.matches(':popover-open'),
    'Back immediately dismisses real popovers before composer/sidebar and ignores tooltips');
  check(window.__ohosDismissWebOverlay() === true && composerClicks === 1 && sidebarClicks === 1,
    'next Back synchronously closes the composer before the sidebar');
  check(window.__ohosDismissWebOverlay() === true && sidebarClicks === 2 &&
    window.__ohosDismissWebOverlay() === false && window.reports.at(-1) === false,
    'next Back closes the remaining sidebar immediately and restores normal Back behavior');
  composer.setAttribute('aria-expanded', 'true'); await settle(); await advance(160);
  const cover = document.createElement('div');
  cover.style.cssText = 'position:fixed;inset:0;z-index:9999;background:white'; document.body.appendChild(cover);
  await settle(); await advance(160);
  const beforeCoveredReport = window.reports.length;
  check(window.__ohosDismissWebOverlay() === false && window.reports.at(-1) === true &&
    window.reports.length === beforeCoveredReport, 'covered control keeps visible latch stable without bridge chatter');
  cover.remove(); await settle(); await advance(160);
  check(window.__ohosDismissWebOverlay() === true && composerClicks === 2 && window.reports.at(-1) === false,
    'uncovered control dismisses on next attempt and publishes closed exactly once');
  await settle(); await advance(200);
  const reportCount = window.reports.length;
  window.eval(window.overlayScript); await settle(); await advance(200);
  check(window.reports.length === reportCount, 'overlay reinjection installs no duplicate reporters');
  // A separate document has its own sprite cache. Trace only the private
  // pending Map while exercising real DOM removals and controllable fetches.
  const host = document.createElement('iframe');
  document.body.appendChild(host);
  const win = host.contentWindow, doc = win.document;
  doc.open();
  doc.write('<!doctype html><body><div id="retryRows"></div></body>');
  doc.close();
  const retryRows = doc.getElementById('retryRows');
  const markup = '<svg><use href="/icons.svg#closed"></use></svg>';
  retryRows.innerHTML = markup.repeat(800);
  let calls = 0, resolveRequest, rejectRequest, requestSignal;
  win.requestAnimationFrame = window.requestAnimationFrame;
  win.cancelAnimationFrame = id => window.frames.delete(id);
  win.setTimeout = window.setTimeout;
  win.clearTimeout = window.clearTimeout;
  Object.defineProperty(win.performance, 'now', { value: () => window.clock });
  win.fetch = (url, options) => { calls++; requestSignal = options.signal; return new Promise((resolve, reject) => {
    resolveRequest = resolve; rejectRequest = reject;
  }); };
  win.eval(window.svgScript.replace('function boot(){', 'window.pendingCount=()=>pending.size;function boot(){'));
  await settle(); await frame();
  const pendingPeak = win.pendingCount();
  check(calls === 1 && pendingPeak <= 256, 'unresolved sprites retain at most 256 queued elements');
  retryRows.replaceChildren();
  rejectRequest(Error('offline'));
  await settle();
  check(win.pendingCount() === 0, 'a failed request releases every removed row');
  for (let i = 0; i < 5; i++) { retryRows.innerHTML = markup.repeat(340); await settle(); await frame(); }
  check(calls === 1 && win.pendingCount() === 0, 'sidebar churn does not defeat sprite backoff');
  await advance(500); await frame();
  check(calls === 2, 'first retry uses a single bounded timer');
  resolveRequest({ ok: false, text: async () => window.sprite });
  await settle(); await advance(1500); await frame();
  check(calls === 3, 'HTTP errors are retried without caching an error page');
  const stale = resolveRequest;
  await advance(12000);
  check(win.pendingCount() === 0, 'a stalled request also releases its queued elements');
  await advance(4500); await frame();
  check(calls === 4, 'one timeout does not create a retry storm');
  stale({ ok: true, text: async () => window.sprite });
  await settle(); await frame();
  check(!retryRows.querySelector('[data-ohos-inline]'), 'late timed-out response cannot win against a newer request');
  resolveRequest({ ok: true, text: async () => '<html>not a sprite</html>' });
  await settle();
  retryRows.innerHTML = markup.repeat(340);
  await settle(); await advance(5000); await frame();
  check(calls === 4 && win.pendingCount() === 0, 'after three retries invalid content enters cooldown with no retained rows');
  win.dispatchEvent(new win.Event('online'));
  await frame();
  check(calls === 5, 'online resumes a failed sprite load before the cooldown expires');
  const suspended = resolveRequest;
  const hide = () => win.dispatchEvent(new win.PageTransitionEvent('pagehide', { persisted: true }));
  const show = () => win.dispatchEvent(new win.PageTransitionEvent('pageshow', { persisted: true }));
  hide();
  check(requestSignal.aborted && win.pendingCount() === 0, 'pagehide aborts the active request and releases pending uses');
  retryRows.innerHTML = markup.repeat(340);
  win.dispatchEvent(new win.Event('online'));
  await settle(); await advance(16000); await frame();
  check(calls === 5 && !win.pendingCount(), 'hidden mutations, timeout and online event cannot restart work');
  show(); show(); await frame();
  check(calls === 6, 'BFCache restore restarts once');
  suspended({ ok: true, text: async () => window.sprite });
  await settle(); await frame();
  check(!retryRows.querySelector('[data-ohos-inline]'), 'old response cannot materialize a restored document');
  resolveRequest({ ok: true, text: async () => window.sprite });
  await settle();
  for (let i = 0; window.frames.size && i < 200; i++) await frame();
  check(retryRows.querySelectorAll('[data-ohos-inline]').length === 340 && win.pendingCount() === 0,
    'all connected rows recover, including those beyond the queue cap');
  const resumedIcon = retryRows.querySelector('use');
  resumedIcon.setAttribute('fill', 'red'); await settle();
  hide();
  resumedIcon.setAttribute('fill', 'blue'); await settle(); await frame();
  check(resumedIcon.nextElementSibling.getAttribute('fill') !== 'blue', 'hidden paint queue cancelled');
  show(); await frame();
  check(resumedIcon.nextElementSibling.getAttribute('fill') === 'blue', 'restored icon reflects hidden paint changes');
  for (let index = 0; window.frames.size && index < 200; index++) await frame();
  resumedIcon.setAttribute('stroke', 'green'); await settle(); await frame();
  check(resumedIcon.nextElementSibling.getAttribute('stroke') === 'green' && calls === 6, 'paint observation resumes without refetch');
  const untouched = resumedIcon.nextElementSibling;
  const burst = Array.from(retryRows.querySelectorAll('use')).slice(1);
  for (const use of burst) use.setAttribute('fill', 'orange');
  await settle();
  check(win.pendingCount() <= 256, 'warm paint burst obeys the same queue cap');
  for (let index = 0; window.frames.size && index < 200; index++) await frame();
  check(burst.every(use => use.nextElementSibling.getAttribute('fill') === 'orange'), 'overflow preserves every changed paint');
  check(resumedIcon.nextElementSibling === untouched, 'overflow never repaints an unchanged icon');
  host.remove();
  return { passed, pendingPeak, icons: 151, svgFrames: drained, maxSyntheticClonesPerFrame: Math.max(...Object.values(window.clonesPerFrame)),
    scope: 'Offline Chromium DOM and deterministic scheduling; no device latency measurement.' };
};

const setup = `
window.clock=0;window.frames=new Map();window.timers=new Map();window.nextId=1;
window.frameNumber=0;window.clones=0;window.clonesPerFrame={};window.svgParses=0;
Object.defineProperty(performance,'now',{value:()=>window.clock});
window.requestAnimationFrame=callback=>{const id=window.nextId++;window.frames.set(id,callback);return id;};
window.setTimeout=(callback,delay=0)=>{const id=window.nextId++;window.timers.set(id,{callback,due:window.clock+delay});return id;};
window.clearTimeout=id=>window.timers.delete(id);
const clone=Node.prototype.cloneNode;
Node.prototype.cloneNode=function(deep){if(this.localName==='svg'&&this.hasAttribute('data-ohos-inline')){
  if(deep!==true)throw Error('template clone must be deep');window.clones++;window.clock++;
  window.clonesPerFrame[window.frameNumber]=(window.clonesPerFrame[window.frameNumber]||0)+1;
}return clone.call(this,deep);};
const inner=Object.getOwnPropertyDescriptor(Element.prototype,'innerHTML');
Object.defineProperty(Element.prototype,'innerHTML',{...inner,set(value){
  if(this.namespaceURI==='http://www.w3.org/2000/svg')window.svgParses++;
  return inner.set.call(this,value);
}});
window.useScans=0;const query=document.querySelectorAll.bind(document);
document.querySelectorAll=function(s){if(s==='use')window.useScans++;return query(s);};
window.observations=[];window.svgRecords=0;const MO=window.MutationObserver;
window.MutationObserver=class extends MO{
  constructor(callback){super((records,observer)=>{window.svgRecords+=records.length;callback(records,observer);});}
  observe(target,options){window.observations.push({target,options});return super.observe(target,options);}
};
window.fetchCalls=0;window.fetch=()=>{window.fetchCalls++;return new Promise(resolve=>window.resolveSprite=resolve);};
window.sprite='<svg><symbol id="closed" viewBox="0 0 20 20" fill="none"><path fill-rule="evenodd" clip-rule="evenodd" d="M0 0h20v20z"/></symbol><symbol id="open" viewBox="0 0 24 24"><path fill-rule="evenodd" d="M0 0h24v24z"/></symbol></svg>';
window.svgScript=${JSON.stringify(svg)};window.overlayScript=${JSON.stringify(overlay)};
window.eval(window.svgScript);
window.addEventListener('load',async()=>{
  try{document.getElementById('result').textContent=JSON.stringify(await (${checks.toString()})());}
  catch(error){document.getElementById('result').textContent=JSON.stringify({error:error.stack});}
});`;
const root = fs.mkdtempSync(path.join(os.tmpdir(), 'chatgpt-sidebar-perf-'));
const html = path.join(root, 'fixture.html');
try {
  fs.writeFileSync(html, '<!doctype html><body><svg><use id="icon" href="/icons.svg#closed"></use></svg>' +
    '<svg id="inline"><path fill-rule="evenodd" d="M0 0h10v10z"/></svg><pre id="result">PENDING</pre><script>' +
    setup.replace(/<\/script/gi, '<\\/script') + '</script>');
  const chrome = process.env.CHROME_EXECUTABLE || 'C:/Program Files/Google/Chrome/Application/chrome.exe';
  const run = cp.spawnSync(chrome, ['--headless=new', '--disable-gpu', '--no-first-run',
    '--no-default-browser-check', '--disable-background-networking',
    '--user-data-dir=' + path.join(root, 'profile'), '--virtual-time-budget=5000', '--dump-dom',
    pathToFileURL(html).href], { encoding: 'utf8', windowsHide: true, timeout: 30000 });
  assert.equal(run.status, 0, 'browser exited successfully: ' + run.stderr?.slice(-1000));
  const found = run.stdout.match(/<pre id="result">([^<]+)<\/pre>/);
  assert.ok(found, 'browser returned a result');
  const result = JSON.parse(found[1].replace(/&quot;/g, '"').replace(/&gt;/g, '>')
    .replace(/&lt;/g, '<').replace(/&amp;/g, '&'));
  assert.ok(!result.error, result.error);
  assert.ok(result.passed?.length >= 35, 'all scheduling and fidelity checks completed');
  console.log(JSON.stringify(result));
  console.log('PASS incremental SVG templates/frame budget and deferred overlay reports with synchronous Back');
} finally {
  assert.ok(path.resolve(root).startsWith(path.resolve(os.tmpdir()) + path.sep + 'chatgpt-sidebar-perf-'));
  fs.rmSync(root, { recursive: true, force: true, maxRetries: 3 });
}
