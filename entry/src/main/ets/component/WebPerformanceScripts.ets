/**
 * 长页面渲染减负、滚动期降载与根节点被动监听。
 *
 * 三个脚本的分工与注入时机：
 *   · PASSIVE_ROOT_LISTENERS_JS —— documentStart：在网页框架挂载之前安装。
 *     把根节点（window/document/documentElement/body）上**省略 options** 的
 *     scroll 监听默认改成 passive。这样页面后续注册的滚动监听不会阻塞合成线程，
 *     滚动帧率直接受益。
 *     只动根节点、只动"没写 options"的注册：元素级监听（SPA 虚拟列表、抽屉、
 *     拖拽库）保持原语义，网页自己的 preventDefault 不会被静默吞掉。
 *     【Stage 2 / P2-10】只被动化 scroll。touchstart/touchmove/wheel 是可取消事件，
 *     滚动锁库（菜单/弹窗打开时锁背景滚动）依赖它们的 preventDefault；
 *     强行 passive 会让“菜单打开时背景仍能滚动”这类行为改变，收益却无法证明。
 *
 *   · SCROLL_PERF_JS —— documentEnd：补上元素级 scroll 被动监听，
 *     并暂停屏幕外的装饰性媒体，保留消息与用户播放。
 *
 *   · MEASURED_RENDER_JS —— documentEnd：用 content-visibility 跳过屏幕外内容，
 *     同时把 MutationObserver 的扫描工作挪到滚动结束之后（或按 <4ms/帧 分摊），
 *     避免 DOM 变更处理和滚动帧抢主线程。
 */

/** content-visibility 与容器查询的可用性判断做成独立常量，便于两处脚本复用。 */
const SUPPORT_GUARD: string =
  'if(!window.ResizeObserver||!window.MutationObserver||!window.CSS||'
  + '!CSS.supports("content-visibility","auto")||'
  + '!CSS.supports("contain-intrinsic-block-size","auto 1px"))return;';

/**
 * 根节点被动监听补丁（documentStart）。
 *
 * 为什么必须在 documentStart：
 *   documentEnd 注入时，网页框架（React/Vue/原生事件委托）早已把大部分监听注册完了，
 *   补丁只能影响"之后注册"的那部分。放到 documentStart，页面脚本一行都还没执行，
 *   后续所有根节点监听都会经过这里。
 *
 * 为什么只改根节点、且只改 scroll（Stage 2 / P2-10）：
 *   scroll 事件规范上不可取消，被动化在任何层级都零行为影响。
 *   touchstart/touchmove/wheel 可取消，网页常用 preventDefault 做滚动锁、下拉、
 *   阻止滚动链；把根节点上的它们静默改成 passive，会让“菜单/弹窗打开时背景不该滚”
 *   变成“照样滚”，属于改行为。收益（滚动起步快一点）无法抵消这个风险，故移除。
 *
 * 只处理 options 省略（undefined/null）的调用：
 *   显式传入 {passive:false} 或布尔 capture 的注册保持原样 —— 那是网页明确的意图。
 */
export const PASSIVE_ROOT_LISTENERS_JS: string = '(function(){try{'
  + 'if(window.__ohosPassiveRoot)return;window.__ohosPassiveRoot=1;'
  + 'if(typeof EventTarget==="undefined"||!EventTarget.prototype)return;'
  + 'var proto=EventTarget.prototype,orig=proto.addEventListener;'
  + 'if(!orig)return;'
  + 'var passiveTypes={scroll:1};'
  + 'function isRoot(t){'
  + 'return t===window||t===document||t===document.documentElement||t===document.body;}'
  + 'proto.addEventListener=function(type,listener,options){'
  + 'if(passiveTypes[type]&&isRoot(this)&&(options===undefined||options===null)){'
  + 'options={passive:true};}'
  + 'return orig.call(this,type,listener,options);};'
  + '}catch(e){}})();';

/**
 * 侧栏与长会话的渲染减负。
 *
 * 思路：先量到元素的真实高度，再用 content-visibility:auto 让屏幕外的部分跳过
 * 布局/绘制，同时用 contain-intrinsic-block-size 保留占位，滚动条长度不变。
 *
 * 和"直接隐藏"的本质区别：
 *   · DOM 全部保留 —— 网页自己的 querySelector、React 状态、事件委托都不受影响；
 *   · 高度保留 —— 滚动位置和锚定不跳；
 *   · :not(:focus-within) —— 正在编辑的元素永远不被跳过，输入不会掉焦点。
 *
 * 侧栏与浮层不参与测量，避免影响外部 SVG 图标和菜单动画。
 *
 * 通用大页面（文章、文档、信息流、表格、代码块）：
 *   仅当文档足够大（回合数或节点数超阈值）时才把 article / main>section /
 *   [role=article] / pre / table 也纳入观察。短页面不做任何额外扫描，
 *   避免为了一点收益给每个页面都加一层 MutationObserver/ResizeObserver 负担。
 *
 * 【Stage 2 的四项根因修复】
 *   P0-3 Radix portal 排除：打开 + 菜单时 MutationObserver 不再对弹层子树跑
 *        querySelectorAll；关闭时也不做 forget() 遍历。
 *   P0-3 流式快路径：流式 token 的 mutation.target 一定在已登记消息内部，
 *        一条 closest() 直接跳过，不再每个节点扫描一次。
 *   P0-3 交互闸门：pointerdown 后 300ms 内不跑 flush()（队列保留、稍后补扫），
 *        点击帧上零 querySelectorAll。
 *   P0-4 高度跟随：ResizeObserver 每次真实高度变化都刷新 --ohos-block-size。
 *        早期版本"量到第一次就 unobserve"会把 ChatGPT 的骨架占位高度（84px）
 *        当成最终高度，正文挂载后不再修正，屏幕外消息永久塌缩成 84px，
 *        文档总高缩水一半，打开会话时视口落进空白 —— 已回退，见脚本内注释。
 */
