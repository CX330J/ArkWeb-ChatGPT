'use strict';
// Fully in-memory profile filesystem and synthetic sessions. No WebView access.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.ARKWEB_TYPESCRIPT || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const app = 'chatgpt';
const omni = app === 'omni';
const service = omni ? 'muse' : app;
const origins = {chatgpt:'https://chatgpt.com',muse:'https://muse.ai',gemini:'https://gemini.google.com'};
const domains = {chatgpt:'.chatgpt.com',muse:'.muse.ai',gemini:'.google.com'};
const files = new Map();
let failIndex=false, failSync=false, shortWrite=false, rejectVault=false, failRead=false;
const fileIo = {
  OpenMode:{READ_WRITE:1, CREATE:2, TRUNC:4},
  access:async p=>files.has(p), mkdir:async p=>files.set(p,null), readText:async p=>{
    if (failRead && p.endsWith('/vault.enc')) throw Error('read error');
    return files.get(p);
  },
  open:async p=>({fd:p}), async close(){}, async fsync(p) {
    if (failSync && p.endsWith('/vault.enc.tmp')) throw Error('flush error');
  },
  async write(p,text) {
    const actual = shortWrite && p.endsWith('/vault.enc.tmp') ? text.slice(0,8) : text;
    files.set(p,actual);
    return Buffer.byteLength(actual);
  },
  async rename(from,to) {
    if (failIndex && to.endsWith(omni?'/services.json':'/index.json')) throw Error('index error');
    files.set(to,files.get(from));files.delete(from);
  },
  unlink:async p=>files.delete(p), listFile:async dir=>[...files.keys()].filter(k=>k.startsWith(dir+'/'))
    .map(k=>k.slice(dir.length+1)), rmdir:async p=>files.delete(p), stat:async ()=>({isDirectory:()=>false})
};
const previous=Module._load;
Module._load=function(id,parent,isMain) {
  if(id==='@kit.CoreFileKit')return {fileIo};
  if(id==='@kit.ArkWeb')return {webview:{}};
  return previous.call(this,id,parent,isMain);
};
require.extensions['.ets']=(m,file)=>m._compile(ts.transpileModule(fs.readFileSync(file,'utf8').replaceAll('import lazy ','import '),{
  compilerOptions:{target:ts.ScriptTarget.ES2021,module:ts.ModuleKind.CommonJS}
}).outputText,file);
const {ProfileRepository}=require(path.join(root,'profiles/ProfileRepository.ets'));
const {encodePortableAccounts:pack,decodePortableAccounts:unpack}=require(path.join(root,'core/backup/PortableAccounts.ets'));
Module._load=previous;
const vault={
  async encryptString(text) {
    if(rejectVault)throw Error('unavailable');
    return 'dummy-sealed:'+Buffer.from(text).toString('base64');
  },
  async decryptString(text) {
    if(!text.startsWith('dummy-sealed:'))throw Error('invalid');
    return Buffer.from(text.slice(13),'base64').toString();
  }
};
const log={info(){},warn(){},error(){},debug(){}};
async function reopen() {
  const repo=new ProfileRepository(vault,log);
  await repo.init('/private');
  if(omni)await repo.enableServiceProfiles();
  return repo;
}
function profile(id,serviceId=service) {
  return {service:serviceId,id,name:'同名账号',accentColor:'#1855DA',isIncognito:false,
    session:{profileId:id,lastUrl:origins[serviceId]+'/discard',savedAt:50,
      cookies:[{name:'example',value:'local-only-fixture',domain:domains[serviceId],path:'/',expiresDate:'',
        isSessionCookie:true,isHttpOnly:true,isSecure:true,samesitePolicy:1}],
      storage:{origin:origins[serviceId],capturedAt:30,localStorage:[{key:'language',value:'中文'}],sessionStorage:[]}}};
}
function selections(repo) {
  return omni ? Object.keys(origins).map(s=>[repo.activeForService(s).id,repo.activeForService(s,true).id])
    : [repo.getActiveProfile().id];
}
function state() {return [...files].sort((a,b)=>a[0].localeCompare(b[0]));}
(async()=>{
  let db=await reopen();
  const selected=omni?db.activeForService(service):db.getActiveProfile();
  if(omni)await db.setServiceShortcut(service,selected.id);
  const initial=selections(db);
  const local=profile(selected.id);
  local.session.cookies.push({...local.session.cookies[0],domain:'irrelevant.example',value:'other-service-placeholder'});
  await db.saveVault(selected.id,local.session);
  const before=state(), previousCount=db.listProfiles().length;
  const raw=await db.exportPortableProfiles([selected.id]);
  assert(!raw.includes('irrelevant.example')&&!raw.includes('other-service-placeholder')&&!raw.includes('/discard'));
  assert.equal(unpack(app,'omni',raw)[0].session.cookies.length,1);
  assert.equal(await db.importPortableProfiles(app,raw),0);
  assert.deepEqual(state(),before);
  await assert.rejects(db.exportPortableProfiles([]));
  await assert.rejects(db.exportPortableProfiles([selected.id,selected.id]));
  await assert.rejects(db.exportPortableProfiles(['../other']));
  failRead=true;
  await assert.rejects(db.exportPortableProfiles([selected.id]));
  failRead=false;
  const other=service==='gemini'?'chatgpt':'gemini';
  if(!omni)assert.equal(await db.importPortableProfiles(other,'not parsed'),0);
  const incoming=pack(service,[profile('one'), profile('two'),{...profile('three'),session:null}]);
  await assert.rejects(db.importPortableProfiles(service,incoming.replace('local-only-fixture','bad; Domain=outside.example')));
  const stableIndex=JSON.stringify(db.index);
  for(const mode of ['vault','short','sync','index']) {
    rejectVault=mode==='vault';shortWrite=mode==='short';failSync=mode==='sync';failIndex=mode==='index';
    await assert.rejects(db.importPortableProfiles(service,incoming));
    rejectVault=shortWrite=failSync=failIndex=false;
    assert.equal(JSON.stringify(db.index),stableIndex,mode);
    assert.deepEqual(state(),before,mode);
  }
  assert.equal(await db.importPortableProfiles(service,incoming),3);
  const added=db.listProfiles().filter(row=>row.name==='同名账号');
  assert.equal(added.length,3);
  assert.equal(db.listProfiles().length,previousCount+3);
  assert.equal(new Set(added.map(p=>p.id)).size,3);
  assert.equal(new Set(added.map(p=>p.fingerprint.fingerprintHash)).size,3);
  for(const [i,entry] of added.entries()) {
    assert.ok(!['one','two','three'].includes(entry.id));
    if(omni){assert.equal(entry.serviceId,service);assert.equal(entry.shortcut,false);}
    const session=await db.loadVaultStrict(entry.id);
    if(i===2){assert.equal(session,null);continue;}
    assert.equal(session.profileId,entry.id);
    assert.equal(session.cookies[0].value,'local-only-fixture');
    assert.equal(session.storage.localStorage[0].value,'中文');
    assert.equal(session.lastUrl,origins[service]);
    assert.ok(files.get(db.vaultPath(entry.id)).startsWith('dummy-sealed:'));
  }
  assert.deepEqual(selections(db),initial);
  assert(!JSON.stringify(state()).includes('local-only-fixture'));
  const savedFiles=state();
  db=await reopen();
  const committed=state();
  const semantic=rows=>rows.map(([key,text])=>[key,key.endsWith('.json')?JSON.parse(text):text]);
  assert.deepEqual(semantic(committed),semantic(savedFiles),'reopening preserves every account field');
  assert.equal(await db.importPortableProfiles(service,incoming),0);
  assert.deepEqual(selections(db),initial);
  assert.deepEqual(state(),committed);
  const staged=(omni?'omni-'+service:service)+'-restore-zz-new-42';
  files.set(db.indexPath+'.adding',JSON.stringify([added[0].id,staged]));
  files.set(db.profilesDir+'/'+staged,null);
  files.set(db.vaultPath(staged),'dummy-sealed:placeholder');
  files.set(db.vaultPath(staged)+'.tmp','dummy-sealed:staged');
  db=await reopen();
  assert.deepEqual(state(),committed,'interruption cleanup keeps every published account');
  if(omni){
    assert.equal(await db.importPortableProfiles(other,pack(other,[profile('one',other)])),1);
    assert.deepEqual(selections(db),initial);
  }
  const activePath=db.vaultPath(selected.id);
  const saved=files.get(activePath);
  files.set(activePath,'invalid');
  await assert.rejects(db.exportPortableProfiles([selected.id]));
  files.delete(activePath);
  await assert.rejects(db.exportPortableProfiles([selected.id]));
  files.set(activePath,saved);
  console.log('PASS '+app+' scoped export, inactive same-name merge, restart, duplicate, journal recovery and four rollback faults');
})().catch(err=>{console.error(err.stack);process.exitCode=1;});
