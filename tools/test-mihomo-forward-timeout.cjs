'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const script = path.join(__dirname, 'mihomo/patch_forward_timeout.py');
const original = 'context.WithTimeout(context.Background(), C.DefaultTCPTimeout)';
const patched = 'context.WithTimeout(context.Background(), 12*time.Second)';
const fixture = fs.mkdtempSync(path.join(os.tmpdir(), 'muse-forward-timeout-'));
try {
  const tunnel = path.join(fixture, 'tunnel');
  fs.mkdirSync(tunnel);
  const target = path.join(tunnel, 'tunnel.go');
  const raw = 'package tunnel\r\n// Preserve surrounding bytes.\r\n' +
    'ctx, cancel := ' + original + '\r\n' +
    'udp := C.DefaultUDPTimeout\r\n';
  fs.writeFileSync(target, raw);
  const run = () => spawnSync('python', [script, fixture], { encoding: 'utf8' });
  assert.equal(run().status, 0);
  assert.equal(fs.readFileSync(target, 'utf8'), raw.replace(original, patched));
  const once = fs.readFileSync(target);
  assert.equal(run().status, 0);
  assert.deepEqual(fs.readFileSync(target), once, 'patching twice is idempotent');
  for (const invalid of [raw + original, raw.replace(original, 'unexpected timeout')]) {
    fs.writeFileSync(target, invalid);
    assert.notEqual(run().status, 0, 'an unknown upstream layout must fail visibly');
    assert.equal(fs.readFileSync(target, 'utf8'), invalid, 'a rejected patch leaves source intact');
  }
  const build = fs.readFileSync(path.join(__dirname, 'mihomo/build-ohos.ps1'), 'utf8');
  assert.ok(build.indexOf('patch_forward_timeout.py') > build.indexOf("Copy-Item (Join-Path $PSScriptRoot 'subscription.go')"));
  console.log('PASS real TCP forwarding budget patch preserves UDP, surrounding bytes and repeatability');
} finally {
  const resolved = path.resolve(fixture);
  assert.ok(resolved.startsWith(path.resolve(os.tmpdir()) + path.sep) &&
    path.basename(resolved).startsWith('muse-forward-timeout-'), 'cleanup stays inside its temporary fixture');
  fs.rmSync(fixture, { recursive: true });
}
