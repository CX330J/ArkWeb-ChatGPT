'use strict';
// Run the shipping view model and recovery callbacks with synthetic state.
// Theme and localization functions are irrelevant for action availability.
const assert=require('node:assert/strict');
const path=require('node:path');
const fs=require('node:fs');
const ts=require(process.env.ARKWEB_TYPESCRIPT||'D:/DevEco Studio/tools/ohpm/node_modules/typescript');
const read=name=>fs.readFileSync(path.resolve(__dirname,'../entry/src/main/ets/'+name+'.ets'),'utf8').replace(/\r/g,'');
const view=read('ui/proxy/ProxyTabView'), list=read('ui/proxy/NodeExplorerView');
const chain=read('ui/advanced/ChainedProxyCard'), filter=read('ui/advanced/SmartFilterPanel');
const pool=read('ui/advanced/PoolTargetCard'), shell=read('app/ShellPanels');
// ArkUI's by-value builder parameters can retain the first projection. The
// actual buttons, progress and terminal summary must all observe the new prop.
assert.match(view,/ProxyHeroCard\(\{\s*model: this\.heroCardModel\(\)/);
assert.match(view,/@Prop model: HeroCardModel;/);
for(const key of ['batchLabel','autoSelectLabel','toggleLabel','progressText','idleSummary']){
  assert.ok(view.includes(`Text(this.model.${key})`),key);
}
assert.doesNotMatch(view,/this\.(?:heroCard|subscriptionBar|subscriptionBarContent|autoScheduleCard)\(this\./);
assert.match(view,/Text\(this\.subscriptionDisplayName\(\).*this\.subscriptionNodeCount\(\)/);
const from=view.indexOf('  private heroCardModel():');
assert(from>=0);
const method=view.slice(from,view.indexOf('\n  }',from)+4);
const state={IDLE:0,RUNNING:1,STARTING:2,STOPPING:3};
const blank=()=>'', theme={neutralSurfaceAlt:blank,neutralText:blank,danger:blank};
const deps={ProxyRuntimeState:state,ProxyMode:{DIRECT:'direct'},ProxyUiColors:theme,
  hasVerifiedProxyRoute:s=>!!s.verifiedExitReady,delayStatusFill:blank,resolveHeroProxyStateText:blank,
  heroModeLabel:blank,heroNodeText:blank,formatDelayText:blank,readableForegroundOn:blank,formatByteSize:blank,
  stripInvisibleTwFlag:blank,toUserFacingProxyError:blank,heroStateColor:blank,SELECTION_BUSY_ERROR:'busy'};
const Factory=Function(...Object.keys(deps),ts.transpileModule('class View {\n'+method+'\n}',{
  compilerOptions:{target:ts.ScriptTarget.ES2021}}).outputText+';return View')(...Object.values(deps));
const v=Object.assign(new Factory(),{subscriptions:[],nodes:[],autoSelecting:false,batchTesting:false,
  batchTestStatusText:'',heroCache:null,progressStatusText:blank,heroChainedConfigured:()=>false,
  snapshot:{traffic:{activeConnections:0},state:state.IDLE,mode:'direct',lastError:'',activeDelayMs:-1,activeNode:''}});
function check(auto,batch){
  const model=v.heroCardModel();
  assert.equal(model.canAutoSelect??(model.running&&!model.busy),auto);
  assert.equal(model.canBatchTest,batch);
}
check(false,false);
v.subscriptions=[{id:'demo'}];check(false,true);
v.subscriptions=[];check(false,false);
v.nodes=[{name:'sample'}];check(false,true);
v.snapshot.state=state.RUNNING;v.snapshot.mode='standard';check(true,true);
v.autoSelecting=true;check(false,false);
v.autoSelecting=false;v.batchTesting=true;check(false,true);
v.nodes=[];check(false,true);
assert.equal(v.heroCardModel().batchAccessibility,'停止测速');
v.progressStatusText=()=>v.batchTestStatusText;
v.batchTestStatusText='正在测速 (本轮新测 3/220 · 已有记录 0/220)…';
assert.equal(v.heroCardModel().progressText,v.batchTestStatusText);
assert.equal(v.heroCardModel().idleSummary,'');
v.batchTesting=false;v.batchTestStatusText='测速已停止';
assert.equal(v.heroCardModel().idleSummary,v.batchTestStatusText);
assert.equal(v.heroCardModel().batchLabel,'测速');
v.nodes=[{name:'sample'}];v.batchResumeText='已测 175/202';v.batchTestStatusText='';
assert.equal(v.heroCardModel().batchLabel,'继续测速');
assert.equal(v.heroCardModel().batchAccessibility,'继续测速，已测 175/202');
assert.equal(v.heroCardModel().idleSummary,'已测 175/202');
v.nodes=[];v.batchResumeText='';
v.batchTesting=false;v.snapshot.state=state.IDLE;check(false,false);
assert.match(view,/if \(this\.subscriptions\.length > 0\) \{\s*GhostButton\(\{\s*label: this\.subscriptions\.length > 1 \? '全部刷新' : '刷新'/);
assert.match(list,/if \(this\.nodes\.length > 0\) \{\s*Button\('显示全部节点'/);
assert.match(list,/Button\(this\.nodes\.length === 0 \? '管理订阅'/);
const callback=view.match(/onRequestAutoScreen: \(\): void => \{([\s\S]*?)\n\s*\},/)[1];
const events=[];
const handler=Function(callback);
const model={nodes:[],onManageSubscriptions:()=>events.push('subscriptions'),onRequestAutoScreen:()=>events.push('measure')};
handler.call(model);model.nodes=[{}];handler.call(model);
assert.deepEqual(events,['subscriptions','measure']);
assert.match(shell,/onRequestAutoScreen: \(\): void => \{\s*this\.coordinator\?\.batchPingVisibleNodes\(\)/);
assert.doesNotMatch(chain,/label: '(候选池容量|容灾池大小)'|this\.config\.fallbackPoolSize = clampInt/);
assert.match(chain,/label: '连续故障阈值'/);
assert.match(pool,/后台自动补池/);
assert.match(filter,/if \(this\.hasPendingResult && this\.topNodes\.length === 0\)/);
assert.match(filter,/原生 \/ 家宽标签/);
assert.match(view,/Text\('巡检间隔'\)/);
console.log('PASS 9 action states, cached-empty transitions, recovery actions, one target and no duplicate first-result action');

// Exercise one mounted header across state updates. Capturing the first
// isOn value in a builder makes the reverse tap look like a duplicate.
const hub=read('ui/hub/ControlHubSheet');
const change=hub.match(/\.onChange\(\(isOn: boolean\) => \{([\s\S]*?)\n\s*\}\)/);
assert.ok(change,'native proxy switch handler');
const js=ts.transpileModule('function change(isOn: boolean){'+change[1]+'}',{compilerOptions:{target:ts.ScriptTarget.ES2021}}).outputText;
const toggle=Function('ProxyRuntimeState','isRunning',js+';return change;')(state,false);
const actions=[];
const mounted={proxySnapshot:{state:state.IDLE},onToggleProxy:on=>actions.push(on)};
for (const [next,on] of [[state.IDLE,false],[state.IDLE,true],[state.STARTING,true],[state.STARTING,false],
  [state.RUNNING,true],[state.RUNNING,false],[state.STOPPING,false],[state.STOPPING,true],
  [state.IDLE,false],[state.IDLE,true]]){
  mounted.proxySnapshot={state:next};toggle.call(mounted,on);
}
assert.deepEqual(actions,[true,false,true]);
assert.match(hub,/isOn: this\.proxySnapshot\.state === ProxyRuntimeState\.RUNNING/);
assert.match(hub,/Text\(this\.proxyStatusText\(\)\)/);
assert.match(hub,/\.enabled\(this\.proxySnapshot\.state !== ProxyRuntimeState\.STARTING\s*&& this\.proxySnapshot\.state !== ProxyRuntimeState\.STOPPING\)/);
assert.doesNotMatch(hub,/this\.proxyBar\(this\.|this\.updateBanner\(this\./);
console.log('PASS an open control hub accepts both toggle directions and ignores stale transition callbacks');
