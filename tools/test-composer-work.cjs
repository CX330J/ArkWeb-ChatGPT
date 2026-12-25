const fs = require('node:fs'), path = require('node:path'), os = require('node:os');
const cp = require('node:child_process');
const { pathToFileURL } = require('node:url');
const ts = require(process.env.TYPESCRIPT_MODULE || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (m, f) => m._compile(ts.transpileModule(fs.readFileSync(f, 'utf8'), {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 }
}).outputText, f);
const perf = require('../entry/src/main/ets/component/WebPerformanceScripts.ets');
const overlay = require('../entry/src/main/ets/component/WebOverlayNavigation.ets');
const chrome = process.env.CHROME_EXECUTABLE || 'C:/Program Files/Google/Chrome/Application/chrome.exe';

function runFixture(name, html, budgetMs) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'composer-test-'));
  const file = path.join(dir, 'fixture.html');
  try {
    fs.writeFileSync(file, html);
    const run = cp.spawnSync(chrome,
      ['--headless=new', '--no-first-run', '--disable-gpu', '--user-data-dir=' + path.join(dir, 'profile'),
        '--virtual-time-budget=' + budgetMs, '--dump-dom', pathToFileURL(file).href],
      { encoding: 'utf8', timeout: 30000, windowsHide: true });
    const title = run.stdout?.match(/<title>([^<]*)<\/title>/);
    if (!title || !title[1].startsWith('PASS')) {
      throw Error(name + ': ' + (title ? title[1] : (run.stdout?.slice(0, 300) || run.stderr?.slice(-300) || 'browser failed')));
    }
    console.log('PASS ' + name + (title[1].length > 4 ? ' (' + title[1].slice(5) + ')' : ''));
  } finally { fs.rmSync(dir, { recursive: true, force: true, maxRetries: 3 }); }
}

// 1) IME composition: editor updates are ignored and the queued page scan resumes after composition,
//    without any whole-document getElementsByTagName("*") probe while typing is active.
runFixture('2000 editor updates ignored, queued page scan resumes after composition', `<body><main></main><div id="editor" contenteditable></div><script>
    let frames = [], scans = 0, subtreeQueries = 0, starCalls = 0;
    window.requestAnimationFrame = f => frames.push(f);
    const matches = Element.prototype.matches;
    Element.prototype.matches = function(selector){
      if(selector.startsWith('main article,')&&(this.id==='sample'||this.parentElement===editor))scans++;
      return matches.call(this,selector);
    };
    const querySelectorAll = Element.prototype.querySelectorAll;
    Element.prototype.querySelectorAll = function(selector){
      if(this===editor||this.id==='sample')subtreeQueries++;
      return querySelectorAll.call(this,selector);
    };
    const gtag = Document.prototype.getElementsByTagName;
    Document.prototype.getElementsByTagName = function(n){if(n==='*')starCalls++;return gtag.call(this,n)};
    ${perf.MEASURED_RENDER_JS}
    for(let i=0;i<2000;i++)editor.replaceChildren(document.createElement('span'));
    editor.dispatchEvent(new CompositionEvent('compositionupdate',{bubbles:true}));
    const sample = document.createElement('section');sample.id='sample';document.body.append(sample);
    function drain(){frames.splice(0).forEach(f=>f())}
    setTimeout(()=>{
      const starsBefore = starCalls;
      drain();
      if(scans||subtreeQueries||starCalls!==starsBefore||!editor.firstChild)throw Error('typing qsa='+subtreeQueries+' stars='+(starCalls-starsBefore)+' scans='+scans);
      setTimeout(()=>{drain();document.title=(scans===1&&subtreeQueries===0&&starCalls-starsBefore<=1)?'PASS':'FAIL-'+scans+'-'+subtreeQueries+'-'+(starCalls-starsBefore)},500)
    },0);
  </script>`, 1200);

// 2) Large-page hint: many message turns enable general mode without ever calling getElementsByTagName("*").
const turnsHtml = Array.from({ length: 24 }, (_, i) => `<article>turn ${i}</article>`).join('');
runFixture('large page hint enables general mode without whole-document tag count', `<!doctype html><head></head><body><main><pre id="block">x</pre><div id="turns">${turnsHtml}</div></main><script>
    let starCalls = 0;
    const gtag = Document.prototype.getElementsByTagName;
    Document.prototype.getElementsByTagName = function(n){if(n==='*')starCalls++;return gtag.call(this,n)};
    ${perf.MEASURED_RENDER_JS}
    setTimeout(()=>{
      const block=document.getElementById('block');
      document.title=(starCalls===0&&block.hasAttribute('data-ohos-render-skip'))?'PASS':'FAIL-star='+starCalls+'-mark='+block.getAttribute('data-ohos-render-skip');
    },50);
  </script></body>`, 1500);

