"""Offline, alternating Chromium trace of the emitted ChatGPT injection scripts."""

import argparse
import json
import os
import re
import subprocess
from pathlib import Path

from playwright.sync_api import sync_playwright


COMPONENT = 'entry/src/main/ets/component/'
FILES = ['WebPerformanceScripts', 'WebOverlayNavigation', 'WebInteractionScripts', 'WebRenderingFixes']
EMIT = r"""
const ts = require(process.env.TYPESCRIPT_MODULE || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const vm = require('node:vm');
const scripts = {};
for (const source of JSON.parse(require('node:fs').readFileSync(0, 'utf8'))) {
  const context = {exports: {}};
  vm.runInNewContext(ts.transpileModule(source, {compilerOptions: {
    module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021
  }}).outputText, context);
  Object.assign(scripts, context.exports);
}
const injections = ['PASSIVE_ROOT_LISTENERS_JS', 'PULL_REFRESH_JS', 'WEB_OVERLAY_NAVIGATION_JS',
  'HAS_INVALIDATION_GUARD_JS', 'SCROLL_PERF_JS', 'MEASURED_RENDER_JS', 'SVG_EVENODD_FIX_JS'].map(key => {
  if (!scripts[key]) throw Error(key);
  return scripts[key];
});
process.stdout.write(JSON.stringify({injections, activity:scripts.WEB_TIMER_ACTIVITY_MONITOR_JS || null}));
"""


def load(revision, activity):
    if revision != 'current' and not re.fullmatch('[a-fA-F0-9]{7,40}', revision):
        raise ValueError('Specify a commit hash or current')
    files = [COMPONENT + name + '.ets' for name in FILES]
    if activity:
        files.append('entry/src/main/ets/app/WebLifecycle.ets')
    sources = [Path(file).read_text(encoding='utf8') if revision == 'current' else
               subprocess.check_output(['git', 'show', revision + ':' + file]).decode() for file in files]
    emitted = json.loads(subprocess.check_output(['node', '-e', EMIT], input=json.dumps(sources).encode()))
    if activity and not emitted['activity']:
        raise ValueError('Missing activity monitor for ' + revision)
    return emitted


HTML = '''<!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
<style>body{margin:0;font:14px/20px sans-serif}main{height:850px;overflow:auto;overflow-anchor:none}
section{padding:10px;border-bottom:1px solid silver}p{margin:0}img,video{display:block;width:224px;height:112px}
.katex{display:inline-block;padding:3px}math{font-size:18px}</style><main id="chat"></main>'''

SETUP = r"""async ({injections, activity}) => {
  const picture = 'data:image/svg+xml,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="224" height="112"><rect width="224" height="112" fill="teal"/></svg>');
  const formula = '<span class="katex"><math><mrow><msup><mi>x</mi><mn>2</mn></msup><mo>+</mo><mfrac><mi>y</mi><mn>3</mn></mfrac></mrow></math></span>';
  const block = '<p>' + 'Streamed text, with inline math. '.repeat(12) + '</p>' + formula.repeat(4);
  chat.innerHTML = Array.from({length:252}, (_, index) => '<section data-turn-id="'+index+'"><article>' +
    block.repeat(5) + (index%3 ? '' : '<img src="'+picture+'">') +
    (index%12 ? '' : '<video controls muted playsinline poster="'+picture+'"></video>') +
    '<span class="stream"><span>0</span></span><button>Copy</button></article></section>').join('');
  await Promise.all(Array.from(document.images, image => image.decode()));
  const canvas = document.createElement('canvas');
  const context = canvas.getContext('2d');
  const video = chat.querySelector('video');
  video.srcObject = canvas.captureStream(0);
  const track = video.srcObject.getVideoTracks()[0];
  window.draw = index => {
    context.fillStyle = index%2 ? 'teal' : 'navy';
    context.fillRect(0,0,160,90); track.requestFrame();
  };
  draw(0); await video.play();
  window.tail = chat.lastElementChild.querySelector('.stream');
  if (activity) {
    tail.setAttribute('data-message-status','streaming');
    chat.insertAdjacentHTML('beforeend','<form><textarea></textarea><button data-testid="send-button">Send</button></form>');
  }
  window.info = {nodes:document.getElementsByTagName('*').length, height:chat.scrollHeight,
    text:chat.textContent.length, images:document.images.length, videos:chat.querySelectorAll('video').length,
    formulas:chat.querySelectorAll('math').length, matches:0, scans:0, bridge:0, frames:0};
  window.ohosBridge = {onWebOverlayState(){info.bridge++;}};
  if (activity) {
    info.activityScans = 0;
    info.activityCalls = [];
    ohosBridge.onWebTimerActivity = busy => info.activityCalls.push(busy);
    const select = document.querySelector.bind(document);
    document.querySelector = selector => {
      if (selector.includes('aria-busy')) info.activityScans++;
      return select(selector);
    };
  }
  const matches = Element.prototype.matches, query = Element.prototype.querySelectorAll;
  const raf = window.requestAnimationFrame.bind(window);
  window.tick = () => new Promise(resolve => raf(resolve));
  Element.prototype.matches = function(selector){
    if(selector.startsWith('main article,'))info.matches++;
    return matches.call(this, selector);
  };
  Element.prototype.querySelectorAll = function(selector){
    if(selector==='[data-ohos-render-skip]')info.scans++;
    return query.call(this,selector);
  };
  window.requestAnimationFrame = callback => {info.frames++;return raf(callback);};
  for(const script of injections)window.eval(script);
  if (activity) {
    new Function('location',activity)({protocol:'https:',hostname:'chatgpt.com',port:''});
    if (info.activityScans!==1 || info.activityCalls.join()!=='true') throw Error('missing initial stream inspection');
    info.activityScans = 0;
  }
  for(let wait=0;wait<300;wait++){
    await tick();
    if(chat.querySelectorAll('[data-ohos-render-skip=ready]').length===252)break;
  }
  await tick();await tick();
  Element.prototype.matches = matches;
  info.ready = chat.querySelectorAll('[data-ohos-render-skip=ready]').length;
  info.live = chat.querySelectorAll('[data-ohos-live-turn]').length;
  info.setupFrames = info.frames;info.frames=0;info.bridge=0;
}"""

