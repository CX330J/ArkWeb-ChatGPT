const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const cp = require('node:child_process');
const { pathToFileURL } = require('node:url');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 }
  }).outputText, filename);
};

const coordinatorSource = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/app/AppCoordinator.ets'), 'utf8');
const perf = require('../entry/src/main/ets/component/WebPerformanceScripts.ets');
const fpBuilder = require('../entry/src/main/ets/fingerprint/FingerprintScriptBuilder.ets');
const { ScreeningPhase: phase, ProxyMode } = require('../entry/src/main/ets/contracts/ProxyContracts.ets');
const timerRows = new Map();
let nextTimerId = 0;

// Run the production coordinator methods with a controllable pipeline and clock.
const file = ts.createSourceFile('coordinator.ts', coordinatorSource, ts.ScriptTarget.Latest, true);
const coordinator = file.statements.find(n => ts.isClassDeclaration(n) && n.name.text === 'AppCoordinator');
const methods = ['clearScreeningPublishTimer', 'updateScreeningProgress', 'setScreeningError',
  'startSmartScreening', 'clearScreeningReport', 'cancelScreeningProbes', 'cancelSmartScreening', 'dispose'].map(name =>
  coordinator.members.find(m => m.name?.text === name).getText(file));
const interval = coordinatorSource.match(/const SCREENING_PUBLISH_INTERVAL_MS: number = (\d+);/);
let runPipeline;
const dependencies = {
  continuitySnapshot: { invalidate() {} },
  ScreeningPhase: phase, ProxyMode, SCREENING_PUBLISH_INTERVAL_MS: Number(interval[1]),
  DIRECT_PREWARM_TRANSITION_DELAY_MS: 800, copyProxyNode: value => ({...value}),
  SCREENING_SLOTS: 5, DEFAULT_CONCURRENCY: 4, PRIMARY_PROBE_URL: 'https://example.invalid/probe',
  CancellationToken: class {
    cancel() { this.cancelled = true; }
    isCancelled() { return !!this.cancelled; }
  },
  ScreeningPipeline: class {
    constructor(config, probe, token, chat, purity, emit) { this.emit = emit; }
    run() { return runPipeline(this.emit); }
  },
  MemoryPressureBridge: { detached: [], detach(sink) { this.detached.push(sink); } },
  resetDocumentStartScriptCache() {}, resetFingerprintScriptCache() {},
  buildIdleScreeningProgress: () => progress(phase.IDLE, 0, 0, ''),
  mapPurityNamesToPlain: () => [],
  setTimeout(callback, delay) { const id = nextTimerId++; timerRows.set(id, { callback, delay }); return id; },
  clearTimeout(id) { timerRows.delete(id); }
};
const output = ts.transpileModule('class AppCoordinator {\n' + methods.join('\n') + '\n}', {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
}).outputText;
const Harness = new Function(...Object.keys(dependencies), output + '\nreturn AppCoordinator;')(...Object.values(dependencies));

function progress(phaseName, completed, total, message) {
  return { phase: phaseName, completed, total, qualifiedCount: completed, message };
}

