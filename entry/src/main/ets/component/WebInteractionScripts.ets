/** 网页输入框只接受用户主动聚焦，覆盖聊天、设置搜索和网页弹窗。 */
export const CHAT_INPUT_FOCUS_JS: string = '(function(){'
  + 'if(window.__ohosInputFocus)return;window.__ohosInputFocus=1;'
  + 'var intent=0,intentField=null,tabIntent=0,amnesty=0,typedAt=0,typedField=null;'
  // 【登录域不设闸（P1-4）】SCRIPT_RULES 也命中 auth.openai.com：
  // 邮箱 -> 密码页切换、验证码页加载都靠页面 autofocus / 网络往返后的 focus()，
  // 经常超过 800ms 特赦窗口而被拦截或被 focusin 立刻 blur。防跳键盘只针对聊天页，
  // 登录域（auth.* / auth0.*）交还原生聚焦；pointerdown 时间戳照常写，
  // MEASURED_RENDER_JS 的交互门控在所有页面保持不变。
  // iframe 不放开：聊天页内嵌的 *.chatgpt.com 子框架同样会 autofocus 弹键盘，
  // 每个框架各自运行一份本脚本，框架内的点击 / 打字特赦照常生效。
  + 'var gated=true;'
  + 'try{var loc=window.location,host=loc&&loc.hostname;if(host&&/^auth\\d*\\./i.test(String(host)))gated=false;}catch(e){}'
  + 'function editable(el){if(!el||!el.closest)return null;'
  + 'var field=el.closest("input,textarea,[contenteditable]:not([contenteditable=false])");'
  + 'if(field&&field.tagName==="INPUT"&&/^(button|submit|reset|checkbox|radio|range|color|file|image|hidden)$/i.test(field.type))return null;return field;}'
  // 【pointerdown 阶段绝不能先失焦（Stage 2 / P0-2）】
  // 旧版 action() 只认 button/a/[role=button]/[type=submit]/send，点中 + 菜单里的
  // [role=menuitem]、[data-radix-collection-item]、label（上传行）或 popper 包装层时，
  // pointerdown 会把输入框 blur 掉：
  //   ① ChatGPT 的 React onBlur 先跑，输入法开始收起；
  //   ② Radix DismissableLayer 收到 focusOutside，在 click 派发之前就把菜单卸载；
  //   ③ 随后的 touchend/click 落在已不存在的节点上 -> “第一次点击没反应，第二次才行”。
  // 现在的规则：操作控件 + 浮层内部一律不 blur；普通空白区域仍然主动失焦（收起键盘）。
  // ACTION：任何可点击/可选中的控件（含嵌套 <svg>/<span>，closest 会向上找）。
  + 'var ACTION="button,a,[role=button],[role=menuitem],[role=menuitemradio],'
  + '[role=menuitemcheckbox],[role=option],[role=tab],[role=switch],[role=checkbox],'
  + '[aria-haspopup],[data-radix-collection-item],[data-testid*=composer],label,summary,[type=submit]";'
  // OVERLAY：popover / dialog / menu / listbox 根节点，其内部任意节点都禁止触发 blur。
  + 'var OVERLAY="[data-radix-popper-content-wrapper],[role=menu],[role=menubar],'
  + '[role=dialog],[role=alertdialog],[role=listbox],[role=tooltip],[data-radix-portal],'
  + '[data-headlessui-portal],[data-floating-ui-portal]";'
  + 'function inAction(el){return !!(el&&el.closest&&el.closest(ACTION));}'
  + 'function inOverlay(el){return !!(el&&el.closest&&el.closest(OVERLAY));}'
  + 'function nowMs(){return (window.performance&&performance.now)?performance.now():Date.now();}'
  // 给渲染减负脚本（MEASURED_RENDER_JS）用的“刚刚发生过交互”时间戳：
  // 每次 pointerdown 只写一个属性，不做任何 DOM 查询。
  + 'function markInteraction(){try{window.__ohosInteractionAt=nowMs();}catch(e){}}'
  // 【同组输入特赦（P1-4）】验证码 / 2FA 分格输入框在 input 事件里把焦点移到下一格，
  // 退格时移回上一格；粘贴整串后跳到最后一格。旧版只认“刚点过的那个框”，
  // 下一格的 focus() 被丢弃、select() 引起的 focusin 被 blur。现在：刚在某个输入框里
  // 打字（keydown / input / compositionend，1200ms 内），同一 form / fieldset / [role=group] /
  // 对话框、或 3 层祖先以内的另一个输入框也可以接收焦点。键盘本来就是弹起状态，
  // 不会出现“键盘自己跳出来”。点空白、点别处（pointerdown）会清掉这份特赦。
  + 'var GROUP="form,fieldset,[role=group],[role=dialog],[role=alertdialog]";'
  + 'function sameGroup(a,b){if(!a||!b)return false;if(a===b)return true;'
  + 'try{var ga=a.closest(GROUP);if(ga&&ga===b.closest(GROUP))return true;'
  + 'var root=document.body,p=a.parentElement;'
  + 'for(var i=0;p&&i<3&&p!==root&&p!==document.documentElement;i++,p=p.parentElement){'
  + 'if(p.contains&&p.contains(b))return true;}}catch(e){}return false;}'
  // 聚焦特赦：点过操作控件后的 800ms 内，页面脚本主动 focus() 不被拦截
  // （例如“编辑消息”先挂载编辑器再 textarea.focus()）。没有手势的自动 focus 仍被拦截。
  + 'function allowed(field){var t=Date.now();'
  + 'return (field===intentField&&t-intent<1200)||t-tabIntent<1200||t-amnesty<800'
  + '||(t-typedAt<1200&&sameGroup(typedField,field));}'
  + 'document.addEventListener("pointerdown",function(e){'
  + 'if(!e.isTrusted)return;markInteraction();if(!gated)return;'
  + 'var t=e.target;intentField=editable(t);intent=intentField?Date.now():0;tabIntent=0;typedAt=0;typedField=null;'
  // 重复点击输入框时省去第二次 closest；焦点在可编辑子树内时仍按所属输入框判断。
  + 'var focused=document.activeElement;'
  + 'if(!focused||focused===intentField)return;'
  + 'var active=editable(focused);'
  + 'if(!active||active===intentField)return;'
  + 'if(inAction(t)||inOverlay(t)){amnesty=Date.now();return;}'
  + 'active.blur();},{capture:true,passive:true});'
  // 不设闸的文档（登录域 / iframe）只保留上面的交互时间戳，不改写 focus、不 blur。
  + 'if(!gated)return;'
  // 软键盘输入常常没有可识别的 keydown（key 为 Unidentified 或干脆不派发），
  // 所以 input 与 compositionend 同样算“正在这个框里打字”。
  + 'function typed(e){if(!e.isTrusted)return;var f=editable(e.target);if(!f)return;'
  + 'intentField=typedField=f;intent=typedAt=Date.now();}'
  + 'document.addEventListener("keydown",function(e){if(!e.isTrusted)return;'
  + 'if(e.key==="Tab"){tabIntent=Date.now();return;}typed(e);},true);'
  + 'document.addEventListener("input",typed,{capture:true,passive:true});'
  + 'document.addEventListener("compositionend",typed,{capture:true,passive:true});'
  + 'var original=HTMLElement.prototype.focus;'
  + 'HTMLElement.prototype.focus=function(){var field=editable(this);'
  + 'if(field&&!allowed(field))return;return original.apply(this,arguments);};'
  + 'document.addEventListener("focusin",function(e){var field=editable(e.target);'
  + 'if(field&&!allowed(field))field.blur();},true);'
  + '})();';