export const MEASURED_RENDER_JS: string = '(function(){'
  + 'if(window.__ohosMeasuredRender)return;' + SUPPORT_GUARD
  + 'var d=document,mark="data-ohos-render-skip";'
  // 【侧栏彻底排除（重要）】
  // 侧栏**永远不参与**这套 content-visibility 机制：不匹配、不登记、不扫描、
  // 不打 data-ohos-render-skip 标记。原因见下方 <style> 前的长注释：
  // 侧栏图标是外部 sprite 的 <use>，一旦所在行被 content-visibility 跳过，
  // 首次绘制就不解析外部引用，表现为"项目行没有文件夹图标 / 新聊天没有铅笔"，
  // 滚动或触摸触发重绘后才恢复。SIDEBAR_SEL 只用于"排除"，不做任何登记。
  + 'var SIDEBAR_SEL="nav,aside,[role=navigation]";'
  + 'var msgSel="main article,main [data-message-id],main [data-chatgpt-search-unit-key],'
  + 'main [data-turn-id],main [data-testid^=conversation-turn-]";'
  // A single section directly below main is often the entire scroll shell.
  // Containing that shell would prevent enrollment of its individual turns.
  + 'var genSel="article,main>section:not(:only-of-type),[role=article],pre,table";'
  + 'var selector=msgSel;'
  + 'var live="data-ohos-live-turn",latest=[],shown=[],publishQueued=false;'
  // 浮层根：Radix portal / dialog / menu / 输入条。这些子树与消息/侧栏无关，
  // 挂载与卸载都不应触发任何扫描（打开 + 菜单的动画帧必须干净）。
  + 'var OVERLAY_SEL="[data-radix-popper-content-wrapper],[role=menu],[role=menubar],'
  + '[role=dialog],[role=alertdialog],[role=listbox],[role=tooltip],'
  + '[data-radix-portal],[data-headlessui-portal],[data-floating-ui-portal],'
  + '[data-testid*=composer],[id=composer-plus-btn]";'
  // 交互闸门：pointerdown 之后这段时间内不跑 flush（由 CHAT_INPUT_FOCUS_JS
  // 写入 window.__ohosInteractionAt）。
  // 同时自己被动跟踪触摸/滚动/输入/组合输入：这些期间既不扫描 DOM，
  // 也不做整文档节点计数（isLarge）。
  + 'var INTERACT_GATE=300,IME_INTERACTION_GATE=400;'
  + 'var busyUntil=0,interactionUntil=0;'
  + 'function markBusy(){busyUntil=now()+INTERACT_GATE;}'
  + 'function markImeInteraction(){interactionUntil=now()+IME_INTERACTION_GATE;busyUntil=interactionUntil;}'
  + 'if(d.addEventListener){["beforeinput","input","compositionstart","compositionupdate","compositionend",'
  + '"touchstart","touchmove","pointerdown","scroll","wheel"].forEach(function(type){'
  + 'd.addEventListener(type,markBusy,{capture:true,passive:true});});}'
  // Keyboard open/close resizes the Web surface while the composer is laying
  // out. Defer measurement and observer flushes for the animation window.
  + 'if(window.addEventListener){window.addEventListener("focusin",markImeInteraction,{capture:true,passive:true});'
  + 'window.addEventListener("resize",markImeInteraction,{passive:true});}'
  + 'if(window.visualViewport&&window.visualViewport.addEventListener){'
  + 'window.visualViewport.addEventListener("resize",markImeInteraction,{passive:true});}'
  + 'var host=d.head||d.documentElement;if(!host)return;window.__ohosMeasuredRender=1;'
  + 'var style=d.createElement("style");style.id="ohos-measured-render";'
  // contain-intrinsic-size 用 auto，浏览器会记住上次真实高度，回滚时不会跳。
  //
  // 【var(--ohos-block-size,600px) 兜底（P1-9）】
  // 如果变量因为任何原因没写上，var() 在计算值阶段失效 -> 整条声明变成 none ->
  // 被跳过的元素高度塌成 0，滚动锚点会大幅跳动。给一个 600px 的合法兜底，
  // 最坏情况只是估高偏差，不会塌陷。
  //
  // 【最后 3 条消息永不跳过（P1-9）】
  // 流式追加只发生在最新消息里；跳过它会让 content-visibility 和 token append
  // 抢同一帧布局。最新 3 条强制 visible，彻底消除这条竞态。
  //
  + 'style.textContent="'
  + '[data-ohos-render-skip=ready]:not(:focus-within){'
  + 'content-visibility:auto;contain-intrinsic-block-size:auto var(--ohos-block-size,600px);}'
  + '[data-ohos-live-turn]{'
  + 'content-visibility:visible!important;contain-intrinsic-block-size:auto!important;}";'
  + 'host.appendChild(style);'
  + 'var sizes=new WeakMap();'
  // The last three children of each wrapper are not the last three messages.
  // Keep at most three outer turns in DOM order. A prepend must not make history
  // live. Coalesce writes so a large scan does not mark every row in transit.
  + 'function publishLatest(){publishQueued=false;var i,el,h;'
  + 'for(i=0;i<shown.length;i++){el=shown[i];if(latest.indexOf(el)>=0)continue;'
  + 'h=sizes.get(el);if(h!==undefined&&el.isConnected)el.style.setProperty("--ohos-block-size",h+"px");'
  + 'el.removeAttribute(live);}'
  + 'for(i=0;i<latest.length;i++)if(shown.indexOf(latest[i])<0)latest[i].setAttribute(live,"");'
  + 'shown=latest.slice();}'
  + 'function syncLatest(){if(!publishQueued){publishQueued=true;Promise.resolve().then(publishLatest);}}'
  + 'function remember(el){if(latest.indexOf(el)>=0)return;var i=latest.length;'
  + 'while(i&&(el.compareDocumentPosition(latest[i-1])&4))i--;'
  + 'if(i===0&&latest.length===3)return;latest.splice(i,0,el);'
  + 'if(latest.length>3)latest.shift();syncLatest();}'
  // 常量集中声明：4ms 是每帧给 DOM 扫描的预算；通用模式的两个触发阈值
  // （节点数 6000）与小块过滤阈值（160px）。
  // GENERAL_MIN_TURNS 是轻量结构提示（main 子节点数 / article 回合数），
  // GENERAL_FULL_INTERVAL 是轻量提示未命中时整文档节点计数的最小间隔。
  + 'var BUDGET=4,GENERAL_MIN_NODES=6000,GENERAL_MIN_BLOCK=160,'
  + 'GENERAL_MIN_TURNS=24,GENERAL_FULL_INTERVAL=20000;'
  + 'var queue=[],removed=[],resizePending=[],observed=new Set(),scheduled=0,scheduleId=0,'
  + 'scheduleTimeout=false,fullScan=0,budgetStart=0,active=!d.hidden;'
  + 'var general=false,lastGeneralCheck=-1,lastFullCount=-1;'
  + 'function now(){return window.performance&&window.performance.now?window.performance.now():Date.now();}'
  + 'function observeElement(el){if(!observed.has(el)){observed.add(el);resize.observe(el);}}'
  + 'function unobserveElement(el){resize.unobserve(el);observed.delete(el);}'
  // 高度只有在真正变化时才写变量：ResizeObserver 在滚动中也会触发，
  // 无条件写 style 会让每帧都有一次样式失效。
  //
  // 【P0-4 一次性测量 —— 已回退】
  // 旧实现第一次量到有效高度就写入 --ohos-block-size 并立刻 unobserve。
  // 真机 + CDP 实测证明这个前提不成立：ChatGPT 打开会话的前 1~3 秒先渲染
  // 骨架占位（每条 82~84px），正文是之后才挂载的。一次性测量正好量在骨架上，
  // 把 84px 锁死成占位高度并停止观察；正文随后长到 472px / 1995px 再也没人
  // 改回来。于是屏幕外的消息永久停留在 84px 的塌缩高度，文档总高从 3583px
  // 变成 1284px，视口正好落进一片空白 —— 这就是"打开会话一片空白，
  // 必须手动滑一下才出内容"的直接原因。
  //
  // 现在的规则：
  //   · 高度变化 ≥1px 就刷新 --ohos-block-size（ResizeObserver 本来只在尺寸
  //     变化时回调，稳定后不再有任何开销，所以"稳定后停止观察"没有收益）；
  //   · 第一次量到高度就标 ready，让 content-visibility 规则立即生效；
  //   · 只有"通用大页面小块"与已断开节点才 unobserve。
  // 这样占位高度始终跟着真实高度走，骨架 -> 正文的替换不会再留下错误估高。
  + 'var resize=new ResizeObserver(function(entries){if(!active)return;'
  + 'for(var i=0;i<entries.length;i++){var e=entries[i],el=e.target;'
  + 'if(now()<interactionUntil){if(resizePending.indexOf(el)<0)resizePending.push(el);schedule();continue;}'
  + 'if(!el.isConnected){unobserveElement(el);sizes.delete(el);el.removeAttribute(mark);continue;}'
  + 'var h=e.contentRect.height;if(h<=0)continue;'
  // 通用模式的小块（按钮行、单行代码、短表格）跳过收益极低，观察一次后直接出列，
  // 避免成百上千个小元素常驻 ResizeObserver。
  + 'if(el.getAttribute("data-ohos-general")==="1"&&h<GENERAL_MIN_BLOCK){'
  + 'el.setAttribute(mark,"small");unobserveElement(el);continue;}'
  + 'var prev=sizes.get(el);'
  // 1px 容差：亚像素抖动不写变量，避免流式输出时反复触发样式失效。
  + 'if(prev!==undefined&&Math.abs(prev-h)<1)continue;'
  + 'sizes.set(el,h);'
  // 最新 3 条消息本来就被 CSS 强制 visible，写变量对它们没有任何收益，
  // 而流式输出恰恰只在这几条里高频改变高度 —— 跳过可省掉每帧的样式失效。
  + 'if(latest.indexOf(el)<0)el.style.setProperty("--ohos-block-size",h+"px");'
  // Writing the same state marker again invalidates the data-attribute style selector.
  // Streaming size changes only need to update the intrinsic size, not rewrite this marker.
  + 'if(el.getAttribute(mark)!=="ready")el.setAttribute(mark,"ready");}});'
  // 通用块判定：匹配 genSel，但不是消息块（它们走原逻辑，不按高度过滤）。
  // 侧栏子树在 enroll/scan 入口就已经被 SIDEBAR_SEL 排除，这里不必再判。
  + 'function isGeneralEl(el){'
  + 'return general&&el.matches(genSel)&&!el.matches(msgSel);}'
  + 'function enroll(el,isGeneral){'
  // 侧栏子树一律不登记（图标是外部 sprite 的 <use>，跳过渲染就会丢图标）。
  + 'if(el.closest&&(el.closest(SIDEBAR_SEL)||el.closest(OVERLAY_SEL)))return;'
  + 'if(el.parentElement&&el.parentElement.closest(selector))return;'
  + 'if(!isGeneral)remember(el);'
  + 'if(el.hasAttribute(mark))return;'
  + 'if(isGeneral)el.setAttribute("data-ohos-general","1");'
  + 'el.setAttribute(mark,"pending");observeElement(el);}'
  // NodeIterator keeps its position even if the last visited turn is removed
  // between frames. Charge non-matches to the same budget as message rows.
  + 'function resumeScan(cursor){var el;if(!cursor.root.isConnected)return;'
  + 'while((el=cursor.nextNode())){'
  + 'if(el.matches(selector))enroll(el,isGeneralEl(el));'
  + 'if(now()-budgetStart>=BUDGET){queue.push(cursor);return;}}}'
  // 入口处再挡一次浮层子树（P0-3）：observer 已经过滤，这里兜住 fullScan / 未来
  // 新增调用路径，保证任何扫描都不会走进 popover / dialog / composer。
  // 侧栏同理：扫描入口直接返回，nav/aside 下的任何节点都不会被登记。
  // Mutation records and an older scan batch can both contain nodes that have
  // since been removed by SPA navigation. Never enroll their descendants.
  + 'function scan(root){if(!root.nodeType){resumeScan(root);return;}'
  + 'if(root.nodeType!==1||!root.isConnected)return;'
  + 'if(root.closest&&root.closest(OVERLAY_SEL))return;'
  + 'if(root.closest&&root.closest(SIDEBAR_SEL))return;'
  + 'if(root.matches(selector)){enroll(root,isGeneralEl(root));return;}'
  // 流式回复内部新增的段落不遍历；外层消息已由 ResizeObserver 跟踪。
  + 'if(root.parentElement&&root.parentElement.closest(selector))return;'
  + 'if(root===d.documentElement||root===d.body||root.tagName==="MAIN"){'
  + 'resumeScan(d.createNodeIterator(root,1));return;}'
  // Keep the native selector fast path for ordinary mutation subtrees.
  + 'var list=root.querySelectorAll(selector);'
  + 'for(var i=0;i<list.length;i++){'
  + 'enroll(list[i],isGeneralEl(list[i]));'
  + 'if(now()-budgetStart>=BUDGET){'
  + 'for(var j=i+1;j<list.length;j++)queue.push(list[j]);return;}}}'
  + 'function clearElement(el){sizes.delete(el);'
  + 'el.removeAttribute(mark);el.removeAttribute("data-ohos-general");'
  + 'el.style.removeProperty("--ohos-block-size");}'
  + 'function forget(root){if(root.nodeType!==1||root.isConnected)return;'
  + 'function drop(el){unobserveElement(el);clearElement(el);}'
  + 'if(root.hasAttribute(mark))drop(root);'
  + 'var list=root.querySelectorAll("[data-ohos-render-skip]");'
  + 'for(var i=0;i<list.length;i++)drop(list[i]);}'
  // 大页面判定：
  //   · 先做轻量结构探测（main 子节点数 / article 回合数），长会话通常直接
  //     命中，根本不触碰 getElementsByTagName("*")；
  //   · 不读取文档高度，避免首次注入时为探测大小强制布局；
  //   · 轻量探测未命中时，整文档节点计数也至少间隔 GENERAL_FULL_INTERVAL，
  //     且调用方（maybeEnableGeneral）保证不在触摸/滚动/输入期间执行。
  //   · general 一旦开启就短路，不再做任何探测。
  + 'function cheapLarge(){try{var main=d.querySelector("main");if(!main)return false;'
  + 'if(main.children&&main.children.length>=GENERAL_MIN_TURNS)return true;'
  + 'var arts=main.getElementsByTagName("article");'
  + 'return !!(arts&&arts.length>=GENERAL_MIN_TURNS);}catch(e){return false;}}'
  + 'function isLarge(){try{'
  + 'if(general)return true;'
  + 'if(cheapLarge())return true;'

  + 'var t=now();if(lastFullCount>=0&&t-lastFullCount<GENERAL_FULL_INTERVAL)return false;'
  + 'lastFullCount=t;'
  + 'return d.getElementsByTagName("*").length>=GENERAL_MIN_NODES;}catch(e){return false;}}'
  // 【P0-3 / B.5】只扫真正需要减负的容器，不再对整棵文档跑 14 条选择器的
  // querySelectorAll —— 后者在 200 条消息的长会话上是注入时最大的一笔同步开销。
  // 【侧栏已移除】旧实现还扫 nav/aside/[role=navigation]，这正是侧栏行被
  // 打上 data-ohos-render-skip 的入口；现在只扫 main，侧栏一个节点都不碰。
  + 'function scanRoots(){var list=[],i,r;'
  + 'var rs=["main"];'
  + 'for(i=0;i<rs.length;i++){r=d.querySelector(rs[i]);if(r)list.push(r);}'
  + 'for(i=0;i<list.length;i++){scan(list[i]);'
  + 'if(now()-budgetStart>=BUDGET){for(var j=i+1;j<list.length;j++)queue.push(list[j]);return;}}}'
  + 'function enableGeneral(){if(general)return;general=true;'
  + 'selector=msgSel+","+genSel;'
  + 'scanRoots();if(queue.length)schedule();}'
  + 'function maybeEnableGeneral(){if(general)return;'
  // 触摸/滚动/输入/组合输入期间直接返回（不推进 lastGeneralCheck，
  // 下次空闲时的 flush 或 boot 再检查）。
  + 'var t=now();'
  + 'if(t<busyUntil||window.__ohosInteractionAt&&t-window.__ohosInteractionAt<INTERACT_GATE)return;'
  // -1 是"还没检查过"的哨兵：performance.now() 在快页面上可能小于 2000，
  // 用 0 当哨兵会把首次检查也节流掉，导致通用大页面模式永远不启用。
  + 'if(lastGeneralCheck>=0&&t-lastGeneralCheck<2000)return;lastGeneralCheck=t;'
  + 'if(isLarge())enableGeneral();}'
  // 【滚动期暂停已移除】旧实现依赖 SCROLL_PERF_JS 在 <html> 上切换
  // data-ohos-scrolling 来推迟 flush。该属性切换本身会让 Blink 重算整棵
  // 文档（6 万节点实测 3.8~4.9s），已从 SCROLL_PERF_JS 删除，这里不再检查
  // 一个永远不会出现的属性。滚动期间的 childList 变更很少（滚动按钮只改
  // class/aria，不触发本观察器），剩余的扫描仍受 4ms/帧预算约束。
  //
  // 【交互闸门（P0-3 / B.2）】点击 + 打开菜单的那一帧绝不能跑扫描：
  // pointerdown 后 300ms 内直接推迟（队列原样保留，300ms 后补扫）。
  // 没有 CHAT_INPUT_FOCUS_JS 时 __ohosInteractionAt 是 undefined，行为不变。
  + 'function flush(){scheduled=0;scheduleId=0;scheduleTimeout=false;if(!active)return;'
  // fullScan 也必须算作"有活要干"：队列超过上限时会清空并只留 fullScan 标记，
  // 若这里只看 queue/removed，全量扫描会被永久跳过。
  + 'if(!queue.length&&!removed.length&&!resizePending.length&&!fullScan){budgetStart=0;return;}'
  + 'var t=now();'
  + 'if(t<busyUntil||t<interactionUntil||window.__ohosInteractionAt&&t-window.__ohosInteractionAt<INTERACT_GATE){'
  + 'scheduleAfter(INTERACT_GATE);return;}'
  + 'budgetStart=t;'
  + 'if(resizePending.length){var pendingResize=resizePending;resizePending=[];'
  + 'for(var rp=0;rp<pendingResize.length;rp++){var pendingEl=pendingResize[rp];'
  + 'if(pendingEl.isConnected){resize.unobserve(pendingEl);resize.observe(pendingEl);}}}'
  + 'if(removed.length){var gone=removed;removed=[];'
  + 'for(var r=0;r<gone.length;r++){forget(gone[r]);'
  + 'if(now()-budgetStart>=BUDGET){'
  + 'if(r+1<gone.length){removed=gone.slice(r+1).concat(removed);}if(removed.length||queue.length||fullScan)schedule();return;}}}'
  // A fresh document scan covers every root queued before this flush.
  + 'if(fullScan){fullScan=0;queue=[d.documentElement];}'
  + 'if(queue.length){var batch=queue;queue=[];'
  + 'for(var i=0;i<batch.length;i++){try{scan(batch[i]);}catch(e){}'
  + 'if(queue.length||now()-budgetStart>=BUDGET){'
  + 'if(i+1<batch.length){queue=batch.slice(i+1).concat(queue);}if(queue.length)schedule();return;}}}'
  + 'maybeEnableGeneral();budgetStart=0;}'
  + 'function cancelSchedule(){if(!scheduleId){scheduled=0;return;}'
  + 'if(scheduleTimeout)clearTimeout(scheduleId);else if(window.cancelAnimationFrame)window.cancelAnimationFrame(scheduleId);'
  + 'scheduleId=0;scheduled=0;scheduleTimeout=false;}'
  + 'function scheduleAfter(delay){if(!active||scheduled)return;scheduled=1;scheduleTimeout=true;'
  + 'scheduleId=setTimeout(function(){scheduleId=0;scheduleTimeout=false;scheduled=0;schedule();},delay);}'
  + 'function schedule(){if(!active||scheduled)return;scheduled=1;'
  + 'if(window.requestAnimationFrame){scheduleTimeout=false;scheduleId=window.requestAnimationFrame(flush);}'
  + 'else{scheduleTimeout=true;scheduleId=setTimeout(flush,16);}}'
  // 只观察 childList：属性变化（滚动中高频发生）不需要惊动这里。
  //
  // 【按帧批量处理】原实现是"每来一条 mutation 就地对新增子树跑一次 querySelectorAll"。
  // 流式回复时 React 每帧都会新增若干段落，等于每帧都要遍历一次子树 ——
  // 主线程被这些扫描切碎，表现为滚动和打字都发涩。改为把新增节点攒进队列，
  // 每帧最多处理 4ms；一帧内新增 50 个节点也只付一次调度开销。
  //
  // 【P0-3 快速路径】三条过滤，全部是 O(1) 的 matches/closest：
  //   · 浮层子树（portal/menu/dialog/composer）：挂载、卸载、内部更新全部忽略；
  //   · 已登记消息内部的变更（流式 token）：mutation.target 命中 selector -> 跳过；
  //   · 浮层内部节点的卸载：不对其做 forget() 遍历。
  // 打开 + 菜单时 dirty 保持 0，不调度 flush —— 弹层动画帧上零 querySelectorAll。
  //
  // 【队列上限】滚动中队列只进不出，极端页面（无限滚动）可能积到很大。
  // 超过 1500 条就清空并标记一次全量扫描：内存有界，滚动结束后补一次扫描即可。
  + 'var mutations=new MutationObserver(function(records){if(!active)return;'
  + 'var dirty=0,i,j;'
  + 'for(i=0;i<records.length;i++){var r=records[i],tgt=r.target;'
  + 'if(tgt&&(tgt.isContentEditable||tgt.tagName==="TEXTAREA"||tgt.tagName==="INPUT"))continue;'
  // 侧栏子树整体忽略：既不排队新节点，也不对卸载节点做 forget()。
  // 侧栏里既没有消息、也不该有任何被登记的元素，任何处理都是纯浪费。
  + 'if(tgt&&tgt.nodeType===1&&tgt.closest&&tgt.closest(SIDEBAR_SEL))continue;'
  + 'for(j=0;j<r.removedNodes.length;j++){var x=r.removedNodes[j];'
  + 'if(!x||x.nodeType!==1)continue;'
  // A closing portal cannot affect tracked content; never queue it.
  + 'if(x.matches&&x.matches(OVERLAY_SEL))continue;'
  + 'if(x.matches&&x.matches(SIDEBAR_SEL))continue;'
  // Deleting or moving an active turn can expose earlier history. Rebuild
  // only on that uncommon path, through the same resumable scan as overflow.
  + 'for(var a=0;a<latest.length;a++){if(x.contains(latest[a])){'
  + 'latest=latest.filter(function(el){return el.isConnected&&!x.contains(el);});'
  + 'syncLatest();fullScan=1;dirty=1;break;}}'
  + 'removed.push(x);}'
  // Portal roots live on body; their mount is never a message row.
  + 'if(tgt&&tgt.nodeType===1&&tgt.closest&&tgt.closest(OVERLAY_SEL))continue;'
  // Streaming: every added token/paragraph is inside an already-enrolled message.
  // One closest() per mutation record instead of one querySelectorAll per node.
  + 'if(tgt&&tgt.nodeType===1&&tgt.closest&&tgt.closest(selector))continue;'
  + 'for(j=0;j<r.addedNodes.length;j++){var n=r.addedNodes[j];'
  + 'if(!n||n.nodeType!==1)continue;'
  + 'if(n.matches&&n.matches(OVERLAY_SEL))continue;'
  + 'if(n.closest&&n.closest(OVERLAY_SEL))continue;'
  + 'if(n.matches&&n.matches(SIDEBAR_SEL))continue;'
  + 'if(n.closest&&n.closest(SIDEBAR_SEL))continue;'
  + 'queue.push(n);dirty=1;}}'
  + 'if(!dirty&&!removed.length)return;'
  + 'if(removed.length>1500){removed.length=0;}'
  + 'if(queue.length>1500){queue.length=0;fullScan=1;}'
  + 'schedule();});'
  + 'function pause(){if(!active)return;active=false;cancelSchedule();mutations.disconnect();resize.disconnect();'
  + 'queue.length=0;removed.length=0;resizePending.length=0;fullScan=1;}'
  + 'function resume(){if(active||d.hidden)return;active=true;mutations.observe(d.documentElement,{childList:true,subtree:true});'
  + 'observed.forEach(function(el){if(el.isConnected)resize.observe(el);else{observed.delete(el);clearElement(el);}});'
  + 'latest=latest.filter(function(el){return el.isConnected;});syncLatest();fullScan=1;schedule();}'
  + 'function visibility(){if(d.hidden)pause();else resume();}'
  + 'd.addEventListener("visibilitychange",visibility);window.addEventListener("pagehide",pause);'
  + 'window.addEventListener("pageshow",function(e){if(e.persisted)resume();});'
  + 'if(active){mutations.observe(d.documentElement,{childList:true,subtree:true});'
  + 'budgetStart=now();maybeEnableGeneral();if(!general)scanRoots();'
  + 'budgetStart=0;if(queue.length)schedule();}'
  + '})();';

