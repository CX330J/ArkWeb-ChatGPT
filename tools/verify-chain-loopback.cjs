'use strict';
// Usage from an ArkWeb project root: node tools/verify-chain-loopback.cjs <path-to-mihomo>
// Explicit integration test, never part of a normal Node or HAP build. All listeners,
// CONNECT targets, generated proxies and test URLs are restricted to IPv4 loopback.
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const http = require('node:http');
const os = require('node:os');
const crypto = require('node:crypto');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { setTimeout: wait } = require('node:timers/promises');
const Module = require('node:module');
const assert = require('node:assert/strict');
const engine = process.argv[2] && fs.realpathSync(process.argv[2]);
assert.ok(engine && fs.statSync(engine).isFile(), 'supply a local Mihomo executable');
// The shared harness reserves argv[2] for an optional TypeScript module.
process.argv.splice(2, 1);
const file = path.resolve('tools/test-manual-probe-coverage.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = Module._nodeModulePaths(path.dirname(file));
const code = fs.readFileSync(file, 'utf8');
const end = code.indexOf('(async()=>{');
assert.ok(end > 0);
harness._compile(code.slice(0, end) + '\nmodule.exports={fixture,root,list,ProxyMode};',file);
const {fixture,root,list,ProxyMode} = harness.exports;
const load = name => require(path.join(root, 'proxy', name + '.ets'));
const {buildChainedPool, GROUP_PRIMARY, GROUP_FALLBACK, GROUP_PROBE_ONLY} = load('chain/ChainBuilder');
const {ConfigBuilder} = load('config/ConfigBuilder');
const {ProxySettingsStore} = load('core/ProxySettings');
const {TransitSelectionMode} = require(path.join(root,'contracts/ProxyContracts.ets'));
const host = '127.0.0.1';
const token = crypto.randomBytes(24).toString('hex');
const servers = [], sockets = new Set(), frontHits = new Set();
const counters = { first: 0, second: 0, sink: 0, rejected: 0, active: 0, peak: 0 };
let child, home, sinkPort;
const rejections = new Map();
function rejectReason(where, reason) {const key=where+'/'+reason;rejections.set(key,(rejections.get(key)||0)+1);counters.rejected++;}
const parent = fs.realpathSync(os.tmpdir());
async function listen(server, ip = host) {
  assert.match(ip, /^127\.0\.0\.\d{1,3}$/);
  server.on('connection', s => {
    sockets.add(s);
    s.on('close', () => sockets.delete(s));
    s.on('error', () => s.destroy());
  });
  server.listen(0, ip);
  await once(server, 'listening');
  servers.push(server);
  return server.address().port;
}
async function reservePort() {
  const server = net.createServer();
  const port = await listen(server);
  await new Promise(resolve => server.close(resolve));
  return port;
}
async function forward(ip, port, key, id) {
  const server = http.createServer((_, res) => { rejectReason(key,'non-connect'); res.writeHead(403);res.end(); });
  server.on('connect', (req, client, head) => {
    if (req.url !== host + ':' + port) {
      rejectReason(key,req.url===host+':'+sinkPort?'attempted direct test target':req.url.startsWith(host+':')?'unexpected loopback port':'unexpected host');
      client.destroy();
      return;
    }
    counters[key]++;
    if (key === 'first') frontHits.add(id);
    const upstream = net.connect({host, port});
    upstream.on('error', () => client.destroy());
    client.on('close', () => upstream.destroy());
    upstream.on('close', () => client.destroy());
    upstream.once('connect', () => {
      client.write('HTTP/1.1 200 Connection Established\r\n\r\n');
      if (head.length) upstream.write(head);
      client.pipe(upstream).pipe(client);
    });
  });
  return listen(server,ip);
}
function get(port, pathname) {
  assert.ok(pathname.startsWith('/proxies/') || pathname === '/version');
  return new Promise((resolve,reject) => {
    const req = http.request({host, port, path: pathname, method: 'GET', agent: false,
      headers: { Authorization:'Bearer ' + token, Connection:'close' } }, res => {
      let value = '';
      res.setEncoding('utf8');
      res.on('data', part => { value += part; });
      res.on('end', () => resolve({ok: res.statusCode === 200, status:res.statusCode, body: value}));
    });
    req.setTimeout(7000, () => req.destroy(new Error('local controller timed out')));
    req.on('error',reject);
    req.end();
  });
}
async function main() {
  home = fs.mkdtempSync(path.join(parent,'arkweb-local-chain-'));
  const sink = await listen(http.createServer(async(req,res) => {
    if(req.url !== '/probe') { rejectReason('sink','other path');res.writeHead(404);res.end();return; }
    counters.sink++;
    await wait(12);
    res.writeHead(204,{'Cache-Control':'no-store'});res.end();
  }));
  sinkPort = sink;
  const landing = await forward(host, sink, 'second', -1);
  const nodes = [];
  for (let i=0;i<list.length;i++) {
    const server = '127.0.0.'+(i+2);
    const port = await forward(server, landing, 'first', i);
    const n = list[i];
    nodes.push({...n,type:'http',server,port,lines:['- name: "' + n.name + '"',
      '  type: http','  server: '+server,'  port: '+port]});
  }
  const mixedPort = await reservePort(), ctl = await reservePort();
  assert.notEqual(mixedPort, ctl);
  const settings = new ProxySettingsStore({}, {debug(){},info(){},warn(){},error(){}});
  const config = settings.getCached().chainAdvanced;
  Object.assign(config, { enabled: true, fallbackPoolSize:60, strictProtocolGate:false,
    bypassAirportDomains:false, transitMode:TransitSelectionMode.AUTO_FALLBACK_POOL });
  Object.assign(config.landing,{enabled:true,protocol:'http',server:host,port:landing,username:''});
  const pool = buildChainedPool(nodes,config,'',new Map(),new Set(),'');
  assert.equal(pool.pairs.length,60);
  assert.equal(pool.validationIssues.length,0);
  const target = 'http://' + host + ':' + sink + '/probe';
  const raw = ConfigBuilder.buildMihomoConfig({mixedPort, controllerPort:ctl,controllerSecret:token,
    filesDir:home,parsed:{proxies:nodes,groups:['url-test','fallback','load-balance'].map(type=>({type,name:'manual-'+type,
      members:nodes.map(n=>n.name),now:''})),rules:[],ruleProviders:[]},groupSelections:new Map(),
    mode:ProxyMode.CHAINED,chainInjection:{...pool,enabled:true,bypassAirportDomains:false,rejectOverseasQuic:true}});
  const yaml = raw.replace(/https?:\/\/[^"'\s]+/g,target);
  assert.ok(yaml.includes('allow-lan: false') && yaml.includes('external-controller: 127.0.0.1:'));
  assert.ok(!yaml.includes('0.0.0.0:') && !yaml.includes('enable: true'));
  const configFile=path.join(home,'qa.yaml');
  fs.writeFileSync(configFile,yaml,{mode:0o600});
  const began=performance.now();
  child=spawn(engine,['-d',home,'-f',configFile],{cwd:home,windowsHide:true,stdio:['ignore','pipe','pipe']});
  let startupFailed=false, logCode='unknown';
  child.once('error',()=>{startupFailed=true;});
  const safeLog=part=>{
    const s=String(part).toLowerCase();
    for(const t of ['parse config error','initial configuration complete','already in use','cannot find','failed to bind','unmarshal','not found','invalid','error']) if(s.includes(t)) logCode=t;
  };
  child.stdout.on('data',safeLog);child.stderr.on('data',safeLog);
  let ready=false;
  for(let i=0;i<100 && !startupFailed && child.exitCode===null;i++){
    try{if((await get(ctl,'/version')).ok){ready=true;break;}}catch{}
    await wait(80);
  }
  assert.ok(ready,'local engine did not start: '+logCode);
  const bootMs=Math.round(performance.now()-began);
  await wait(1450);
  console.log('idle ingress', counters.first, counters.second, counters.sink, Object.fromEntries(rejections));
  const readGroup=async name=>JSON.parse((await get(ctl,'/proxies/'+encodeURIComponent(name))).body);
  const primary=await readGroup(GROUP_PRIMARY), incumbent=await readGroup(GROUP_FALLBACK);
  assert.equal(incumbent.all.length,60);
  assert.equal((await readGroup(GROUP_PROBE_ONLY)).all.length,160);
  assert.ok(!primary.all.includes(GROUP_PROBE_ONLY));
  assert.equal(counters.first + counters.second + counters.sink + counters.rejected,0,
    'catalogue and imported groups must stay passive before measurement');
  const {m,ui,events}=await fixture(true);
  m.settings=settings;
  m.getLoadedNodes=()=>nodes;
  m.isNetworkOffline=()=>false;
  m.control=async pathname=>{
    const probe=pathname.includes('/delay?');
    if(probe){
      pathname=pathname.split('?')[0]+'?timeout=4500&url='+encodeURIComponent(target);
      counters.active++;counters.peak=Math.max(counters.peak,counters.active);
    }
    try{return await get(ctl,pathname);}finally{if(probe)counters.active--;}
  };
  const start=performance.now();
  await ui.batchPingVisibleNodes();
  const elapsedMs=Math.round(performance.now()-start);
  const positive=events.writes.filter(([,v])=>v>0).length;
  const summary={bootMs,elapsedMs,configBytes:Buffer.byteLength(yaml),activeGroup:60,passive:160,
    rejections:Object.fromEntries(rejections),firstHops:frontHits.size,positive,reports:events.writes.length,...counters};
  console.log(JSON.stringify(summary));
  assert.equal(positive,220);
  assert.equal(frontHits.size,220);
  assert.equal(counters.rejected,0);
  assert.equal(counters.peak,4);
  assert.ok(counters.first>=220 && counters.second>=220 && counters.sink>=220);
  assert.equal((await readGroup(GROUP_PRIMARY)).now,primary.now);
  assert.equal((await readGroup(GROUP_FALLBACK)).now,incumbent.now);
  console.log('PASS local Mihomo, all complete HTTP chains, incumbent preserved');
}
async function cleanup() {
  if(child && child.pid && child.exitCode === null) {
    const finished=once(child,'exit').catch(()=>{});
    child.kill();
    await finished;
  }
  for(const socket of sockets) socket.destroy();
  for(const server of servers) if(server.listening) server.close();
  if(home) {
    const resolved=fs.realpathSync(home);
    assert.equal(path.dirname(resolved),parent);
    assert.match(path.basename(resolved),/^arkweb-local-chain-[a-zA-Z0-9]+$/);
    fs.rmSync(resolved,{recursive:true,force:true,maxRetries:3,retryDelay:120});
  }
}
main().catch(e=>{console.error('Loopback check failed',String(e.message).replaceAll(token,'[redacted]').slice(0,200),
  'first/second/target/rejected',counters.first,counters.second,counters.sink,counters.rejected);
  process.exitCode=1;}).finally(cleanup);