/**
 * 手机点击去掉双击缩放等待；保留文本选择、原生滚动和手动输入。
 *
 * 全部是静态 CSS：只在样式解析时参与一次规则匹配，滚动期间不产生任何
 * 布局读取、样式写入或事件监听，对帧率零开销。
 * touch-action:manipulation 只关掉双击缩放等待，不改变滚动方向与惯性。
 *
 * 【覆盖面（Stage 2 / P1-5）】旧版只覆盖 button/a/[role=button]，Radix 菜单项
 * （div[role=menuitem]）、[aria-haspopup] 触发器、label 上传行、输入框都还带着
 * Chromium 的 300ms 双击缩放等待 —— 这正是“菜单项第一下点着发虚”的来源。
 * 这里补齐全部交互元素；**不能**用 *{touch-action:manipulation}，
 * 代码块横向滚动、图片裁剪等手势面需要保留自己的 touch-action。
 *
 * 【注入时机】由 HOVER_FIX_JS 在 documentStart 注入（不再是 documentEnd）：
 * 页面刚出现、onPageEnd 之前的第一次点击也能立刻享受零延迟。
 */
export const TOUCH_RESPONSE_CSS: string =
  'a,button,[role="button"],[role="menuitem"],[role="menuitemradio"],[role="menuitemcheckbox"],'
  + '[role="option"],[role="tab"],[role="switch"],[role="checkbox"],[aria-haspopup],'
  + '[data-radix-collection-item],[data-testid*="composer"],'
  + 'input,textarea,select,summary,label,[tabindex]{'
  + 'touch-action:manipulation;-webkit-tap-highlight-color:transparent;}'
  // 触摸端的 sticky :hover 不再做过渡动画（颜色瞬时切换，不会“粘住”一段动画）。
  + '@media (hover:none){'
  + 'a:hover,button:hover,[role="button"]:hover,[role="menuitem"]:hover,[aria-haspopup]:hover,'
  + 'input:hover,textarea:hover,select:hover,summary:hover,[tabindex]:hover{'
  + 'transition-duration:0s!important;transition-delay:0s!important;}}'
  + '@media (prefers-reduced-motion:reduce){html{scroll-behavior:auto;}}';

