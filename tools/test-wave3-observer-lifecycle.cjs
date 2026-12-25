// Execute production injections in Chrome with deterministic scheduling and visibility.
// PERF_BASELINE_REF + PERF_METRICS_ONLY=1 measures an older commit without weakening this gate.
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
const root = path.resolve(__dirname, '..');
const ref = process.env.PERF_BASELINE_REF;
const read = file => ref ? cp.execFileSync('git', ['show', ref + ':' + file],
  { cwd: root, encoding: 'utf8' }) : fs.readFileSync(path.join(root, file), 'utf8');
const exported = {};
vm.runInNewContext(ts.transpileModule(read('entry/src/main/ets/component/WebPerformanceScripts.ets'),
  { compilerOptions: { module: ts.ModuleKind.CommonJS } }).outputText, { exports: exported });
const theme = read('entry/src/main/ets/pages/Index.ets').match(/const THEME_JS: string = `([\s\S]*?)`;/);
assert.ok(theme, 'theme injection exists');
const scripts = [exported.MEASURED_RENDER_JS, exported.OFFSCREEN_MEDIA_JS,
  exported.HAS_INVALIDATION_GUARD_JS, theme[1]];
const metricsOnly = process.env.PERF_METRICS_ONLY === '1';
const chrome = process.env.CHROME_EXECUTABLE || 'C:/Program Files/Google/Chrome/Application/chrome.exe';
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'wave3-observer-'));
try {
  for (const initiallyHidden of [false, true]) {
    const fixture = path.join(temp, 'fixture.html');
    const html = `<!doctype html><html><head><title>PENDING</title></head><body>
      <main>${Array.from({ length: 24 }, (_, i) => '<article id="turn-' + i + '">turn</article>').join('')}</main>
      <div id="decoration" data-ohos-decorative></div><output id="result"></output><script>
      window.addEventListener('load', async () => {
        const metrics = {}, checks = [];
        const check = (condition, label) => { checks.push(label); if (!condition && !${metricsOnly}) throw Error(label); };
        const nativeTimeout = window.setTimeout.bind(window);
        const wait = () => new Promise(resolve => nativeTimeout(resolve, 0));
        const frames = new Map(), timers = new Map();
        const registrations = new Map();
        for (const target of [document, window, window.visualViewport]) {
          const scoped = new Map();
          registrations.set(target, scoped);
          for (const method of ['addEventListener', 'removeEventListener']) {
            const original = target[method].bind(target);
            target[method] = (type, handler, options) => {
              if (['markBusy', 'markImeInteraction'].includes(handler.name)) {
                const key = type + ':' + (options === true || !!options?.capture);
                if (!scoped.has(key)) scoped.set(key, new Set());
                const group = scoped.get(key);
                if (method === 'addEventListener') group.add(handler);
                else group.delete(handler);
              }
              return original(type, handler, options);
            };
          }
        }
        let nextId = 1, clockMs = 1000, hidden = ${initiallyHidden};
        Object.defineProperty(document, 'hidden', { get: () => hidden });
        Object.defineProperty(window.performance, 'now', { value: () => clockMs });
        window.setTimeout = (callback, delay) => { const id = nextId++; timers.set(id, { callback, delay }); return id; };
        window.clearTimeout = id => timers.delete(id);
        window.requestAnimationFrame = callback => { const id = nextId++; frames.set(id, callback); return id; };
        window.cancelAnimationFrame = id => frames.delete(id);
        const mutations = [], resizes = [], intersections = [];
        const NativeMutationObserver = window.MutationObserver;
        window.MutationObserver = class extends NativeMutationObserver {
          constructor(callback) { super(callback); this.targets = new Set(); mutations.push(this); }
          observe(target, options) { this.targets.add(target); return super.observe(target, options); }
          disconnect() { this.targets.clear(); super.disconnect(); }
        };
        window.ResizeObserver = class {
          constructor(callback) { this.callback = callback; this.targets = new Set(); resizes.push(this); }
          observe(target) { this.targets.add(target); }
          unobserve(target) { this.targets.delete(target); }
          disconnect() { this.targets.clear(); }
        };
        window.IntersectionObserver = class {
          constructor(callback) { this.callback = callback; this.targets = new Set(); intersections.push(this); }
          observe(target) { this.targets.add(target); }
          unobserve(target) { this.targets.delete(target); }
          disconnect() { this.targets.clear(); }
        };
        const snapshot = () => ({
          interactionListeners: Array.from(registrations.values()).flatMap(groups => Array.from(groups.values()))
            .reduce((total, group) => total + group.size, 0),
          mutationTargets: mutations.reduce((sum, observer) => sum + observer.targets.size, 0),
          resizeTargets: resizes.reduce((sum, observer) => sum + observer.targets.size, 0),
          intersectionTargets: intersections.reduce((sum, observer) => sum + observer.targets.size, 0),
          frames: frames.size, timers: timers.size, mutationAllocations: mutations.length
        });
        const dormant = value => value.mutationTargets === 0 && value.resizeTargets === 0 &&
          value.intersectionTargets === 0 && value.frames === 0 && value.timers === 0 && value.interactionListeners === 0;
        const visibility = value => { hidden = value; document.dispatchEvent(new Event('visibilitychange')); };
        const settle = async () => {
          for (let i = 0; i < 120; i++) {
            await wait();
            if (!frames.size && !timers.size) return;
            const batch = Array.from(frames); frames.clear();
            clockMs += 16;
            for (const [, callback] of batch) callback(performance.now());
            const delayed = Array.from(timers); timers.clear();
            for (const [, timer] of delayed) { clockMs += timer.delay; timer.callback(); }
          }
          throw Error('render work failed to settle');
        };
        const animation = { playState: 'running', effect: { getTiming: () => ({ iterations: Infinity }) },
          pause() { this.playState = 'paused'; }, play() { this.playState = 'running'; } };
        document.getElementById('decoration').getAnimations = () => [animation];
        let bridgeReady = true;
        window.ohosBridge = { onWebTheme: () => bridgeReady };
        try {
          for (const script of ${JSON.stringify(scripts)}) window.eval(script);
          await settle();
          metrics.initial = snapshot();
          if (${initiallyHidden}) {
            check(dormant(metrics.initial), 'initially hidden document starts no observations or work');
            visibility(false); await settle();
          }
          metrics.foreground = snapshot();
          check(metrics.foreground.interactionListeners === 13, 'one active set of interaction listeners');
          check(metrics.foreground.resizeTargets === 24, 'all 24 outer turns are measured');
          check(metrics.foreground.intersectionTargets === 1, 'decorative media is observed');

          let fullScans = 0;
          const originalQuery = document.querySelectorAll.bind(document);
          const originalCount = document.getElementsByTagName.bind(document);
          const originalIterator = document.createNodeIterator.bind(document);
          document.querySelectorAll = selector => { fullScans++; return originalQuery(selector); };
          document.getElementsByTagName = selector => { fullScans++; return originalCount(selector); };
          document.createNodeIterator = (root, ...args) => {
            if (root === document.documentElement || root.tagName === 'MAIN') fullScans++;
            return originalIterator(root, ...args);
          };
          const streaming = document.getElementById('turn-23');
          for (let i = 0; i < 2000; i++) streaming.appendChild(document.createElement('p'));
          await settle();
          metrics.streaming = { paragraphs: 2000, fullScans };
          check(fullScans === 0, 'streaming 2000 paragraphs never scans a document or main subtree');
          document.querySelectorAll = originalQuery;
          document.getElementsByTagName = originalCount;
          document.createNodeIterator = originalIterator;

          const queued = document.createElement('article'); document.querySelector('main').appendChild(queued);
          bridgeReady = false; document.documentElement.setAttribute('data-theme', 'dark');
          await wait();
          metrics.pending = snapshot();
          check(metrics.pending.frames > 0 && metrics.pending.timers > 0, 'exercise pending render and theme retry');
          visibility(true);
          metrics.hidden = snapshot();
          check(dormant(metrics.hidden), 'hidden disconnects every observer and cancels pending frames and timers');
          check(animation.playState === 'paused', 'hidden pauses already-enrolled decorative animation');
          const detached = document.getElementById('turn-0'); detached.remove();
          document.getElementById('turn-1').remove();
          const newTurn = document.createElement('article'); document.querySelector('main').appendChild(newTurn);
          const lateStyle = document.createElement('style');
          lateStyle.textContent = '.thread-scroll-layout:has(.pending){color:red}'; document.head.appendChild(lateStyle);
          const lateLink = document.createElement('link'); lateLink.rel = 'stylesheet'; document.head.appendChild(lateLink);
          let linkLoadListeners = 0;
          const linkListen = lateLink.addEventListener.bind(lateLink);
          lateLink.addEventListener = (type, ...args) => { if (type === 'load') linkLoadListeners++; linkListen(type, ...args); };
          bridgeReady = true;
          await wait();
          check(dormant(snapshot()), 'background DOM mutations never reschedule work');
          visibility(false); await settle();
          metrics.resumed = snapshot();
          check(metrics.resumed.interactionListeners === 13, 'resume reattaches the exact interaction set');
          check(!detached.hasAttribute('data-ohos-render-skip'), 'discarded turn releases its enrollment marker');
          check(resizes[0].targets.size === 24, 'resume retains only current outer turns');
          check(lateStyle.sheet.cssRules.length === 0, 'resume protects stylesheet mounted while hidden');
          for (let i = 0; i < 3; i++) { visibility(true); visibility(false); await settle(); }
          check(linkLoadListeners === 1, 'pending stylesheet owns only one load listener across resumes');
          const linkSheet = new CSSStyleSheet(); linkSheet.insertRule('.composer-expand:has(.pending){color:red}');
          Object.defineProperty(lateLink, 'sheet', { value: linkSheet }); lateLink.dispatchEvent(new Event('load'));
          check(linkSheet.cssRules.length === 0, 'pending stylesheet mounted while hidden is enrolled on resume');
          check(animation.playState === 'running', 'visible decorative animation resumes');
          document.querySelector('main').appendChild(detached); await settle();
          check(resizes[0].targets.has(detached), 'later reinserted turn is enrolled again');

          const allocationStart = mutations.length;
          for (let i = 0; i < 8; i++) { visibility(true); visibility(false); await settle(); }
          metrics.repeatThemeAllocations = mutations.length - allocationStart;
          check(metrics.repeatThemeAllocations === 0, 'visibility cycles reuse the theme observer');
          visibility(true);
          window.dispatchEvent(new PageTransitionEvent('pageshow', { persisted: true }));
          metrics.hiddenPageshow = snapshot();
          check(dormant(metrics.hiddenPageshow), 'hidden BFCache pageshow cannot restart observers');
          visibility(false); await settle();
          window.dispatchEvent(new PageTransitionEvent('pagehide', { persisted: true }));
          metrics.pagehide = snapshot();
          check(dormant(metrics.pagehide), 'pagehide cancels every owned observation and task');
          window.dispatchEvent(new PageTransitionEvent('pageshow', { persisted: true })); await settle();
          check(resizes[0].targets.size === 25, 'visible BFCache pageshow restores all current turns');
          check(snapshot().interactionListeners === 13, 'repeated restores do not multiply listeners');
          nextId = 0;
          document.querySelector('main').appendChild(document.createElement('article'));
          await wait();
          check(frames.has(0), 'exercise an animation frame with handle zero');
          visibility(true);
          check(dormant(snapshot()), 'frame zero is cancelled on hide');
          document.getElementById('result').textContent = JSON.stringify(metrics);
          document.title = 'PASS observer lifecycle';
        } catch (error) { document.title = 'FAIL ' + error.message; }
      });
      </script></body></html>`;
    fs.writeFileSync(fixture, html);
    const run = cp.spawnSync(chrome, ['--headless=new', '--disable-gpu', '--no-first-run',
      '--no-default-browser-check', '--disable-background-networking',
      '--user-data-dir=' + path.join(temp, 'profile-' + initiallyHidden),
      '--virtual-time-budget=5000', '--dump-dom', pathToFileURL(fixture).href],
    { encoding: 'utf8', windowsHide: true, timeout: 30000, maxBuffer: 2 * 1024 * 1024 });
    assert.equal(run.status, 0, 'Chrome exits successfully: ' + (run.stderr || '').slice(-500));
    const title = run.stdout.match(/<title>([^<]*)<\/title>/);
    assert.equal(title && title[1], 'PASS observer lifecycle');
    const report = run.stdout.match(/<output id="result">([^<]*)<\/output>/);
    assert.ok(report, 'lifecycle metrics are emitted');
    console.log(JSON.stringify({ ref: ref || 'working-tree', initiallyHidden,
      scriptBytes: scripts.reduce((sum, script) => sum + Buffer.byteLength(script), 0),
      ...JSON.parse(report[1]) }));
  }
} finally {
  fs.rmSync(temp, { recursive: true, force: true, maxRetries: 3 });
}