async function checkScreeningThrottle() {
  const noop = () => {};
  const idle = dependencies.buildIdleScreeningProgress();
  const page = new Harness();
  Object.assign(page, {
    finishTransientTail: noop, disposed: false, pageVisible: true, screeningActive: false, screeningProbeCancels: new Set(), screeningPublishTimerId: -1,
    screeningProgress: idle, filterError: '', snapshot: { screeningProgress: idle },
    ensureProbeAdmission: async () => true, cloneFilterConfig: () => ({}), clampMinAliveThreshold: () => 1,
    proxySnapshot: { mode: ProxyMode.STANDARD }, proxyManager: { getLoadedNodes: () => [{ name: 'sample' }], isAutoSelecting: () => false, shutdown: noop,
      screeningRunKey: () => 'current', screeningSourceKey: () => 'source', screeningMode: () => ProxyMode.STANDARD,
      commitScreeningMeasurements: () => true }, refreshProxyData: noop, scheduleDirectPrewarm: noop,
    collectPreviouslyVettedNodes: () => [], errText: e => e.message, publishScreeningNotification: noop,
    context: null, lifecycleQueue: { dispose: noop }, proxyUnsubscribe: null, listeners: [],
    downloadProgressListener: null, downloadStateListener: null, downloadNameListener: null,
    downloadCoordinator: null, clearUpdateCheckTimer: noop, cancelDirectPrewarm: noop, ownMemoryLevelSink: null,
    clearBfCacheRelax: noop, clearIdlePrefetch: noop, stopTrafficRefresh: noop,
    publishes: [],
    publish() { this.snapshot = { screeningProgress: this.screeningProgress }; this.publishes.push(this.screeningProgress); }
  });
  let emit, finish, fail;
  async function start() {
    runPipeline = callback => new Promise((resolve, reject) => { emit = callback; finish = resolve; fail = reject; });
    const pending = page.startSmartScreening();
    await Promise.resolve();
    assert.equal(page.snapshot.screeningProgress.phase, phase.SCREEN);
    return { pending };
  }
  const first = await start();
  emit(progress(phase.NETWORK, 0, 80, 'probe start'));
  assert.equal(page.snapshot.screeningProgress.phase, phase.NETWORK, 'phase changes publish immediately');
  const published = page.publishes.length;
  for (let i = 1; i <= 70; i++) emit(progress(phase.NETWORK, i, 80, 'batch ' + i));
  assert.equal(page.publishes.length, published, 'same-phase progress updates coalesce');
  assert.equal(timerRows.size, 1, 'only one trailing timer is armed');
  const trailing = timerRows.get(page.screeningPublishTimerId);
  assert.ok(trailing.delay >= 150 && trailing.delay <= 200, 'bounded coalescing window');
  timerRows.delete(page.screeningPublishTimerId);
  trailing.callback();
  assert.equal(page.publishes.length, published + 1, 'trailing timer publishes once');
  assert.equal(page.snapshot.screeningProgress.completed, 70, 'trailing publish carries the latest counters');
  emit(progress(phase.NETWORK, 75, 80, 'batch'));
  emit(progress(phase.NETWORK, 80, 80, 'complete'));
  assert.equal(page.snapshot.screeningProgress.completed, 80, 'last batch publishes immediately');
  assert.equal(timerRows.size, 0);
  emit(progress(phase.PLANNING, 0, 4, 'planning'));
  assert.equal(page.snapshot.screeningProgress.phase, phase.PLANNING);
  emit(progress(phase.VERIFY, 0, 6, 'verification start'));
  emit(progress(phase.VERIFY, 2, 6, 'verification batch'));
  assert.equal(page.snapshot.screeningProgress.phase, phase.VERIFY);
  assert.equal(page.snapshot.screeningProgress.completed, 0);
  assert.equal(timerRows.size, 1);
  emit(progress(phase.EVALUATED, 6, 6, 'evaluated'));
  assert.equal(page.snapshot.screeningProgress.phase, phase.EVALUATED);
  assert.equal(timerRows.size, 0, 'phase transition cancels the old timer');
  finish({ evaluated: [] });
  await first.pending;
  assert.equal(page.filterError, '');

  const errorRun = await start();
  emit(progress(phase.NETWORK, 0, 80, 'start'));
  emit(progress(phase.NETWORK, 13, 80, 'probe batch'));
  fail(new Error('probe failed'));
  await errorRun.pending;
  assert.match(page.filterError, /筛选未完成/, 'failure is visible without forwarding controller details');
  assert.doesNotMatch(page.filterError, /probe failed/);
  assert.equal(page.snapshot.screeningProgress.phase, phase.ERROR, 'error state publishes immediately');
  assert.equal(timerRows.size, 0, 'error cancels the pending timer');
  const cancelled = await start();
  emit(progress(phase.VERIFY, 0, 6, 'start'));
  emit(progress(phase.VERIFY, 2, 6, 'batch'));
  page.cancelSmartScreening();
  emit(progress(phase.VERIFY, 3, 6, 'late batch'));
  assert.equal(page.snapshot.screeningProgress.phase, phase.IDLE);
  assert.equal(timerRows.size, 0, 'cancel ignores late callbacks');
  finish({ cancelled: true });
  await cancelled.pending;

  const disposal = await start();
  emit(progress(phase.NETWORK, 0, 80, 'probe start'));
  emit(progress(phase.NETWORK, 2, 80, 'probe batch'));
  assert.equal(timerRows.size, 1);
  const memorySink = () => {};
  page.ownMemoryLevelSink = memorySink;
  page.dispose();
  assert.deepEqual(dependencies.MemoryPressureBridge.detached, [memorySink], 'dispose detaches its own memory sink');
  assert.equal(page.ownMemoryLevelSink, null);
  emit(progress(phase.NETWORK, 3, 80, 'late batch'));
  assert.equal(page.screeningPublishTimerId, -1, 'dispose cleanup resets the timer field');
  assert.equal(timerRows.size, 0, 'dispose cancels the timer and prevents rearming');
  finish({ cancelled: true });
  await disposal.pending;
  console.log('PASS screening progress throttle, immediate phases/errors, and dispose timer cleanup');
}

