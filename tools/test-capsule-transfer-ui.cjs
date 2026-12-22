'use strict';
// Run the shipped event handlers with synthetic metadata. Never open a device profile.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const read = f => fs.readFileSync(path.join(__dirname, '../entry/src/main/ets', f + '.ets'), 'utf8').replace(/\r\n/g, '\n');
const panel = read('ui/hub/CapsuleBackupPanel');
const coordinator = panel.match(/import lazy \{ (\w+Coordinator) \} from '\.\.\/\.\.\/app\//)[1];
const app = read('app/' + coordinator);
const omni = app.includes('private captureService(') || app.includes('private async captureService(');
const slice = (source, start, end) => {
  const a = source.indexOf(start), b = source.indexOf(end, a + start.length);
  assert.ok(a !== -1 && b > a, start);
  return source.slice(a, b);
};
function compile(body, env) {
  const code = ts.transpileModule('class View {\n' + body + '\n}', {reportDiagnostics:true,
    compilerOptions:{target:ts.ScriptTarget.ES2022, module:ts.ModuleKind.None}});
  assert.deepEqual(code.diagnostics, []);
  return Function(...Object.keys(env), code.outputText + '\nreturn View;')(...Object.values(env));
}
function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return {promise, resolve};
}
const fixture = {id:'one', name:'Fixture', serviceId:'muse', isIncognito:false};
const second = {...fixture, id:'two', serviceId:'gemini'};
const hidden = {...fixture, id:'private', isIncognito:true};
const data = [fixture, second, hidden];
const descriptions = data.slice(0,2).map(({id,name,serviceId}) => ({id,name,service:serviceId}));
const ok = () => true;
async function accountBoundary() {
  const Controller = compile(slice(app, '  listBackupAccounts()', '  async switchProfile('),
    {OMNI_SERVICES:[{id:'muse'},{id:'gemini'}]});
  const calls = [];
  const c = Object.assign(new Controller(), {
    initialized:true, disposed:false, switching:false, profileTransferBusy:false, activeProfile:fixture,
    cookieJarRestoreHealthy:true, controller:{}, museLoadCompleted:true, geminiLoadCompleted:true,
    privateProfiles:new Map(), blockedServices:new Set(), controllers:new Map([['muse',{}],['gemini',{}]]),
    profileForSlot:id => data.find(p=>p.serviceId===id),
    repo:{listProfiles:()=>data, getActiveProfile:()=>fixture, activeForService:id=>data.find(p=>p.serviceId===id),
      exportPortableProfiles:async ids=>{ calls.push(['export',...ids]);return 'synthetic'; },
      importPortableProfiles:async ()=>{ calls.push(['restore']);return 1; }, loadVaultStrict:async()=>null},
    isolator:{captureActiveProfile:async(id,url,run,loaded,strict)=>{
      assert.ok(loaded && strict); calls.push(['capture',id]);
    }}, captureService:async(id,user)=>calls.push(['capture',user.id]),
    refreshProfiles:()=>calls.push(['refresh']),publish:()=>calls.push(['publish'])
  });
  assert.deepEqual(c.listBackupAccounts().map(row=>row.id),['one','two']);
  assert.deepEqual(Object.keys(c.listBackupAccounts()[0]).sort(),['id','name','service']);
  assert.deepEqual(calls,[]);
  for (const ids of [[],['one','one'],['private'],['unknown']]) await assert.rejects(c.exportBackupAccounts(ids, ok));
  await assert.rejects(c.exportBackupAccounts(['one'],()=>false));
  assert.deepEqual(calls,[]);
  await c.exportBackupAccounts(['two'], ok);
  assert.deepEqual(calls.splice(0),omni ? [['capture','two'],['export','two']] : [['export','two']]);
  await c.exportBackupAccounts(['one'],ok);
  assert.deepEqual(calls.splice(0),[['capture','one'],['export','one']]);
  if (omni) c.privateProfiles.set('muse',hidden); else c.activeProfile=hidden;
  await c.exportBackupAccounts(['one'],ok);
  assert.deepEqual(calls.splice(0),[['export','one']]);
  if (omni) { c.privateProfiles.clear();c.blockedServices.add('muse'); } else {
    c.activeProfile=fixture;c.cookieJarRestoreHealthy=false;
  }
  await assert.rejects(c.exportBackupAccounts(['one'],ok));
  assert.ok(!c.profileTransferBusy);
  c.switching=true;
  await assert.rejects(c.importBackupAccounts('muse','synthetic'));
  assert.deepEqual(c.listBackupAccounts(),[]);
  c.switching=false;
  assert.equal(await c.importBackupAccounts('muse','synthetic'),1);
  assert.deepEqual(calls.splice(0),[['restore'],['refresh'],['publish']]);
  assert.equal(c.activeProfile,fixture);
  assert.ok(!c.profileTransferBusy);
  console.log('PASS explicit managed selection, scoped capture, no live incognito, stable active profile');
}
async function events() {
  const calls = [], toasts = [], dialogs = [];
  const service = {listBackupAccounts:()=>descriptions, exportBackupAccounts:async ids=>{
    calls.push(['accounts',...ids]); return 'synthetic'; }, importBackupAccounts:async()=>1};
  const transfer = {snapshot:{},accountCount:1,source:'muse'};
  let pendingFile = null, conflicts = 0, choice = 0, wait = null;
  const env = { [coordinator]:{peekShared:()=>service}, ProxyDiagnostics:{count:()=>0},
    curves:{responsiveSpringMotion:()=>({})}, animateAt120Hz:(_ctx,_ms,_curve,fn)=>fn(),
    DROPDOWN_ANIM_MS:200, PORTABLE_VERSION:4, validCapsulePassword:s=>s.length>=8,
    ProxyUiColors:{primary:()=>''}, openCapsule:async()=>pendingFile,
    exportCapsule:async(_ctx,_pwd,accounts,alive)=>{assert.ok(alive());calls.push(['save',accounts]);return true;},
    unlockPortableBackup:async()=>transfer, decryptCapsuleSnapshot:async()=>({}),
    previewCapsuleRestore:async(_ctx,incoming)=>({incoming,conflicts,added:2,changed:true}),
    scheduleCapsuleRestore:async(_ctx,preview,replace,importer,alive)=>{
      assert.ok(alive());calls.push(['commit',replace]);return {accountsAdded:0,proxy:'pending'};
    }};
  const View = compile(slice(panel,'  aboutToAppear()', '  private refreshDiagnostics()') +
    slice(panel,'  private current(epoch:', '  @Builder\n  private backupRow()'),env);
  const v=Object.assign(new View(),{ lifecycleEpoch:0, disposed:true, formMode:'',
    palette:()=>({textSecondary:''}),toast:msg=>toasts.push(msg),getUIContext:()=>({
      getHostContext:()=>({}),getPromptAction:()=>({showDialog:async opts=>{
        dialogs.push(opts);if (wait) await wait.promise;return {index:choice};}})}) });
  v.aboutToAppear(); await v.pickBackup(true);
  assert.deepEqual(v.selectedIds,[]);assert.equal(v.accountsExpanded,false);
  v.toggleBackupAccounts();v.selectAccount('one',true);v.selectAccount('one',true);v.toggleBackupAccounts();
  assert.deepEqual(v.selectedIds,['one']);assert.equal(v.accountsExpanded,false);
  const moves=[]; v.settingsScroller={scrollTo:opts=>moves.push(opts)};
  v.toggleBackupAccounts(); v.focusBackupPassword(); v.focusBackupPassword();
  assert.deepEqual(v.selectedIds,['one']); assert.equal(v.accountsExpanded,false);
  assert.deepEqual(moves,[{xOffset:0,yOffset:0,animation:false}]);
  v.backupPassword='synthetic1';v.repeatPassword='synthetic2';await v.saveBackup();assert.deepEqual(calls,[]);
  v.repeatPassword=v.backupPassword;await v.saveBackup();
  assert.deepEqual(calls.splice(0),[['accounts','one'],['save','synthetic']]);
  assert.equal(v.backupPassword+v.repeatPassword+v.formMode,'');assert.deepEqual(v.selectedIds,[]);
  await v.pickBackup(true);v.backupPassword=v.repeatPassword='synthetic';await v.saveBackup();
  assert.deepEqual(calls.splice(0),[['save',undefined]]);
  pendingFile={snapshot:null,encryptedArchive:'ciphertext',version:4};
  await v.pickBackup(false);v.backupPassword='synthetic';await v.unlockBackup();
  assert.deepEqual(calls,[]);assert.equal(dialogs.pop().buttons.length,2);assert.equal(v.lockedArchive,'');
  conflicts=3;
  for(choice of [0,1,2]) {
    await v.confirmRestore({},transfer);
    assert.deepEqual(dialogs.pop().buttons.map(b=>b.text),['取消','保留本机','采用备份']);
    assert.deepEqual(calls.splice(0),choice?[['commit',choice===2]]:[]);
  }
  wait=deferred();const pending=v.confirmRestore({},transfer);await new Promise(r=>setImmediate(r));
  v.backupPassword=v.repeatPassword='synthetic';v.lockedArchive='ciphertext';v.aboutToDisappear();
  assert.equal(v.lockedArchive+v.backupPassword+v.repeatPassword,'');
  v.aboutToAppear();wait.resolve();await pending;
  assert.deepEqual(calls,[]);assert.doesNotMatch(JSON.stringify([toasts,dialogs]),/synthetic|ciphertext/);
  assert.match(panel,/\.type\(InputType\.Password\)[\s\S]*?\.enableAutoFill\(false\)/);
  assert.match(panel,/\.select\(this.selectedIds.includes\(account.id\)\)/);
  console.log('PASS default proxy only, selection, password mismatch, cancel, conflict choices and stale dialogs');
}
function keyboard() {
  const page=read('pages/Index');
  const host=read('app/ShellPanels').split('export struct ControlHubModalHost {')[1].split('\n}')[0];
  assert.doesNotMatch(page, /@Storage(?:Prop|Link)\((?:IME_HEIGHT_VP|'ime\.heightPx')\)/);
  assert.match(host, /@StorageProp\((?:IME_HEIGHT_VP|'ime\.heightPx')\) @Watch\('reportHubKeyboard'\)/);
  const method=host.match(/  private reportHubKeyboard\(\): void \{[\s\S]*?\n  \}/)[0];
  const Observer=compile(method,{}); const calls=[];
  const observer=Object.assign(new Observer(),{reportingKeyboard:false,keyboardSample:400,onHubKeyboard:x=>calls.push(x)});
  observer.reportHubKeyboard();observer.reportingKeyboard=true;observer.reportHubKeyboard();
  observer.keyboardSample=NaN;observer.reportHubKeyboard();observer.keyboardSample=-3;observer.reportHubKeyboard();
  observer.reportingKeyboard=false;observer.keyboardSample=350;observer.reportHubKeyboard();
  assert.deepEqual(calls,[400,0]);
  const SheetSize={MEDIUM:0,LARGE:1};
  const methods=slice(page,'  private hubSheetSize()', '  private onHubVisibleChanged()');
  const Index=compile(methods,{SheetSize});
  const px=methods.includes('this.pxToVp(this.hubKeyboardHeight)');
  const v=Object.assign(new Index(),{hubVisible:true,hubKeyboardHeight:0,fpVisible:false,subVisible:false,
    screenHeightVp:px?()=>800:800,pxToVp:x=>x/3.5,getUIContext:()=>({px2vp:x=>x/3.5})});
  // Without a keyboard the sheet keeps whatever detent the user dragged to (no forced selection).
  assert.equal(v.hubSheetSize(),undefined);assert.equal(v.hubKeyboardInset(),0);
  v.hubKeyboardHeight=px?1260:360;
  assert.equal(v.hubSheetSize(),1);assert.equal(v.hubKeyboardInset(),360);
  v.hubKeyboardHeight=px?3500:1000;assert.equal(v.hubKeyboardInset(),560);
  v.hubKeyboardHeight=0;assert.equal(v.hubSheetSize(),undefined);
  v.hubKeyboardHeight=NaN;assert.equal(v.hubKeyboardInset(),0);
  v.fpVisible=true;v.hubKeyboardHeight=100;assert.equal(v.hubKeyboardInset(),0);assert.equal(v.hubSheetSize(),undefined);
  v.fpVisible=false;v.subVisible=true;assert.equal(v.hubKeyboardInset(),0);assert.equal(v.hubSheetSize(),undefined);
  v.subVisible=false;v.hubVisible=false;assert.equal(v.hubKeyboardInset(),0);assert.equal(v.hubSheetSize(),undefined);
  assert.match(page,/detentSelection: this.hubSheetSize\(\)/);
  assert.doesNotMatch(page,/onDetentsDidChange/);
  assert.match(page,/padding\(\{ bottom: this.hubKeyboardInset\(\) \}\)/);
  assert.match(panel,/onFocus\(\(\) => \{ this.focusBackupPassword\(\); \}\)/);
  console.log('PASS input method preserves medium and large detents and does not resize the web surface');
}
(async()=>{await accountBoundary();await events();keyboard();})().catch(e=>{console.error(e);process.exitCode=1;});
