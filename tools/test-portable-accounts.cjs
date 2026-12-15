'use strict';
// No ArkWeb or device profile is opened. All sessions are synthetic.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.ARKWEB_TYPESCRIPT || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript');
function compile(name, deps) {
  const file = path.join(__dirname, '../entry/src/main/ets/core/backup', name + '.ets');
  const js = ts.transpileModule(fs.readFileSync(file, 'utf8').replaceAll('import lazy ', 'import '), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 }
  }).outputText;
  const out = {};
  new Function('exports','require',js)(out, key => {
    assert(Object.hasOwn(deps, key), key);
    return deps[key];
  });
  return out;
}
const ownership = compile('CapsuleAppPolicy', {});
const { encodePortableAccounts:pack, decodePortableAccounts:open, portableAccountKey:key } =
  compile('PortableAccounts', {'./CapsuleAppPolicy':ownership});
const hosts = {chatgpt:'chatgpt.com', muse:'muse.ai', gemini:'gemini.google.com'};
const domains = {chatgpt:'.openai.com', muse:'.muse.ai', gemini:'.google.com'};
const storage = (origin, n = 0) => ({origin, localStorage:[{key:'sample',value:'entry ' + n}],
  sessionStorage:[{key:'language',value:'中文'}],capturedAt:150+n});
const cookie = (domain) => ({domain, path:'/', name:'demo', value:'fictional', isSessionCookie:true,
  expiresDate:'', isHttpOnly:true, isSecure:true, samesitePolicy:1});
function item(service,id='sample-id') {
  const url = 'https://' + hosts[service];
  return {id, service,name:'测试账号',accentColor:'#18aaff',isIncognito:false,
    session:{profileId:id,cookies:[cookie(domains[service])],storage:storage(url),
      additionalStorage:[storage('https://www.' + hosts[service],1)],savedAt:190,
      lastUrl:url+'/sample?discard#private'}, untrusted:'must not be serialized'};
}
let cases = 0;
for (const service of Object.keys(hosts)) {
  const p = item(service);
  p.session.cookies.push(cookie('outside.example'));
  p.session.additionalStorage.push(storage('https://outside.example', 2));
  const raw = pack(service,[p]);
  for (const text of ['outside.example','discard','untrusted','private']) assert(!raw.includes(text));
  for (const to of ['omni',...Object.keys(hosts)]) {
    const result = open(service,to,raw);
    if (to!=='omni' && to!==service) {
      assert.deepEqual(result,[]);
      assert.deepEqual(open(service,to,'not a parsed section'),[]);
    } else {
      assert.equal(result.length,1);
      assert.equal(result[0].session.cookies.length,1);
      assert.equal(result[0].session.additionalStorage.length,1);
      assert.equal(result[0].session.storage.sessionStorage[0].value,'中文');
      assert.deepEqual(result[0].session.cookies[0],cookie(domains[service]));
      assert.equal(key(service,result[0]),service+'/'+service+'/sample-id');
    }
    cases++;
  }
}
const all = Object.keys(hosts).map(s=>item(s));
const three = pack('omni',all);
assert.equal(open('omni','omni',three).length,3);
for (const s of Object.keys(hosts)) assert.deepEqual(open('omni',s,three),[]);
assert.deepEqual(open('muse','omni',pack('muse',[{...item('muse'),session:null}]))[0].session,null);
assert.throws(()=>pack('muse',[item('chatgpt')]));
assert.throws(()=>pack('muse',[item('muse'),item('muse')]));
assert.throws(()=>pack('omni',[]));
assert.throws(()=>pack('omni',[{...item('muse'),isIncognito:true}]));
assert.throws(()=>pack('omni',[{...item('muse'),id:'../bad'}]));
assert.throws(()=>open('muse','omni','bad'));
const mutations = [
  p=>p.id='../unsafe', p=>p.isIncognito=true, p=>p.name='bad\nname', p=>p.accentColor='url(fake)',
  p=>p.service='gemini', p=>p.session.profileId='other', p=>p.session.cookies[0].domain='.google.com',
  p=>p.session.cookies[0].domain='muse.ai.outside.example', p=>p.session.cookies[0].domain='..muse.ai',
  p=>p.session.cookies[0].domain='x..muse.ai', p=>p.session.cookies[0].domain='fake@muse.ai',
  p=>p.session.cookies[0].path='/; Domain=invalid', p=>p.session.cookies[0].path='//foo?test',
  p=>p.session.cookies[0].value='x;\nPath=/',p=>p.session.cookies[0].name='bad=name',
  p=>p.session.cookies[0].name='__Host-demo', p=>p.session.cookies[0].expiresDate='x; Domain=invalid',
  p=>p.session.cookies[0].isSecure=1, p=>p.session.cookies[0].samesitePolicy=3,
  p=>p.session.cookies=Array(2001).fill(cookie('muse.ai')), p=>p.session.storage.origin='http://muse.ai',
  p=>p.session.storage.origin='https://muse.ai:444',p=>p.session.storage.origin='https://user@muse.ai',
  p=>p.session.storage.origin='https://muse.ai/',p=>p.session.storage.origin='https://muse.ai.fake',
  p=>p.session.storage.origin='https://gemini.google.com',p=>p.session.additionalStorage=[p.session.storage],
  p=>p.session.storage.localStorage=[{},{}],p=>p.session.storage.localStorage=Array(5001).fill({key:'k',value:'v'}),
  p=>p.session.storage.sessionStorage.push({key:'language',value:'x'}), p=>p.session.savedAt=null,
  p=>p.session.additionalStorage='invalid'
];
for (const mutation of mutations) {
  const p=item('muse');
  mutation(p);
  assert.throws(()=>open('muse','omni',JSON.stringify({version:1,profiles:[p]})),
    err=>!String(err).includes('fictional') && !String(err).includes('sample-id'));
}
console.log('PASS portable profiles: '+cases+' destination checks, 3 services, '+mutations.length+
  ' invalid records, private mode exclusion, no navigation paths or unrelated storage');