const fingerprint = {
  presetId: 'test', deviceLabel: 'test', deviceModel: 'Pixel', androidVersion: '15', buildId: 'test',
  chromeMajor: 130, chromeFullVersion: '130', isMobile: true,
  userAgent: 'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36',
  brands: [{ brand: 'Chromium', majorVersion: '130', fullVersion: '130' }],
  platform: 'Android', platformVersion: '15', screenWidth: 400, screenHeight: 800,
  devicePixelRatio: 2, hardwareConcurrency: 8, deviceMemory: 8, maxTouchPoints: 5,
  webglVendor: 'Google Inc.', webglRenderer: 'ANGLE', timezone: 'America/New_York',
  timezoneOffsetMinutes: 300, locale: 'en-US', languages: ['en-US'], acceptLanguage: 'en-US', seed: 12345,
  fingerprintHash: 'canvas-regression', canvasNoiseEnabled: true, webglNoiseEnabled: false,
  audioNoiseEnabled: false, clientRectsNoiseEnabled: false, webrtcProtectionEnabled: false,
  hideWebViewArtifacts: false
};

function runChromeFixture(name, fixture, timeout = 60000) {
  const chrome = process.env.CHROME_EXECUTABLE || 'C:/Program Files/Google/Chrome/Application/chrome.exe';
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'cycle17-audit-'));
  const html = path.join(dir, 'fixture.html');
  try {
    fs.writeFileSync(html, fixture);
    const run = cp.spawnSync(chrome, ['--headless=new', '--disable-gpu', '--no-first-run',
      '--disable-background-networking', '--user-data-dir=' + path.join(dir, 'profile'),
      '--virtual-time-budget=30000', '--dump-dom', pathToFileURL(html).href],
    { encoding: 'utf8', timeout, windowsHide: true });
    assert.equal(run.status, 0, name + ' browser exits: ' + (run.stderr || '').slice(-1200));
    const title = run.stdout.match(/<title>([^<]*)<\/title>/);
    assert.ok(title && title[1].startsWith('PASS'), name + ': ' +
      (title ? title[1] : run.stdout.slice(-1200)));
    console.log('PASS ' + name + (title[1].length > 4 ? ' (' + title[1].slice(5) + ')' : ''));
  } finally {
    fs.rmSync(dir, { recursive: true, force: true, maxRetries: 3 });
  }
}

