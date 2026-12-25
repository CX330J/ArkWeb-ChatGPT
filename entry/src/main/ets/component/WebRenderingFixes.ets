/**
 * ArkWeb SVG 渲染修复：`fill-rule="evenodd"` 的路径会被整条丢弃。
 *
 * 【现象（真机 + CDP 实测，127.0.0.1:5555）】
 *   · 侧栏「新聊天」图标只剩外框，右上角的斜铅笔笔画不见；
 *   · 输入框右下角麦克风只剩底座 `◡`，上面的椭圆胶囊不见；
 *   · 项目文件夹图标成片缺失（尤其打开侧栏后的前几行）。
 *
 * 【定位过程】把图标原样克隆到固定定位的探针容器里逐个变量对比：
 *     A 原样（path 带 fill-rule="evenodd"）      -> 铅笔/胶囊缺失
 *     B 仅把 fill-rule 改成 nonzero               -> 完整显示
 *     C 原样 + translateZ(0)（强制独立合成层）    -> 仍然缺失
 *     D 麦克风 symbol 原样（evenodd）             -> 胶囊缺失
 *     E 麦克风 symbol 改 nonzero                  -> 完整显示
 *     F 只改 fill-rule、保留 clip-rule=evenodd    -> 完整显示
 *     G 只改 clip-rule、保留 fill-rule=evenodd    -> 仍然缺失
 *   结论：只有 `fill-rule="evenodd"` 会丢路径；`clip-rule` 无关；
 *   合成层提升、强制重绘、`RenderMode.SYNC_RENDER`（也实测过）都无效。
 *
 * 【修法】
 *   1) 行内 SVG（如「新聊天」图标）：注入 CSS
 *      `path[fill-rule=evenodd]{fill-rule:nonzero !important}`。
 *      `fill-rule` 是 CSS 属性，样式表规则能压过同名的呈现属性。
 *   2) 外部 sprite（`<svg><use href="/cdn/.../icons-xxx.svg#id">`，绝大多数图标）：
 *      CSS 进不去 `<use>` 的 shadow tree（实测给 `svg path` 上色，sprite 图标
 *      颜色不变），所以把 sprite 里的 symbol 抓下来、evenodd 改 nonzero 之后
 *      **在 `<use>` 旁边渲染一份内联副本**：
 *        · `<use>` 本身保留在 DOM 里（React 仍可更新它的 href），只是 display:none；
 *        · 副本是 `<svg viewBox="<symbol 的 viewBox>" width/height=100%>`，
 *          内容和 symbol 一致，缩放语义与原 `<use>` 等价；
 *        · 监听 href 变化（文件夹开/合会切换 symbol），变化时按新 id 重新生成。
 *
 * 【为什么不用"把 href 改成文档内 symbol"这种更轻的方案】
 *   实测过：改成 `#id` 后 ArkWeb 会偶发缓存一次"解析失败"，即使 symbol 已经在
 *   DOM 里也不再重试，个别行（首帧渲染的那批）永远不显示；手动重设 href 也只是
 *   有时有效。内联副本没有解析步骤，实测稳定复现"立刻出现"。
 */
