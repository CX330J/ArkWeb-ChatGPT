'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const crypto = require('node:crypto');
const ts = require(process.env.TYPESCRIPT_MODULE || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src');
const source = f => fs.readFileSync(path.join(root, f), 'utf8');
const transpile = text => ts.transpileModule(text, {
  compilerOptions: {module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021}
}).outputText;
require.extensions['.ets'] = (m, f) => m._compile(transpile(fs.readFileSync(f, 'utf8')), f);
const testManifest = source('ohosTest/module.json5');
const host = source('ohosTest/ets/pages/DomBench.ets');
const ability = source('ohosTest/ets/dombench/DomBenchAbility.ets');
const testDoc = source('ohosTest/ets/dombench/DomFixture.ets');
assert.match(testManifest, /"name": "DomBenchAbility"/);
assert.doesNotMatch(testManifest, /MyAbilityStage|EntryAbility/);
assert.doesNotMatch(source('main/module.json5'), /DomBench|dom_bench/);
assert.doesNotMatch([host, ability, testDoc].join('\n'),
  /AppCoordinator|CoreServices|WebCookieManager|javaScriptProxy|AppStorage|setWebDebuggingAccess|loadUrl\(|getUrl\(|getWant\(/);
assert.match(host, /\.blockNetwork\(true\)/);
assert.match(host, /incognitoMode: true/);
assert.match(host, /\.fileAccess\(false\)/);
assert.match(host, /\.domStorageAccess\(false\)/);
assert.match(host, /loadData\(encodeURIComponent\(html\)/);
const { buildDomFixture } = require(path.join(root, 'ohosTest/ets/dombench/DomFixture.ets'));
const { CURRENT_MEASURED_RENDER_JS: current } = require(path.join(root, 'ohosTest/ets/dombench/CurrentMeasuredRender.ets'));
const { LEGACY_MEASURED_RENDER_JS: base } = require(path.join(root, 'ohosTest/ets/dombench/LegacyMeasuredRender.ets'));
const prod = require(path.join(root, 'main/ets/component/WebPerformanceScripts.ets'));
assert.doesNotMatch(source('ohosTest/ets/dombench/CurrentMeasuredRender.ets'), /\b(?:import|require)\b/,
  'the test module must carry an independent candidate even if the installed host is older');
assert.equal(current, prod.MEASURED_RENDER_JS, 'test candidate must match production byte-for-byte');
assert.equal(crypto.createHash('sha256').update(base).digest('hex'),
  '8da2914e4a023e9a82dff5616ebdb4a9c62351f5d1a19da1d2979456272159ba', 'frozen 08b4726 baseline must not drift');
for (const fixed of [true, false]) {
  for (const nested of [true, false]) {
    const html = buildDomFixture(fixed, nested, 13);
    assert.ok(html.includes('generation=13,variant="' + (fixed ? 'fixed' : 'base') + '",nested=' + nested));
    assert.ok(html.includes("default-src 'none'") && html.includes("connect-src 'none'"));
    assert.doesNotMatch(html, /\b(?:https?|wss?|file|resource):|fetch\(|XMLHttpRequest|WebSocket|sendBeacon|localStorage|document\.cookie/i);
    const script = html.split('<script>')[1].split('</script>')[0];
    new vm.Script(script);
    assert.ok(script.includes(fixed ? prod.MEASURED_RENDER_JS : base));
    assert.ok(!script.includes(fixed ? base : prod.MEASURED_RENDER_JS));
    for (const key of ['PASSIVE_ROOT_LISTENERS_JS', 'SCROLL_PERF_JS', 'HAS_INVALIDATION_GUARD_JS']) {
      assert.ok(script.includes(prod[key]), key);
    }
  }
}
const colorFixture = buildDomFixture(true,true,11,true);
for (let trial = 0; trial < 8; trial++) {
  const html = buildDomFixture(true, true, 11, true, trial);
  assert.ok(html.includes(`const trial=${trial};`));
  assert.ok(html.includes(current));
  assert.doesNotMatch(html, /\b(?:https?|wss?|file|resource):|fetch\(|XMLHttpRequest|WebSocket|sendBeacon|localStorage|document\.cookie/i);
  new vm.Script(html.split('<script>')[1].split('</script>')[0]);
}
for (const invalid of [-1, 8, 1.5, NaN, Infinity, '0;']) {
  assert.throws(() => buildDomFixture(true, true, 11, true, invalid), /Unsupported offline trial/);
}
assert.ok(colorFixture.includes(',paintOnly=true;'));
assert.ok(buildDomFixture(true,true,12).includes(',paintOnly=false;'));
assert.ok(colorFixture.includes('paintOnly&&source!==0'), 'automatic batches retain the width-change workload');
assert.match(host, /this\.controller\.runJavaScript\(batch \? 'window\.runDomBatch\(\)' : 'window\.runDomSingle\(\)'\)/);
assert.match(host, /Button\('Run 1'\)[\s\S]*?this\.runAction\(false\)/);
assert.match(host, /Button\('Run 8'\)[\s\S]*?this\.runAction\(true\)/);
const method = host.match(/  private readMetrics\(title: string\): void \{[\s\S]*?\n  \}/)[0];
const Reader = new Function(transpile('class Reader {\n' + method + '\n}') + '\nreturn Reader;')();
const fixture = Object.assign(new Reader(), {generation: 13, trial: 0, header: 'qa/loading', ready: false});
const valid = '13|qa/fixed/nested/ready/58729/252/249/171864|tap/8/12/14/13|scroll/72/8/0/9/0|diag/1/1/252/3/2/249|input/1/0/1/32/0/8/32|trial/0/1/1/2/3';
for (const input of [valid.replace('13|', '12|'), valid + 'invalid', valid.replace('nested', '../'),
  valid.replace('trial/0/', 'trial/1/'), valid.replace('trial/0/', 'trial/8/'), valid.replace('trial/0/1/', 'trial/0/4/'),
  valid.replace('input/1/0/', 'input/3/0/'), valid.replace('input/1/0/', 'input/1/2/'),
  valid.replace('/32/0/', '/x/0/'), 'data:text/html,not-a-report', '', 'x'.repeat(400)]) {
  fixture.readMetrics(input);
  assert.equal(fixture.header, 'qa/loading');
  assert.equal(fixture.ready, false);
}
fixture.readMetrics(valid);
assert.equal(fixture.ready, true);
assert.equal(fixture.header, valid.split('|')[1]);
assert.equal(fixture.taps, valid.split('|')[2]);
assert.equal(fixture.scrolling, valid.split('|')[3]);
assert.equal(fixture.diagnostics, valid.split('|')[4]);
assert.equal(fixture.phases, 'input/1/0/1/32/0/8/32');
assert.equal(fixture.interaction, 'trial/0/1/1/2/3');
fixture.readMetrics(valid.replace('/ready/', '/running/'));
assert.equal(fixture.ready, false);
fixture.readMetrics(valid.replace('/ready/', '/done/'));
assert.equal(fixture.ready, true);
console.log('PASS isolated test-only DOM benchmark, four script combinations, frozen baseline, stale and non-metric titles');