/**
 * 长距离下拉刷新。
 *
 * 只有同时满足下面三条才触发，避免和网页自身的滚动/选择/拖拽打架：
 *   1) 手指按下时，事件起点所在的滚动容器已经在顶部（scrollTop <= 0）；页面中途滑到顶不算，
 *      否则正常向上滚动会不断触发刷新；
 *   2) 向下拖动距离达到阈值（默认 180px）—— 用户要的是"下滑距离很长"才刷新；
 *   3) 拖动方向以纵向为主（|dy| > |dx| * 1.5），斜着划不触发。
 *
 * 为什么用 touchstart/touchmove 的 capture 阶段：
 *   ChatGPT 自己会在某些容器上 preventDefault 吞掉触摸事件；在 capture 上先看一眼
 *   不影响它后续的处理（这里从不 preventDefault，只是记录）。
 *
 * 下拉过程中的视觉反馈是一个固定在顶部中央的圆环：外圈是固定的轨道，内圈是环形进度，
 * 随下拉距离从 0 长到 100%，到 100% 时圆环变绿并显示"松开刷新"的提示。
 * 它是独立于网页 DOM 的一个 fixed 元素，不插入网页列表、不引起 React 重新渲染、不参与布局；
 * 位移用 transform（合成层），进度用 stroke-dashoffset（只重绘不重排）。
 *
 * 【滚动期布局读取】
 *   · touchstart 只排除交互控件并记录坐标，不读取布局或样式；
 *   · 首次有效下拉只查一次滚动容器和顶部位置，后续移动只更新进度。
 *     起手上滑、横滑或不在顶部时退出本次跟踪；
 *   · 真正需要画的时候，transform 与 stroke-dashoffset 通过 requestAnimationFrame
 *     合并成"每帧最多一次"写入，快速下滑/回滑不会同步触发布局抖动；
 *   · 从未触发过下拉时，圆环 DOM 根本不会被创建（applyPaint(0) 直接返回）。
 *
 * 【交互起点排除（Stage 2 / P2-12）】
 *   旧版只排除输入框。从 composer（form）、+ 菜单、dialog、按钮、label 上往下拖
 *   同样会点亮刷新圆环，甚至最终触发整页刷新、丢掉正在流式输出的回答。
 *   现在 touchstart 先做一次 closest(SKIP)：命中交互控件/浮层就直接不跟踪，
 *   每次触摸只多一次 closest（选择器已缓存，无布局、无样式读取）。
 *
 * 与 ArkTS 侧手势屏蔽的关系：
 *   onGestureRecognizerJudgeBegin 拦的是 PAN/DRAG/LONG_PRESS 手势识别器（原生侧），
 *   本脚本只读 touch 坐标、不回传任何拦截，两者互不干扰，原有屏蔽行为保持不变。
 */
