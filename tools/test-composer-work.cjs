const fs = require('node:fs'), path = require('node:path'), os = require('node:os');
const ts = require(process.env.TYPESCRIPT_MODULE || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (m, f) => m._compile(ts.transpileModule(fs.readFileSync(f, 'utf8'), {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 }
}).outputText, f);
const script = require('../entry/src/main/ets/component/WebPerformanceScripts.ets').MEASURED_RENDER_JS;
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'composer-test-'));
const file = path.join(dir, 'fixture.html');
try {
  fs.writeFileSync(file, `<body><main></main><div id="editor" contenteditable></div><script>
    let frames = [], scans = 0, callbacks = [];
    window.requestAnimationFrame = f => frames.push(f);
    const query = Element.prototype.querySelectorAll;
    Element.prototype.querySelectorAll = function(s){if(this.id==='sample'||this.parentElement===editor)scans++;return query.call(this,s)};
    ${script}
    for(let i=0;i<2000;i++)editor.replaceChildren(document.createElement('span'));
    editor.dispatchEvent(new CompositionEvent('compositionupdate',{bubbles:true}));
    const sample = document.createElement('section');sample.id='sample';document.body.append(sample);
    function drain(){frames.splice(0).forEach(f=>f())}
    setTimeout(()=>{drain(); if(scans||!editor.firstChild)throw Error('typing');
      setTimeout(()=>{drain();document.title=scans===1?'PASS':'FAIL-'+scans},500)},0);
  </script>`);
  const run = require('node:child_process').spawnSync(process.env.CHROME_EXECUTABLE || 'C:/Program Files/Google/Chrome/Application/chrome.exe',
    ['--headless=new','--no-first-run','--disable-gpu','--user-data-dir='+path.join(dir,'profile'),'--virtual-time-budget=1200','--dump-dom',require('node:url').pathToFileURL(file).href],
    { encoding:'utf8',timeout:20000,windowsHide:true });
  if(!run.stdout?.includes('<title>PASS</title>')) throw Error(run.stdout?.slice(0,180) || 'browser failed');
  console.log('PASS 2000 editor updates ignored, queued page scan resumes after composition');
} finally { fs.rmSync(dir, { recursive:true, force:true, maxRetries:3 }); }