export const SVG_EVENODD_FIX_JS: string = '(function(){'
  + 'if(window.__ohosSvgFix)return;window.__ohosSvgFix=1;'
  + 'var d=document;'
  + 'var NS="http://www.w3.org/2000/svg";'
  + 'var XLINK="http://www.w3.org/1999/xlink";'
  // m[1] 必须包含 `.svg`：这个前缀会直接拿去 fetch，少扩展名会 404。
  + 'var RE=/^(.*\\.svg)#(.+)$/;'
  + 'var map=null,spriteUrl="",busy=false,frame=null,FRAME_BUDGET=4;'
  + 'var active=false,timeout=0,ctl=null;'
  + 'var pending=new Map(),observed=new WeakMap(),MAX_PENDING=256,scans=[],scanIndex=0;'
  + 'var retryTimer=0,failures=0,retryAfter=0,attempt=0,overflow=false,live=null,cursor=0;'
  + 'function nowMs(){return (window.performance&&performance.now)?performance.now():Date.now();}'
  // 行内路径：CSS 直接压过呈现属性，同时覆盖后续动态插入的行内 SVG。
  + 'var st=d.createElement("style");st.id="ohos-svg-evenodd";'
  + 'st.textContent="path[fill-rule=evenodd]{fill-rule:nonzero !important;}use[data-ohos-icon]{display:none !important;}";'
  + '(d.head||d.documentElement).appendChild(st);'
  + 'function patchRules(s){'
  + 'return s.replace(/fill-rule="evenodd"/g,"fill-rule=\\"nonzero\\"")'
  + '.replace(/clip-rule="evenodd"/g,"clip-rule=\\"nonzero\\"");}'
  // 保留 symbol 的呈现属性；颜色继续用 currentColor 随主题继承。
  // use 属性放外层，symbol 属性放内层，保留原有继承优先级。
  + 'var PA=["fill","fill-rule","fill-opacity","stroke","stroke-width","stroke-opacity",'
  + '"stroke-linecap","stroke-linejoin","stroke-miterlimit","stroke-dasharray","stroke-dashoffset",'
  + '"color","opacity","class","style","transform","visibility"];'
  + 'var paintOptions={attributes:true,attributeFilter:PA},xlinkOptions={attributes:true};'
  + 'function copyPaint(src,dst){'
  + 'for(var k=0;k<PA.length;k++){var v=src.getAttribute(PA[k]);'
  + 'if(v!==null)dst.setAttribute(PA[k],v);}}'
  + 'function parseSprite(text){'
  + 'var out=Object.create(null),doc=new DOMParser().parseFromString(text,"image/svg+xml");'
  + 'var symbols=doc.querySelectorAll("symbol");'
  + 'for(var i=0;i<symbols.length;i++){var sym=symbols[i],id=sym.getAttribute("id");'
  + 'if(id)out[id]={symbol:sym,template:null};}return out;}'
  // Build only the symbols actually used, charging the first clone to the frame budget.
  + 'function templateFor(id){var icon=map[id];if(icon.template)return icon.template;'
  + 'var sym=icon.symbol,group=d.createElementNS(NS,"g");copyPaint(sym,group);'
  + 'group.innerHTML=patchRules(sym.innerHTML);'
  + 'var svg=d.createElementNS(NS,"svg"),vb=sym.getAttribute("viewBox");'
  + 'if(vb)svg.setAttribute("viewBox",vb);'
  + 'svg.setAttribute("width","100%");svg.setAttribute("height","100%");'
  + 'svg.setAttribute("aria-hidden","true");svg.setAttribute("data-ohos-inline",id);'
  + 'svg.appendChild(group);icon.template=svg;return svg;}'
  + 'function hrefOf(u){'
  + 'return u.getAttribute("href")||u.getAttributeNS(XLINK,"href")||"";}'
  + 'function idOf(href){'
  + 'var m=RE.exec(href);'
  + 'if(m)return m[2];'
  + 'return href.charAt(0)==="#"?href.slice(1):null;}'
  // 在 <use> 后面放一份内联副本；同一 id 只生成一次。
  + 'function materialize(u,refresh){'
  + 'if(!u||!u.isConnected||!u.parentNode)return;'
  + 'var id=idOf(hrefOf(u)),sib=u.nextElementSibling,oldId=u.getAttribute("data-ohos-icon");'
  + 'var inline=sib&&sib.getAttribute("data-ohos-inline");'
  + 'if(!id||!map[id]){if(oldId){u.removeAttribute("data-ohos-icon");'
  + 'if(inline===oldId)sib.remove();}return;}'
  // Namespaced attributes bypass attributeFilter. Only legacy xlink uses need this exception.
  + 'var options=u.hasAttributeNS(XLINK,"href")?xlinkOptions:paintOptions;'
  + 'if(observed.get(u)!==options){refresh=true;paintMo.observe(u,options);observed.set(u,options);}'
  + 'if(!refresh&&oldId===id&&inline===id)return;'
  + 'var svg=templateFor(id).cloneNode(true);'
  + 'copyPaint(u,svg);'
  + 'if(oldId!==id)u.setAttribute("data-ohos-icon",id);'
  + 'if(inline)u.parentNode.replaceChild(svg,sib);else u.parentNode.insertBefore(svg,u.nextSibling);}'
  + 'function schedule(){if(active&&frame===null&&!busy&&!retryTimer&&(pending.size||live||scanIndex<scans.length))frame=requestAnimationFrame(flush);}'
  + 'function enqueue(u,refresh){if(!active||!u||!u.isConnected||retryTimer||(!map&&nowMs()<retryAfter))return;'
  + 'if(!spriteUrl){var m=RE.exec(hrefOf(u));if(m)spriteUrl=m[1];}'
  + 'if(pending.size>=MAX_PENDING&&!pending.has(u)){if(refresh)observed.delete(u);if(!map)overflow=true;else if(!live||cursor)discover();return;}'
  + 'if(refresh||!pending.has(u))pending.set(u,refresh);schedule();}'
  // A live collection drops detached nodes. Rediscovery runs only on overflow
  // or a failed request and shares the normal 4 ms frame budget.
  + 'function discover(){scans=[];scanIndex=0;live=d.getElementsByTagName("use");cursor=0;schedule();}'
  + 'function release(abort){clearTimeout(timeout);timeout=0;if(abort&&ctl)ctl.abort();ctl=null;busy=false;}'
  + 'function reset(){pending.clear();scans=[];scanIndex=0;live=null;cursor=0;overflow=false;spriteUrl="";}'
  + 'function failed(token){if(token!==attempt)return;attempt++;release(true);reset();failures++;'
  + 'if(failures>3){retryAfter=nowMs()+30000;return;}'
  + 'retryTimer=setTimeout(function(){retryTimer=0;discover();},500*Math.pow(3,failures-1));}'
  + 'function load(){busy=true;var token=++attempt,options={cache:"force-cache"};'
  + 'ctl=typeof AbortController==="function"?new AbortController():null;if(ctl)options.signal=ctl.signal;'
  + 'timeout=setTimeout(function(){failed(token);},12000);'
  + 'try{fetch(spriteUrl,options).then(function(r){if(token!==attempt)return;if(r.ok===false)throw Error("sprite");return r.text();})'
  + '.then(function(t){if(token!==attempt)return;var parsed=parseSprite(t);'
  + 'if(!Object.keys(parsed).length)throw Error("empty sprite");release(false);'
  + 'map=parsed;failures=0;retryAfter=0;'
  + 'if(overflow){pending.clear();overflow=false;discover();}else schedule();})'
  + '.catch(function(){failed(token);});}catch(e){failed(token);}}'
  + 'function online(){if(!active||map||busy||!failures)return;'
  + 'clearTimeout(retryTimer);retryTimer=0;failures=0;retryAfter=0;discover();}'
  + 'function flush(){frame=null;if(!active||busy||retryTimer)return;var start=nowMs(),count=0;'
  + 'if(!map){while(!spriteUrl&&live&&cursor<live.length){var match=RE.exec(hrefOf(live[cursor++]));'
  + 'if(match){spriteUrl=match[1];break;}if(++count>=128||nowMs()-start>=FRAME_BUDGET){schedule();return;}}'
  + 'while(!spriteUrl&&scanIndex<scans.length){var scanWalker=scans[scanIndex],scanRoot=scanWalker.nodeType===1?scanWalker:scanWalker.root;'
  + 'if(!scanRoot.isConnected){scanIndex++;if(scanIndex>=scans.length){scans=[];scanIndex=0;}continue;}'
  + 'if(scanWalker.nodeType===1){scanWalker=d.createTreeWalker(scanWalker,1);scans[scanIndex]=scanWalker;}'
  + 'var scanNode=scanWalker.nextNode();if(!scanNode){scanIndex++;if(scanIndex>=scans.length){scans=[];scanIndex=0;}continue;}'
  + 'if(scanNode.localName==="use"){var scanMatch=RE.exec(hrefOf(scanNode));if(scanMatch){spriteUrl=scanMatch[1];enqueue(scanNode,false);break;}}'
  + 'if(++count>=128||nowMs()-start>=FRAME_BUDGET){schedule();return;}}'
  + 'if(!spriteUrl){pending.clear();live=null;return;}if(live){overflow=true;live=null;}load();return;}'
  + 'var batch=pending.entries();while(pending.size||live||scanIndex<scans.length){if(pending.size){'
  + 'var item=batch.next().value;pending.delete(item[0]);materialize(item[0],item[1]);}'
  + 'else if(scanIndex<scans.length){'
  + 'var walker=scans[scanIndex],scanRoot=walker.nodeType===1?walker:walker.root;'
  + 'if(!scanRoot.isConnected){scanIndex++;if(scanIndex>=scans.length){scans=[];scanIndex=0;}continue;}'
  + 'if(walker.nodeType===1){walker=d.createTreeWalker(walker,1);scans[scanIndex]=walker;}'
  + 'var node=walker.nextNode();if(node){if(node.localName==="use")enqueue(node,false);'
  + 'if(++count>=128||nowMs()-start>=FRAME_BUDGET)break;}else{scanIndex++;if(scanIndex>=scans.length){scans=[];scanIndex=0;}}}'
  + 'else if(cursor<live.length){materialize(live[cursor++],false);}else{live=null;break;}'
  + 'if(nowMs()-start>=FRAME_BUDGET||(live&&++count>=128))break;}schedule();}'
  + 'var paintMo=new MutationObserver(function(records){'
  + 'for(var i=0;i<records.length;i++){var r=records[i];'
  + 'if(PA.indexOf(r.attributeName)>=0||(r.attributeNamespace===XLINK&&r.attributeName==="href"))'
  + 'enqueue(r.target,true);}});'
  + 'function collect(n){if(!n||n.nodeType!==1||!n.isConnected)return;'
  + 'if(n.getAttribute("data-ohos-inline"))return;'
  + 'if(!map&&nowMs()<retryAfter)return;'
  + 'if(n.localName==="use"){enqueue(n,false);return;}if(!n.firstElementChild)return;'
  + 'if(scans.length>=MAX_PENDING){discover();return;}scans.push(n);schedule();}'
  + 'var mo=new MutationObserver(function(records){if(!active)return;'
  + 'var i,j,n;'
  + 'for(i=0;i<records.length;i++){'
  + 'var r=records[i];'
  // href 变化（文件夹开/合）只关心 <use> 自身。
  + 'if(r.type==="attributes"){if(r.target.localName==="use")enqueue(r.target,true);continue;}'
  // 流式文本与普通段落的增删不改变 SVG 引用。只检查新增子树，避免每次
  // token 更新都全页 querySelectorAll("use")；修复自己插入的内联副本也会跳过。
  + 'for(j=0;j<r.addedNodes.length;j++){n=r.addedNodes[j];'
  + 'collect(n);}}});'
  + 'function pause(){if(!active)return;active=false;attempt++;release(true);reset();'
  + 'if(frame!==null)window.cancelAnimationFrame(frame);frame=null;clearTimeout(retryTimer);retryTimer=0;'
  + 'mo.disconnect();paintMo.disconnect();observed=new WeakMap();window.removeEventListener("online",online);}'
  + 'function boot(){if(active||d.hidden)return;active=true;window.addEventListener("online",online);'
  + 'mo.observe(d.documentElement,{childList:true,subtree:true,attributes:true,attributeFilter:["href"]});'
  + 'if(map){discover();return;}if(nowMs()<retryAfter)return;'
  + 'var uses=d.querySelectorAll("use");for(var k=0;k<uses.length;k++)enqueue(uses[k],false);}'
  + 'window.addEventListener("pagehide",pause);window.addEventListener("pageshow",function(e){if(e.persisted)boot();});'
  + 'd.addEventListener("visibilitychange",function(){if(d.hidden)pause();else boot();});'
  + 'if(d.readyState==="loading"){d.addEventListener("DOMContentLoaded",boot,{once:true});}else{boot();}'
  + '})();';