export const PULL_REFRESH_JS: string = '(function(){'
  + 'if(window.__ohosPullRefresh)return;window.__ohosPullRefresh=1;'
  + 'var THRESHOLD=180,MAX_DY=420,GAP=1200,MIN_PULL_MS=350,MAX_DOWN_SPEED=0.85;'
  + 'var startY=0,startX=0,tracking=false,armed=false,activePointerId=null,dy=0,lastFire=0,startAt=0,lastY=0,lastMoveAt=0;'
  + 'var bar=null,arc=null,shown=false,pendingFrame=null,listening=false,pageAway=false;'
  + 'var useFrame=!!(window.requestAnimationFrame&&window.cancelAnimationFrame);'
  + 'function canPull(){return !pageAway&&!document.hidden;}'
  // 从触摸点向上找最近的纵向滚动容器。
  // 先比较 scrollHeight/clientHeight，只有确实溢出的祖先才读
  // getComputedStyle 确认 overflowY —— 大多数祖先在这里被直接跳过。
  + 'function scroller(el){'
  + 'while(el&&el!==document.body&&el!==document.documentElement){'
  + 'if(el.scrollHeight>el.clientHeight+1){'
  + 'var s=getComputedStyle(el);'
  + 'if(/(auto|scroll|overlay)/.test(s.overflowY))return el;}'
  + 'el=el.parentElement;}'
  + 'return document.scrollingElement||document.documentElement;}'
  + 'function atTop(el){'
  + 'if(el===document.scrollingElement||el===document.documentElement||el===document.body)'
  + 'return (window.scrollY||document.documentElement.scrollTop||0)<=0;'
  + 'return el.scrollTop<=0;}'
  // 圆环尺寸与 SVG 周长：r=18 -> 周长 2*pi*r ≈ 113.1，用来换算 dashoffset。
  // 整段都是网页侧 JS 字符串，字符串里的变量必须用 JS 侧声明，
  // 不能直接拼接 TS 常量的值（这里曾误写成 TS 变量，编译期找不到名字）。
  + 'var R=18,CIRC=2*Math.PI*R;'
  + 'function ensureBar(){'
  + 'if(bar)return bar;'
  + 'bar=document.createElement("div");bar.id="ohos-pull-refresh";'
  // 用 SVG 画环：两个 circle 共享圆心，轨道固定、进度圈的 dasharray/dashoffset 控制长度。
  // 初始 translateY(-56px) 收在屏幕上方，下拉时才滑下来。
  // transition 只写在创建时，后续每帧不再重复写 opacity 的过渡声明。
  + 'bar.style.cssText="position:fixed;left:50%;top:0;width:44px;height:44px;margin-left:-22px;'
  + 'z-index:2147483647;pointer-events:none;opacity:0;'
  + 'transform:translateY(-44px);'
  + 'transition:opacity .1s linear;";'
  + 'bar.innerHTML='
  + '"<svg viewBox=\\\"0 0 44 44\\\" width=\\\"44\\\" height=\\\"44\\\" style=\\\"display:block;overflow:visible\\\">"'
  + '+"<circle cx=\\\"22\\\" cy=\\\"22\\\" r=\\\"18\\\" fill=\\\"none\\\" stroke=\\\"rgba(128,128,128,.28)\\\" stroke-width=\\\"3\\\"/>"'
  + '+"<circle id=\\\"ohos-pull-arc\\\" cx=\\\"22\\\" cy=\\\"22\\\" r=\\\"18\\\" fill=\\\"none\\\" stroke=\\\"#10a37f\\\" stroke-width=\\\"3\\\"'
  + ' stroke-linecap=\\\"round\\\" stroke-dasharray=\\\"113.1\\\" stroke-dashoffset=\\\"113.1\\\"'
  + ' transform=\\\"rotate(-90 22 22)\\\" style=\\\"transition:stroke .15s linear\\"/>"'
  + '+"</svg>";'
  // 挂到 body：documentElement 上若被站点设了 transform/filter 会形成层叠上下文，
  // 把 fixed 子元素关进去，看起来就是"元素存在但看不见"。
  + '(document.body||document.documentElement).appendChild(bar);'
  + 'arc=bar.querySelector("#ohos-pull-arc");'
  + 'return bar;}'
  // 真正的绘制。只在当前帧回调或收起圆环（hideProgress）时调用。
  // 从未显示过、且本次也是隐藏时直接返回：零 DOM 创建、零样式写入。
  + 'function applyPaint(p){'
  + 'if(bar&&bar.isConnected===false){bar=null;arc=null;shown=false;}'
  + 'if(!shown&&p<=0)return;'
  + 'var b=ensureBar(),visible=p>0;'
  + 'var ratio=Math.min(1,p);b.style.willChange=visible?"transform,opacity":"auto";'
  + 'if(visible!==shown){b.style.opacity=visible?"1":"0";shown=visible;}'
  + 'if(!visible)return;'
  // 透明背景 + 浅色卡片：无论网页是深色还是浅色都能看清，不需要读网页主题。
  // 外层的 rotate 只是装饰性的转动，实际进度由内圈 dashoffset 表达。
  // 【可见性】起点必须让圆环在"刚开始下拉"时就露出来：
  //   原先写成 -56 + ratio*72，要 ratio≈0.78（下拉 140px）才进入屏幕，
  //   在那之前用户完全看不到任何反馈，像是"没有这个功能"。
  //   现在 -0.24 + ratio*1.18：ratio=0.13（下拉 23px）就开始露头，
  //   到 100% 时整体在屏幕内 52px 处，一直在视野里。
  + 'b.style.transform="translateY("+((ratio*1.18-0.24)*44).toFixed(1)+"px) rotate("+(ratio*220).toFixed(0)+"deg)";'
  + 'if(arc){'
  + 'arc.setAttribute("stroke-dashoffset",(CIRC*(1-ratio)).toFixed(1));'
  // 到 100% 换成更亮的绿色，提示"可以松手了"。
  + 'arc.setAttribute("stroke",ratio>=1?"#0ac97f":"#10a37f");}}'
  // 取消已排队的帧，避免手势结束后还多画一帧旧进度。
  + 'function hideProgress(){var frame=pendingFrame;pendingFrame=null;'
  + 'if(frame){if(useFrame)window.cancelAnimationFrame(frame.id);else clearTimeout(frame.id);}'
  + 'applyPaint(0);}'
  // 每帧最多一次写入：touchmove 可能一帧内触发多次，这里只保留最新进度。
  + 'function queuePaint(target){if(pendingFrame)return;'
  + 'var frame={};pendingFrame=frame;'
  + 'function run(){if(pendingFrame!==frame)return;pendingFrame=null;'
  + 'if(!tracking||!canPull()){cancel();return;}'
  + 'if(!armed){if(target.isConnected===false||!atTop(scroller(target))){cancel();return;}armed=true;}'
  + 'applyPaint(dy>=12?Math.max(0.02,dy/THRESHOLD):0);}'
  + 'frame.id=useFrame?window.requestAnimationFrame(run):setTimeout(run,16);}'
  // 注意：字符串里绝对不能写 // 注释 —— 生成出来的 JS 是一整行，
  // 行注释会把后面所有代码都注释掉，表现为 "Unexpected end of input"。
  // 【坐标字段】Touch 对象只有 clientX/clientY，没有 x/y。
  // 这里曾直接读 t.x/t.y，取到 undefined -> 距离算出 NaN -> paint 的 shown 恒为 false，
  // 真机上表现为"事件都收到了、日志正常，但圆环永远不出现"。
  // 统一走 pos() 归一化，touch 与 pointer 两条分支共用同一套坐标。
  + 'function pos(e){var t=e.touches&&e.touches.length?e.touches[0]:e;'
  + 'return {y:(t.clientY!==undefined?t.clientY:t.pageY),x:(t.clientX!==undefined?t.clientX:t.pageX)};}'
  // 交互起点（composer / 菜单 / 弹窗 / 按钮 / label / 输入框）不参与下拉刷新。
  + 'var SKIP="form,input,textarea,select,button,a,label,summary,[role=button],'
  + '[role=menuitem],[role=menu],[role=dialog],[role=listbox],[aria-haspopup],'
  + '[data-radix-popper-content-wrapper],[data-testid*=composer],'
  + '[contenteditable]:not([contenteditable=false])";'
  + 'function isInteractive(tgt){return !!(tgt&&tgt.closest&&tgt.closest(SKIP));}'
  // 按下只记录坐标：滚动容器延迟到"确实在下拉"时再解析，
  // 普通点击/轻触无需查询滚动高度或 getComputedStyle。
  + 'function beginAt(e,p){cancel();'
  + 'if(isInteractive(e.target)){tracking=false;return;}'
  + 'tracking=true;armed=false;dy=0;startY=p.y;startX=p.x;startAt=Date.now();lastY=p.y;lastMoveAt=startAt;}'
  + 'function moveTo(e,p){'
  // O(1) 早退：没有在跟踪（普通滚动/点击）直接返回，不碰 DOM。
  + 'if(!tracking)return;'
  + 'var sampleAt=Date.now(),sampleDt=sampleAt-lastMoveAt,sampleDy=p.y-lastY;'
  + 'if(sampleDy>0&&sampleDt>0&&sampleDy/sampleDt>MAX_DOWN_SPEED){cancel();return;}'
  + 'lastY=p.y;lastMoveAt=sampleAt;'
  + 'var d=p.y-startY;'
  + 'if(d<0){cancel();return;}'
  + 'var dx=Math.abs(p.x-startX);'
  // 横向为主 -> 用户在左右滑（例如消息横向滚动/侧栏手势），退出本次判定。
  + 'if(dx>=12&&dx>d*1.5){cancel();return;}'
  // 第一次下移就判定顶部，不能等到圆环显示时才检查，否则短距离滚到顶也会触发。
  + 'if(d===0||(armed&&d<12)){if(dy!==0){dy=0;hideProgress();}return;}'
  + 'dy=Math.min(d,MAX_DY);queuePaint(e.target);}'
  + 'function finish(event){if(!touch&&event&&event.pointerId!==activePointerId)return;'
  + 'if(!tracking||!canPull()){cancel(event);return;}'
  + 'var endedAt=Date.now();'
  + 'var fire=armed&&dy>=THRESHOLD&&endedAt-startAt>=MIN_PULL_MS&&endedAt-lastFire>GAP;'
  + 'cancel();'
  + 'if(!fire)return;'
  + 'try{var b=window.ohosBridge;'
  + 'if(b&&typeof b.onPullRefresh==="function"&&b.onPullRefresh()===true)lastFire=Date.now();}catch(e){}}'
  + 'function cancel(event){if(!touch&&event&&event.pointerId!==activePointerId)return;'
  + 'tracking=false;armed=false;activePointerId=null;dy=0;hideProgress();}'
  // 【必须用 touch，不能用 pointer】
  // 真机实测：页面一开始向下滚动，浏览器就把它当作滚动手势接管，
  // pointer 事件立刻收到 pointercancel，此后 pointermove 全部消失 ——
  // 只收到过一次 move（dy≈39），阈值永远凑不满。
  // touchmove 不同：它属于"已经开始的滚动"，在滚动过程中会持续派发，
  // 所以这里以 touch 为主；pointer 仅作为没有 touch 事件的环境（如 2in1 触控板）的兜底。
  + 'var touch="ontouchstart" in window||!window.PointerEvent;'
  + 'var types=touch?["touchstart","touchmove","touchend","touchcancel"]:["pointerdown","pointermove","pointerup","pointercancel"];'
  + 'function multi(event){return touch&&(!event.touches||event.touches.length!==1);}'
  + 'function begin(event){if(!canPull()||multi(event)){cancel();return;}'
  + 'if(!touch&&(event.pointerId===undefined||event.isPrimary===false||tracking&&event.pointerId!==activePointerId))return;'
  + 'beginAt(event,pos(event));if(!touch&&tracking)activePointerId=event.pointerId;}'
  + 'function move(event){if(!tracking)return;if(!touch&&event.pointerId!==activePointerId)return;'
  + 'if(!canPull()||multi(event)){cancel(event);return;}moveTo(event,pos(event));}'
  + 'function listen(enable){if(listening===enable)return;listening=enable;if(!enable)cancel();'
  + 'var method=enable?"addEventListener":"removeEventListener",options={capture:true,passive:true};'
  + '[begin,move,finish,cancel].forEach(function(handler,index){document[method](types[index],handler,options);});}'
  + 'function visibility(){listen(canPull());}'
  + 'window.addEventListener("pagehide",function(){pageAway=true;visibility();});'
  + 'window.addEventListener("pageshow",function(event){if(event.persisted){pageAway=false;visibility();}});'
  + 'document.addEventListener("visibilitychange",visibility);visibility();'
  + '})();';