/** Pause only offscreen decorative media; conversation and user playback stay untouched. */
export const OFFSCREEN_MEDIA_JS: string = "(function(){"
  + "if(window.__ohosMediaPause||!window.IntersectionObserver||!window.MutationObserver)return;"
  + "window.__ohosMediaPause=1;var d=document,active=!d.hidden,frame=0,queue=[],items=[],touched=new WeakSet();var MAX_MEDIA=96,MAX_ROOTS=64,SCAN_STEPS=128,SCAN_MS=4;"
  + "var SEL=\"video,[data-ohos-decorative],img[aria-hidden=true],svg[aria-hidden=true]\";"
  + "var KEEP=\"article,[data-message-id],[data-turn-id],[data-testid^=conversation-turn-],[data-chatgpt-search-unit-key],[data-ohos-live-turn],form,[contenteditable],[data-testid*=composer],[role=dialog]\";"
  + "function safe(el){if(!el.isConnected||touched.has(el)||el.closest(KEEP))return false;"
  + "return el.tagName!==\"VIDEO\"||(!el.controls&&el.muted&&el.loop&&el.autoplay);}"
  + "function restore(item){var el=item.el;"
  + "if(item.paused){item.paused=false;if(el.isConnected&&!touched.has(el)&&!el.ended){try{var p=el.play();if(p&&p.catch)p.catch(function(){});}catch(e){}}}"
  + "for(var i=0;i<item.animations.length;i++){var a=item.animations[i];"
  + "if(a.playState===\"paused\"){try{a.play();}catch(e){}}}item.animations=[];}"
  + "function update(item){var el=item.el;if(!safe(el)){restore(item);return;}"
  + "if(item.visible&&!d.hidden){restore(item);return;}"
  + "if(el.tagName===\"VIDEO\"&&!el.paused&&!el.ended){item.paused=true;el.pause();}"
  + "if(el.getAnimations){var list=el.getAnimations();for(var i=0;i<list.length;i++){var a=list[i];"
  + "if(a.playState!==\"running\"||!a.effect||a.effect.getTiming().iterations!==Infinity)continue;"
  + "a.pause();item.animations.push(a);}}}"
  + "var io=new IntersectionObserver(function(entries){if(!active)return;"
  + "for(var i=0;i<entries.length;i++){var e=entries[i];"
  + "for(var j=0;j<items.length;j++)if(items[j].el===e.target){items[j].visible=e.isIntersecting;update(items[j]);break;}}});"
  + "function enroll(el){if(items.length>=MAX_MEDIA||!el.matches(SEL)||!safe(el))return;"
  + "for(var i=0;i<items.length;i++)if(items[i].el===el)return;"
  + "items.push({el:el,visible:true,paused:false,animations:[]});io.observe(el);}"
  + "function clock(){return window.performance?window.performance.now():Date.now();}"
  + "function flush(){frame=0;if(!active)return;var start=clock(),steps=0;"
  + "for(var i=items.length-1;i>=0;i--){if(!safe(items[i].el)){io.unobserve(items[i].el);restore(items[i]);items.splice(i,1);}}"
  + "while(queue.length){var cursor=queue[0],el;"
  + "if(!cursor.root.isConnected){queue.shift();continue;}"
  + "while((el=cursor.nextNode())){enroll(el);steps++;if(steps>=SCAN_STEPS||clock()-start>=SCAN_MS){schedule();return;}}queue.shift();}}"
  + "function schedule(){if(active&&!frame)frame=window.requestAnimationFrame(flush);}"
  + "function enqueue(root){if(!root||root.nodeType!==1||root.closest(KEEP))return;"
  + "if(queue.length>=MAX_ROOTS)return;"
  + "var walker=d.createTreeWalker(root,1,{acceptNode:function(el){return el.matches(KEEP)?2:1;}});"
  + "enroll(root);queue.push(walker);schedule();}"
  + "var mo=new MutationObserver(function(records){if(!active)return;"
  + "for(var i=0;i<records.length;i++){var r=records[i];"
  + "if(r.target.nodeType===1&&r.target.closest(KEEP))continue;"
  + "if(r.removedNodes.length)schedule();"
  + "for(var j=0;j<r.addedNodes.length;j++)enqueue(r.addedNodes[j]);}});"
  + "function intent(e){var el=e.target&&e.target.closest?e.target.closest(SEL):null;if(!el)return;"
  + "for(var i=0;i<items.length;i++)if(items[i].el===el){restore(items[i]);items[i].paused=false;}"
  + "touched.add(el);schedule();}"
  + "function pause(){if(!active)return;active=false;if(frame)window.cancelAnimationFrame(frame);frame=0;queue=[];mo.disconnect();io.disconnect();"
  + "for(var i=0;i<items.length;i++)update(items[i]);}"
  + "function resume(){if(active||d.hidden)return;active=true;mo.observe(d.documentElement,{childList:true,subtree:true});"
  + "for(var i=items.length-1;i>=0;i--){if(!safe(items[i].el)){restore(items[i]);items.splice(i,1);}"
  + "else{io.observe(items[i].el);update(items[i]);}}enqueue(d.documentElement);}"
  + "function visibility(){if(d.hidden)pause();else resume();}"
  + "function boot(){if(!d.documentElement||d.hidden)return;active=true;"
  + "mo.observe(d.documentElement,{childList:true,subtree:true});enqueue(d.documentElement);}"
  + "d.addEventListener(\"pointerdown\",intent,{capture:true,passive:true});"
  + "d.addEventListener(\"keydown\",intent,{capture:true,passive:true});"
  + "d.addEventListener(\"visibilitychange\",visibility);"
  + "window.addEventListener(\"pagehide\",pause);"
  + "window.addEventListener(\"pageshow\",function(e){if(e.persisted)resume();});"
  + "boot();})();";

