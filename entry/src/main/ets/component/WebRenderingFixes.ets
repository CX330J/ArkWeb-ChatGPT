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
  + 'var map=null,spriteUrl="",busy=false,queued=false;'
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
  + 'function copyPaint(src,dst){'
  + 'for(var k=0;k<PA.length;k++){var v=src.getAttribute(PA[k]);'
  + 'if(v!==null)dst.setAttribute(PA[k],v);}}'
  + 'function parseSprite(text){'
  + 'var out=Object.create(null),doc=new DOMParser().parseFromString(text,"image/svg+xml");'
  + 'var symbols=doc.querySelectorAll("symbol");'
  + 'for(var i=0;i<symbols.length;i++){var sym=symbols[i],id=sym.getAttribute("id");'
  + 'if(!id)continue;var group=d.createElementNS(NS,"g");copyPaint(sym,group);'
  + 'group.innerHTML=patchRules(sym.innerHTML);'
  + 'out[id]={vb:sym.getAttribute("viewBox")||"",inner:group.outerHTML};}'
  + 'return out;}'
  + 'function hrefOf(u){'
  + 'return u.getAttribute("href")||u.getAttributeNS(XLINK,"href")||"";}'
  + 'function idOf(href){'
  + 'var m=RE.exec(href);'
  + 'if(m)return m[2];'
  + 'return href.charAt(0)==="#"?href.slice(1):null;}'
  // 在 <use> 后面放一份内联副本；同一 id 只生成一次。
  + 'function materialize(u,refresh){'
  + 'if(!u||!u.parentNode)return;'
  + 'var id=idOf(hrefOf(u));'
  + 'if(!id||!map||!map[id])return;'
  + 'if(!refresh&&u.getAttribute("data-ohos-icon")===id)return;'
  + 'u.setAttribute("data-ohos-icon",id);'
  + 'var sib=u.nextElementSibling;'
  + 'if(sib&&sib.getAttribute&&sib.getAttribute("data-ohos-inline"))sib.parentNode.removeChild(sib);'
  + 'var svg=d.createElementNS(NS,"svg");'
  + 'copyPaint(u,svg);'
  + 'if(map[id].vb)svg.setAttribute("viewBox",map[id].vb);'
  + 'svg.setAttribute("width","100%");'
  + 'svg.setAttribute("height","100%");'
  + 'svg.setAttribute("aria-hidden","true");'
  + 'svg.setAttribute("data-ohos-inline",id);'
  + 'svg.innerHTML=map[id].inner;'
  + 'u.parentNode.insertBefore(svg,u.nextSibling);}'
  + 'function apply(){'
  + 'if(busy){queued=true;return;}'
  + 'var uses=d.querySelectorAll("use"),i,m,need=false,url="",id;'
  + 'for(i=0;i<uses.length;i++){'
  + 'm=RE.exec(hrefOf(uses[i]));'
  + 'if(!m)continue;'
  + 'need=true;if(!url)url=m[1];}'
  + 'if(!need)return;'
  + 'if(!spriteUrl)spriteUrl=url;'
  + 'if(map){'
  + 'for(i=0;i<uses.length;i++)materialize(uses[i]);'
  + 'return;}'
  + 'busy=true;'
  + 'fetch(spriteUrl,{cache:"force-cache"}).then(function(r){return r.text();})'
  + '.then(function(t){'
  + 'map=parseSprite(t);busy=false;'
  + 'for(id=0;id<uses.length;id++)materialize(uses[id]);'
  + 'if(queued){queued=false;apply();}'
  + '})'
  + '.catch(function(){busy=false;});}'
  + 'function boot(){'
  + 'apply();'
  + 'var mo=new MutationObserver(function(records){'
  + 'var i,j,n;'
  + 'for(i=0;i<records.length;i++){'
  + 'var r=records[i];'
  // href 变化（文件夹开/合）只关心 <use> 自身。
  + 'if(r.type==="attributes"&&r.target&&r.target.tagName&&r.target.tagName.toLowerCase()==="use"){'
  + 'if(r.attributeName==="href"){apply();return;}'
  + 'materialize(r.target,true);continue;}'
  // 流式文本与普通段落的增删不改变 SVG 引用。只检查新增子树，避免每次
  // token 更新都全页 querySelectorAll("use")；修复自己插入的内联副本也会跳过。
  + 'for(j=0;j<r.addedNodes.length;j++){n=r.addedNodes[j];'
  + 'if(!n||n.nodeType!==1)continue;'
  + 'if((n.tagName&&n.tagName.toLowerCase()==="use")||n.querySelector("use")){'
  + 'apply();return;}}}});'
  + 'mo.observe(d.documentElement,{childList:true,subtree:true,attributes:true,attributeFilter:["href"].concat(PA)});}'
  + 'if(d.readyState==="loading"){d.addEventListener("DOMContentLoaded",boot,{once:true});}else{boot();}'
  + '})();';