/**
 * 触摸设备的 hover/none 两个查询必须互斥；复用原生 MediaQueryList 的变化事件。
 *
 * 【Stage 2 / P1-5 + P2-11：documentStart 注入触摸 CSS】
 * 旧版只包裹 matchMedia，不注入任何样式，而且触摸 CSS 在 documentEnd 才注入 ——
 * 页面出现后、onPageEnd 之前的第一次点击仍要付 300ms 双击缩放等待。
 * 现在把 TOUCH_RESPONSE_CSS（JSON.stringify 转义，避免引号拼接错误）在
 * documentStart 就写进 <head>，并给粗指针设备挂 html.ohos-touch；
 * matchMedia 改写放在样式注入之后执行。
 *
 * 开销说明：这里只包裹 window.matchMedia 一个函数，不注册任何滚动/触摸监听；
 * 页面不调用 matchMedia 时连函数体都不会执行，滚动期间零布局/绘制开销。
 */
export const HOVER_FIX_JS: string = '(function(){'
  + 'if(window.__ohosHv)return;window.__ohosHv=1;'
  + 'var d=document;'
  + 'function inject(){try{'
  + 'if(d.getElementById("ohos-touch-css"))return true;'
  + 'var h=d.head||d.documentElement;if(!h)return false;'
  + 'var s=d.createElement("style");s.id="ohos-touch-css";s.textContent=' + JSON.stringify(TOUCH_RESPONSE_CSS) + ';'
  + 'h.appendChild(s);return true;}catch(e){return false;}}'
  + 'if(!inject()){d.addEventListener("DOMContentLoaded",inject,{once:true});}'
  + 'var mm=window.matchMedia;if(!mm||!mm.call(window,"(pointer: coarse)").matches)return;'
  + 'if(d.documentElement)d.documentElement.classList.add("ohos-touch");'
  + 'var wrap=function(q){var fixed=q;if(typeof q==="string")fixed=q'
  + '.replace(/\\(\\s*(?:any-)?hover\\s*:\\s*hover\\s*\\)/gi,"(pointer: fine)")'
  + '.replace(/\\(\\s*(?:any-)?hover\\s*:\\s*none\\s*\\)/gi,"(pointer: coarse)");'
  + 'return mm.call(window,fixed);};'
  + 'Object.defineProperty(window,"matchMedia",{configurable:true,get:function(){return wrap;}});'
  + '})();';

