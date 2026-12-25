// Focused regression for detached-node enrollment and SPA observer cleanup.
const assert = require('node:assert/strict');
const cp = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (module, filename) => {
  const source = fs.readFileSync(filename, 'utf8');
  module._compile(ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 }
  }).outputText, filename);
};
const perf = require('../entry/src/main/ets/component/WebPerformanceScripts.ets');
const overlay = require('../entry/src/main/ets/component/WebOverlayNavigation.ets');
const chrome = process.env.CHROME_EXECUTABLE || 'C:/Program Files/Google/Chrome/Application/chrome.exe';
const root = fs.mkdtempSync(path.join(os.tmpdir(), 'web-script-memory-'));
const html = path.join(root, 'fixture.html');

const fixture = `<!doctype html><html><head></head><body>
  <div id="old-ancestor"><button id="tracked-close" aria-label="Close sidebar" aria-expanded="false"
    style="position:fixed;left:10px;top:10px;width:40px;height:40px">close</button></div>
  <div id="old-popover" popover="manual">temporary</div>
  <main><article id="existing-message">turn</article></main>
  <pre id="result">PENDING</pre>
  <script>
    window.requestAnimationFrame = callback => setTimeout(() => callback(performance.now()), 16);
    const NativeMutationObserver = window.MutationObserver;
    window.trackedObservers = [];
    window.MutationObserver = class extends NativeMutationObserver {
      constructor(callback) { super(callback); this.activeTargets = new Set(); window.trackedObservers.push(this); }
      observe(target, options) { this.activeTargets.add(target); return super.observe(target, options); }
      disconnect() { this.activeTargets.clear(); return super.disconnect(); }
    };
    window.observedRenderTargets = new Set();
    window.ResizeObserver = class {
      constructor(callback) { this.callback = callback; window.testResizeObserver = this; }
      observe(target) { window.observedRenderTargets.add(target); }
      unobserve(target) { window.observedRenderTargets.delete(target); }
      disconnect() { window.observedRenderTargets.clear(); }
    };
    window.reports = [];
    window.ohosBridge = { onWebOverlayState(open) { window.reports.push(open); } };
    const stalePopover = document.getElementById('old-popover');
    stalePopover.showPopover();
    window.arrayOwnersForPopover = [];
    const nativePush = Array.prototype.push;
    Array.prototype.push = function() {
      for (let i = 0; i < arguments.length; i++) {
        if (arguments[i] === stalePopover || (arguments[i] && arguments[i].id === 'fresh-popover')) {
          window.arrayOwnersForPopover.push({ owner: this, node: arguments[i] });
        }
      }
      return nativePush.apply(this, arguments);
    };
    window.eval(${JSON.stringify(perf.MEASURED_RENDER_JS)});
    window.eval(${JSON.stringify(overlay.WEB_OVERLAY_NAVIGATION_JS)});
    window.addEventListener('load', async () => {
      const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
      const check = (condition, message) => { if (!condition) throw Error(message); };
      try {
        await wait(40);
        const oldAncestor = document.getElementById('old-ancestor');
        const closeButton = document.getElementById('tracked-close');
        const attrsObserver = window.trackedObservers.find(observer => observer.activeTargets.has(oldAncestor));
        check(!!attrsObserver, 'tracked button observes its original ancestor');

        const newAncestor = document.createElement('div');
        document.body.appendChild(newAncestor);
        newAncestor.appendChild(closeButton);
        await wait(80);
        check(oldAncestor.isConnected && !attrsObserver.activeTargets.has(oldAncestor) &&
          attrsObserver.activeTargets.has(newAncestor), 'connected old parent is released after a button moves');
        document.getElementById('old-popover').hidePopover();
        await wait(200);
        check(window.reports.at(-1) === false, 'no other overlay masks the movement test');
        closeButton.setAttribute('aria-expanded', 'true');
        await wait(180);
        check(window.reports.at(-1) === true, 'the moved button opens the sidebar');
        newAncestor.hidden = true;
        await wait(180);
        check(window.reports.at(-1) === false, 'visibility follows the new ancestor without a button mutation');
        closeButton.setAttribute('aria-expanded', 'false');
        newAncestor.hidden = false;
        oldAncestor.remove();
        await wait(80);
        check(!attrsObserver.activeTargets.has(oldAncestor),
          'SPA reparent rebuilds attribute observation without the detached ancestor');

        const stalePopover = document.getElementById('old-popover');
        stalePopover.remove();
        await wait(60);
        const freshPopover = document.createElement('div');
        freshPopover.id = 'fresh-popover';
        freshPopover.setAttribute('popover', 'manual');
        document.body.appendChild(freshPopover);
        freshPopover.showPopover();
        await wait(60);
        const freshOwner = window.arrayOwnersForPopover.find(item => item.node === freshPopover);
        check(!!freshOwner && !freshOwner.owner.includes(stalePopover),
          'popover registry discards detached entries before retaining a new open popover');

        freshPopover.remove();
        await wait(60);
        const nestedPopover = document.createElement('div');
        nestedPopover.setAttribute('popover', 'manual');
        document.getElementById('existing-message').appendChild(nestedPopover);
        nestedPopover.showPopover();
        await wait(60);
        check(window.reports.at(-1) === true, 'message-area popover is observed while open');
        nestedPopover.remove();
        await wait(200);
        check(window.reports.at(-1) === false,
          'removing an active popover inside a skipped message subtree clears retained overlay state');

        const detachedRoot = document.createElement('section');
        const detachedMessage = document.createElement('article');
        detachedRoot.appendChild(detachedMessage);
        document.body.appendChild(detachedRoot);
        detachedRoot.remove();
        await wait(80);
        check(!window.observedRenderTargets.has(detachedMessage) &&
          !detachedMessage.hasAttribute('data-ohos-render-skip'),
          'measured rendering never enrolls descendants whose queued root was detached');

        const reportCount = window.reports.length;
        window.eval(${JSON.stringify(overlay.WEB_OVERLAY_NAVIGATION_JS)});
        await wait(40);
        check(window.reports.length === reportCount,
          'SPA reinjection remains idempotent and does not install duplicate observers');
        await wait(200);
        const jobs = new Map();
        window.setTimeout = callback => { const id = jobs.size; jobs.set(id, callback); return id; };
        window.clearTimeout = id => jobs.delete(id);
        closeButton.setAttribute('aria-expanded', 'true');
        await Promise.resolve();
        document.dispatchEvent(new Event('scroll'));
        check(jobs.size === 1 && jobs.has(0), 'a zero report handle is still an active timer');
        window.dispatchEvent(new PageTransitionEvent('pagehide', {persisted: true}));
        check(!jobs.size && !attrsObserver.activeTargets.size, 'pagehide cancels timer zero and attribute observation');
        document.title = 'PASS detached DOM and navigation observer hygiene';
      } catch (error) {
        document.title = 'FAIL ' + error.message;
      }
    });
  </script>
</body></html>`;

try {
  fs.writeFileSync(html, fixture);
  const run = cp.spawnSync(chrome, [
    '--headless=new', '--disable-gpu', '--no-first-run', '--no-default-browser-check',
    '--disable-background-networking', '--run-all-compositor-stages-before-draw',
    '--user-data-dir=' + path.join(root, 'profile'), '--virtual-time-budget=5000',
    '--dump-dom', pathToFileURL(html).href
  ], { encoding: 'utf8', windowsHide: true, timeout: 30000 });
  assert.equal(run.status, 0, 'browser exits successfully: ' + (run.stderr || '').slice(-1000));
  const title = run.stdout.match(/<title>([^<]*)<\/title>/);
  assert.ok(title && title[1] === 'PASS detached DOM and navigation observer hygiene',
    'memory hygiene fixture passes: ' + (title ? title[1] : run.stdout.slice(-500)));
  console.log('PASS detached DOM pruning, SPA observer cleanup, and idempotent reinjection');
} finally {
  fs.rmSync(root, { recursive: true, force: true, maxRetries: 3 });
}