/**
 * 滚动期间的额外减负。
 *
 * 把 scroll 监听降级为 passive，并追加有界的屏幕外装饰媒体管理。
 *   根节点上的 scroll 已由 documentStart 的 PASSIVE_ROOT_LISTENERS_JS 处理；
 *   这里补它覆盖不到的元素级注册。scroll 事件本身不可取消（规范里它就是
 *   non-cancelable），所以加 passive 对网页逻辑零影响 —— 这是唯一的"白拿"优化。
 *   【为什么不顺手把 touchmove / wheel 也改成 passive】这两类事件是**可取消**的，
 *   网页常用 preventDefault 拦截（例如阻止滚动链、禁用双指缩放、自定义下拉）。
 *   元素级强行 passive 会让那些 preventDefault 静默失效，属于改行为，不做。
 *
 * 【已移除：滚动中给 <html> 加 data-ohos-scrolling 冻结动画/毛玻璃】
 *   原实现每次滚动开始/结束都在 <html> 上切换 data-ohos-scrolling，配合
 *     html[data-ohos-scrolling] [class*=animate-] { ... }
 *   这类**整文档后代选择器**。在 6 万节点的长会话上，一次属性切换会让 Blink
 *   重新匹配全部 62,710 个元素。CDP trace（127.0.0.1:5555，化工原理长会话）
 *   实测：UpdateLayoutTree 3,846ms / elementCount 62,710，一次手势要付两遍
 *   （加属性 + 120ms 后移除），单次滚动卡顿 4~7 秒。
 *   收益（暂停几个无限动画）远小于代价，整段删除。
 *
 * 注意：不改任何点击/长按行为，手势屏蔽仍由 ArkTS 侧的 onGestureRecognizerJudgeBegin 负责。
 */