function checkCanvasExports() {
  const fpScript = fpBuilder.buildFingerprintDocumentStartScript(fingerprint);
  const otherProfile = fpBuilder.buildFingerprintDocumentStartScript({ ...fingerprint, seed: 98765 });
  const fixture = `<!doctype html><canvas id="source" width="8" height="8"></canvas><script>
    window.onerror=message=>{document.title='FAIL '+message;};
    document.title='PENDING canvas initialization';
    const canvas = document.getElementById('source');
    const ctx = canvas.getContext('2d'); ctx.fillStyle = 'rgb(80, 120, 160)'; ctx.fillRect(0,0,8,8);
    const nativeRead = CanvasRenderingContext2D.prototype.getImageData;
    const offRead = typeof OffscreenCanvas !== 'undefined' && new OffscreenCanvas(1,1).getContext('2d').getImageData;
    const sourceBefore = Array.from(nativeRead.call(ctx,0,0,8,8).data);
    const frame = document.createElement('iframe'); document.body.appendChild(frame);
    const other = frame.contentDocument.createElement('canvas'); other.width=8; other.height=8;
    other.getContext('2d').drawImage(canvas,0,0);
    frame.contentWindow.eval(${JSON.stringify(otherProfile)});
    window.eval(${JSON.stringify(fpScript)});
    const check = (condition, message) => { if (!condition) throw Error(message); };
    const same = (left,right) => left.length===right.length&&left.every((value,index)=>value===right[index]);
    const decode = async (blob, dataUrl) => { const image = new Image(); image.src = dataUrl || URL.createObjectURL(blob); await image.decode();
      const copy = document.createElement('canvas'); copy.width=image.width; copy.height=image.height;
      const copyCtx=copy.getContext('2d'); copyCtx.drawImage(image,0,0); if(blob) URL.revokeObjectURL(image.src);
      return Array.from(nativeRead.call(copyCtx,0,0,copy.width,copy.height).data); };
    // Give the native image encoder event-loop turns before Chrome advances
    // its virtual clock straight to the dump deadline.
    const pendingEncoding=setInterval(()=>{},4);
    (async()=>{try{
      document.title='PENDING HTML toDataURL';
      const first=canvas.toDataURL('image/png'), second=canvas.toDataURL('image/png');
      check(first===second,'repeated HTML exports are deterministic');
      check(first!==other.toDataURL('image/png'),'different profile seeds produce distinct noise');
      check(same(sourceBefore,Array.from(nativeRead.call(ctx,0,0,8,8).data)),'HTML exports leave live pixels unchanged');
      document.title='PENDING decode HTML toDataURL'; const htmlPixels=await decode(null,first);
      check(!same(sourceBefore,htmlPixels),'HTML export keeps deterministic canvas noise');
      document.title='PENDING HTML toBlob'; const blob=await new Promise(resolve=>canvas.toBlob(resolve,'image/png'));
      document.title='PENDING decode HTML toBlob';
      check(same(htmlPixels,await decode(blob)),'toBlob uses the same deterministic noise');
      const again=await new Promise(resolve=>canvas.toBlob(resolve,'image/png'));
      check(same(htmlPixels,await decode(again)),'repeated toBlob calls remain stable');
      check(same(sourceBefore,Array.from(nativeRead.call(ctx,0,0,8,8).data)),'toBlob leaves live pixels unchanged');
      document.title='PENDING HTML getImageData'; const read1=Array.from(ctx.getImageData(0,0,8,8).data), read2=Array.from(ctx.getImageData(0,0,8,8).data);
      check(same(read1,read2),'repeated getImageData calls do not accumulate noise');
      check(same(read1,htmlPixels),'HTML exports and getImageData apply the same single noise pass');
      check(same(sourceBefore,Array.from(nativeRead.call(ctx,0,0,8,8).data)),'getImageData leaves live pixels unchanged');
      if(typeof OffscreenCanvas!=='undefined'){
        document.title='PENDING OffscreenCanvas convertToBlob';
        const off=new OffscreenCanvas(8,8), offCtx=off.getContext('2d');
        offCtx.fillStyle='rgb(80, 120, 160)'; offCtx.fillRect(0,0,8,8);
        const offBefore=Array.from(offRead.call(offCtx,0,0,8,8).data);
        const offBlob1=await off.convertToBlob(), offBlob2=await off.convertToBlob();
        const offPixels1=await decode(offBlob1), offPixels2=await decode(offBlob2);
        check(same(offPixels1,offPixels2),'repeated OffscreenCanvas exports are deterministic');
        check(!same(offBefore,offPixels1),'OffscreenCanvas export keeps fingerprint noise');
        check(same(htmlPixels,offPixels1),'OffscreenCanvas uses the same single noise pass');
        check(same(offBefore,Array.from(offRead.call(offCtx,0,0,8,8).data)),'OffscreenCanvas export leaves live pixels unchanged');
      }
      document.title='PASS all canvas noise exports are deterministic and non-mutating';
    }catch(error){document.title='FAIL '+error.message;}
    finally{clearInterval(pendingEncoding);}})();
  </script>`;
  runChromeFixture('non-mutating canvas exports and zero drift', fixture);
}

