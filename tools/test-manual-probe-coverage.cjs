'use strict';
// Execute the real Coordinator action, bounded worker pool and proxy manager.
// Only NetworkKit, the kernel and the controller response are simulated.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.ARKWEB_TYPESCRIPT || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = Module._nodeModulePaths(__dirname);
const kit = fs.readFileSync(file, 'utf8');
const boundary = kit.indexOf('(async () => {');
assert.ok(boundary > 0);
harness._compile(kit.slice(0,boundary) + '\nmodule.exports={managerFixture,ProxyMode,root,NetworkWatcher};',file);
const { managerFixture, ProxyMode, root, NetworkWatcher } = harness.exports;
const helpers = require(path.join(root,'app/CoordinatorHelpers.ets'));
const { PROBE_OFFLINE } = require(path.join(root,'proxy/chain/HopAttribution.ets'));
const { formatLandingChainName } = require(path.join(root,'proxy/chain/ChainModel.ets'));
const { PRIMARY_PROBE_URL, FALLBACK_PROBE_URL } = require(path.join(root,'proxy/core/ProxyConstants.ets'));
const uiFile = path.join(root,'ui/proxy/ProxyTabView.ets');
const ui = fs.readFileSync(uiFile,'utf8');
assert.match(ui,/batchTesting \? '停止测速' : \(resume \? '继续测速，' \+ this\.batchResumeText : '测速'\)/);
assert.match(ui,/canBatchTest: !this\.autoSelecting/);
const coordFile = ['GeminiCoordinator','AppCoordinator'].map(name=>path.join(root,'app',name+'.ets')).find(fs.existsSync);
const source = fs.readFileSync(coordFile,'utf8');
const ast = ts.createSourceFile(coordFile, source, ts.ScriptTarget.Latest, true);
const members=ast.statements.filter(ts.isClassDeclaration).flatMap(d=>[...d.members]);
const methods = ['batchPingVisibleNodes','flushPingBatch','ensureProbeAdmission','clearScreeningPublishTimer','clearScreeningReport','cancelScreeningProbes','cancelSmartScreening','selectNode'].map(name=>{
  const method=members.find(m=>m.name?.getText(ast)===name);
  assert.ok(method,name);
  return method.getText(ast);
});
const transpiled=ts.transpileModule('class BatchUI {\n'+methods.join('\n')+'\n}', {
  compilerOptions:{target:ts.ScriptTarget.ES2021,module:ts.ModuleKind.CommonJS}
}).outputText;
const UI=Function('env','const {ProxyRuntimeState,DIRECT_PREWARM_BATCH_GAP_MS, DelayBatchCollector, runBoundedBatch, applyDelaysToNodes, formatBatchPingSummary, PROBE_OFFLINE, buildIdleScreeningProgress}=env;\n'+transpiled+'\nreturn BatchUI;')({...helpers,PROBE_OFFLINE,buildIdleScreeningProgress:()=>({phase:'idle',completed:0,total:0,qualifiedCount:0,message:''}),ProxyRuntimeState:{IDLE:'idle',RUNNING:'running',ERROR:'error'}});
const node=(name,i)=>({name,airport:'fixture',type:'ss',port:8000+i,server:'stub-'+i+'.reserved.test',
  regionCode:name.slice(0,2),regionLabel:'',lines:[],alive:false,delayMs:-1});