export const SCROLL_PERF_JS: string = '(function(){'
  + 'if(window.__ohosScrollPerf)return;window.__ohosScrollPerf=1;'
  + 'try{'
  + 'var orig=EventTarget.prototype.addEventListener;'
  + 'EventTarget.prototype.addEventListener=function(type,fn,opts){'
  + 'if(type==="scroll"){'
  + 'if(opts===undefined||opts===null){opts={passive:true};}'
  + 'else if(typeof opts==="object"&&opts.passive===undefined){'
  + 'opts=Object.assign({},opts,{passive:true});}}'
  + 'return orig.call(this,type,fn,opts);};}catch(e0){}'
  + '})();' + OFFSCREEN_MEDIA_JS;

/**
 * 大页面 `:has()` 失效风暴防护（documentEnd）。
 *
 * 【问题（CDP trace + 逐元素失效记录，127.0.0.1:5555）】
 *   ChatGPT 的会话容器 `.group/thread-scroll-layout`（内含约 6 万个节点）上有
 *   若干 Tailwind `has-[...]` 规则：
 *     .has-[.composer-question-open]:[container-type:size]:has(.composer-question-open)
 *     .has-[[data-composer-expandable]]:[container-type:size]:has([data-composer-expandable])
 *     .has-[[data-thread-focus-mode]]:bg-surface:has([data-thread-focus-mode])
 *   滚动时 ChatGPT 会更新 data-thread-reading / data-thread-reading-passage，
 *   以及"回到底部"按钮的 class / aria-hidden / tabindex。Blink 为这些变化
 *   重新求值祖先上的 `:has()`，必须扫描容器的整棵子树：
 *     UpdateLayoutTree 3.9~5.0s，elementCount 62,710，一次手势 4~7 秒。
 *   这是本会话"滑动像卡死"的直接原因（JS 侧 profile 92.9% idle，纯原生样式失效）。
 *
 * 【修法】
 *   在 documentEnd（此时 SPA 会话内容尚未挂载、文档还很小）删除这些
 *   "祖先是大容器 + :has()" 的规则。规则删掉后 Blink 不再建立对应的失效集合，
 *   后续滚动只更新自己的状态属性，不再触发全子树扫描。
 *   实测（同一会话、同一手势序列）：长任务从 7.3s/4.2s 降到最大 191ms，
 *   5 次甩动滚动 5,554px 无一次秒级卡顿。
 *
 * 【为什么必须在 documentEnd 而不是会话渲染后】
 *   规则删除会让已存在的失效集合过期；若在 6 万节点已经渲染后删除，第一次
 *   滚动仍要付一次 ~4s 的全量重算。documentEnd 运行在 React 挂载会话之前，
 *   删除后新内容直接按"无这些规则"的样式表构建，没有过期集合。
 *
 * 【安全性】
 *   · 只删 selectorText 同时含 `:has(` 与下列大容器/组合器特征的规则；
 *     ChatGPT 改版后特征不存在时脚本自然 no-op，不会误删别的样式。
 *   · 被删规则只影响：输入框展开时的 container-type、阅读模式的背景色、
 *     流式内容的 sticky top。都是视觉细节，不影响登录/图标/滚动/输入。
 *   · 文档已是大页面（>20000 元素）时直接跳过，避免在用户滚动中触发重算。
 */
