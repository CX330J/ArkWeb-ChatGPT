"""Compare local ChatGPT DOM rendering between two git revisions.

Run from the repository root with Python Playwright and Chrome installed.
The browser is offline. Only in-memory synthetic content is displayed.
Tap latency is from click-handler entry until the second animation frame,
not an estimate of hardware input-to-photon latency.
"""

import argparse
import json
import os
import subprocess
import re
from playwright.sync_api import sync_playwright
from pathlib import Path
SOURCE='entry/src/main/ets/component/WebPerformanceScripts.ets'
def load_script(rev):
    if rev != 'current' and not re.fullmatch('[a-fA-F0-9]{7,40}', rev):
        raise ValueError('Use a commit hash or current')
    source=Path(SOURCE).read_bytes() if rev=='current' else subprocess.check_output(['git','show',rev+':'+SOURCE])
    js=r"""const fs = require('node:fs'),vm=require('node:vm');
const ts = require(process.env.TYPESCRIPT_MODULE || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const c={exports:{}};
vm.runInNewContext(ts.transpileModule(fs.readFileSync(0,'utf8'),{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2021}}).outputText,c);
process.stdout.write(c.exports.MEASURED_RENDER_JS);"""
    return subprocess.run(['node','-e',js],input=source,capture_output=True,check=True).stdout.decode()