// Enable only after device click-to-paint and sheet-close focus acceptance.
export const ENABLE_IDLE_FOCUS_PREWARM: boolean = false;

/** Warm non-editable focus once after readiness, yielding to all user intent. */
export const IDLE_FOCUS_PREWARM_JS: string = '(function(){'
  + 'if(window.__ohosFocusPrewarm)return;window.__ohosFocusPrewarm=1;'
  + 'var d=document,cancelled=false;'
  + 'function cancel(){cancelled=true;cleanup();}'
  + 'function cleanup(){["pointerdown","touchstart","keydown","focusin"].forEach(function(t){'
  + 'd.removeEventListener(t,cancel,true);});}'
  + '["pointerdown","touchstart","keydown","focusin"].forEach(function(t){'
  + 'd.addEventListener(t,cancel,{capture:true,passive:true});});'
  + 'function warm(){cleanup();if(cancelled||d.visibilityState!=="visible")return;'
  + 'if(d.activeElement&&d.activeElement!==d.body&&d.activeElement!==d.documentElement)return;'
  + 'var main=d.querySelector("main")||d.body;'
  + 'if(!main||!main.isConnected||main.isContentEditable||'
  + 'main.closest("input,textarea,select,[contenteditable]:not([contenteditable=false]),[hidden],[aria-hidden=true],[inert]"))return;'
  + 'var selection=window.getSelection&&window.getSelection();if(selection&&!selection.isCollapsed)return;'
  + 'if(main.hasAttribute("tabindex")&&main.getAttribute("tabindex")!=="-1")return;'
  + 'if(!main.hasAttribute("tabindex"))main.setAttribute("tabindex","-1");'
  + 'try{main.focus({preventScroll:true});}catch(e){}}'
  + 'function ready(){if(window.requestIdleCallback)window.requestIdleCallback(warm);else setTimeout(warm,250);}'
  + 'if(d.readyState==="loading")d.addEventListener("DOMContentLoaded",ready,{once:true});else ready();'
  + '})();';
