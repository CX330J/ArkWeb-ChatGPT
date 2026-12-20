'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'muse-chain-timing-'));
const script = path.join(__dirname, 'mihomo/patch_chain_timing.py');
const httpFile = path.join(dir, 'adapter/outbound/http.go');
const adapterFile = path.join(dir, 'adapter/adapter.go');
const proxyFile = path.join(dir, 'hub/route/proxies.go');
fs.mkdirSync(path.dirname(httpFile), { recursive: true });
fs.mkdirSync(path.dirname(proxyFile), { recursive: true });
const http = 'package outbound\nimport (\n\t"strconv"\n' +
  '\t"github.com/metacubex/mihomo/component/ca"\n)\n' +
  'type Http struct {\n}\nfunc dial() {\n' +
  '\tc, err := h.dialer.DialContext(ctx, "tcp", h.addr)\n}\n';
const adapter = 'package adapter\nimport (\n)\n' +
  '// URLTest get the delay for the specified URL\nfunc probe() {\n' +
  '\tvar satisfied bool\n\tinstance, err := p.DialContext(ctx, &addr)\n' +
  '\tresp, err := client.Do(req)\n}\n';
const run = () => spawnSync('python', [script, dir], { encoding: 'utf8' });
try {
  fs.writeFileSync(httpFile, http);
  fs.writeFileSync(adapterFile, adapter);
  fs.writeFileSync(proxyFile, 'ctx, cancel := context.WithTimeout(context.Background(), time.Millisecond*time.Duration(timeout))');
  assert.equal(run().status, 0);
  const changedHttp = fs.readFileSync(httpFile, 'utf8');
  const changedAdapter = fs.readFileSync(adapterFile, 'utf8');
  assert.match(changedHttp, /traceID <= 16/);
  assert.match(changedAdapter, /traceID <= 24/);
  assert.match(fs.readFileSync(proxyFile, 'utf8'), /context\.WithTimeout\(r\.Context\(\),/);
  assert.match(changedHttp, /h\.dialer\.DialContext\(ctx, "tcp", h\.addr\)/);
  assert.match(changedAdapter, /p\.DialContext\(ctx, &addr\)/);
  assert.match(changedAdapter, /client\.Do\(req\)/);
  const logged = [changedHttp, changedAdapter].flatMap(text =>
    text.split('\n').filter(line => line.includes('log.Infoln(')));
  assert.equal(logged.length, 2);
  assert.ok(logged.every(line => !/%s|addr|host|err\.Error|Name\(/.test(line)),
    'timing logs contain numeric fields and success flags');
  assert.equal(run().status, 0);
  assert.equal(fs.readFileSync(httpFile, 'utf8'), changedHttp);
  assert.equal(fs.readFileSync(adapterFile, 'utf8'), changedAdapter);
  fs.writeFileSync(httpFile, http);
  fs.writeFileSync(adapterFile, 'unknown upstream');
  assert.notEqual(run().status, 0);
  assert.equal(fs.readFileSync(httpFile, 'utf8'), http,
    'failure in the second source leaves the first source intact');
  console.log('PASS bounded private-safe timings preserve dialing, cancel abandoned probes and reject unknown layouts');
} finally {
  const resolved = path.resolve(dir);
  assert.ok(resolved.startsWith(path.resolve(os.tmpdir()) + path.sep) &&
    path.basename(resolved).startsWith('muse-chain-timing-'));
  fs.rmSync(resolved, { recursive: true });
}