def measure(browser,script,shape,total):
    page=browser.new_page(viewport=dict(width=430,height=920),is_mobile=True,has_touch=True,service_workers='block',offline=True)
    page.route('**/*',lambda route:route.abort())
    try:
        page.set_content('''<!doctype html><meta name="viewport" content="width=device-width,initial-scale=1"><style>
        body{margin:0;font:14px/20px sans-serif}main{width:424px;height:844px;overflow:auto;overflow-anchor:none}main.narrow{width:350px}
  #turns>*{padding:8px 6px 10px;border-bottom:1px solid #ddd}p{margin:0 0 8px}pre{padding:2px;white-space:pre-wrap}
        table{width:100%;table-layout:fixed}small{font-variant-numeric:tabular-nums}#toggle{height:60px;width:150px;touch-action:manipulation}
  </style><button id="toggle">sidebar</button><main id="chat"><div id="turns"></div></main>''')
        count=page.evaluate(r'''([shape,total]) => {
                const rows=[], words='<span>short line. </span><em>case </em><small>64.21</small><a href="#fixture">test</a><span> 42 </span><strong>value</strong>';
                const inner='<div class="markdown">' + ('<p>'+words.repeat(3)+'</p>').repeat(11)+'<pre>'+words.repeat(2)+'</pre><table><tbody><tr><td>alpha</td><td>beta</td></tr></tbody></table></div><button>Copy</button>';
                for(let i=0;i<total;i++){
                        let msg='<div data-message-id="m'+i+'">'+inner+'</div>';
                        let row='<article>'+msg+'</article>';
                        if(shape==='nested')row='<section data-testid="conversation-turn-'+i+'" data-turn-id="t'+i+'"><div>'+row+'</div></section>';
                        if(shape==='message')row='<section data-testid="conversation-turn-'+i+'" data-turn-id="t'+i+'"><div>'+msg+'</div></section>';
                        if(shape==='shell')row='<article data-testid="conversation-turn-'+i+'">'+msg+'</article>';
                        if(shape==='mixed')row='<div><div data-testid="conversation-turn-'+i+'">'+row+'</div></div>';
                        rows.push(row);
                }
                if(shape==='shell'){const c=document.createElement("section");turns.before(c);c.append(turns);}
                turns.innerHTML=rows.join('');
                window.stat={click:[],input:[],frames:[],long:[]};
                window.raf=()=>new Promise(resolve=>requestAnimationFrame(resolve));
                window.longObserver=new PerformanceObserver(s=>stat.long.push(...s.getEntries().map(e=>e.duration)));
                longObserver.observe({type:'longtask'});
                toggle.addEventListener("click",e=>{
                            const now=performance.now();
                            chat.classList.toggle("narrow");
                            requestAnimationFrame(()=>requestAnimationFrame(()=>{stat.click.push(performance.now()-now);stat.input.push(now-e.timeStamp);}));
                });
                return [document.getElementsByTagName('*').length,chat.scrollHeight];}''',[shape,total])
        page.evaluate(script)
        page.wait_for_timeout(1050)
        initial=page.evaluate(r'''()=>{
                const measured=[...turns.querySelectorAll('[data-ohos-render-skip=ready]')];
                const skipped=[...turns.children].filter(e=>!e.querySelector('p').checkVisibility({contentVisibilityAuto:true})).length;
                return [chat.scrollHeight,measured.length,measured.filter(e=>getComputedStyle(e).contentVisibility==='auto').length,skipped]
        }''')
        assert abs(initial[0]-count[1])<=2, (shape,initial,count)
        page.evaluate('stat.long=[]')
        cdp=page.context.new_cdp_session(page)
        cdp.send("Performance.enable")
        def metrics():return {x['name']:x['value'] for x in cdp.send('Performance.getMetrics')['metrics']}
        before=metrics()
        for i in range(8):
            page.touchscreen.tap(74,30)
            page.wait_for_function('n=>stat.click.length>=n',arg=i+1,timeout=30000)
            page.wait_for_timeout(70)
        after=metrics()
        result=page.evaluate(r'''async()=>{
                    const start=chat.scrollHeight;
                    let last=await raf();
                    for(let i=0;i<72;i++){
                            chat.scrollTop+=(i<36?1:-1)*245;const now=await raf();
                            stat.frames.push(now-last);last=now
                    }
                    await raf();await raf();
                    function q(arr,p){return +[...arr].sort((a,b)=>a-b)[Math.max(0,Math.ceil(arr.length*p)-1)].toFixed(1)}
                    return {height:start,finalHeight:chat.scrollHeight,clickP50:q(stat.click,.5),clickP95:q(stat.click,.95),tapP50:q(stat.input,.5),frameP95:q(stat.frames,.95),longCount:stat.long.length,over25:stat.frames.filter(x=>x>25).length,maxLong:Math.max(...stat.long,0)};
        }''')
        assert count[1] == result['height'] == result['finalHeight'], 'scroll extents changed'
        result.update(elements=count[0],rows=initial[1],auto=initial[2],skipped=initial[3],layoutMs=round(1000*(after['LayoutDuration']-before['LayoutDuration']),1),styleMs=round(1000*(after['RecalcStyleDuration']-before['RecalcStyleDuration']),1))
        return result
    finally:page.close()
def run(revs,shapes,total=252,runs=1):
    scripts={r:load_script(r) for r in revs}
    with sync_playwright() as api:
        b=api.chromium.launch(executable_path=os.environ.get("CHROME_EXECUTABLE","C:/Program Files/Google/Chrome/Application/chrome.exe"),headless=True,args=['--disable-background-networking','--no-first-run','--disable-default-apps','--disable-sync','--no-default-browser-check','--disable-extensions','--disable-component-update'])
        try:
            print('Browser',b.version,flush=True)
            for i in range(runs):
                for shape in shapes:
                    for rev in (revs if i%2==0 else reversed(revs)):
                        print(json.dumps(dict(rev=rev,shape=shape,iteration=i+1,**measure(b,scripts[rev],shape,total))),flush=True)
        finally:b.close()

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--baseline', default='08b4726')
    parser.add_argument('--candidate', default='current')
    parser.add_argument('--rounds', type=int, default=3)
    parser.add_argument('--shapes', nargs='+', choices=['nested','message','flat','shell','mixed'],
                        default=['nested','shell','flat'])
    args = parser.parse_args()
    run([args.baseline, args.candidate], args.shapes, runs=args.rounds)
