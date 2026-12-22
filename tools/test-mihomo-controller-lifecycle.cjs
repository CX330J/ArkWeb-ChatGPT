'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const read = (name) => fs.readFileSync(path.resolve(__dirname, 'mihomo', name), 'utf8').replace(/\r\n/g, '\n');
const source = read('cshared_main.go');
const buildScript = read('build-ohos.ps1');
const routeStop = read('route_stop.go');
const lifecyclePatch = read('patch_route_lifecycle.py');

assert.match(source, /lifecycleMu\s+sync\.Mutex/, 'native lifecycle calls are serialized');

const startAt = source.indexOf('func MihomoStart()');
const stopAt = source.indexOf('func MihomoStop()');
assert.ok(startAt >= 0 && stopAt > startAt, 'MihomoStart and MihomoStop exports exist');
const start = source.slice(startAt, stopAt);
assert.match(start, /if !controllerStarted \{[\s\S]*?route\.StartEmbedServer\(/,
  'start recreates the embedded controller when the stop path cleared it');
assert.match(start, /route\.StartEmbedServer\([\s\S]*?\); err != nil \{[\s\S]*?stopCoreLocked\(\)[\s\S]*?return -1/,
  'controller bind failure rolls back and is reported from MihomoStart');

const stop = source.slice(stopAt);
assert.match(stop, /hasController\s*:=\s*controllerStarted/, 'stop observes a previously-created controller');
assert.match(stop, /stopCoreLocked\(\)/, 'stop uses the shared teardown');
const teardownAt = source.indexOf('func stopCoreLocked()');
assert.ok(teardownAt >= 0, 'shared teardown exists');
const teardown = source.slice(teardownAt, source.indexOf('\n}\n', teardownAt));
assert.match(teardown, /controllerStarted\s*=\s*false/, 'teardown clears the restart guard');
assert.ok(teardown.indexOf('route.StopEmbedServer()') >= 0 &&
  teardown.indexOf('route.StopEmbedServer()') < teardown.indexOf('executor.Shutdown()'),
  'controller closes before listener shutdown');

assert.match(buildScript, /patch_route_lifecycle\.py/,
  'native build applies the generation-aware controller patch');
assert.match(buildScript, /patch_listener_cleanup\.py/,
  'native build releases mixed/socks/http listeners on stop');
assert.match(buildScript, /route_stop\.go.*hub[\\/]route[\\/]stop_embed\.go/,
  'native build exports the embedded controller stop helper');

assert.match(routeStop, /func StopEmbedServer\(\)[\s\S]*?stopEmbedServers\(\)/,
  'stop helper closes all route controller listeners');
assert.match(routeStop, /func stopEmbedServers\(\)[\s\S]*?pendingBinds[\s\S]*?slot\.close\(\)[\s\S]*?<-phase\.done/,
  'stop closes published listeners and waits for in-flight binds');
assert.match(routeStop, /type controllerSlot struct \{[\s\S]*?listener\s+net\.Listener/,
  'controller slots track the raw listener for synchronous close');
assert.match(routeStop, /func publishServer\([\s\S]*?if !current \{[\s\S]*?l\.Close\(\)/,
  'a superseded start closes its own listener before its bind phase ends');
assert.match(lifecyclePatch, /publishServer\(&\{slot\}, generation, server, l\)/,
  'route patch publishes servers with their listeners');
assert.match(lifecyclePatch, /phase\.finish\(listenError\(cfg\.Addr, err\)\)/,
  'route patch reports the TCP controller bind error');

console.log('PASS mihomo embedded controller stop/start lifecycle contract');