function checkBudgetedFullScan() {
  const fixture = `<!doctype html><html><head></head><body>
    <main><div id="missed">existing row</div><nav><article id="sidebar-row">side</article></nav>
    <div role="dialog"><article id="overlay-row">overlay</article></div></main><script>
    let syntheticNow=0; Object.defineProperty(performance,'now',{value:()=>syntheticNow});
    const frames=[]; window.requestAnimationFrame=callback=>{frames.push(callback);return frames.length;};
    const delayed=[]; window.setTimeout=callback=>delayed.push(callback);
    const main=document.querySelector('main'), fragment=document.createDocumentFragment();
    const originalQuery=Element.prototype.querySelectorAll, originalMatches=Element.prototype.matches;
    let bulkQueries=0, observed=0;
    Element.prototype.querySelectorAll=function(selector){
      if(this===document.documentElement||this===document.body||this===main)bulkQueries++;
      return originalQuery.call(this,selector);
    };
    // Charge the selector work, including non-matching nodes, rather than reads of the clock.
    Element.prototype.matches=function(selector){
      if(selector.startsWith('main article,'))syntheticNow+=0.25;
      return originalMatches.call(this,selector);
    };
    window.ResizeObserver=class{observe(){observed++;} unobserve(){} disconnect(){}};
    window.eval(${JSON.stringify(perf.MEASURED_RENDER_JS)});
    // Attribute-only changes do not enqueue roots. Only the overflow scan can find this message.
    const missed=document.getElementById('missed'); missed.setAttribute('data-message-id','missed');
    for(let i=0;i<1800;i++){
      fragment.appendChild(document.createElement('article'));
      if(i%10===0)fragment.appendChild(document.createElement('span'));
    }
    main.appendChild(fragment);
    (async()=>{try{
      await Promise.resolve();
      let turns=0;
      while(frames.length&&turns<5000){
        if(frames.length!==1)throw Error('duplicate scheduled flushes');
        const callback=frames.shift(),before=syntheticNow;
        callback(syntheticNow);const elapsed=syntheticNow-before;
        if(elapsed>4)throw Error('one frame exceeded 4ms budget: '+elapsed.toFixed(2)+'ms');
        turns++;
        if(turns===1){
          for(const [target,type] of [[window,'focusin'],[window,'resize'],[window.visualViewport,'resize']]){
            target.dispatchEvent(new Event(type));
            const atPause=syntheticNow;
            frames.shift()(syntheticNow);
            if(syntheticNow!==atPause||frames.length||delayed.length!==1)throw Error('pause gate failed for '+type);
            syntheticNow+=401;
            delayed.shift()();
          }
        }
      }
      if(bulkQueries)throw Error('synchronous full-root querySelectorAll');
      if(turns<2)throw Error('full scan did not yield');
      const enrolled=originalQuery.call(main,':scope > article[data-ohos-render-skip]').length;
      if(turns>=5000||frames.length)throw Error('scan did not finish; remaining frames='+frames.length);
      if(!missed.hasAttribute('data-ohos-render-skip'))throw Error('fullScan missed pre-existing row');
      if(enrolled!==1800||observed!==1801)throw Error('fullScan enrolled='+enrolled+' observed='+observed);
      if(document.getElementById('sidebar-row').hasAttribute('data-ohos-render-skip'))throw Error('sidebar was enrolled');
      if(document.getElementById('overlay-row').hasAttribute('data-ohos-render-skip'))throw Error('overlay was enrolled');
      document.title='PASS 1800-node overflow scan yielded within budget across '+turns+' frames';
    }catch(error){document.title='FAIL '+error.message;}})();
    </script></body></html>`;
  runChromeFixture('budgeted fullScan yield', fixture);
}

(async () => {
  await checkScreeningThrottle();
  checkCanvasExports();
  checkBudgetedFullScan();
})().catch(error => { console.error(error.stack || error); process.exitCode = 1; });
