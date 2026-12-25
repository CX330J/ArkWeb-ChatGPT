'use strict';
// Actual Chromium DOM with deterministic animation and resize callbacks. A
// separate timing benchmark drives real touch events and rendering frames.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const os = require('node:os');
const cp = require('node:child_process');
const { pathToFileURL } = require('node:url');
const ts = require(process.env.TYPESCRIPT_MODULE || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const src = fs.readFileSync(path.join(__dirname,'../entry/src/main/ets/component/WebPerformanceScripts.ets'),'utf8');
const moduleContext = { exports: {} };
vm.runInNewContext(ts.transpileModule(src, { compilerOptions: {
  module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021
} }).outputText, moduleContext);
const code = moduleContext.exports.MEASURED_RENDER_JS;
const chrome = process.env.CHROME_EXECUTABLE || 'C:/Program Files/Google/Chrome/Application/chrome.exe';
const parent = fs.realpathSync(os.tmpdir());
const dir = fs.mkdtempSync(path.join(parent, 'arkweb-turns-'));
const fixture = path.join(dir,'fixture.html');
const html = `<!doctype html><meta charset="utf-8"><title>boot</title>
<main><section id="shell"><div id="turns"></div></section></main>
<nav><article id="side"></article></nav>
<script>
(async()=>{
  const check=(ok,message)=>{if(!ok)throw Error(message);};
  const frames=[], observed=new Set();
  window.requestAnimationFrame=fn=>frames.push(fn);
  window.ResizeObserver=class {
    constructor(callback){window.resize=callback;}
    observe(el){observed.add(el);}
    unobserve(el){observed.delete(el);}
    disconnect(){observed.clear();}
  };
  const deliver=(el,height)=>resize([{target:el,contentRect:{height}}]);
  const idle=async()=>{
    await Promise.resolve();
    for(let i=0;frames.length&&i<600;i++){
      frames.shift()();await Promise.resolve();
    }
    check(!frames.length,'queue failed to settle');
    await Promise.resolve();
  };
  const row=i=>{
    const el=document.createElement('section');
    el.id='turn-'+i;
    el.dataset.testid='conversation-turn-'+i;
    el.innerHTML='<div><article><div data-message-id="message-'+i+'"><p>synthetic text</p><button>Action</button></div></article></div>';
    return el;
  };
  const recent=()=>[...document.querySelectorAll('[data-ohos-live-turn]')].map(el=>el.id).join(',');
  const recentSet=()=>[...document.querySelectorAll('[data-ohos-live-turn]')].map(el=>el.id).sort().join(',');
  for(let i=0;i<81;i++)turns.append(row(i));
  const odd=document.createElement('div');
  odd.innerHTML='<div><article id="legacy"><div data-message-id="old"></div></article></div>';
  turns.prepend(odd);
  window.eval(${JSON.stringify(code)});
  await idle();
  check(observed.size===82,'only outer messages observed, got '+observed.size);
  check(!observed.has(shell)&&!observed.has(side),'shell and sidebar excluded');
  for(const el of observed) deliver(el,160);
  await idle();
  check(recent()==='turn-78,turn-79,turn-80','three latest turns protected');
  check(getComputedStyle(document.getElementById('legacy')).contentVisibility==='auto','single child wrapper can skip');
  for(let i=0;i<81;i++){
    const el=document.getElementById('turn-'+i);
    check(observed.has(el),'missing turn '+i);
    check(getComputedStyle(el).contentVisibility===(i<78?'auto':'visible'),'wrong visibility for '+i);
    check(!el.querySelector('[data-ohos-render-skip]'),'double containment');
  }
  const former=document.getElementById('turn-78');
  deliver(former,801);
  check(!former.style.getPropertyValue('--ohos-block-size'),'no active streaming height churn');
  turns.append(row(81));
  await idle();
  check(recent()==='turn-79,turn-80,turn-81','new reply advances tail');
  check(former.style.getPropertyValue('--ohos-block-size')==='801px','retired turn retains latest streamed height');
  const prefix=row(999);
  turns.prepend(prefix);
  await idle();
  check(recent()==='turn-79,turn-80,turn-81','history prepend must not displace active reply');
  const wrapper=document.createElement('div');
  wrapper.innerHTML='<div role="dialog"><article id="modal">do not observe</article></div>';
  document.querySelector('main').append(wrapper);
  await idle();
  check(!observed.has(document.getElementById('modal')),'nested overlay excluded');
  const last=turns.lastElementChild;
  last.remove();
  await idle();
  check(!observed.has(last)&&!last.hasAttribute('data-ohos-live-turn'),'detached tail released');
  check(recent()==='turn-78,turn-79,turn-80','delete rediscovered previous turn');
  turns.prepend(turns.lastElementChild);
  await idle();
  check(recent()==='turn-77,turn-78,turn-79','reorder recomputes recent turns');
  const replacement=document.createElement('div');
  for(let i=120;i<149;i++)replacement.append(row(i));
  turns.replaceChildren(replacement);
  await idle();
  check(recent()==='turn-146,turn-147,turn-148','SPA replacement tail is local to the new conversation');
  check(observed.size===29,'detached conversation must be released: '+observed.size);
  const moved=replacement.firstElementChild;
  deliver(moved,700);
  side.parentElement.append(moved);
  await idle();
  check(!observed.has(moved)&&!moved.hasAttribute('data-ohos-render-skip')&&!moved.style.getPropertyValue('--ohos-block-size'),
    'a turn moved into a connected sidebar must release measurement and styles');
  replacement.prepend(moved);await idle();deliver(moved,702);
  check(observed.has(moved),'return from the sidebar re-enrolls the turn');
  moved.remove();deliver(moved,0);await idle();
  check(!observed.has(moved)&&!moved.style.getPropertyValue('--ohos-block-size'),'late resize cannot leave detached styles');
  replacement.prepend(moved);await idle();
  const huge=document.createDocumentFragment();
  for(let index=0;index<1601;index++)huge.append(row(200+index));
  turns.replaceChildren(huge);
  await idle();
  check(observed.size===1601,'bulk insertion enrolls every outer turn');
  const stale=turns.firstElementChild;
  turns.replaceChildren(row(2000));
  await idle();
  check(observed.size===1&&!stale.hasAttribute('data-ohos-render-skip'),'bulk deletion releases all old turns: '+observed.size);
  const streaming=turns.querySelector('p');
  const token=document.createElement('span');
  streaming.append(token);await idle();
  const closest=Element.prototype.closest;
  let ancestorReads=0;
  streaming.closest=function(selector){ancestorReads++;return closest.call(this,selector);};
  for(let index=0;index<500;index++)streaming.replaceChildren(document.createElement('span'));
  await Promise.resolve();
  check(!frames.length,'stream replacements do not schedule detached-subtree scans');
  check(ancestorReads<=3,'one ancestry check per streaming target, got '+ancestorReads);
  const matches=Element.prototype.matches;
  let inside=0;
  Element.prototype.matches=function(selector){
    if(selector.startsWith('main article,')&&this.classList.contains('katex'))inside++;
    return matches.call(this,selector);
  };
  const history=document.createElement('main');
  const mixed=row(2001);
  mixed.querySelector('p').innerHTML='<span class="katex"><math><mi>alpha</mi></math></span>'.repeat(3000)+'<img><video controls></video>';
  history.append(mixed);document.body.append(history);await idle();
  check(observed.has(mixed)&&inside===0,'formula interiors skipped: '+inside);
  check(mixed.querySelectorAll('.katex').length===3000&&mixed.querySelector('video').controls,'mixed content intact');
  history.remove();await idle();
  let clock=10000;
  Object.defineProperty(performance,'now',{value:()=>clock});
  const group=document.createElement('div');
  const rows=Array.from({length:10},(_,index)=>row(3000+index));
  const edge=document.createElement('span');
  let nestedVisits=0;
  group.append(...rows);
  Element.prototype.matches=function(selector){
    if(selector.startsWith('main article,')){
      if(this.parentElement===group||this===edge)clock+=4;
      if(this.parentElement?.parentElement===group)nestedVisits++;
    }
    return matches.call(this,selector);
  };
  turns.append(group);await Promise.resolve();
  frames.shift()();await Promise.resolve();
  check(observed.has(rows[0])&&!observed.has(rows[1]),'force yield before second turn');
  group.append(rows[1]);await idle();
  const enrolled=rows.filter(el=>observed.has(el)).length;
  const snapshots=[];
  const restore=async()=>{
    window.dispatchEvent(new PageTransitionEvent('pageshow',{persisted:true}));
    for(let step=0;frames.length&&step<50;step++){
      frames.shift()();await Promise.resolve();snapshots.push(recentSet());
    }
    check(!frames.length&&snapshots.length>=5,'restore must yield and settle');
  };
  const hide=()=>window.dispatchEvent(new PageTransitionEvent('pagehide',{persisted:true}));
  const stable='turn-3001,turn-3008,turn-3009';
  hide();await restore();
  check(enrolled===10&&snapshots.every(value=>value===stable),
    'reordered '+enrolled+'/10; restore '+JSON.stringify([...new Set(snapshots)]));
  hide();group.prepend(rows[1]);snapshots.length=0;await restore();
  const changed='turn-3007,turn-3008,turn-3009';
  check(snapshots.at(-1)===changed&&snapshots.every(value=>value===stable||value===changed),
    'hidden reorder publishes only the completed new tail: '+JSON.stringify(snapshots));
  check(observed.size===11,'restore reconnects all resize targets');
  hide();group.append(rows[1]);document.body.append(edge);snapshots.length=0;await restore();
  check(snapshots.at(-1)===stable&&snapshots.every(value=>value===changed||value===stable),
    'last node at the frame budget must still publish the completed tail: '+JSON.stringify(snapshots));
  check(nestedVisits===0,'resumed scans entered matched message bodies '+nestedVisits+' times');
  const prefixGroup=document.createElement('div'),moving=document.createElement('div');
  const prefixRows=[row(5000),row(5001),row(5002)];
  moving.append(prefixRows[0],prefixRows[1]);prefixGroup.append(moving,prefixRows[2]);
  const timedMatches=Element.prototype.matches;
  Element.prototype.matches=function(selector){
    if(this===prefixRows[0]&&selector.startsWith('main article,'))clock+=4;
    return timedMatches.call(this,selector);
  };
  turns.prepend(prefixGroup);await Promise.resolve();frames.shift()();await Promise.resolve();
  check(observed.has(prefixRows[0])&&!observed.has(prefixRows[1]),'force yield inside a non-tail wrapper');
  prefixGroup.append(moving);await idle();
  check(prefixRows.every(el=>observed.has(el))&&recentSet()===stable,'moving the cursor ancestor cannot skip its old sibling');
  Element.prototype.matches=timedMatches;prefixGroup.remove();await idle();
  const stats=window.__ohosMeasuredRenderStats();
  check(stats.restarts>0&&stats.yields>0&&stats.errors===0&&!stats.pending,'scan diagnostics reflect completed recovery');
  const broken=document.createElement('div');
  broken.matches=selector=>{if(selector.startsWith('main article,'))throw Error('injected selector failure');return false;};
  turns.append(broken,row(4000));await idle();
  check(window.__ohosMeasuredRenderStats().errors===1&&observed.has(document.getElementById('turn-4000')),
    'failed root counted, subsequent roots still processed');
  hide();const afterError=row(4001);turns.append(afterError);snapshots.length=0;await restore();
  const recovered=window.__ohosMeasuredRenderStats();
  check(recovered.errors===2&&!recovered.pending&&observed.has(afterError)&&recentSet()==='turn-3001,turn-4000,turn-4001',
    'a bad descendant cannot truncate a full restore');
  hide();turns.replaceChildren();window.dispatchEvent(new PageTransitionEvent('pageshow',{persisted:true}));await idle();
  check(recent()===''&&observed.size===0&&!rows.some(el=>el.hasAttribute('data-ohos-live-turn')),'empty restore clears old tail');
  document.title='PASS';
})().catch(e=>{document.title='FAIL '+e.message;});
</script>`;
try {
  fs.writeFileSync(fixture,html);
  const result=cp.spawnSync(chrome,[
    '--headless=new','--no-first-run','--disable-gpu','--disable-background-networking',
    '--no-default-browser-check','--user-data-dir='+path.join(dir,'profile'),
    '--virtual-time-budget=2500','--dump-dom',pathToFileURL(fixture).href
  ],{windowsHide:true,timeout:30000,encoding:'utf8',maxBuffer:4*1024*1024});
  assert.equal(result.status,0);
  assert.equal(result.stdout.match(/<title>([^<]*)<\/title>/)?.[1],'PASS');
  console.log('PASS wrapped tails, streamed sizes, SPA replacement, same-root reorder 10/10, atomic restore and scan failure isolation');
} finally {
  const resolved=fs.realpathSync(dir);
  assert.equal(path.dirname(resolved),parent);
  assert.match(path.basename(resolved),/^arkweb-turns-[A-Za-z0-9]+$/);
  fs.rmSync(resolved,{recursive:true,force:true,maxRetries:3});
}
