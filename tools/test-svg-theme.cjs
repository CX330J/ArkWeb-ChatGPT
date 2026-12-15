/*
 * Offline regression for ChatGPT's emitted SVG_EVENODD_FIX_JS.
 * Run from anywhere with
 *   node tools/test-svg-theme.cjs
 * --source optionally selects another production script.
 * Optional --report <file> writes the machine-readable result.
 * Exit 0 means all assertions passed, 1 means regression failures, 2 means harness failure.
 * Fixtures are synthetic. This verifies browser DOM/CSS behavior, not ArkWeb rendering.
 */
'use strict';
const assert = require('node:assert/strict');
const cp = require('node:child_process');
const crypto = require('node:crypto');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const { pathToFileURL } = require('node:url');

function option(name) {
  const index = process.argv.indexOf(name);
  if (index < 0) return undefined;
  assert.ok(process.argv[index + 1] && !process.argv[index + 1].startsWith('--'),
    name + ' requires a value');
  return process.argv[index + 1];
}

async function main() {
  const sourcePath = path.resolve(option('--source') || process.env.SVG_FIX_SOURCE ||
    path.join(__dirname, '../entry/src/main/ets/component/WebRenderingFixes.ets'));
  const reportPath = option('--report');
  const ts = require(process.env.TYPESCRIPT_MODULE ||
    'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
  const source = fs.readFileSync(sourcePath, 'utf8');
  const mod = { exports: {} };
  vm.runInNewContext(ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS }
  }).outputText, { exports: mod.exports });
  const script = mod.exports.SVG_EVENODD_FIX_JS;
  assert.equal(typeof script, 'string', 'production SVG script was exported');
  new vm.Script(script);

  const shape = '<path fill-rule="evenodd" d="M1 1h18v18H1z"/>';
  const sprite = '<svg xmlns="http://www.w3.org/2000/svg">' +
    '<symbol id="plain" viewBox="0 0 20 20">' + shape + '</symbol>' +
    '<symbol id="two" viewBox="0 0 10 10">' + shape + '</symbol>' +
    '<symbol id="symbol-current" viewBox="0 0 20 20" fill="currentColor">' + shape + '</symbol>' +
    '<symbol id="symbol-none" viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="2">' + shape + '</symbol>' +
    '<symbol id="symbol-color" viewBox="0 0 20 20" fill="#ef4444">' + shape + '</symbol>' +
    '<symbol id="symbol-style" viewBox="0 0 20 20" style="fill:currentColor;stroke:#16a34a">' + shape + '</symbol>' +
    '<symbol id="path-current" viewBox="0 0 20 20"><path fill="currentColor" fill-rule="evenodd" d="M1 1h18v18H1z"/></symbol>' +
    '<symbol id="path-colors" viewBox="0 0 20 20">' +
    '<path fill="#ef4444" d="M0 0h5v5H0z"/>' +
    '<path fill="#3b82f6" d="M6 0h5v5H6z"/>' +
    '<path fill="#000000" d="M0 6h5v5H0z"/>' +
    '<path fill="none" stroke="#16a34a" d="M6 6h5v5H6z"/></symbol></svg>';

  const cases = [
    { id: 'default-no-color', symbol: 'plain' },
    { id: 'symbol-current', symbol: 'symbol-current' },
    { id: 'symbol-none', symbol: 'symbol-none' },
    { id: 'symbol-color', symbol: 'symbol-color' },
    { id: 'symbol-style', symbol: 'symbol-style' },
    { id: 'use-current', symbol: 'plain', use: ' fill="currentColor"' },
    { id: 'use-style', symbol: 'plain', use: ' style="fill:currentColor;stroke:#16a34a"' },
    { id: 'use-local-color', symbol: 'plain', use: ' fill="currentColor" color="#7c3aed"' },
    { id: 'symbol-wins', symbol: 'symbol-color', use: ' fill="currentColor"' },
    { id: 'symbol-inherits-use-color', symbol: 'symbol-current', use: ' color="#7c3aed"' },
    { id: 'use-class', symbol: 'plain', use: ' class="paint-ink"' },
    { id: 'path-current', symbol: 'path-current' },
    { id: 'path-colors', symbol: 'path-colors' },
    { id: 'outer-current', symbol: 'plain', outer: ' fill="currentColor"' },
    { id: 'outer-none', symbol: 'plain', outer: ' fill="none" stroke="currentColor"' }
  ];
  const fixtures = cases.map(item => '<div class="fixture"><svg width="24" height="24"' +
    (item.outer || '') + '><use id="' + item.id + '" href="./icons.svg#' +
    item.symbol + '"' + (item.use || '') + '></use></svg></div>').join('');

  const checks = async function () {
    const results = [];
    const tick = () => new Promise(resolve => setTimeout(resolve, 80));
    const check = (pass, name, actual, expected) => {
      results.push({ name, pass: !!pass, ...(actual === undefined ? {} : { actual, expected }) });
    };
    const equal = (actual, expected, name) =>
      check(actual === expected, name, actual, expected);
    const copy = id => document.getElementById(id)?.nextElementSibling;
    const style = (id, property, index = 0) => {
      const target = copy(id)?.querySelectorAll('path')[index];
      return target ? getComputedStyle(target).getPropertyValue(property) : 'MISSING';
    };
    await tick();
    await tick();
    equal(copy('icon')?.getAttribute('data-ohos-inline'), 'plain', 'original / initial icon renders');
    equal(copy('icon')?.querySelector('path')?.getAttribute('fill-rule'), 'nonzero',
      'original / external evenodd is repaired');
    equal(getComputedStyle(document.querySelector('#inline-original path')).fillRule, 'nonzero',
      'original / inline evenodd CSS is repaired');

    const originalQuery = document.querySelectorAll.bind(document);
    let fullScans = 0;
    document.querySelectorAll = function (selector) {
      if (selector === 'use') fullScans++;
      return originalQuery(selector);
    };
    const article = document.querySelector('article');
    for (let turn = 0; turn < 5; turn++) {
      const fragment = document.createDocumentFragment();
      for (let index = 0; index < 400; index++) {
        const paragraph = document.createElement('p');
        paragraph.textContent = 'Synthetic streaming text ' + index;
        fragment.appendChild(paragraph);
      }
      article.appendChild(fragment);
      await tick();
    }
    equal(fullScans, 0, 'original / 2,000 paragraphs cause zero document icon scans');
    article.firstElementChild.remove();
    article.appendChild(document.createTextNode('synthetic token'));
    await tick();
    equal(fullScans, 0, 'original / text insertion and removal cause zero document icon scans');
    const holder = document.createElement('section');
    holder.innerHTML = '<svg><use href="./icons.svg#two"></use></svg>';
    article.appendChild(holder);
    await tick();
    await tick();
    const added = holder.querySelector('use');
    equal(added.nextElementSibling?.getAttribute('data-ohos-inline'), 'two',
      'original / newly inserted nested icon renders');
    equal(fullScans, 0, 'original / added SVG repair never scans the document');
    const icon = document.querySelector('#icon');
    icon.setAttribute('href', './icons.svg#two');
    await tick();
    await tick();
    equal(copy('icon')?.getAttribute('data-ohos-inline'), 'two', 'original / href change updates icon');
    equal(originalQuery('#initial [data-ohos-inline]').length, 1, 'original / href replaces old copy');
    equal(fullScans, 0, 'original / href change re-materializes without scanning');
    added.remove();
    await tick();
    equal(fullScans, 0, 'original / removing an icon does not rescan');
    window.eval(window.productionScript);
    equal(originalQuery('#ohos-svg-evenodd').length, 1, 'original / reinjection remains idempotent');

    const snapshots = {};
    const sampleTheme = async (theme, label) => {
      document.body.className = theme;
      await tick();
      const ink = theme === 'dark' ? 'rgb(245, 245, 245)' : 'rgb(20, 20, 20)';
      const black = 'rgb(0, 0, 0)';
      const red = 'rgb(239, 68, 68)';
      const green = 'rgb(22, 163, 74)';
      const expected = [
        ['default-no-color', 'fill', black],
        ['symbol-current', 'fill', ink],
        ['symbol-none', 'fill', 'none'],
        ['symbol-none', 'stroke', ink],
        ['symbol-none', 'stroke-width', '2px'],
        ['symbol-color', 'fill', red],
        ['symbol-style', 'fill', ink],
        ['symbol-style', 'stroke', green],
        ['use-current', 'fill', ink],
        ['use-style', 'fill', ink],
        ['use-style', 'stroke', green],
        ['use-local-color', 'fill', 'rgb(124, 58, 237)'],
        ['symbol-wins', 'fill', red],
        ['symbol-inherits-use-color', 'fill', 'rgb(124, 58, 237)'],
        ['use-class', 'fill', ink],
        ['path-current', 'fill', ink],
        ['path-colors', 'fill', red, 0],
        ['path-colors', 'fill', 'rgb(59, 130, 246)', 1],
        ['path-colors', 'fill', black, 2],
        ['path-colors', 'fill', 'none', 3],
        ['path-colors', 'stroke', green, 3],
        ['outer-current', 'fill', ink],
        ['outer-none', 'fill', 'none'],
        ['outer-none', 'stroke', ink]
      ];
      snapshots[label] = {};
      for (const [id, property, value, index = 0] of expected) {
        const actual = style(id, property, index);
        const name = id + ' / path ' + index + ' / ' + property;
        snapshots[label][name] = actual;
        equal(actual, value, label + ' / ' + name);
      }
    };
    const beforeThemes = fullScans;
    const originalCopies = window.fixtureIds.map(id => copy(id));
    await sampleTheme('light', 'initial light');
    await sampleTheme('dark', 'switch to dark');
    await sampleTheme('light', 'switch back to light');
    check(window.fixtureIds.every((id, index) => copy(id) === originalCopies[index]),
      'theme / switching preserves the same icon nodes');
    equal(fullScans, beforeThemes, 'theme / class-only switching causes zero document icon scans');
    const changing = document.getElementById('use-current');
    changing.setAttribute('color', '#7c3aed');
    await tick();
    equal(style('use-current', 'fill'), 'rgb(124, 58, 237)',
      'mutation / use color updates the rendered copy');
    changing.setAttribute('style', 'fill:none;stroke:currentColor');
    await tick();
    equal(style('use-current', 'fill'), 'none', 'mutation / use inline style preserves fill none');
    equal(style('use-current', 'stroke'), 'rgb(124, 58, 237)',
      'mutation / use inline style preserves currentColor stroke');
    changing.removeAttribute('style');
    changing.removeAttribute('color');
    await tick();
    equal(style('use-current', 'fill'), 'rgb(20, 20, 20)',
      'mutation / removing overrides restores inherited theme color');
    equal(fullScans, beforeThemes, 'mutation / paint changes cause zero document icon scans');
    equal(window.fixtureFetchCalls.length, 1, 'offline / sprite fetched once through local stub');
    check(window.fixtureFetchCalls.every(url => url === './icons.svg'),
      'offline / no unexpected fetch request', window.fixtureFetchCalls, ['./icons.svg']);
    return {
      passed: results.filter(item => item.pass).length,
      failed: results.filter(item => !item.pass).length,
      total: results.length,
      results,
      snapshots,
      fullScans,
      streamedParagraphs: 2000,
      scope: 'Synthetic local fixtures and computed SVG styles in desktop Chromium. ArkWeb is untested.'
    };
  };

  const setup = `
window.requestAnimationFrame = callback => setTimeout(() => callback(performance.now()), 16);
window.fixtureFetchCalls = [];
window.fetch = async function(url) {
  window.fixtureFetchCalls.push(String(url));
  if (String(url) !== "./icons.svg") throw Error("Unexpected offline fixture URL");
  return { ok:true, text:async function(){ return ${JSON.stringify(sprite)}; } };
};
window.fixtureIds = ${JSON.stringify(cases.map(item => item.id))};
window.productionScript = ${JSON.stringify(script)};
window.eval(window.productionScript);
window.addEventListener('load', async function() {
  try {
    const result = await (${checks.toString()})();
    document.getElementById('result').textContent = JSON.stringify(result);
  } catch(error) {
    document.getElementById('result').textContent = JSON.stringify({ harnessError:String(error.stack || error) });
  }
});`;
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'chatgpt-svg-regression-'));
  const htmlPath = path.join(root, 'check.html');
  fs.writeFileSync(path.join(root, 'icons.svg'), sprite);
  fs.writeFileSync(htmlPath, '<!doctype html><html><head><meta charset="utf-8">' +
    '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; ' +
    'script-src \'unsafe-inline\' \'unsafe-eval\'; style-src \'unsafe-inline\'; img-src file: data:; connect-src \'none\'">' +
    '<style>body.light{color:#141414;background:#fff}body.dark{color:#f5f5f5;background:#171717}' +
    '.fixture{display:inline-block}.paint-ink{fill:currentColor}</style></head><body class="light">' +
    '<div id="initial"><svg><use id="icon" href="./icons.svg#plain"></use></svg></div>' +
    '<svg id="inline-original"><path fill-rule="evenodd" fill="currentColor" d="M1 1h18v18H1z"/></svg>' +
    fixtures + '<article></article><pre id="result">PENDING</pre><script>' +
    setup.replace(/<\/script/gi, '<\\/script') + '</script></body></html>');
  const chrome = process.env.CHROME_EXECUTABLE ||
    'C:/Program Files/Google/Chrome/Application/chrome.exe';
  const run = cp.spawnSync(chrome, [
    '--headless=new', '--disable-gpu', '--no-first-run', '--no-default-browser-check',
    '--disable-background-networking', '--disable-component-update', '--disable-sync',
    '--disable-extensions', '--disable-default-apps', '--disable-domain-reliability',
    '--metrics-recording-only', '--no-pings', '--disable-quic',
    '--proxy-server=http://127.0.0.1:9', '--host-resolver-rules=MAP * ~NOTFOUND',
    '--user-data-dir=' + path.join(root, 'profile'),
    '--virtual-time-budget=10000', '--dump-dom', pathToFileURL(htmlPath).href
  ], { encoding: 'utf8', windowsHide: true, timeout: 30000, maxBuffer: 4 * 1024 * 1024 });
  assert.equal(run.status, 0, 'browser exited successfully ' +
    String(run.error || run.stderr).slice(-1000));
  const found = run.stdout.match(/<pre id="result">([^<]+)<\/pre>/);
  assert.ok(found, 'browser returned a result');
  const result = JSON.parse(found[1].replace(/&quot;/g, '"').replace(/&amp;/g, '&'));
  assert.ok(!result.harnessError, result.harnessError);
  assert.ok(result.total >= 70, 'all baseline and color assertions completed');
  Object.assign(result, {
    sourcePath,
    sourceSha256: crypto.createHash('sha256').update(source).digest('hex'),
    testedAt: new Date().toISOString(),
    artifactsDirectory: root
  });
  if (reportPath) fs.writeFileSync(path.resolve(reportPath), JSON.stringify(result, null, 2) + '\n');
  for (const item of result.results) {
    if (!item.pass) console.log('FAIL ' + item.name + ' expected=' +
      JSON.stringify(item.expected) + ' actual=' + JSON.stringify(item.actual));
  }
  console.log(JSON.stringify({
    passed: result.passed, failed: result.failed, total: result.total,
    fullScans: result.fullScans, sourcePath, sourceSha256: result.sourceSha256,
    artifactsDirectory: root, reportPath: reportPath ? path.resolve(reportPath) : undefined
  }));
  process.exitCode = result.failed ? 1 : 0;
}

main().catch(error => {
  console.error('HARNESS ERROR ' + String(error.stack || error));
  process.exitCode = 2;
});