export const HAS_INVALIDATION_GUARD_JS: string = '(function(){'
  + 'if(window.__ohosHasGuard)return;window.__ohosHasGuard=1;'
  + 'var RE=/thread-scroll-layout|l_FOQD8M|thread-focus-mode|'
  + 'composer-question-open|composer-expand|in-progress-fixed-content/;'
  + 'var processed=new WeakMap(),pendingLinks=new WeakSet(),sheetObserver=null,active=!document.hidden;'
  + 'function strip(sheet,changed){if(!sheet)return 0;var rules;'
  + 'try{rules=sheet.cssRules;}catch(e){return 0;}if(!rules)return 0;'
  + 'if(!changed&&processed.get(sheet)===rules.length)return 0;var deleted=0;'
  + 'function walk(list,owner){var idx=[],j,r,sel;'
  + 'for(j=0;j<list.length;j++){r=list[j];sel=r.selectorText||"";'
  + 'if(sel.indexOf(":has(")>=0&&RE.test(sel)){idx.push(j);}'
  + 'if(r.cssRules&&r.cssRules.length)walk(r.cssRules,r);}'
  + 'for(j=idx.length-1;j>=0;j--){try{owner.deleteRule(idx[j]);deleted++;}catch(e){}}}'
  + 'walk(rules,sheet);processed.set(sheet,rules.length);return deleted;}'
  + 'function enroll(el){if(!el||el.nodeType!==1)return;'
  + 'if(el.tagName==="STYLE"){strip(el.sheet);}'
  + 'else if(el.tagName==="LINK"&&el.relList&&el.relList.contains("stylesheet")){'
  + 'if(!el.sheet&&!pendingLinks.has(el)){pendingLinks.add(el);'
  + 'el.addEventListener("load",function(){pendingLinks.delete(el);if(active)strip(el.sheet);},{once:true});}'
  + 'if(active)strip(el.sheet);}}'
  + 'function boot(){var sheets=document.styleSheets,initial=[],i;'
  + 'for(i=0;i<sheets.length;i++)initial.push(sheets[i]);'
  // Only already-mounted sheets are skipped on a large cold document.
  // New chunks are processed individually, without a full-page recount/flush.
  + 'var large=false;try{large=document.getElementsByTagName("*").length>20000;}catch(e){}'
  + 'if(!large)for(i=0;i<initial.length;i++){try{strip(initial[i]);}catch(e){}}'
  // Remember the large cold sheets without invalidating their rules on resume.
  + 'else for(i=0;i<initial.length;i++){try{processed.set(initial[i],initial[i].cssRules.length);}catch(e){}}'
  + 'var links=document.querySelectorAll("link[rel~=stylesheet]");'
  + 'for(i=0;i<links.length;i++)if(!links[i].sheet)enroll(links[i]);'
  + 'try{sheetObserver=new MutationObserver(function(recs){if(!active)return;'
  + 'for(var i=0;i<recs.length;i++){var ns=recs[i].addedNodes;'
  + 'if(recs[i].target.tagName==="STYLE")strip(recs[i].target.sheet,true);'
  + 'for(var j=0;j<ns.length;j++)enroll(ns[j]);}'
  + '});if(active)sheetObserver.observe(document.documentElement,{childList:true});'
  + 'if(active&&document.head)sheetObserver.observe(document.head,{childList:true,subtree:true});'
  + 'function pause(){active=false;sheetObserver.disconnect();}'
  // Reconcile stylesheets, never the streaming conversation DOM. New pending
  // links also need their one-shot load handler after a disconnected interval.
  + 'function resume(){if(active||document.hidden)return;active=true;'
  + 'var sheets=document.styleSheets;for(var i=0;i<sheets.length;i++)strip(sheets[i]);'
  + 'var links=document.querySelectorAll("link[rel~=stylesheet]");'
  + 'for(var j=0;j<links.length;j++)if(!links[j].sheet)enroll(links[j]);'
  + 'sheetObserver.observe(document.documentElement,{childList:true});'
  + 'if(document.head)sheetObserver.observe(document.head,{childList:true,subtree:true});}'
  + 'if(window.addEventListener){window.addEventListener("pagehide",pause);'
  + 'window.addEventListener("pageshow",function(e){if(e.persisted)resume();});'
  + 'document.addEventListener("visibilitychange",function(){if(document.hidden)pause();else resume();});}}catch(e){}'
  + '}'
  + 'if(document.readyState==="loading"){'
  + 'document.addEventListener("DOMContentLoaded",boot,{once:true});}else{boot();}'
  + '})();';

/**
 * 侧栏滚动锚定修正。
 *
 * 侧栏用 content-visibility 跳过屏幕外行之后，个别浏览器版本会出现
 * "拖动滚动条时位置回弹"。这里在侧栏容器上启用 overscroll-behavior:contain，
 * 阻止滚动链传到外层（外层是 Web 组件本身，滚到头会把整个页面一起拽）。
 * 纯 CSS，不碰 DOM 结构。
 */
export const SIDEBAR_SCROLL_CSS: string =
  'nav,aside,[role="navigation"]{overscroll-behavior:contain;}'
  + '.sidebar-item[data-sidebar-cycle-item],[data-sidebar-cycle-item]{'
  + 'overscroll-behavior:contain;overscroll-behavior-y:contain;}';