// 3) WebOverlayNavigation: rapid streaming/burst mutations coalesce with zero per-mutation
//    querySelectorAll, typing defers the scan, real overlays/popovers are still discovered,
//    and Escape/Back keep overlay state accurate.
runFixture('overlay navigation coalesces mutations, defers while typing, keeps Escape/Back', `<!doctype html><body>
  <article id="article"></article>
  <div id="burst"></div>
  <button id="composer" data-composer-navigation-target="add-context" aria-expanded="false" data-state="closed" style="position:fixed;left:20px;bottom:20px;width:48px;height:48px;z-index:40">add</button>
  <div id="menu" popover="auto">menu</div>
  <script>
    let rafScheduled = 0;
    window.requestAnimationFrame = cb => { rafScheduled++; return setTimeout(() => cb(performance.now()), 16); };
    window.reports = [];
    window.composerClicks = 0;
    window.ohosBridge = { onWebOverlayState(open){ window.reports.push(open); } };
    document.getElementById('composer').onclick = function(){ window.composerClicks++; this.setAttribute('aria-expanded','false'); this.setAttribute('data-state','closed'); };
    let subtreeScans = 0, docScans = 0;
    const elQuery = Element.prototype.querySelectorAll;
    Element.prototype.querySelectorAll = function(sel){ if(this.id==='burst'||(this.closest&&this.closest('#burst'))) subtreeScans++; return elQuery.call(this, sel); };
    const docQuery = document.querySelectorAll.bind(document);
    document.querySelectorAll = function(sel){ docScans++; return docQuery(sel); };
    window.eval(${JSON.stringify(overlay.WEB_OVERLAY_NAVIGATION_JS)});
    window.addEventListener('load', async () => {
      const passed = [];
      const check = (c,l) => { if(!c) throw Error(l); passed.push(l); };
      const sleep = ms => new Promise(r => setTimeout(r, ms));
      try {
        await sleep(60);
        check(JSON.stringify(window.reports) === '[false]', 'initial state closed');
        const streamDoc = docScans, streamSub = subtreeScans;
        const article = document.getElementById('article');
        for (let round = 0; round < 10; round++) {
          const frag = document.createDocumentFragment();
          for (let i = 0; i < 200; i++) { const p = document.createElement('p'); p.textContent = 'stream ' + i; frag.appendChild(p); }
          article.appendChild(frag);
        }
        await sleep(60);
        check(subtreeScans === streamSub, 'article streaming does zero subtree querySelectorAll');
        check(docScans === streamDoc, 'article streaming schedules zero overlay reports');
        const burst = document.getElementById('burst');
        for (let i = 0; i < 120; i++) {
          const w = document.createElement('div');
          w.innerHTML = '<p>chunk ' + i + '</p>';
          burst.appendChild(w);
        }
        await sleep(80);
        check(subtreeScans === streamSub, 'rapid burst mutations coalesce without per-mutation querySelectorAll');
        document.dispatchEvent(new KeyboardEvent('keydown', { key: 'a', bubbles: true }));
        const overlay = document.createElement('div');
        overlay.setAttribute('role', 'dialog');
        overlay.innerHTML = '<button aria-label="Close sidebar" style="position:fixed;inset:0;z-index:60">close</button>';
        document.body.appendChild(overlay);
        await sleep(50);
        check(window.reports.at(-1) === false, 'overlay scan deferred during active typing');
        await sleep(300);
        check(window.reports.at(-1) === true, 'real sidebar overlay detected after activity settles');
        overlay.remove();
        await sleep(200);
        check(window.reports.at(-1) === false, 'removing active overlay clears state');
        const composer = document.getElementById('composer');
        composer.setAttribute('aria-expanded', 'true');
        composer.setAttribute('data-state', 'open');
        await sleep(200);
        check(window.reports.at(-1) === true, 'resident composer opening reports active overlay');
        const scansBeforeEscape = rafScheduled;
        let reads = 0;
        const rect = composer.getClientRects.bind(composer);
        composer.getClientRects = () => { reads++; return rect(); };
        document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
        await sleep(60);
        check(rafScheduled === scansBeforeEscape && reads === 0, 'Escape avoids frame-time geometry scans');
        await sleep(140);
        check(reads === 1 && window.reports.at(-1) === true, 'Escape rechecks the overlay once after quiet time');
        check(window.__ohosDismissWebOverlay() === true && window.composerClicks === 1, 'Back clicks the tracked composer control');
        await sleep(60);
        check(window.reports.at(-1) === false, 'composer dismissal clears overlay state');
        const menu = document.getElementById('menu');
        menu.showPopover();
        await sleep(60);
        check(window.reports.at(-1) === true, 'HTML popover opening reports active overlay');
        check(window.__ohosDismissWebOverlay() === true && !menu.matches(':popover-open'), 'Back closes the HTML popover');
        await sleep(60);
        check(window.reports.at(-1) === false, 'popover dismissal clears overlay state');
        check(subtreeScans === streamSub, 'burst subtree never scanned by querySelectorAll');
        document.title = 'PASS ' + passed.length + ' checks';
      } catch (error) {
        document.title = 'FAIL ' + error.message + ' reports=' + JSON.stringify(window.reports) + ' docScans=' + docScans + ' raf=' + rafScheduled;
      }
    });
  </script></body>`, 5000);