SCROLL = r"""async fullRange => {
  const gaps = [], hits = [];
  const limit = chat.scrollHeight-chat.clientHeight;
  const step = fullRange ? limit/36 : Math.min(410,limit/36);
  let peak = 0;
  let previous = await tick();
  for(let index=1;index<=72;index++){
    const start = performance.now();
    if(!chat.contains(document.elementFromPoint(167,311)))throw Error('missing scroll hit');
    hits.push(performance.now()-start);
    chat.scrollTop = Math.min(index,72-index)*step;
    if(index%6===0)draw(index/6);
    const token = document.createElement('span');token.textContent = String(index);
    tail.replaceChildren(token);
    const stamp = await tick();gaps.push(stamp-previous);previous=stamp;
    if (index===36) peak=chat.scrollTop;
  }
  await tick();await tick();
  const p95 = values => +values.sort((left,right)=>left-right)[Math.ceil(values.length*.95)-1].toFixed(3);
  return {p95:p95(gaps), over25:gaps.filter(value=>value>25).length, max:+Math.max(...gaps).toFixed(1),
    hitP95:p95(hits), peak, limit, endHeight:chat.scrollHeight, position:chat.scrollTop, playing:!chat.querySelector('video').paused};
}"""


def summarize(events):
    result = {}
    for name in ['HitTest', 'Layout', 'UpdateLayoutTree', 'Paint']:
        spans = sorted((event['pid'], event['tid'], event['ts'], event['dur']) for event in events
                       if event['name'] == name and event['ph'] == 'X' and 'dur' in event)
        ends = {}
        elapsed = 0
        for process, thread, start, duration in spans:
            key = (process, thread)
            last = ends.get(key, 0)
            elapsed += max(0, start + duration - max(start, last))
            ends[key] = max(last, start + duration)
        result[name] = [len(spans), round(elapsed / 1000, 2)]
    return result


def measure(browser, scripts, full_range):
    page = browser.new_page(viewport=dict(width=430, height=920), is_mobile=True, has_touch=True,
                            service_workers='block', offline=True)
    errors = []
    page.on('pageerror', lambda error: errors.append(str(error)))
    page.route('**/*', lambda route: route.abort())
    try:
        page.set_content(HTML)
        page.evaluate(SETUP, scripts)
        session = page.context.new_cdp_session(page)
        events = []
        session.on('Tracing.dataCollected', lambda packet: events.extend(packet['value']))
        session.send('Tracing.start', {'categories': 'devtools.timeline', 'transferMode': 'ReportEvents'})
        result = page.evaluate(SCROLL, full_range)
        completed = []
        session.once('Tracing.tracingComplete', lambda packet: completed.append(packet))
        session.send('Tracing.end')
        for _ in range(300):
            if completed:
                break
            page.wait_for_timeout(50)
        assert completed and not completed[0].get('dataLossOccurred'), 'missing or truncated Chrome trace'
        page.wait_for_timeout(800)
        result.update(page.evaluate('info'))
        result.update(summarize(events))
        if full_range:
            assert abs(result['peak'] - result['limit']) <= 2, result
        if scripts['activity']:
            assert result['activityCalls'] == [True], result
            page.evaluate("tail.removeAttribute('data-message-status')")
            page.wait_for_function('info.activityCalls.length > 1', timeout=3000)
            result['activityCalls'] = page.evaluate('info.activityCalls')
            assert result['activityCalls'] == [True, False], result
        assert result['HitTest'][0] and result['Paint'][0] and result['Layout'][0], result
        assert result['images'] == 84 and result['formulas'] == 5040 and result['videos'] == 21, result
        assert result['bridge'] == 0, result
        assert not errors, errors
        assert result['ready'] == 252 and result['live'] == 3 and result['playing'], result
        assert result['position'] == 0 and abs(result['endHeight']-result['height']) <= 2, result
        return result
    finally:
        page.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--baseline', default='a1f2a2f')
    parser.add_argument('--candidate', default='current')
    parser.add_argument('--rounds', type=int, default=3)
    parser.add_argument('--activity', action='store_true', help='Run the activity bridge with a local HTTPS location stub')
    parser.add_argument('--full-range', action='store_true', help='Scroll to the last turn and back in 72 frames')
    args = parser.parse_args()
    if args.rounds < 1 or args.baseline == args.candidate:
        parser.error('Choose distinct revisions and at least one round')
    sources = {revision: load(revision, args.activity) for revision in [args.baseline, args.candidate]}
    with sync_playwright() as api:
        browser = api.chromium.launch(executable_path=os.environ.get('CHROME_EXECUTABLE',
                                      'C:/Program Files/Google/Chrome/Application/chrome.exe'),
                                      headless=True, args=['--disable-background-networking', '--disable-sync'])
        try:
            for index in range(args.rounds):
                for revision in (reversed(sources) if index % 2 else sources):
                    result = measure(browser, sources[revision], args.full_range)
                    if args.activity and revision == 'current':
                        assert result['activityScans'] == 0, result
                    print(json.dumps(dict(browser=browser.version, revision=revision, trial=index + 1, **result)), flush=True)
        finally:
            browser.close()


if __name__ == '__main__':
    main()