const list=Array.from({length:220},(_,i)=>node((i<100?'US':i<140?'JP':i<180?'SG':'HK')+' '+String(i).padStart(3,'0'),i));
const fast='SG 179';
const delay=n=>n===fast?12:n.startsWith('US')?280:120+Number(n.slice(3))%30;
const fixture=async(chained=false)=>{
  const m=await managerFixture();
  let nodes=list.slice();
  m.mode=m.snapshot.mode=chained?ProxyMode.CHAINED:ProxyMode.STANDARD;
  m.snapshot.activeNode='';
  m.getLoadedNodes=()=>nodes;
  m.scheduleValidatedPoolSave=m.persistStickyState=()=>{};
  const events={flushed:0,notices:[],calls:[],writes:[],updates:0,settles:0,indexes:new Set()};
  const record=m.recordMeasuredDelay.bind(m);
  m.recordMeasuredDelay=(name,value,indexes)=>{
    assert.ok(indexes?.byName instanceof Map,'one shared node index');
    events.indexes.add(indexes);
    events.writes.push([name,value]);record(name,value,indexes);
  };
  m.putSelection=async()=>{throw Error('measurement must never write a selection');};
  const ui=Object.assign(new UI(),{
    proxyManager:m,nodes,disposed:false,batchTesting:false,autoSelecting:false,subs:null,
    ensureProbeAdmission:async()=>true,
    cancelDirectPrewarm:()=>{events.preempted=(events.preempted||0)+1;},
    scheduleDirectPrewarm:ms=>{events.resumed=ms;},shouldStartDirectPrewarm:()=>false,
    toast:msg=>events.notices.push(msg),publish:()=>events.updates++,
    refreshProxyData:()=>events.flushed++,
    replenishChainedPoolAfterBatchPass:async()=>{events.settles++;return false;}
  });
  return {m,ui,events,replace(){nodes=nodes.slice();}};
};
(async()=>{
  const {m,ui,events}=await fixture();
  const plan=await m.getProbeTargets(true);
  assert.equal(plan.length,220);
  assert.equal(new Set(plan).size,220);
  assert.deepEqual(plan.slice(0,3),['HK 180','JP 100','SG 140']);
  assert.ok(plan.slice(0,120).every(n=>!n.startsWith('US')));
  assert.ok(plan.slice(120).every(n=>n.startsWith('US')));
  assert.ok(plan.includes(fast));
  assert.equal((await m.getProbeTargets()).length,60,'bounded automatic comparison');
  let active=0,peak=0;
  m.probeDelay=async(name,url,timeout,cache)=>{
    assert.equal(cache,false);assert.equal(url,PRIMARY_PROBE_URL);
    assert.equal(timeout,3250,'manual batch probes reserve a 5 s shared deadline');
    events.calls.push(name);active++;peak=Math.max(active,peak);
    await Promise.resolve(); active--;return delay(name);
  };
  await ui.batchPingVisibleNodes();
  assert.deepEqual(events.calls,plan);
  assert.equal(peak,8);assert.equal(active,0);
  assert.equal(events.writes.length,220);assert.equal(events.indexes.size,1);
  assert.equal(m.getMeasuredDelays().get(fast),12);
  assert.equal((await m.getProbeTargets())[0],fast,'a late measured route can participate in the next race');
  assert.equal(ui.batchTesting,false);
  assert.equal(events.settles,1);
  assert.equal(events.preempted,1);
  assert.ok(events.updates<20,'rapid replies must not publish per node');
  assert.equal(events.notices.at(-1),helpers.formatBatchPingSummary(220,220));
  // A manual tap preempts every page-owned background pass synchronously and
  // enters the manager selection path without waiting for old scan promises.
  const priority=await fixture();
  const order=[];
  priority.ui.cancelBatchScan=()=>order.push('batch');
  priority.ui.screeningToken={cancel:()=>order.push('screen-token')};
  priority.ui.screeningProbeCancels=new Set([()=>order.push('screen-probe')]);
  priority.ui.cancelDirectPrewarm=()=>order.push('prewarm');
  priority.m.selectNode=async()=>{order.push('select');return true;};
  await priority.ui.selectNode('group','node');
  assert.deepEqual(order,['batch','screen-token','screen-probe','prewarm','select']);
  console.log('PASS manual tap cancels owned scans before zero-wait route selection');
  console.log('PASS full manual scan: 220/220, nearby first, peak='+peak+', index builds='+events.indexes.size+
    ', publishes='+events.updates+', fastest=12ms (synthetic)');
  for(const invalidation of ['network','manual','subscription','stop','background','dispose','kernel','route']){
    const f=await fixture();let release;
    const waiting=new Promise(resolve=>{release=resolve;});
    f.m.probeDelay=async(name)=>{ f.events.calls.push(name);await waiting;return 30; };
    const work=f.ui.batchPingVisibleNodes();
    for(let i=0;i<25&&f.events.calls.length<8;i++)await Promise.resolve();
    assert.equal(f.events.calls.length,8,invalidation);
    if(invalidation==='network')f.m.networkHandoffEpoch++;
    if(invalidation==='kernel')f.m.standbyProbeGeneration++;
    if(invalidation==='route')f.m.selectionRevision++;
    if(invalidation==='manual')f.m.manualSelectionRevision++;
    if(invalidation==='subscription')f.replace();
    if(invalidation==='stop')await f.ui.batchPingVisibleNodes();
    if(invalidation==='background')f.m.appForeground=false;
    if(invalidation==='dispose')f.ui.disposed=true;
    release();await work;
    assert.equal(f.events.calls.length,8,invalidation);
    assert.equal(f.events.writes.length,0,invalidation);
    assert.equal(f.events.settles,0,invalidation);
    assert.equal(f.ui.batchTesting,false);
    assert.equal(f.m.manualProbePasses,0);
    const reasons={network:'网络已切换',manual:'已手动选择节点',subscription:'订阅节点已更新',
      background:'应用已切到后台',kernel:'测速服务已切换',route:'代理出口已调整'};
    if(reasons[invalidation])assert.equal(f.ui.batchTestStatusText,reasons[invalidation]+'，已测 0/220');
  }
  // A dismissible system toast must not be the only record of a failed
  // admission. Inspect the last published snapshot while the tab stays open.
  for(const reason of ['standby','transition','error','empty','exception','stop','pass']){
    const f=await fixture(), states=[];
    f.ui.publish=()=>states.push([f.ui.batchTesting,f.ui.batchTestStatusText]);
    f.ui.proxySnapshot={state:reason==='transition'?'starting':reason==='error'?'error':'idle'};
    delete f.ui.ensureProbeAdmission;
    let unlock;
    f.m.ensureStandbyProbeKernelReady=()=>new Promise(resolve=>{unlock=resolve;});
    f.m.isStandbyProbeActive=()=>false;
    if(reason==='exception')f.m.prepareManualProbeScan=async()=>{throw Error('fixture');};
    if(reason==='empty')f.m.getProbeTargets=async()=>[];
    if(reason==='pass'){
      f.m.getProbeTargets=async()=>['SG 179','JP 100'];
      f.m.probeDelay=async()=>31;
    }
    const work=f.ui.batchPingVisibleNodes();
    assert.deepEqual(states[0],[true,'正在准备测速…']);
    if(reason==='stop')await f.ui.batchPingVisibleNodes();
    if(unlock)unlock(reason!=='standby'&&reason!=='stop');
    await work;
    const expected={standby:'暂无可测速订阅或内核启动失败',transition:'代理正在切换，请稍后重试',
      error:'代理异常，请恢复后重试',empty:'暂无可测速节点',exception:'测速未完成，请稍后重试',stop:'测速已停止',
      pass:helpers.formatBatchPingSummary(2,2)}[reason];
    assert.deepEqual(states.at(-1),[false,expected],reason+' must finish with an honest caption');
    if(reason==='stop')assert.deepEqual(f.events.notices,[]);
    else assert.deepEqual(f.events.notices,[expected]);
    if(reason==='pass')assert.ok(states.some(([active,text])=>active&&text.includes('0/2')));
    assert.equal(f.ui.batchStopRequested,false);
  }
  console.log('PASS manual progress, standby rejection, transition, runtime error, empty plan, exception and cancellation while preparing');
  // A destroyed NetworkKit request need not ever settle. Exercise the real
  // controller, including a simultaneous delay owned by another UI action.
  const {http}=require('@kit.NetworkKit');
  http.RequestMethod={GET:'GET',PUT:'PUT',HEAD:'HEAD'};
  http.HttpDataType={STRING:0};
  const tick=()=>new Promise(resolve=>setImmediate(resolve));
  for(const reason of ['delays','secondary','catalogue','standby','hidden','dispose']){
    const f=await fixture(reason==='catalogue');
    const requests=[];
    http.createHttp=()=>{
      const record={destroyed:0};
      return {request(url,options){
        record.delay=url.includes('/delay?');record.timeout=options.readTimeout;
        requests.push(record);
        return new Promise((ok,fail)=>{record.ok=ok;record.fail=fail;});
      },destroy(){record.destroyed++;}};
    };
    if(reason==='standby'){
      delete f.ui.ensureProbeAdmission;
      f.ui.proxySnapshot={state:'idle'};
      f.m.ensureStandbyProbeKernelReady=()=>new Promise(ok=>{f.unlock=ok;});
      f.m.isStandbyProbeActive=()=>true;
    }
    const sibling=f.m.probeDelay('JP sibling',PRIMARY_PROBE_URL,1000,false);
    let settled=false;
    const work=f.ui.batchPingVisibleNodes().then(()=>{settled=true;});
    await tick();
    if(reason==='secondary'){
      for(const req of requests.slice(1))req.ok({responseCode:504,result:''});
      await tick();
    }
    const expected={delays:7,secondary:14,catalogue:1,standby:0,hidden:7,dispose:7}[reason];
    assert.equal(requests.length,expected+1,reason);
    if(reason==='catalogue')assert.equal(requests[1].delay,false);
    if(reason==='dispose')f.ui.disposed=true;
    if(reason==='hidden'||reason==='dispose')f.ui.cancelBatchScan();
    else await f.ui.batchPingVisibleNodes();
    await tick();
    console.log('MEASURE stop '+reason+' active='+f.ui.batchTesting+' closed='+requests.slice(1).filter(r=>r.destroyed).length+'/'+expected);
    assert.equal(settled,true,reason+' did not finish before network response');
    assert.equal(f.ui.batchTesting,false);assert.equal(f.ui.cancelBatchScan,null);
    assert.equal(f.ui.batchTestStatusText,'测速已停止');
    assert.equal(f.m.pendingNetworkProbes.size,1);assert.equal(requests[0].destroyed,0);
    assert.ok(requests.slice(1).every(r=>r.destroyed===1));
    if(f.unlock)f.unlock(true);
    requests.slice(1).forEach((r,i)=>i%2?r.fail(Error('late')):r.ok({responseCode:200,result:'{"delay":16}'}));
    requests[0].ok({responseCode:200,result:'{"delay":113}'});
    assert.equal(await sibling,113);await work;await tick();
    assert.equal(f.m.pendingNetworkProbes.size,0);assert.equal(f.events.writes.length,0);
    assert.ok(requests.every(r=>r.destroyed===1));assert.equal(requests.length,expected+1);
    assert.ok(f.events.notices.every(msg=>msg==='测速已停止'));
  }
  assert.match(source,/this\.pageVisible = false;\s*this\.cancelBatchScan\?\.\(\);/);
  assert.match(source,/this\.disposed = true;[\s\S]*?this\.cancelBatchScan\?\.\(\);/);
  for(const needed of [true,false]){
    const f=await fixture();f.ui.pageVisible=true;f.ui.shouldStartDirectPrewarm=()=>needed;
    f.m.getProbeTargets=async()=>['JP 100'];f.m.probeDelay=async()=>121;
    await f.ui.batchPingVisibleNodes();
    assert.equal(f.events.preempted,1);
    assert.equal(f.events.resumed,needed?helpers.DIRECT_PREWARM_BATCH_GAP_MS:undefined);
    assert.equal(f.m.manualProbePasses,0);
  }
  // Reproduce the long interrupted scan without touching real providers. Eight
  // requests are in flight at the cut. Only their *accepted* predecessors count.
  async function interruptedPass(f, goal, cut) {
    const arrivals=[];
    f.m.probeDelay=async name=>{
      f.events.calls.push(name);
      if(f.events.calls.length<=goal)return 43;
      return new Promise(ok=>arrivals.push(ok));
    };
    const job=f.ui.batchPingVisibleNodes();
    await tick();
    assert.equal(arrivals.length,8);
    if (cut==='network') f.m.beginNetworkChange(false);
    else if (cut==='stop') await f.ui.batchPingVisibleNodes();
    else if (cut==='hidden') { f.ui.cancelBatchScan(); f.m.setAppForeground(false); }
    else throw Error('bad interruption');
    arrivals.forEach(ok=>ok(23));await job;await tick();
    assert.equal(f.ui.batchTesting,false);assert.equal(f.m.manualProbePasses,0);
    assert.equal(f.events.writes.length,goal,'late packets cannot count as completed');
    assert.equal(f.events.calls.length,goal+8,'no automatic restart');
  }
  for (const cut of ['network','stop','hidden']) {
    const f=await fixture(), names=(await f.m.getProbeTargets(true)).slice(0,202);
    f.m.getProbeTargets=async()=>names.slice();
    await interruptedPass(f,175,cut);
    if(cut==='network') {
      assert.equal(f.m.getMeasuredDelays().size,0,'historical observations stay outside live routing');
      f.m.snapshot.networkTransitionPending=false;f.m.snapshot.verifiedExitReady=true;
    }
    if(cut==='hidden')f.m.setAppForeground(true);
    f.events.calls.length=0;
    f.m.probeDelay=async name=>{f.events.calls.push(name);return 71;};
    const progress=[];f.ui.publish=()=>progress.push(f.ui.batchTestStatusText);
    await f.ui.batchPingVisibleNodes();await tick();
    console.log('MEASURE resume '+cut+' accepted=175/202 next='+f.events.calls.length);
    assert.equal(f.events.calls.length,27,'must request just the remaining routes');
    assert.ok(progress.some(text=>text.includes('175/202')),'the first visible count must carry over');
    assert.equal(new Set(f.events.writes.map(row=>row[0])).size,202);
    assert.equal(f.events.writes.length,202);assert.equal(f.m.manualProbePasses,0);
    if(cut==='network') {
      assert.equal(f.m.getMeasuredDelays().size,27);
      assert.equal(f.events.settles,0,'no mixed-network pool admission');
    }
    assert.ok(f.ui.batchTestStatusText.includes('202'));
    f.events.calls.length=0;await f.ui.batchPingVisibleNodes();
    assert.equal(f.events.calls.length,202,'a new explicit tap after completion starts a fresh pass');
  }
  // Checkpoints must also survive an ability restart. In particular, a
  // controller outages (-2) and timeouts (-1) both need another attempt.
  const db=new Map();const writes=[];
  const prefs={getString:(k,fallback)=>db.get(k)??fallback,
    async putStringDurable(k,v){writes.push(v);db.set(k,v);},
    putString(){throw Error('prefer durable writes');}};
  const cold=await fixture();const subset=['HK 180','SG 179','JP 100','US 000'];
  cold.m.manualProgress.attach(prefs);cold.m.getProbeTargets=async()=>subset;
  cold.m.probeDelay=async n=>n===subset[0]?57:n===subset[1]?-1:PROBE_OFFLINE;
  await cold.ui.batchPingVisibleNodes();await tick();
  assert.equal(cold.m.manualProbeResumeText(),'已测 1/4');
  assert.ok(writes.length>=1&&writes.length<=2,'coalesce checkpoint writes');
  const saved=writes.at(-1);assert.ok(saved.length>0);
  assert.doesNotMatch(saved,/fixture|reserved|stub-|HK 180|SG 179|JP 100|US 000|wifi|https?:/);
  const restart=await fixture();restart.m.manualProgress.attach(prefs);
  assert.equal(restart.m.manualProbeResumeText(),'已测 1/4');
  restart.m.getProbeTargets=async()=>subset.slice().reverse();
  restart.m.probeDelay=async n=>{restart.events.calls.push(n);return 60;};
  await restart.ui.batchPingVisibleNodes();await tick();
  assert.deepEqual(restart.events.calls,[subset[3],subset[2],subset[1]]);
  assert.equal(restart.m.manualProbeResumeText(),'');assert.equal(writes.at(-1),'');
  const smaller=await fixture();smaller.m.manualProgress.attach({getString:()=>saved,putStringDurable:async()=>{}});
  smaller.m.getProbeTargets=async()=>subset.slice(0,2);
  smaller.m.probeDelay=async n=>{smaller.events.calls.push(n);return 13;};
  await smaller.ui.batchPingVisibleNodes();
  assert.equal(smaller.ui.batchTestStatusText,'本轮新测 1/1 · 累计已测 2/2 · 本次可用 1/1');
  assert.deepEqual(smaller.events.calls,[subset[1]]);assert.equal(smaller.m.manualProbeResumeText(),'');
  const changed=await fixture();changed.m.manualProgress.attach({getString:()=>saved,putStringDurable:async()=>{}});
  changed.m.getProbeTargets=async()=>subset;
  const revised=list.map(row=>row.name===subset[0]?{...row,lines:['  server: rotated.example.test']}:row);
  changed.m.getLoadedNodes=()=>revised;
  changed.m.probeDelay=async n=>{changed.events.calls.push(n);return 77;};
  await changed.ui.batchPingVisibleNodes();
  assert.deepEqual(changed.events.calls,subset,'changed route cannot inherit same-name coverage');
  const broken=await fixture();
  for(const invalid of ['not json', '{}', '[]', '[null]', saved.replace(/"delay":57/, '"delay":-2'),
    saved.replace(/"delay":57/, '"delay":-1'), saved.replace(/"delay":57/, '"delay":0'),
    saved.replace(/"updated":\d+/, '"updated":0'),saved.replace(/"total":4/, '"total":1')]){
    broken.m.manualProgress.attach({getString:()=>invalid});assert.equal(broken.m.manualProbeResumeText(),'');
  }
  broken.m.manualProgress.attach({getString:()=>'',putStringDurable:async()=>{throw Error('disk');}});
  broken.m.getProbeTargets=async()=>subset;
  broken.m.probeDelay=async n=>n===subset[0]?57:PROBE_OFFLINE;
  await broken.ui.batchPingVisibleNodes();await tick();
  assert.match(broken.m.manualProbeResumeText(),/已测 1\/4.*仅本次运行保留/);
  broken.m.probeDelay=async n=>{broken.events.calls.push(n);return 80;};
  await broken.ui.batchPingVisibleNodes();assert.deepEqual(broken.events.calls,subset.slice(1));
  // Two independent interruptions must advance the cursor without resetting
  // on a new network, and a renamed landing must invalidate two-hop results.
  const repeated=await fixture();const targets=(await repeated.m.getProbeTargets(true)).slice(0,202);
  repeated.m.getProbeTargets=async()=>targets;
  for(const [batch,goal] of [[73,73],[102,175]]) {
    repeated.events.calls=[];repeated.events.writes=[];
    await interruptedPass(repeated,batch,'network');
    assert.equal(repeated.m.manualProbeResumeText(),'已测 '+goal+'/202');
    repeated.m.snapshot.networkTransitionPending=false;repeated.m.snapshot.verifiedExitReady=true;
  }
  repeated.events.calls=[];repeated.m.probeDelay=async n=>{repeated.events.calls.push(n);return 30;};
  await repeated.ui.batchPingVisibleNodes();assert.deepEqual(repeated.events.calls,targets.slice(175));
  const linked=await fixture(true);const chained=subset.map(n=>formatLandingChainName('fixture',n));
  let landing='a.example.test';linked.m.settings={getCached:()=>({chainAdvanced:{enabled:true,landing:{server:landing}}})};
  linked.m.getProbeTargets=async()=>chained;
  linked.m.probeDelay=async n=>n===chained[0]?75:PROBE_OFFLINE;
  await linked.ui.batchPingVisibleNodes();assert.equal(linked.m.manualProbeResumeText(),'已测 1/4');
  landing='b.example.test';assert.equal(linked.m.manualProbeResumeText(),'');
  linked.m.probeDelay=async n=>{linked.events.calls.push(n);return 88;};
  await linked.ui.batchPingVisibleNodes();assert.deepEqual(linked.events.calls,chained);
  console.log('PASS restart, timeout vs unavailable, repeated cuts, private durable storage, bad data, source and landing changes');
  // The OS may apply moderate/critical pressure between onPageHide and
  // onPageShow. It must never convert active, failed or untested rows to an
  // empty persisted pool. Verify both fresh and previously restored samples.
  const background=await fixture();const bg=background.m;
  const catalogue=bg.getLoadedNodes();
  const counted=await bg.prepareManualProbeScan(()=>false);
  bg.probeDelay=async name=>name===counted.targets[171]?-1:53;
  for(const name of counted.targets.slice(0,172))await counted.measure(name);
  counted.finish();
  const priorName=counted.targets[0];
  bg.restoredPoolNames.add(priorName);
  const savedPool=bg.validatedPool.exportJson();
  const beforeList=Array.from(bg.getMeasuredDelays());
  assert.equal(beforeList.length,172);
  const beforeProgress=bg.manualProbeResumeText();assert.equal(beforeProgress,'已测 171/220');
  for(let round=0;round<3;round++){
    bg.setAppForeground(false);
    if (typeof bg.trimMemoryCaches==='function')bg.trimMemoryCaches();else bg.trimDisposableCaches();
    bg.setAppForeground(true);
    const next=bg.getMeasuredDelays();
    const priorSamples=JSON.parse(bg.validatedPool.exportJson()).samples.length;
    console.log('MEASURE background round='+round+' catalogue='+bg.getLoadedNodes().length+
      ' measured='+next.size+' saved='+priorSamples);
    assert.equal(bg.getLoadedNodes(),catalogue,'subscription catalogue stays loaded');
    assert.equal(next.size,172,'background must retain all 172 tested rows');
    assert.equal(priorSamples,171,'pressure cannot evict earlier successful results');
    assert.equal(bg.validatedPool.exportJson(),savedPool);
    assert.ok(bg.restoredPoolNames.has(priorName));
    assert.deepEqual(Array.from(next),beforeList);
    assert.equal(next.get(counted.targets[171]),0,'confirmed timeout survives');
    assert.equal(next.has(counted.targets[172]),false,'unmeasured is distinct from timeout');
    assert.equal(bg.manualProbeResumeText(),beforeProgress);
  }
  const resumedPlan=await bg.prepareManualProbeScan(()=>false);
  assert.equal(resumedPlan.remaining.length,49);resumedPlan.finish();
  console.log('PASS 3 background/pressure/return cycles preserve the catalogue, prior results, timeout and remaining work');
  const partial=await fixture();
  partial.m.getProbeTargets=async()=>['HK 180','SG 179','JP 100'];
  partial.m.probeDelay=async(n,url)=>{
    partial.events.calls.push([n,url]);
    return n==='HK 180'?PROBE_OFFLINE:n==='SG 179'&&url===FALLBACK_PROBE_URL?24:-1;
  };
  await partial.ui.batchPingVisibleNodes();
  assert.equal(partial.events.calls.length,5);
  assert.equal(partial.events.writes.length,2);
  assert.ok(partial.events.notices.at(-1).includes('未完成 1'));
  assert.equal(partial.events.settles,0);
  const chain=await fixture(true);
  const route=formatLandingChainName('fixture','SG 179');
  chain.m.fetchGroupMembers=async()=>[route,'DIRECT','SG 179'];
  chain.m.probeDelay=async n=>{chain.events.calls.push(n);return 97;};
  await chain.ui.batchPingVisibleNodes();
  assert.deepEqual(chain.events.calls,[route]);
  assert.deepEqual(chain.events.writes,[[route,97]]);
  assert.equal(chain.m.getMeasuredDelays().get(fast),97);
  const empty=await fixture();
  empty.ui.subs={list:()=>[]};
  empty.ui.ensureProbeAdmission=()=>{throw Error('empty source must not start the kernel');};
  await empty.ui.batchPingVisibleNodes();
  assert.deepEqual(empty.events.notices,['请先添加订阅']);
  console.log('PASS cancellation, eight stale-result guards, offline separation, fallback, landing-only and empty state');
})().catch(err=>{console.error(err.stack);process.exitCode=1;}).finally(()=>NetworkWatcher.stop());
