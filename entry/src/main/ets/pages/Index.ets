import { continuitySnapshot } from '../web/ContinuitySnapshot';
import { ContinuityFrame } from '../web/ContinuityFrame';
import { Wave3Telemetry, monotonicNowMs } from '../core/performance/Wave3Telemetry';
import { APP_FOREGROUND_KEY, NOTIFICATION_ROUTE_KEY } from '../core/notifications/NotificationModels';
import { STATUS_BAR_OVERLAY_COVERS_KEY, STATUS_BAR_OVERLAY_DARK_KEY, STATUS_BAR_OVERLAY_EVENT,
  DEFER_INACTIVE_BACKGROUND_KEY, CONTINUITY_SNAPSHOT_REVISION_KEY } from '../core/constants/StorageKeys';
import { WEB_TIMER_ACTIVITY_MONITOR_JS, WEB_TIMER_ACTIVITY_STATE_KEY, WEB_TIMER_BACKGROUND_BUSY_KEY,
  WEB_TIMER_PICKER_ACTIVE_KEY, WebTimerActivityState } from '../app/WebLifecycle';
import { systemToastOptions } from '../ui/shell/SystemToast';
import { StartupLoadingView } from '../ui/shell/StartupLoadingView';
import { NetworkHandoffToast } from '../ui/shell/NetworkHandoffToast';
import { ProxyMode, ScreeningPhase, ProxyRuntimeState as CapsuleProxyState } from '../contracts/ProxyContracts';
//这个框架是github框架的上载版本

import { CAPSULE_SETTINGS_OPEN_KEY } from '../ui/hub/CapsuleBackupPanel';
import { webview } from '@kit.ArkWeb';
import { BusinessError, pasteboard, deviceInfo } from '@kit.BasicServicesKit';
import { WEB_DARK_MODE, WEB_THEME_EVENT } from '../core/constants/StorageKeys';
import { AbilityConstant, common, Want } from '@kit.AbilityKit';
import { resourceManager } from '@kit.LocalizationKit';
import { OAuthSheet } from '../component/OAuthSheet'
// ===== Stage 3: ArkWeb-Muse 1:1 shell =====
// AppCoordinator 持有全部非 UI 服务（核心服务 / HUKS / 账号仓库 / 会话隔离 /
// 代理管理器 / 订阅 / 指纹脚本 / 下载），每次状态迁移后推送一份不可变
// AppUiSnapshot；本页只做投影与转发。EntryAbility.onCreate 已预载同一个实例。
import { AppCoordinator, AppUiSnapshot, buildDefaultAppUiSnapshot } from '../app/AppCoordinator';
import { DownloadConfirmDialog as CoordinatorDownloadConfirmDialog } from '../app/WebDownloadService';
import { ControlHubModalHost, FingerprintSheetHost, SubscriptionSheetHost } from '../app/ShellPanels';
import { HubTab, isFingerprintSelfTestUrl } from '../ui/hub/ControlHubSheet';
import { shouldShowUpdateBadge } from '../core/update/GitHubUpdateChecker';
import { EdgeControlPill } from '../ui/shell/EdgeControlPill';
import { MuseAccountProfile, SwitchProgressStage } from '../contracts/ProfileContracts';
import { getOrBuildDocumentStartScripts } from '../fingerprint/DocumentStartScriptCache';
import { ProxyRuntimeState } from '../contracts/ProxyContracts';
import { WebLoadState, WebNavCommand } from '../contracts/WebContracts';
import { fingerprintSheetTitle } from '../ui/accounts/FingerprintDetailSheet';
import { setProxyUiDark } from '../ui/proxy/ProxyUiModels';
import { Palette, getPalette } from '../ui/theme/DesignTokens';
import { CHAT_INPUT_FOCUS_JS, ENABLE_IDLE_FOCUS_PREWARM, IDLE_FOCUS_PREWARM_JS, HOVER_FIX_JS, PULL_REFRESH_JS } from '../component/WebInteractionScripts';
import { PASSIVE_ROOT_LISTENERS_JS, MEASURED_RENDER_JS, SCROLL_PERF_JS, SIDEBAR_SCROLL_CSS, HAS_INVALIDATION_GUARD_JS } from '../component/WebPerformanceScripts';
import { SVG_EVENODD_FIX_JS } from '../component/WebRenderingFixes';
import { WEB_OVERLAY_NAVIGATION_JS, DISMISS_WEB_OVERLAY_JS } from '../component/WebOverlayNavigation';
import { canonicalHandoffUrl, isHttpOrHttpsUrl, mayBeExternalScheme } from '../component/WebNavigationHelpers';
import { WebContextMenuState, WebContextMenuType, classifyWebContextMenu, resolveImageDownloadProxy } from '../component/WebContextMenuState';
// 120Hz 交互窗口：onTouch 采样驱动的 displaySync 泵（零 onScroll IPC）。
// 该模块只依赖 displaySync 与 UIContext 两个类型，直接 import 不会拉长冷启动。
import { DisplaySync120HzBooster, FRAME_BOOST_FLING_MS, isFrameBoostReleaseTouch, shouldRearmFrameBoost, TOUCH_KIND_DOWN, TOUCH_KIND_MOVE } from '../core/performance/FrameRateHelper';
// 渲染进程 ANR 策略：宽限期后终止一次卡死的渲染进程，由既有 onRenderExited 负责重载。
import { ANR_GRACE_PERIOD_MS, RenderAnrPolicy } from '../web/RenderAnrPolicy';
// 设备门控的 API 26 Web 属性（2in1 上不应用）+ benchMode 专用 onConsole。
import { BenchConsoleModifier, FULLSCREEN_VIDEO_OVERLAY } from '../web/WebAttributeModifiers';
// 内存压力 -> ArkWeb 桥：EntryAbility.onMemoryLevel 通过静态 sink 找到当前页面控制器。
import { WebMemoryTrimSink } from '../web/WebMemoryTrim';
import { appLogger } from '../core/logging/SafeLogger';
// ===== 网络切换（handoff）期间的文档保留（ArkWeb-Muse e7f7d33）=====
// 原生入口（WebEgressGate）在切换时切断传输但保留 DOM；HandoffNavigation 负责
// 区分"屏幕上仍是旧文档"与"新导航已在途"，让被切断的旧 epoch 错误不会顶掉会话页面。
import { WebEgressGate } from '../proxy/core/WebEgressGate';
import { HandoffNavigation, shouldPreserveDocumentAcrossHandoff, shouldPublishWebNetworkOffline, shouldReloadOnGateOpen, shouldShowStartupLoading } from '../web/HandoffNavigation';
// ===== 冷启动加速（从 ArkWeb-Muse 移植）=====
// Blankless 首屏快照两阶段协议（get before load / set after load）+ 账号/无痕
// 隐私隔离；post-gate 精简 CDN 预连接（仅代理门禁验证通过且首屏绘制后）。
import {
  prepareBlanklessNavigationCapacity,
  isStableBlanklessLanding,
  BlanklessCommitResult,
  BlanklessEligibilityInput,
  BlanklessInfoLike,
  BlanklessPrepareResult,
  BlanklessSessionController,
  clearAllBlanklessCacheSafe,
  enableBlanklessLoadingSafe,
  queryBlanklessInfoSafe,
  shouldDeferSpinnerForActivatedBlankless
} from '../web/BlanklessLoadingPolicy';
import {
  beginPostGatePrewarmEpoch,
  isChatGptOrigin,
  POST_GATE_PREWARM_DEFER_MS,
  POST_GATE_PREWARM_STAGGER_MS,
  prewarmPostGateChatGptOrigin,
  POST_GATE_CHATGPT_PREWARM_TARGETS,
  shouldRunDeferredPostGatePrewarm,
  shouldSchedulePostPaintPrewarm
} from '../app/WebHostBridge';
import { StartupPhase } from '../app/StartupTimingPolicy';
import {
  buildChatGptBridgePermission,
  isTrustedChatGptOrigin,
  strictHttpsHost,
  shouldBlockUnsafeTopLevelNavigation,
  SCHEME_MAILTO, SCHEME_QQ_LOGIN, SCHEME_SMS, SCHEME_TEL, SCHEME_WEIXIN
} from '../app/WebSecurityPolicy';
import { isBlankPopupTarget, shouldUsePhotoViewPicker } from '../app/ChatGptUploadPopupPolicy';
// 写 mihomo 配置文件用。**必须是普通 import，不能用 lazy**：
// lazy 导入在 aboutToAppear 阶段可能尚未求值，调用会静默失败（实测踩过）。
// 与文件后面 `import lazy { fileIo as fs }` 是两个不同的本地名，不冲突。
import { fileIo } from '@kit.CoreFileKit';
// 以下模块只在事件回调里用到：改为 lazy，把它们的求值开销移出冷启动关键路径
// （官方冷启动文档：减少启动路径上的模块数量与 import 规模）
import lazy { http } from '@kit.NetworkKit';
import lazy { image } from '@kit.ImageKit';
import lazy { photoAccessHelper } from '@kit.MediaLibraryKit';
import lazy { cameraPicker } from '@kit.CameraKit';
import lazy { fileIo as fs, picker } from '@kit.CoreFileKit';
import lazy { call } from '@kit.TelephonyKit';


//const url = "https://web.feishu.cn"; //飞书
//const url = "https://music.163.com";  //网易云音乐
//const url = "https://www.bilibili.com";  //B站
//const url = "https://chat.deepseek.com";  //deepseek
//const url = "https://www.iconfont.cn";  //阿里巴巴矢量图库
const url = "https://chatgpt.com";
//const url = $rawfile('index (2).html')
//const url = "https://oc.sjtu.edu.cn";
//const url = "https://shuiyuan.sjtu.edu.cn";

// UA设置（修改为更精准的移动端标识）
const forceMobileUA = false;  // 强制手机UA开关设置为true
const mobileUserAgent = "Mozilla/5.0 (Linux; Android 13; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36"; // 移动端Chrome UA
const pcUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"; // PC端Chrome UA
const titleBlankHeight = 0;  //空白标题栏的高度，如果你的网页最上面一排没有按钮和需要点击的内容，可以设置为0

// 注入脚本作用的站点规则（web.d.ts:3561-3568 通配符语义）
// 规则 2 是精确匹配；规则 3 的 "https://*.x.com" 是模糊匹配，只命中 xxx.x.com 这类子域，
// **不命中裸域 x.com 本身** —— 所以 'https://chatgpt.com' 必须保留，它和 'https://*.chatgpt.com' 不重复。
// 'https://auth.openai.com' 已经落在 'https://*.openai.com' 的模糊匹配范围内，属冗余但无害；
// 保留是为了"登录域必须生效"这条语义在代码里一眼可见（规则一旦写错，整条 scriptRules 会失效）。
const SCRIPT_RULES: Array<string> = ['https://chatgpt.com', 'https://*.chatgpt.com', 'https://*.openai.com', 'https://auth.openai.com'];
// 只给"性能补丁"用的站点规则：登录域（auth.openai.com / *.openai.com）
// 一律不跑页面级样式手术，保证登录链路零接触。
const CHATGPT_PERF_RULES: Array<string> = ['https://chatgpt.com', 'https://*.chatgpt.com'];

// ===== 流畅度基准页（Stage 3 验收用）=====
// 启动参数 benchMode=1 时，Index 改为加载本地基准页并对它执行同一套生产注入脚本，
// 由 onConsole 把页面里的 CHATGPT_BENCH_* JSON 打进 hilog，供 run_fluency_bench.ps1 抓取。
// 正常启动路径完全不会走到这里。
const BENCH_PAGE_URL: string = 'resource://rawfile/chatgpt_fluency_bench.html';
// 自定义协议只支持“协议前缀”规则（web.d.ts ScriptItem 规则 5：必须形如 resource://）。
// benchMode 下只会加载本地 rawfile 页面，这条规则不会命中任何线上站点。
const BENCH_SCRIPT_RULES: Array<string> = ['resource://'];

// 仅上报主文档的显式主题。未指定主题时由 Ability 跟随系统，避免把一次媒体查询结果锁成手选颜色。
// 只观察根元素，聊天区的流式更新不经过桥。桥晚于 documentStart 注入时最多补试三次。
const THEME_JS: string = `(function(){
  if (window.top !== window || window.__ohosTh) return;
  window.__ohosTh = 1;
  var last = '', timer = 0, tries = 0, observer = null, observing = false, started = false;
  function report() {
    if (document.hidden) return;
    var root = document.documentElement;
    var mode = root && root.getAttribute('data-theme');
    if (mode !== 'dark' && mode !== 'light') mode = 'system';
    if (mode === last) return;
    try {
      if (window.ohosBridge && window.ohosBridge.onWebTheme(mode)) {
        last = mode;
        tries = 0;
        if (timer) clearTimeout(timer);
        timer = 0;
        return;
      }
    } catch (_) {}
    if (!timer && tries < 3) {
      tries++;
      timer = setTimeout(function(){ timer = 0; report(); }, 200);
    }
  }
  function attach() {
    var root = document.documentElement;
    if (document.hidden || observing || !root || typeof MutationObserver !== 'function') return;
    if (!observer) observer = new MutationObserver(report);
    observer.observe(root, {attributes:true, attributeFilter:['data-theme']});
    observing = true;
  }
  function detach() {
    if (observer) observer.disconnect();
    observing = false;
    if (timer) { clearTimeout(timer); timer = 0; }
  }
  function start() {
    if (started) return;
    started = true;
    var root = document.documentElement;
    if (!root) return;
    attach();
    report();
  }
  if (document.addEventListener) document.addEventListener('visibilitychange', function() {
    if (document.hidden) detach(); else { attach(); report(); }
  });
  if (document.documentElement) start();
  else document.addEventListener('DOMContentLoaded', start, {once:true});
  window.addEventListener('pagehide', detach);
  window.addEventListener('pageshow', function(e) {
    if (!document.hidden) attach();
    if (e.persisted || !last) { last = ''; tries = 0; report(); }
  });
})();`;

// 视口补丁：保证 viewport-fit=cover（沉浸式：网页内容可延伸到系统栏下，状态栏避让由宿主控制）
// 关键点：**不改动网页已有的 viewport content**。移动端浏览器（含 ArkWeb）对 viewport 的 HTML 属性改
// 不触发重解析，运行时改它是无效操作，只会白白多一次属性写入 + 样式重算；因此只在"完全没有 meta viewport"
// 时才新建（此时 documentStart 时机尚早，新建的 meta 还能被正常解析）。
// 原先用 querySelector("meta[name=viewport]")：属性选择器没有索引，会退化成遍历所有 meta，
// 而且 chatgpt.com 里有更早树的 meta；documentStart 跑在首帧关键路径上，改成 O(1) 的固定探测。
const VIEWPORT_FIX_JS: string = '(function(){try{'
  + 'if(window.__ohosVf){return;}window.__ohosVf=1;'
  + 'var d=document;if(!d)return;'
  + 'var m=d.querySelector(\'meta[name="viewport"]\');if(m)return;'
  + 'var h=d.head||d.documentElement;if(!h)return;'
  + 'm=d.createElement("meta");m.setAttribute("name","viewport");'
  + 'm.setAttribute("content","width=device-width, initial-scale=1.0, viewport-fit=cover");'
  + 'h.appendChild(m);}catch(e){}})();';

// 隐藏"下载 App"横幅（所有设备）——用前缀匹配 ^= 而非子串匹配 *=，浏览器可索引，避免样式重算变慢。
// 三条规则拆成 2 个独立 <style>：CSS 的规则列表是"一损俱损"的，只要有一条选择器解析失败，
// 整个列表后面的规则都会被丢弃；`i`（大小写不敏感）标志在旧内核上未必支持，拆开后即使那条坏了，
// ^= 前缀规则那条仍然生效。另外挂 onerror 自删：解析失败时 style 元素会触发 error，
// 直接把它摘掉，保证"注入失败也绝不影响网页自身的样式"。
const HIDE_DOWNLOAD_SEL_MAIN: string = '[data-testid^="download-app"]{display:none !important}';
const HIDE_DOWNLOAD_SEL_I: string = '[aria-label^="Download app" i]{display:none !important}';
// 风险低的放前、依赖 `i` 标志的放后；两个 style 各自独立解析，一个坏不影响另一个
const HIDE_DOWNLOAD_CSS_LOW_RISK: string = HIDE_DOWNLOAD_SEL_MAIN;
const HIDE_DOWNLOAD_CSS_RISKY: string = HIDE_DOWNLOAD_SEL_I;

// 通用小工具：往 head 追加一个带 id 的 <style>。
// 要点：①去重守卫（getElementById，O(1)）②onerror 自删 ③CSS 用 JSON.stringify 转义，
// 避免像旧代码那样用单引号包裹 CSS 再混进含引号的选择器，一旦不匹配就是整段注入脚本语法错误。
// 所有 <style> 注入都由这里生成，保证"同一个 IIFE + try/catch 包裹"的形态一致。
function buildStyleInjectJs(id: string, css: string): string {
  return '(function(){try{'
    + 'var d=document;if(!d)return;'
    // 去重守卫：刷新（bfcache 恢复）或 SPA 导航重复注入时直接返回，避免 <style> 越堆越多
    + 'if(d.getElementById(' + JSON.stringify(id) + ')){return;}'
    + 'var h=d.head||d.documentElement;if(!h)return;'
    + 'var s=d.createElement("style");s.setAttribute("id",' + JSON.stringify(id) + ');'
    + 's.onerror=function(){try{if(s.parentNode){s.parentNode.removeChild(s);}}catch(e0){}};'
    + 's.textContent=' + JSON.stringify(css) + ';'
    + 'h.appendChild(s);}catch(e){}})();';
}

const HIDE_DOWNLOAD_STYLE_JS: string = buildStyleInjectJs('ohos-hide-download-a', HIDE_DOWNLOAD_CSS_LOW_RISK)
  + buildStyleInjectJs('ohos-hide-download-b', HIDE_DOWNLOAD_CSS_RISKY);

// ====== 注入项（模块级常量：不再用 @State 承载，避免多一次无谓的状态更新）======
// 时机说明：宿主用的是 runJavaScriptOnDocumentStart / runJavaScriptOnDocumentEnd（API 15+），
// 这两个 API 文档明确写的是"按数组顺序执行"，所以下面的数组顺序 = 真实执行顺序，不要随意调整。
// 注意：同一次注入里"内容完全相同"的脚本会被静默去重——本文件里每个 ScriptItem 的 script
// 都互不相同（以文件内唯一常量名开头的注释区分），不要把它们拼成同一段字符串。
//
// documentStart 提前安装聚焦、触摸能力和主题补丁；此时不查询页面内容。
// 【侧栏条目触摸修正】修掉"手指落在某个条目上就滑不动"和"项目条目一按就能拖动"。
//
// 真机现象（用户实测，两阶段）：
//   ① 手指落在具体对话项上时侧栏完全不滚，手感像用鼠标拖动 -> 已修
//   ② 用户复核后补充：「项目」分组下的条目"不用点击直接可以拖动"，而「对话」项不会乱走。
//      也就是说对话项已经正常，但项目条目仍然按着就跟着手指跑，必须也只能滚动/点击。
//
// 根因（在保存下来的 ChatGPT.html 里可直接看到）：
//   侧栏所有可排序条目外层都带 dnd-kit 的 class `touch-none`：
//     <div class="after:block after:h-px after:content-[''] last:after:hidden touch-none"
//          role="listitem" aria-roledescription="sortable">
//   `.touch-none{touch-action:none}`（在 886701.b3a8fdb21c.css 里确认），语义是"这个元素上
//   所有触摸手势都不交给浏览器处理"。于是手指按在条目上时，内核拿不到垂直滚动这个动作，
//   整串触摸被交给页面的拖拽排序逻辑 -> 拖不起来也滚不动；项目条目上则直接被拖走。
//   侧栏空白处没有这个类，所以那里起手是正常的（这也解释了现象与起点强相关）。
//
//   关键差异（对比 HTML 全文 20 处 touch-none 元素，按标记分组）：
//     · 对话条目(8)  : role=listitem + data-pinned-content-tab-drop-key + touch-none
//     · 项目内对话(8): role=listitem + touch-none      <- 没有 drop-key，旧规则漏掉
//     · 项目分组行(3): role=listitem + aria-roledescription="sortable" + touch-none  <- 纯拖拽项
//     · 其它(1)     : 无 role 的容器
//   上一版规则只认 data-pinned-content-tab-drop-key，故只覆盖了对话条目；
//   项目分组行与项目内对话用的是另一套标记，所以"项目能直接拖动"没有解决。
//
// 修法：不再依赖某一个 data 属性，直接对准"带 touch-none 的条目"这个统一的拖拽容器特征，
// 用多条通用选择器做并集覆盖，并附带一条兜底规则按 class 子串匹配，避免网页改版后再次漏掉。
//   · pan-y 保留了垂直滚动 -> 手指按在条目上也能滚动列表，
//     同时单指纵向拖动不再被认作拖拽排序手势，项目条目也就不会跟着手指跑
//   · pan-y 仍然禁用了水平/缩放等其它手势 -> 不影响（也不触发）拖拽排序的横向交互
//   · 全部用 !important 压过工具类 .touch-none 的同等优先级
//   · 选择器都带 role/aria/class 特征，不会波及 .contents 内部按钮的点击
// 这是移动端 dnd-kit 的标准兼容做法（拖拽排序与页面滚动共存）。
const SIDEBAR_TOUCH_CSS: string =
  // 1) 对话条目：有 drop-key 的置顶/最近对话
  '[data-pinned-content-tab-drop-key],'
  // 2) 所有 dnd-kit 可排序条目（含项目分组行、项目内对话行）
  + '[aria-roledescription="sortable"],'
  // 3) 侧栏列表条目本身（覆盖没有 drop-key 也没有 sortable 的 listitem）
  + '[role="listitem"],'
  // 4) 任意 *-drop-key / *-drop-target 的拖放容器（项目条目可能挂其它前缀）
  + '[data-pinned-content-tab-drop-key],[class*="drop-key"],'
  + '[data-sidebar-project-kind],[data-sidebar-project-container-id],'
  + '[data-app-action-sidebar-project-row],[data-app-action-sidebar-project-id],'
  // 5) 旧的内部内容层兜底
  + '[role="listitem"]>.overflow-hidden>.contents{'
  + 'touch-action:pan-y!important;'
  + '}'
  // 6) 兜底：任何直接带 touch-none 工具类的元素（网页无论怎么改标记都覆盖得到）
  + '[class~="touch-none"]{touch-action:pan-y!important;}'
  // 7) 子串兜底：class 里含 touch-none 变体（如 xxx:touch-none）的元素
  + '[class*="touch-none"]{touch-action:pan-y!important;}';

const SIDEBAR_TOUCH_JS: string = buildStyleInjectJs('ohos-sidebar-touch', SIDEBAR_TOUCH_CSS);

const DOC_START_SCRIPTS: Array<ScriptItem> = [
  // 0) 根节点被动监听补丁：必须是第一个 —— 网页框架一行脚本都还没执行，
  //    之后注册到 window/document/documentElement/body 上的 scroll 监听才会默认走
  //    passive 路径。只动根节点、只动省略 options 的注册；touchstart/touchmove/wheel
  //    可取消且常被滚动锁依赖，不再被动化（Stage 2 / P2-10）。
  { script: PASSIVE_ROOT_LISTENERS_JS, scriptRules: SCRIPT_RULES },
  { script: CHAT_INPUT_FOCUS_JS, scriptRules: SCRIPT_RULES },
  // 1) 触摸媒体查询修正 + 触摸响应 CSS 注入：必须在网页任何脚本之前执行，
  //    才能改掉它对 hover/指针能力的判断；TOUCH_RESPONSE_CSS 也在这里写进 <head>，
  //    页面一出现（onPageEnd 之前）的第一次点击就已是零双击缩放等待。
  { script: HOVER_FIX_JS, scriptRules: SCRIPT_RULES },
  // 2) 主题上报：观察 data-theme，并同步校验受信页面及主题优先级。
  { script: THEME_JS, scriptRules: SCRIPT_RULES }
];

// 【documentEnd】页面解析完成、DOM 与样式表就绪后按顺序执行。
// 触摸响应 CSS 已在 documentStart 注入；这里补视口、横幅隐藏与渲染减负。
const DOC_END_SCRIPTS: Array<ScriptItem> = [
  // 1) 视口补丁：补齐 viewport-fit=cover（O(1)，不改网页已有 content）
  { script: VIEWPORT_FIX_JS, scriptRules: SCRIPT_RULES },
  // 2) 隐藏"下载 App"横幅：两条规则各自独立 <style>，带 id 去重与 onerror 自删
  { script: HIDE_DOWNLOAD_STYLE_JS, scriptRules: SCRIPT_RULES },
  // 2.5) 侧栏对话项触摸修正：去掉拖拽排序留下的 touch-action:none，恢复垂直滚动
  { script: SIDEBAR_TOUCH_JS, scriptRules: SCRIPT_RULES },
  // 2.6) 侧栏滚动链隔离：滚到边界时不再把整个页面一起拽动
  { script: buildStyleInjectJs('ohos-sidebar-scroll', SIDEBAR_SCROLL_CSS), scriptRules: SCRIPT_RULES },
  // 2.65) 长距离下拉刷新：只读触摸坐标，不拦截事件，不影响现有手势屏蔽
  { script: PULL_REFRESH_JS, scriptRules: SCRIPT_RULES },
  // 真网页附件菜单/移动侧栏先关闭，再允许系统返回历史或退出。
  { script: WEB_OVERLAY_NAVIGATION_JS, scriptRules: CHATGPT_PERF_RULES },
  // 2.68) 大页面 :has() 失效风暴防护：删除"大容器 + :has()"规则，
  //       避免滚动状态属性变化触发 6 万元素的全量样式重算。
  //       必须早于会话内容挂载（documentEnd 时 SPA 还没渲染会话，文档很小）。
  { script: HAS_INVALIDATION_GUARD_JS, scriptRules: CHATGPT_PERF_RULES },
  // 2.7) 滚动期减负：元素级 scroll 监听降级 passive
  //      （原"滚动中暂停动画/毛玻璃"的 data-ohos-scrolling 已移除：
  //       整文档后代选择器在长会话上每次切换要重算 62,710 个元素，单次 3.8~4.9s）
  { script: SCROLL_PERF_JS, scriptRules: SCRIPT_RULES },
  // 2.8) 长页面渲染减负：content-visibility 跳过屏幕外内容；
  //      MutationObserver 扫描在滚动中暂停、非滚动期按 <4ms/帧 分摊，
  //      并覆盖通用大页面块（article/pre/table 等，仅页面足够大时启用）
  { script: MEASURED_RENDER_JS, scriptRules: SCRIPT_RULES },
  // 2.9) SVG 修复：ArkWeb 会把 fill-rule="evenodd" 的路径整条丢掉
  //      （「新聊天」缺铅笔、麦克风缺椭圆、文件夹图标缺笔）。
  //      行内路径用 CSS 改 nonzero；外部 sprite 的 <use> 换成引用文档内
  //      已修正的 symbol。详见 WebRenderingFixes.ets 顶部的实测记录。
  { script: SVG_EVENODD_FIX_JS, scriptRules: SCRIPT_RULES },
];
// 触摸响应 CSS 已并入 documentStart 的 HOVER_FIX_JS（见 DOC_START_SCRIPTS），
// documentEnd 不再重复注入 —— 早注入才能覆盖“页面刚出现、onPageEnd 之前”的点击。

/**
 * 复制一份注入项并替换 scriptRules。
 *
 * 只给 benchMode 用：把生产注入脚本原样跑在本地基准页上（resource:// 协议）。
 * script 字符串是同一个引用（注入内容完全相同），只改匹配规则，零拷贝开销。
 */
function withScriptRules(items: Array<ScriptItem>, rules: Array<string>): Array<ScriptItem> {
  const out: Array<ScriptItem> = [];
  for (let i = 0; i < items.length; i++) {
    const item: ScriptItem = { script: items[i].script, scriptRules: rules };
    out.push(item);
  }
  return out;
}

const BENCH_START_SCRIPTS: Array<ScriptItem> = withScriptRules(DOC_START_SCRIPTS, BENCH_SCRIPT_RULES);
// Bench excludes focus prewarming even when the experiment is enabled.
const BENCH_END_SCRIPTS: Array<ScriptItem> = withScriptRules(DOC_END_SCRIPTS, BENCH_SCRIPT_RULES);
if (ENABLE_IDLE_FOCUS_PREWARM) {
  const focusPrewarm: ScriptItem = { script: IDLE_FOCUS_PREWARM_JS, scriptRules: CHATGPT_PERF_RULES };
  DOC_END_SCRIPTS.push(focusPrewarm);
}

// BFCache（前进/后退缓存）配置：
// size = 可缓存的页面实例数。默认 1、最大 50 —— 取 3 覆盖"最常返回的那一两跳"，
//        再多会让整个页面树（DOM/JS 堆）留很多份，是实打实的内存。
// timeToLive = 缓存存活秒数，默认 600。保持默认值即可。
const BF_CACHE_SIZE: number = 3;
const BF_CACHE_TTL_SECONDS: number = 600;

// 状态栏兜底高度（vp）：只在读不到 insets.top 时使用。
// 常见手机状态栏约 32~40vp，取 40 是"宁可多让一点"的安全侧：
// 多让只有顶部少量留白，少让则会让网页顶栏压住时间/电量（真机上已经出现过）。
const FALLBACK_STATUS_BAR_VP: number = 40;

// SSO 登录域：回到前台时由 warmConnections 做轻量连接预热（用户点
// "用 Google/Microsoft 登录"时会跳到该域）；不在 homepage onPageEnd 创建 renderer。
const AUTH_ORIGIN: string = 'https://auth.openai.com';
// 主站 origin：回到前台时预连接用（与 AbilityStage 冷启动预连接的目标保持一致）。
const HOME_ORIGIN: string = 'https://chatgpt.com';

// UA 选择：按设备类型 + 逻辑宽度（vp）决定，不再拿物理像素和 600 比较。
//
// 【原实现的缺陷】resolveUserAgent(widthPx, landscape) 用 widthPx < 600 判断小屏。
// 物理像素在高 DPI 手机上动辄 1200+（1260×2720 很常见），这个条件永远为 false；
// 一旦 deviceType 读不到（旧代码缓存函数没被调用），手机就会拿到桌面 UA，
// 加载 DOM/JS 都重得多的桌面版页面 —— 这是"打开慢、滑动卡"的直接来源之一。
// 现在：
//   · 手机/穿戴：无论分辨率与横竖屏，一律移动版（折叠屏展开也按手机处理）；
//   · 平板/2in1：只有窗口逻辑宽度 >= 600vp 才用桌面版，分屏/悬浮窗等窄窗口仍用移动版；
//   · 其它设备：以 vp 宽度为准。
// 这样"手机和折叠态永远拿到轻量移动布局"，只有真正宽的桌面窗口才走 PC 版。
const DESKTOP_MIN_WIDTH_VP: number = 600;
// px2vp 失败时的兜底密度：1260px -> 420vp（手机），2560px -> 853vp（平板/2in1），
// 方向与真值一致，不会把手机误判成桌面。
const FALLBACK_DENSITY: number = 3;

let cachedDeviceType: string = '';

function getDeviceTypeCached(): string {
  if (cachedDeviceType.length === 0) {
    try {
      cachedDeviceType = deviceInfo.deviceType;
    } catch (err) {
      cachedDeviceType = 'default';
    }
  }
  return cachedDeviceType;
}

function resolveUserAgent(widthVp: number): string {
  // deviceInfo.deviceType 是系统属性读取，放在冷启动路径上每次问一次不划算：模块级缓存一次即可。
  // 必须走缓存函数：直接读 cachedDeviceType 会拿到空串初值（它只有本函数才会填充）。
  const deviceType: string = getDeviceTypeCached();
  if (forceMobileUA || deviceType === 'phone' || deviceType === 'wearable') {
    return mobileUserAgent;
  }
  // 平板/2in1 以及其它设备：窗口逻辑宽度达到桌面门槛才用 PC UA。
  // 分屏、悬浮窗、折叠态等窄窗口继续用移动版，避免加载重得多的桌面页面。
  return widthVp >= DESKTOP_MIN_WIDTH_VP ? pcUserAgent : mobileUserAgent;
}

// 冷启动首帧底色兜底：EntryAbility 若因异常没写入 'sys.isDark'，深色模式下会先画一帧白色（启动白闪）。
// 链路：AppStorage('sys.isDark') → resourceManager 当前配置的 colorMode → 白色。
// 注意：Context 基类上没有 config 字段、ApplicationContext 也没有 getConfigurationSync()；
// resourceManager.getConfigurationSync() 是唯一"同步取当前配置、不在首帧挂异步"的可靠兜底。
function resolveColdStartDark(): boolean {
  try {
    const stored: boolean | undefined = AppStorage.get<boolean>('sys.isDark');
    if (stored !== undefined) {
      return stored === true;
    }
    const ctx = getContext();
    if (ctx !== undefined && ctx !== null) {
      const rmCfg: resourceManager.Configuration = ctx.resourceManager.getConfigurationSync();
      return rmCfg.colorMode === resourceManager.ColorMode.DARK;
    }
  } catch (err) {
    // 兜底链路全部失败时按浅色处理，与旧行为一致
  }
  return false;
}

// 原生桥接对象：供网页 JS 调用（window.ohosBridge.xxx）
class OhosBridge {
  private appContext: common.UIAbilityContext;
  private webController: webview.WebviewController;
  active: boolean = false;
  /**
   * 下拉刷新的回调，由页面在构造后注入。
   *
   * 为什么不在这里直接持有 controller：
   *   桥对象在 controller 挂载前就创建了（构造早于 Web 组件），直接存 controller 会拿到
   *   一个还没 attach 的实例；而且刷新要避开"页面不可见/正在加载"等状态，这些判断都在页面里。
   */
  onPullRefreshRequest: () => boolean = () => false;
  onWebOverlayChanged: (open: boolean) => void = (_open: boolean): void => {};
  onWebTimerActivityChanged: (busy: boolean) => void = (_busy: boolean): void => {};
  constructor(context: common.UIAbilityContext, controller: webview.WebviewController) {
    this.appContext = context;
    this.webController = controller;
  }

  /** Check the live document URL on every host-bridge invocation. */
  private isTrustedPage(): boolean {
    if (!this.active) {
      return false;
    }
    try {
      return isTrustedChatGptOrigin(this.webController.getLastJavascriptProxyCallingFrameUrl()) &&
        isTrustedChatGptOrigin(this.webController.getUrl());
    } catch (err) {
      return false;
    }
  }

  // 窗口与底色由同一个 Ability 更新，桥不缓存窗口或上一次写入的颜色。
  onWebTheme(mode: string): boolean {
    if (!this.isTrustedPage()) {
      return false;
    }
    if (mode !== 'dark' && mode !== 'light' && mode !== 'system') {
      return false;
    }
    this.appContext.eventHub.emit(WEB_THEME_EVENT, mode);
    return true;
  }

  // 可信新文档在 documentStart 自行上报，保留过渡底色，避免同站刷新闪白。
  onNavigation(url: string): void {
    if (this.active && !isTrustedChatGptOrigin(url)) {
      this.appContext.eventHub.emit(WEB_THEME_EVENT, 'system');
    }
  }

  /**
   * 网页长距离下拉到底 -> 刷新当前页。
   *
   * 只做一次"转发"，所有状态判断（是否可见、是否正在加载、当前 URL 是否可刷新）
   * 都留给页面里的回调 —— 桥对象不该知道页面生命周期。
   */
  onPullRefresh(): boolean {
    if (!this.isTrustedPage()) {
      return false;
    }
    try {
      return this.onPullRefreshRequest();
    } catch (err) {
      appLogger.error('Index', 'redacted diagnostic');
      return false;
    }
  }

  onWebOverlayState(open: boolean): void {
    if (!this.isTrustedPage()) {
      return;
    }
    this.onWebOverlayChanged(open);
  }

  onWebTimerActivity(busy: boolean): void {
    if (!this.isTrustedPage()) {
      this.onWebTimerActivityChanged(true);
      return;
    }
    this.onWebTimerActivityChanged(busy !== false);
  }

}

// 图片/视频扩展名集合（ChatGPT 的 accept 用的是扩展名而非 MIME 类型）
// 用 Set 而不是 Array：原先每个扩展名都跑一次 Array.indexOf（线性扫描），accept 里有两三百项时会退化成 O(n²)。
const IMAGE_EXTS: Set<string> = new Set<string>(['tif', 'pjp', 'pjpeg', 'jfif', 'bmp', 'ico', 'xbm', 'svgz', 'gif', 'svg', 'apng', 'tiff', 'png', 'jpg', 'webp', 'hevc', 'jpe', 'avif', 'heif', 'jpeg', 'heic']);
const VIDEO_EXTS: Set<string> = new Set<string>(['avi', 'mov', 'ogv', 'mpe', 'webm', 'm4v', 'mpg', 'mp4', 'mpeg', 'ogm', 'mkv', '3gp', 'wmv', 'asf', 'qt']);

// 定义菜单类型枚举
/** Empty WebLoadState used before the first navigation callback lands. */
function buildEmptyWebLoadState(): WebLoadState {
  const state: WebLoadState = {
    currentUrl: '', title: '', progress: 0, isLoading: false,
    canGoBack: false, canGoForward: false, hasError: false, errorDescription: ''
  };
  return state;
}

/** Width threshold (vp) below which the Control Hub renders as a bottom sheet. */
const PHONE_BREAKPOINT_VP: number = 700;

// 网络切换文档保留/重载/离线提示策略见 HandoffNavigation.ets 的纯函数：
// 只有"已有可见文档 + 原生入口已接管"才保留；保留成功时绝不重载、绝不在
// 入口等待新路由期间向网页发布离线错误；保留文档也绝不覆盖全屏加载遮罩。

/** Transient main-frame net errors: navigation cancelled / cache miss. Never an error page. */
const ERR_ABORTED: number = -3;
const ERR_CACHE_MISS: number = -400;

/** Dock width of the tablet/2in1 Control Hub panel (vp). */
const TABLET_HUB_WIDTH_VP: number = 380;
const RENDER_RECOVERY_COVER_TIMEOUT_MS: number = 15000;
const RENDER_RELOAD_BACKOFF_MS: Array<number> = [300, 600, 1200, 2400, 4000];
const RENDER_RELOAD_STABLE_WINDOW_MS: number = 60000;
const RENDER_OOM_HOME_FALLBACK_COUNT: number = 2;

function renderReloadBackoffMs(attempt: number): number {
  if (attempt <= 0) { return 0; }
  if (attempt > RENDER_RELOAD_BACKOFF_MS.length) {
    return RENDER_RELOAD_BACKOFF_MS[RENDER_RELOAD_BACKOFF_MS.length - 1];
  }
  return RENDER_RELOAD_BACKOFF_MS[attempt - 1];
}

function shouldBlockUrlForProxyGate(requestUrl: string, gateReady: boolean): boolean {
  if (gateReady) { return false; }
  const lower: string = requestUrl.toLowerCase();
  return lower.indexOf('http://') === 0 || lower.indexOf('https://') === 0;
}

function isProfileSwitchActive(stage: SwitchProgressStage): boolean {
  return stage === SwitchProgressStage.CAPTURING || stage === SwitchProgressStage.WIPING ||
    stage === SwitchProgressStage.RESTORING || stage === SwitchProgressStage.REMOUNTING;
}


@Entry
@Component
struct WebComponent {
  needReloadWhenVisible: boolean = false;
  webIsVisible: boolean = false;
  private weMarkedItInactive: boolean = false;
  private inactiveAt: number = -1;
  private continuityRouteEpoch: number = 0;
  private continuityRoute: string = '';
  private recoveryNavigation: boolean = false;
  private recoveryLoadStarted: boolean = false;
  private recoveryMeaningfulPaint: boolean = false;
  private recoveryFrameEpoch: number = 0;
  private recoveryCoverEpoch: number = 0;
  private recoveryCoverTimerId: number = -1;
  private renderReloadTimerId: number = -1;
  private renderReloadTimerEpoch: number = 0;
  private renderReloadDelayMs: number = 0;
  private lastRenderPageEndAtMs: number = -1;
  private renderOomReloadCount: number = 0;
  private recoveryPageEnded: boolean = false;
  private capturedRouteEpoch: number = -1;
  @State private recoveryCoverVisible: boolean = false;
  @State private recoveryPixels: image.PixelMap | undefined = undefined;
  @StorageProp(CONTINUITY_SNAPSHOT_REVISION_KEY) @Watch('onContinuityInvalidated')
  private continuityRevision: number = 0;
  // Web 组件与 controller 绑定完成、且首帧导航已发起的标记
  private webAttached: boolean = false;
  renderReloadMaxForCrashed: number = 5;
  renderReloadCountForCrashed: number = 0;
  renderReloadMaxForOthers: number = 10;
  renderReloadCountForOthers: number = 0;
  controller: webview.WebviewController = new webview.WebviewController();
  // ===== 120Hz 交互窗口（Stage 2 / P1-7）=====
  // Down 立即锁 120Hz 600ms；Move 由纯函数合并为最多每 250ms 一次，
  // Up/Cancel 延长至 1600ms 覆盖惯性尾段。
  // 刻意不接 onScroll：OnScrollEvent 每帧跨 ArkWeb→ArkTS 桥，正是要避免的 IPC。
  private frameBooster: DisplaySync120HzBooster | null = null;
  private frameBoostUnavailable: boolean = false;
  private lastFrameBoostArmMs: number = 0;
  // 手势起点（vp）：既用于把 PAN/LONG_PRESS 屏蔽限定在左侧栏（P1-6），
  // 也作为 120Hz 窗口的输入 —— 同一个 onTouch 回调，零额外 IPC。
  private lastTouchDownXvp: number = -1;
  private lastTouchDownYvp: number = -1;
  private readonly sidebarMaxVp: number = 360;
  private readonly frameBoostIdleMs: number = 600;
  private frameBoostGestureActive: boolean = false;
  // ===== 渲染进程 ANR（Stage 2 / B.9.4）=====
  // onRenderProcessNotResponding -> 15s 宽限期 -> 仍无响应才终止一次；
  // 重载仍由既有 onRenderExited 退避逻辑负责。
  private anrPolicy: RenderAnrPolicy = new RenderAnrPolicy();
  private anrTimerId: number = -1;
  // ===== 流畅度基准模式（Stage 3）=====
  // benchMode 时加载 rawfile 基准页；onConsole 只在 benchMode 下注册（见 BenchConsoleModifier），
  // 正常启动不会让页面 console 消息跨桥。
  private benchMode: boolean = false;
  // 热启动（onNewWant --ps benchMode 1/0）通过 AppStorage 通知本页切换。
  @StorageProp('benchMode') @Watch('onBenchModeFlagChanged') benchModeFlag: boolean = false;
  private benchConsoleModifier: BenchConsoleModifier = new BenchConsoleModifier(false);
  private downloadWebLoading: CustomDialogController | null = null;
  private downloadDialogOpen: boolean = false;
  private result: WebContextMenuResult | undefined = undefined;
  // 上下文菜单显隐。命中/未命中都在外层容器上，不牵动 Web 子树。
  @State showMenu: boolean = false;
  // 菜单弹出的位置（vp）。单独用 @State 承载：popup 的 offset 只依赖这两个值，
  // 网页内容的滚动/长按不会因为它们变化而重建 Web 组件。
  @State menuOffsetX: number = 0;
  @State menuOffsetY: number = 0;
  private menuState: WebContextMenuState = new WebContextMenuState();
  // 【不是 @State】currentUrl 只在方法里读写（loadUrl / 深链 / 重载），从未出现在 build() 的组件树中。
  // 声明成 @State 时，每次赋值都会走一遍"标记脏 + 通知订阅者 + 触发重建检查"的流程，
  // 却没有任何 UI 依赖它 —— 纯属开销。改成普通字段即可。
  private currentUrl: string = url;
  @State @Watch('syncStatusBarContrast') oauthVisible: boolean = false;
  @State oauthUrl: string = '';
  @StorageLink('coldStartUrl') @Watch('onColdStartUrlChange') coldStartUrl: string = '';
  @StorageProp(NOTIFICATION_ROUTE_KEY) @Watch('onNotificationRouteChanged') notificationRouteJson: string = '';
  // 系统状态栏高度（px）。EntryAbility 在 loadContent 之前写入 AppStorage，首帧即可读到。
  // 用于给页面容器加顶部让位，避免网页顶栏画到状态栏上（真机实测必须显式让位，隐式安全区不生效）。
  @StorageProp('insets.top') insetsTopPx: number = 0;
  // 底部安全区和窗口尺寸由 EntryAbility 发布，键盘高度由 EdgeControlPill 直接订阅。
  @StorageProp('insets.bottom') insetsBottomPx: number = 0;
  @StorageProp('win.widthPx') winWidthPx: number = 0;
  @StorageProp('win.heightPx') winHeightPx: number = 0;
  // 系统深浅色。浮窗 / 三页签面板 / 半模态都叠在网页之上，
  // 若写死浅色，在深色模式的 ChatGPT 页面上会非常刺眼（实测过）。
  @StorageProp('sys.isDark') @Watch('onSysDarkChanged') sysIsDark: boolean = false;
  // ===== Stage 3: AppCoordinator 投影 =====
  // 每次 coordinator.publish() 推一份新的不可变快照；本页只读它，不写。
  @State @Watch('onUiChanged') ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  /** Control Hub 半模态/侧栏是否可见（手机 <700vp 走 bindSheet）。 */
  // Only the mounted native hub reports its keyboard. Web typing never subscribes the root.
  @State private hubKeyboardHeight: number = 0;
  private hubSheetDismissing: boolean = false;
  @State @Watch('onHubVisibleChanged') hubVisible: boolean = false;
  @State @Watch('syncStatusBarContrast') private hubSheetPresented: boolean = false;
  @State @Watch('syncStatusBarContrast') private fpSheetPresented: boolean = false;
  @State @Watch('syncStatusBarContrast') private subSheetPresented: boolean = false;
  @State @Watch('syncStatusBarContrast') private oauthSheetPresented: boolean = false;
  /** 三页签当前页（账号 / 代理 / 高级），与 ControlHubModalHost 双向绑定。 */
  @State hubTab: HubTab = HubTab.ACCOUNTS;
  /** 指纹详情半模态。 */
  @State @Watch('syncStatusBarContrast') fpVisible: boolean = false;
  @State fpProfileId: string = '';
  /** 订阅管理半模态。 */
  @State @Watch('syncStatusBarContrast') subVisible: boolean = false;
  /** 网页加载状态投影（hub 头部前进/后退按钮 + 指纹自检页顶栏用）。 */
  @State webLoadState: WebLoadState = buildEmptyWebLoadState();
  /** 进程共享 coordinator：EntryAbility.onCreate 已预载，这里只 join。 */
  private readonly coordinator: AppCoordinator = AppCoordinator.acquireShared();
  private coordinatorUnsub: (() => void) | null = null;
  /**
   * 上一次快照里的 webMountKey。账号切换会 bump 它：本页没有 keyed <Web>
   * 重挂载，所以在变化时主动把 Web 导航到新账号的 lastUrl（或主站）。
   */
  private lastWebMountKey: string = '';
  private handoffToast: NetworkHandoffToast = new NetworkHandoffToast();
  private initialNavigationStarted: boolean = false;
  private pageDisposed: boolean = false;
  // 仅供同步 onBackPress 判定，不参与 ArkUI 组件状态更新。
  private webOverlayOpen: boolean = false;
  private webOverlayBackRequestId: number = 0;
  private webOverlayBackTimerId: number = -1;
  // Web 只订阅脚本版本。数组保持为普通字段，避免订阅整份 ui 快照。
  @State private webScriptsRevision: number = 0;
  private renderedScriptsRevision: number = 0;
  private scriptNavigationTimerId: number = -1;
  private pendingScriptNavigation: (() => void) | null = null;
  private composedStartScriptsCache: Array<ScriptItem> = DOC_START_SCRIPTS;
  private composedStartScriptsSource: Array<ScriptItem> | null = null;
  private composedStartScriptsProfileId: string = '';
  private composedStartScriptsFingerprintVersion: string = '';
  private composedStartScriptsThemeFlags: number = -1;
  private composedStartScriptsCacheable: boolean = false;
  private composedStartScriptsMountKey: string = '';
  private previewController: webview.WebviewController = new webview.WebviewController();
  private popupSequence: number = 0;
  private lastUserGestureAtMs: number = 0;
  private readonly userGestureWindowMs: number = 1500;
  private popupController: webview.WebviewController | undefined = undefined;
  uiContext: UIContext = this.getUIContext();
  context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
  private jsBridge: OhosBridge = new OhosBridge(this.context, this.controller);
  /** 下拉刷新冷却：避免用户连续下拉把页面反复重载（每次重载都会丢失当前流式输出）。 */
  private lastPullRefreshAt: number = 0;
  private readonly pullRefreshCooldownMs: number = 3000;
  /** 回到前台后第一次 onPageShow 已完成（AbilityStage 已预连接，不必重复）。 */
  private firstShowDone: boolean = false;
  /** 页面当前是否可见。下拉刷新/自动重载只在可见时执行。 */
  private pageVisible: boolean = true;
  /** System camera/photo/document pickers keep the Web surface warm. */
  private filePickerActiveCount: number = 0;
  private filePickerSafetyTimerId: number = -1;
  private webTimerActivityState: WebTimerActivityState = 'unknown';
  private filePickerLifecycleSkipped: boolean = false;
  private filePickerNetworkKey: string = '';
  private readonly filePickerSafetyTimeoutMs: number = 120000;

  // ===== 冷启动加速：Blankless 两阶段 + post-gate 精简预连接 =====
  /**
   * Blankless 会话：generation 守卫的 get-before-load / set-after-load。
   * 账号切换 / 无痕 / 登出 / 主题 / 指纹变化都会 bump generation，任何迟到的
   * commit 都不能启用旧账号的快照。
   */
  private blanklessSession: BlanklessSessionController = new BlanklessSessionController();
  /** 已处理的 coordinator Blankless 过渡 tick（账号/无痕/登出/清空/主题/指纹）。 */
  private lastBlanklessTransitionTick: number = 0;
  /** 当前代理门禁打开 epoch；每次 false→true 分配新值。 */
  private gateOpenEpoch: number = 0;
  /** 上一次快照里的 proxyGateReady（检测门禁边沿）。 */
  private lastGateReady: boolean = false;
  /** 延迟到首屏绘制后的 post-gate CDN 预连接定时器。 */
  private postGatePrewarmTimerId: number = -1;
  private postGatePrewarmOriginTimerId: number = -1;
  /** Foreground resume auth preconnect timer; cancelled when the page hides. */
  private warmConnectionsTimerId: number = -1;
  private warmConnectionsEpoch: number = -1;
  /** 已排程预连接的 gate epoch（每个 epoch 最多一次）。 */
  private postGatePrewarmArmedEpoch: number = -1;
  /** 首屏是否已经绘制（FCP / onPageEnd）——预连接绝早于它。 */
  @State @Watch('syncStatusBarContrast') private firstPaintSeen: boolean = false;
  @State private showingPreview: boolean = false;
  @State private dispatchFailed: boolean = false;
  private retriedInitialGet: boolean = false;
  private documentRetryTimerId: number = -1;
  private deferredDocumentRetry: boolean = false;
  private lastRouteTick: number = 0;
  private failedTarget: string = '';

  // ===== 网络切换（handoff）文档保留 =====
  /** 主框架导航归属：一次导航 + 它底下仍然可见的文档。 */
  private handoffNav: HandoffNavigation = new HandoffNavigation();
  /** 切换等待期间按下的主页命令：门禁重开时补执行一次。 */
  private pendingHandoffHome: boolean = false;
  /** 门禁已关闭但文档被原地保留（不 stop / 不 about:blank / 不重载）。 */
  @State private retainedNetworkDocument: boolean = false;
  /** Profile owning the currently rendered ChatGPT frame; cleared at session boundaries. */
  private paintedDocumentProfileId: string = '';
  private paintedDocumentUrl: string = '';
  /** 门禁关闭时文档不可保留（冷启动 / 未受保护）：重开后需要重新加载。 */
  private needsReloadOnGateOpen: boolean = false;
  /** 被切断、且尚未产生任何可见文档的导航：门禁重开时补发它。 */
  private handoffReloadUrl: string = '';
  /** 本页是否已向内核发布过"网络不可用"（保留分支在非等待态下发布）。 */
  private webNetworkSuspended: boolean = false;

  // ==================== Stage 3: coordinator 投影与 Web 导航 ====================

  /** 系统深浅色变化：同步代理 UI 调色板（与 ArkWeb-Muse 参考实现一致）。 */
  private onSysDarkChanged(): void {
    setProxyUiDark(this.sysIsDark);
    this.syncStatusBarContrast();
  }

  private onWebDarkChanged(): void {
    // Blankless 边界：key 里带主题位，但旧主题像素仍需全局清空；coordinator
    // 同时 bump 该账号的 epoch，确保任何迟到的 commit 都失效。
    this.coordinator.noteBlanklessThemeChanged();
    this.invalidateBlankless('theme', true);
  }

  /**
   * benchMode 热切换（EntryAbility.onNewWant 带 --ps benchMode 0/1）。
   * 冷启动路径由 aboutToAppear 直接读取；这里只处理页面已存在的情况：
   * 切换 onConsole 注册并立即导航到目标页面。
   */
  private onBenchModeFlagChanged(): void {
    const next: boolean = this.benchModeFlag === true;
    if (next === this.benchMode) {
      return;
    }
    this.benchMode = next;
    this.benchConsoleModifier = new BenchConsoleModifier(next);
    this.webScriptsRevision++;
    const target: string = next ? BENCH_PAGE_URL : url;
    this.currentUrl = target;
    if (!this.initialNavigationStarted) {
      this.tryStartInitialNavigation();
      return;
    }
    if (this.webAttached && !this.pageDisposed) {
      this.pendingScriptNavigation = (): void => {
        if (this.pageDisposed || !this.webAttached || this.benchMode !== next) {
          return;
        }
        try {
          this.markHandoffLoadStarted(target);
          this.controller.loadUrl(target);
        } catch (err) {
          appLogger.error('Index', 'redacted diagnostic');
        }
      };
    }
    this.perfMark('benchModeSwitch', next ? '1' : '0');
  }

  private hubSheetSize(): SheetSize | undefined {
    return this.hubVisible && this.hubKeyboardHeight > 0 && !this.fpVisible && !this.subVisible
      ? SheetSize.LARGE : undefined;
  }

  private hubKeyboardInset(): number {
    if (!this.hubVisible || this.fpVisible || this.subVisible || !Number.isFinite(this.hubKeyboardHeight)) { return 0; }
    return Math.max(0, Math.min(this.pxToVp(this.hubKeyboardHeight), this.screenHeightVp() - 240));
  }

  /** Hub 打开/关闭：关闭期间 coordinator 跳过纯流量 tick 的 UI 发布。 */
  private onHubVisibleChanged(): void {
    if (!this.hubVisible) {
      this.hubSheetDismissing = true;
    }
    this.coordinator.setHubVisible(this.hubVisible);
    this.syncStatusBarContrast();
  }

  private nativeChromeCover(): boolean {
    return this.hubVisible || this.fpVisible || this.subVisible || this.oauthVisible ||
      this.hubSheetPresented || this.fpSheetPresented || this.subSheetPresented || this.oauthSheetPresented ||
      shouldShowStartupLoading(this.benchMode, this.ui.proxyGateError.length,
        this.retainedNetworkDocument, this.ui.proxyGateReady, this.firstPaintSeen,
        this.showingPreview, this.dispatchFailed);
  }

  private syncStatusBarContrast(): void {
    const cover: boolean = !this.pageDisposed && this.nativeChromeCover();
    if (AppStorage.get<boolean>(STATUS_BAR_OVERLAY_COVERS_KEY) === cover &&
      AppStorage.get<boolean>(STATUS_BAR_OVERLAY_DARK_KEY) === this.sysIsDark) { return; }
    AppStorage.setOrCreate(STATUS_BAR_OVERLAY_COVERS_KEY, cover);
    AppStorage.setOrCreate(STATUS_BAR_OVERLAY_DARK_KEY, this.sysIsDark);
    this.context.eventHub.emit(STATUS_BAR_OVERLAY_EVENT);
  }

  private onContinuityInvalidated(): void { this.recoveryPixels = undefined; }

  private advanceContinuityRoute(target: string): void {
    const route: string = canonicalHandoffUrl(target);
    if (this.recoveryNavigation && route === this.continuityRoute) { return; }
    this.continuityRoute = route;
    this.continuityRouteEpoch++;
    this.recoveryMeaningfulPaint = false;
    this.capturedRouteEpoch = -1;
    this.recoveryFrameEpoch++;
    continuitySnapshot.invalidate();
    this.recoveryPixels = undefined;
  }

  private async captureContinuityFrame(): Promise<void> {
    if (this.pageDisposed || !this.pageVisible || !this.webIsVisible || !this.webAttached ||
      this.recoveryCoverVisible || !this.recoveryMeaningfulPaint || this.ui.activeProfile.isIncognito ||
      this.capturedRouteEpoch === this.continuityRouteEpoch ||
      !this.coordinator.canCaptureContinuitySnapshot(this.ui.activeProfile.id) ||
      !this.isRetryableDocument(this.currentUrlSafe())) { return; }
    const epoch: number = this.continuityRouteEpoch;
    const profile: string = this.ui.activeProfile.id;
    const route: string = this.continuityRoute;
    const accepted: boolean = await continuitySnapshot.capture(profile, epoch, false, monotonicNowMs(),
      (): Promise<image.PixelMap> => this.uiContext.getComponentSnapshot().get('chatgpt-primary-web'),
      (): boolean => !this.pageDisposed && this.pageVisible && this.webIsVisible &&
        !this.recoveryCoverVisible && !this.ui.activeProfile.isIncognito &&
        this.coordinator.canCaptureContinuitySnapshot(profile) &&
        this.ui.activeProfile.id === profile && this.continuityRouteEpoch === epoch &&
        canonicalHandoffUrl(this.currentUrlSafe()) === route);
    if (accepted && epoch === this.continuityRouteEpoch) { this.capturedRouteEpoch = epoch; }
  }

  private showRenderRecoveryCover(armFailureTimer: boolean = true): void {
    this.clearRenderRecoveryTimer();
    Wave3Telemetry.renderExited();
    continuitySnapshot.cancelCapture();
    this.recoveryFrameEpoch++;
    this.capturedRouteEpoch = -1;
    this.recoveryLoadStarted = false;
    this.recoveryPageEnded = false;
    this.recoveryMeaningfulPaint = false;
    this.recoveryPixels = continuitySnapshot.matching(this.ui.activeProfile.id,
      this.continuityRouteEpoch, monotonicNowMs());
    this.recoveryCoverVisible = true;
    this.frameBooster?.stop();
    if (armFailureTimer) {
      this.armRenderRecoveryCoverTimer();
    }
  }

  private armRenderRecoveryCoverTimer(): void {
    if (!this.recoveryCoverVisible || this.recoveryCoverTimerId >= 0) { return; }
    const epoch: number = this.recoveryCoverEpoch;
    this.recoveryCoverTimerId = setTimeout((): void => {
      if (!this.pageDisposed && epoch === this.recoveryCoverEpoch) {
        this.retireRenderRecoveryCover(!this.recoveryPageEnded);
      }
    }, RENDER_RECOVERY_COVER_TIMEOUT_MS);
  }

  private clearRenderRecoveryTimer(): void {
    this.recoveryCoverEpoch++;
    if (this.recoveryCoverTimerId >= 0) {
      clearTimeout(this.recoveryCoverTimerId);
      this.recoveryCoverTimerId = -1;
    }
  }

  private clearRenderReloadTimer(): void {
    this.renderReloadTimerEpoch++;
    if (this.renderReloadTimerId >= 0) {
      clearTimeout(this.renderReloadTimerId);
      this.renderReloadTimerId = -1;
    }
    this.renderReloadDelayMs = 0;
  }

  private retireRenderRecoveryCover(failed: boolean = false): void {
    this.clearRenderRecoveryTimer();
    this.recoveryFrameEpoch++;
    if (!this.recoveryCoverVisible) { return; }
    this.recoveryCoverVisible = false;
    this.recoveryPixels = undefined;
    if (failed) {
      // Reveal actionable native error UI even if the pre-crash page painted.
      this.recoveryMeaningfulPaint = false;
      this.firstPaintSeen = false;
      this.showingPreview = false;
      this.retainedNetworkDocument = false;
      this.dispatchFailed = true;
      this.needReloadWhenVisible = false;
    }
    this.syncStatusBarContrast();
  }

  private finishRenderRecoveryCover(): void {
    if (!this.recoveryCoverVisible || !this.recoveryMeaningfulPaint || !this.pageVisible ||
      !this.ui.proxyGateReady || !WebEgressGate.isOpen()) { return; }
    const epoch: number = ++this.recoveryFrameEpoch;
    try {
      this.uiContext.postFrameCallback(new ContinuityFrame((): void => {
        if (epoch !== this.recoveryFrameEpoch || this.pageDisposed || !this.pageVisible || !this.webIsVisible ||
          !this.recoveryMeaningfulPaint || !this.ui.proxyGateReady || !WebEgressGate.isOpen()) { return; }
        this.retireRenderRecoveryCover();
        Wave3Telemetry.nativeFrame();
        void this.captureContinuityFrame();
      }));
    } catch (_) { /* The bounded cover timer handles an unavailable native context. */ }
  }

  private noteGatePresentation(): void {
    if (!this.pageVisible || !this.firstPaintSeen || this.recoveryCoverVisible ||
      !this.ui.proxyGateReady || !WebEgressGate.isOpen()) { return; }
    const epoch: number = this.gateOpenEpoch;
    try {
      this.uiContext.postFrameCallback(new ContinuityFrame((): void => {
        if (!this.pageDisposed && this.pageVisible && this.firstPaintSeen && !this.recoveryCoverVisible &&
          epoch === this.gateOpenEpoch && this.ui.proxyGateReady && WebEgressGate.isOpen()) {
          Wave3Telemetry.nativeFrame();
        }
      }));
    } catch (_) { /* No frame is reported for an unavailable native context. */ }
  }

  // ==================== 冷启动加速：Blankless + post-gate 预连接 ====================

  /** 记录一个启动时间线阶段（纯数字，不包含 URL/账号）。 */
  private markStartupPhase(phase: StartupPhase): void {
    try {
      const timeline = this.coordinator.getStartupTimeline();
      if (!timeline.hasPhase(phase)) {
        timeline.mark(phase, Date.now());
      }
    } catch (err) {
      // 非 UI 测试环境没有 timeline；忽略即可。
    }
  }

  /**
   * 过渡边界（账号切换 / 无痕 / 登出 / 会话清空 / 主题 / 指纹变化）：
   * bump generation 取消任何在途 enable；需要时清空引擎全局快照缓存，
   * 保证旧账号/旧主题的像素不可能跨边界存活。
   */
  private invalidateBlankless(reason: string, clearCache: boolean): void {
    if (reason !== 'gate_closed') {
      this.advanceContinuityRoute(this.currentUrlSafe());
      this.recoveryMeaningfulPaint = false;
    }
    const result = this.blanklessSession.invalidateOnTransition(reason, (): void => {
      if (clearCache) {
        clearAllBlanklessCacheSafe();
      }
    });
    this.perfMark('blanklessInvalidate', 'reason=' + reason
      + ' gen=' + result.generation.toString()
      + ' cleared=' + (result.cleared ? '1' : '0'));
  }

  /**
   * 每次快照都检查两类边界（必须在 webMountKey 早退之前执行）：
   *  1. coordinator 的 Blankless 过渡 tick：账号/无痕/登出/清空/主题/指纹；
   *  2. 代理门禁 false→true / true→false 边沿：分配新 epoch / 取消预连接。
   */
  private syncBlanklessBoundaries(changingProfile: boolean = false): void {
    if (this.ui.blanklessTransitionTick !== this.lastBlanklessTransitionTick) {
      this.lastBlanklessTransitionTick = this.ui.blanklessTransitionTick;
      this.invalidateBlankless('coordinator_transition', true);
    }
    const gateReady: boolean = this.ui.proxyGateReady;
    const tick: number = this.ui.proxySnapshot.pipelinedSwitchTick ?? 0;
    const changed: boolean = tick > this.lastRouteTick;
    this.lastRouteTick = tick;
    if (gateReady === this.lastGateReady) {
      if (!changingProfile && changed && gateReady && !this.benchMode && this.webAttached && !this.pageDisposed &&
        !this.handoffNav.hasContent && (this.failedTarget.length > 0 ||
          (!this.firstPaintSeen && !this.retriedInitialGet && this.handoffNav.canReplay()))) {
        this.retryUnpaintedDocument();
      }
      this.syncStatusBarContrast();
      return;
    }
    this.lastGateReady = gateReady;
    if (gateReady) {
      // 新的门禁窗口：预连接只能在这个 epoch 内、且首屏绘制之后排程。
      this.gateOpenEpoch = beginPostGatePrewarmEpoch();
      this.perfMark('gateOpenEpoch', this.gateOpenEpoch.toString());
      // 初始文档可能已在门禁关闭时完成首屏：此时补排一次（仍然是 post-paint）。
      if (!changingProfile) {
      this.schedulePostPaintPrewarm(true);
        this.onProxyGateOpened();
      }
    } else {
      // 门禁关闭 = 网络 kill switch：取消预连接并取消在途 Blankless enable。
      this.clearPostGatePrewarmTimer();
      this.postGatePrewarmArmedEpoch = -1;
      this.invalidateBlankless('gate_closed', false);
      this.onProxyGateClosed();
    }
    this.syncStatusBarContrast();
  }

  /**
   * 代理门禁 false→true（网络切换完成 / 代理重新验证通过）。
   *
   * 被保留的文档只恢复网络可用性，绝不重载 —— 重载会丢掉正在进行的会话。
   * 切换等待期间按下的主页命令在这里补执行；被切断且从未产生可见文档的导航在这里补发。
   */
  private onProxyGateOpened(): void {
    this.finishRenderRecoveryCover();
    this.noteGatePresentation();
    this.reloadDeferredRenderExit();
    const homeRequested: boolean = this.pendingHandoffHome;
    this.pendingHandoffHome = false;
    if (!this.initialNavigationStarted) {
      this.tryStartInitialNavigation();
      return;
    }
    if (this.benchMode) {
      // benchMode 只加载本地 rawfile 页，与门禁无关：保持既有直通行为。
      return;
    }
    const resumed: boolean = this.retainedNetworkDocument;
    if (this.retainedNetworkDocument) {
      this.retainedNetworkDocument = false;
    }
    if (resumed || this.webNetworkSuspended) {
      this.publishWebNetwork(true);
      if (!homeRequested) {
        appLogger.info('Index', 'redacted diagnostic');
      }
    }
    // 补发只发生在"没有任何可见文档会被顶掉"的前提下：保留成功、或补发前文档已经可见，都不补发。
    const shouldReload: boolean = shouldReloadOnGateOpen(this.needsReloadOnGateOpen, resumed,
      this.handoffNav.hasContent);
    const reloadUrl: string = this.handoffReloadUrl;
    this.needsReloadOnGateOpen = false;
    this.handoffReloadUrl = '';
    if (homeRequested) {
      this.currentUrl = url;
      this.dispatchBlanklessLoad(url);
      return;
    }
    if (shouldReload && isHttpOrHttpsUrl(reloadUrl)) {
      this.failedTarget = reloadUrl;
      this.retryUnpaintedDocument();
    }
  }

  /**
   * 代理门禁 true→false（网络切换开始 / 代理需要重新验证）。
   *
   * 已加载且受原生入口保护的文档原地保留：原生入口已经关掉传输，DOM 不需要被销毁。
   * 冷启动或入口未生效时沿用本页既有行为（门禁关闭不 stop、不 about:blank、不标记重载）。
   */
  private onProxyGateClosed(): void {
    if (this.benchMode) {
      return;
    }
    this.cancelDocumentRetry();
    const paintedSameSession: boolean = this.hasPaintedChatGptDocument(this.currentUrlSafe());
    const retain: boolean = shouldPreserveDocumentAcrossHandoff(this.handoffNav.hasContent || paintedSameSession,
      WebEgressGate.isProtected());
    if (this.retainedNetworkDocument !== retain) {
      this.retainedNetworkDocument = retain;
    }
    if (retain) {
      this.needsReloadOnGateOpen = false;
      this.handoffReloadUrl = '';
      appLogger.info('Index', 'redacted diagnostic');
      if (shouldPublishWebNetworkOffline(retain, WebEgressGate.isWaitingForRoute())) {
        // 在线/离线事件帮助网页自己的重连逻辑；真正的屏障由原生入口执行，
        // 不是这条面向 JS 的标志。切换等待期间入口会把请求就地挂起，不需要离线错误。
        this.publishWebNetwork(false);
      }
      return;
    }
    // Only a known, safe GET may survive as a replay target. A failed
    // revision itself is sealed and no longer counts as an in-flight GET.
    if (this.failedTarget.length > 0) {
      this.needsReloadOnGateOpen = true;
      this.handoffReloadUrl = this.failedTarget;
    } else if (this.initialNavigationStarted && !this.handoffNav.hasContent &&
      this.handoffNav.canReplay() && this.isRetryableDocument(this.handoffNav.requestedUrl())) {
      this.needsReloadOnGateOpen = true;
      this.handoffReloadUrl = this.handoffNav.requestedUrl();
      this.handoffNav.clear();
      try { this.controller.stop(); } catch (err) { /* already stopped */ }
    } else if (!this.handoffNav.hasContent && this.handoffNav.requestedUrl().length > 0) {
      // Do not resume a form submission or a navigation with unknown method.
      this.dispatchFailed = true;
    }
    appLogger.info('Index', 'redacted diagnostic');
  }

  private hasPaintedChatGptDocument(targetUrl: string): boolean {
    return this.firstPaintSeen && this.paintedDocumentProfileId.length > 0 &&
      this.paintedDocumentProfileId === this.ui.activeProfile.id &&
      isChatGptOrigin(this.paintedDocumentUrl) && isChatGptOrigin(targetUrl);
  }

  /**
   * 发布网页侧网络可用状态。只是面向网页 JS 的提示；真正的传输屏障由原生入口执行。
   * 记录已发布的状态，保证任何路径结束保留期时都能把它恢复成可用。
   */
  private publishWebNetwork(available: boolean): void {
    try {
      this.controller.setNetworkAvailable(available);
      this.webNetworkSuspended = !available;
    } catch (err) {
      appLogger.warn('Index', 'redacted diagnostic');
    }
  }

  /** 保留期被其它路径结束（新宿主加载 / 账号切换）：把网页侧网络状态恢复为可用。 */
  private resumeWebNetworkIfSuspended(): void {
    if (this.webNetworkSuspended) {
      this.publishWebNetwork(true);
    }
  }

  /** 实时 URL（controller 未绑定时返回空串）。 */
  private currentUrlSafe(): string {
    try {
      return this.controller.getUrl();
    } catch (err) {
      return '';
    }
  }

  private isRetryableDocument(target: string): boolean {
    // An auth callback can be a one-time exchange even if it arrived via GET.
    return isChatGptOrigin(target) && /^https:\/\/(www\.)?chatgpt\.com(:443)?([/?#]|$)/i.test(target) &&
      !/\/(auth|oauth|oauth2|callback|logout|signin|signout|login)([/?#]|$)|[?&#](code|token|access_token|id_token|refresh_token|ticket|assertion)=/i.test(target);
  }

  private cancelDocumentRetry(): void {
    if (this.documentRetryTimerId >= 0) {
      clearTimeout(this.documentRetryTimerId);
      this.documentRetryTimerId = -1;
    }
    this.deferredDocumentRetry = false;
  }

  // Route recovery and the short transient-failure timer compete for the
  // same target. Consume it before loadUrl, including synchronous callbacks.
  private retryUnpaintedDocument(manual: boolean = false): void {
    if (this.pageDisposed || !this.webAttached || this.benchMode ||
      (this.handoffNav.hasContent && !(manual && this.dispatchFailed))) { return; }
    if (manual && !this.dispatchFailed && this.failedTarget.length === 0) { return; }
    const target: string = this.failedTarget || (manual && this.dispatchFailed ? url :
      (this.handoffNav.canReplay() ? this.handoffNav.requestedUrl() : ''));
    if (!this.isRetryableDocument(target)) { return; }
    if (!this.pageVisible || !this.ui.proxyGateReady || !WebEgressGate.isOpen()) {
      if (!manual) { this.deferredDocumentRetry = true; }
      return;
    }
    this.cancelDocumentRetry();
    this.initialNavigationStarted = true;
    this.currentUrl = target;
    this.dispatchBlanklessLoad(target, !manual);
  }

  private noteHandoffNavigation(target: string, request?: WebResourceRequest, hostGet: boolean = false): void {
    if (!hostGet && this.handoffNav.hasFailed() && !this.handoffNav.hasContent &&
      this.handoffNav.matches(target)) { return; }
    const revision: number = this.handoffNav.revision();
    if (!this.handoffNav.request(canonicalHandoffUrl(target), WebEgressGate.generation(), request, hostGet)) {
      return;
    }
    if (this.handoffNav.revision() !== revision) { this.advanceContinuityRoute(target); }
    if (!hostGet && this.handoffNav.revision() !== revision) {
      this.cancelDocumentRetry();
      this.failedTarget = '';
      this.retriedInitialGet = false;
      if (this.dispatchFailed) { this.dispatchFailed = false; }
    }
    this.needsReloadOnGateOpen = false;
    this.handoffReloadUrl = '';
    this.pendingHandoffHome = false;
  }

  /**
   * 一次新的宿主加载开始：丢弃保留状态并重新登记导航归属。
   * http(s) 目标按当前 epoch 登记；本地页（resource://）只清空。
   */
  private markHandoffLoadStarted(target: string): void {
    this.clearRenderReloadTimer();
    if (this.retainedNetworkDocument) {
      this.retainedNetworkDocument = false;
    }
    this.resumeWebNetworkIfSuspended();
    this.cancelDocumentRetry();
    this.handoffNav.clear();
    this.failedTarget = '';
    if (this.dispatchFailed) { this.dispatchFailed = false; }
    if (isHttpOrHttpsUrl(target)) {
      this.noteHandoffNavigation(target, undefined, true);
    } else {
      this.needsReloadOnGateOpen = false;
      this.handoffReloadUrl = '';
    }
  }

  /**
   * onLoadIntercept 放行一次导航：主框架 http(s) 与宿主 loadUrl 走同一套归属登记
   * （当前 epoch），返回 false 让内核继续加载。
   */
  private allowHandoffNavigation(requestUrl: string, isMainFrame: boolean, request: WebResourceRequest): boolean {
    // 先做纯字符串判断再问 isMainFrame()：onLoadIntercept 对每个子资源都会触发，
    // data:/blob:/resource: 这类请求不需要为它们多付一次跨桥调用。
    if (isHttpOrHttpsUrl(requestUrl) && isMainFrame) {
      this.noteHandoffNavigation(requestUrl, request);
    }
    return false;
  }

  /**
   * 主框架错误归属：只有"门禁确认打开 + 当前 epoch + 当前导航目标"的错误才算当前错误。
   * 网络切换时被切断的旧 epoch 错误一律忽略，绝不能用错误页顶掉被保留的会话页面。
   * benchMode 加载的是本地 rawfile 页，没有网络 epoch 可归属：保持既有行为。
   */
  private handoffErrorIsCurrent(reqUrl: string, code: number, request: WebResourceRequest): boolean {
    if (this.benchMode) {
      return true;
    }
    const epoch: number = WebEgressGate.generation();
    const active: boolean = this.ui.proxyGateReady && WebEgressGate.isOpen() &&
      this.handoffNav.acceptsError(reqUrl, epoch, request);
    this.perfMark('handoffError', 'epoch=' + epoch.toString() + ' code=' + code.toString()
      + ' current=' + (active ? '1' : '0'));
    return active;
  }

  /**
   * 归属校验没通过的主框架错误：如果它正是当前导航目标、且屏幕上还没有任何可见文档，
   * 说明这次导航被切断了。记下来在门禁重开时补发（门禁重开时最多补发一次，
   * 且只在没有可见文档可丢时发生）。有可见文档时绝不补发。
   */
  private noteHandoffNavigationCut(failUrl: string): void {
    if (this.handoffNav.hasContent || !this.handoffNav.matches(failUrl) || !this.isRetryableDocument(failUrl)) {
      return;
    }
    this.needsReloadOnGateOpen = true;
    this.handoffReloadUrl = failUrl;
    this.perfMark('handoffNavigationCut');
  }

  /** 取消挂起的 post-gate 预连接定时器。 */
  private clearPostGatePrewarmTimer(): void {
    if (this.postGatePrewarmTimerId >= 0) {
      clearTimeout(this.postGatePrewarmTimerId);
      this.postGatePrewarmTimerId = -1;
    }
    if (this.postGatePrewarmOriginTimerId >= 0) {
      clearTimeout(this.postGatePrewarmOriginTimerId);
      this.postGatePrewarmOriginTimerId = -1;
    }
  }

  /**
   * 首屏绘制（FCP / onPageEnd）之后才允许排程 post-gate 精简 CDN 预连接：
   * 此时主文档的 TLS + HTTP/2 连接已经建立，次要域名的 8 个 socket 不再和
   * 首屏文档抢同一条刚验证过的代理出口。
   *
   * 每个 gate-open epoch 最多排程一次；定时器回调再次校验
   * `proxyGateReady && gateOpenEpoch === epoch`，门禁关闭/页面销毁时零 socket。
   */
  private schedulePostPaintPrewarm(afterPageEnd: boolean = false): void {
    if (this.pageDisposed || !this.pageVisible || !this.firstPaintSeen ||
      this.benchMode || !this.ui.proxyGateReady || !WebEgressGate.isOpen() ||
      !isHttpOrHttpsUrl(this.currentUrl) || this.selfTestBarVisible()) {
      return;
    }
    const epoch: number = this.gateOpenEpoch;
    if (afterPageEnd && this.postGatePrewarmArmedEpoch === epoch) {
      this.clearPostGatePrewarmTimer();
      this.postGatePrewarmArmedEpoch = -1;
    }
    if (!shouldSchedulePostPaintPrewarm(this.ui.proxyGateReady, epoch,
      this.postGatePrewarmArmedEpoch)) {
      return;
    }
    // 排程时即记账：FCP + onPageEnd 背靠背触发也只排一个定时器。
    this.postGatePrewarmArmedEpoch = epoch;
    this.clearPostGatePrewarmTimer();
    this.postGatePrewarmTimerId = setTimeout((): void => {
      this.postGatePrewarmTimerId = -1;
      if (this.pageDisposed || !this.pageVisible) {
        return;
      }
      if (this.benchMode || !this.ui.proxyGateReady || !WebEgressGate.isOpen() ||
        !shouldRunDeferredPostGatePrewarm(this.ui.proxyGateReady, this.gateOpenEpoch, epoch)) {
        return;
      }
      this.runPostGatePrewarmOrigin(epoch, 0);
    }, afterPageEnd ? 0 : POST_GATE_PREWARM_DEFER_MS);
  }

  private runPostGatePrewarmOrigin(epoch: number, index: number): void {
    if (this.pageDisposed || !this.pageVisible || this.benchMode ||
      !this.ui.proxyGateReady || !WebEgressGate.isOpen() ||
      !shouldRunDeferredPostGatePrewarm(this.ui.proxyGateReady, this.gateOpenEpoch, epoch)) { return; }
    const ran: boolean = prewarmPostGateChatGptOrigin(epoch, index,
      this.ui.proxyGateReady && WebEgressGate.isOpen() && !this.benchMode &&
      epoch === this.gateOpenEpoch);
    this.perfMark('postGatePrewarm', 'epoch=' + epoch.toString() + ' index=' + index.toString()
      + ' ran=' + (ran ? '1' : '0'));
    const next: number = index + 1;
    if (ran && next < POST_GATE_CHATGPT_PREWARM_TARGETS.length) {
      this.postGatePrewarmOriginTimerId = setTimeout((): void => {
        this.postGatePrewarmOriginTimerId = -1;
        this.runPostGatePrewarmOrigin(epoch, next);
      }, POST_GATE_PREWARM_STAGGER_MS);
    }
  }

  /**
   * 带 Blankless 两阶段协议的导航入口：
   *   1. 仅在 `proxyGateReady && !isIncognito` 且目标是 chatgpt.com 时，
   *      在 loadUrl 之前调用 `getBlanklessInfoWithKey`；
   *   2. 触发 loadUrl；
   *   3. loadUrl 之后用同一 key 调用 `setBlanklessLoadingWithKey`（get 成功时
   *      必须配对，true=相似帧插值 / false=完成快照采集）。
   * 非 ChatGPT / 本地页面 / 门禁关闭时退化为普通 loadUrl，行为不变。
   */
  private dispatchBlanklessLoad(target: string, recovering: boolean = false): void {
    if (target.length === 0 || this.pageDisposed || !this.webAttached) {
      return;
    }
    let prepared: BlanklessPrepareResult | null = null;
    const profile: MuseAccountProfile = this.ui.activeProfile;
    if (this.ui.proxyGateReady && !profile.isIncognito && isStableBlanklessLanding(target) &&
      prepareBlanklessNavigationCapacity()) {
      const input: BlanklessEligibilityInput = {
        enabledByFeatureFlag: true,
        isIncognito: profile.isIncognito,
        proxyGateReady: this.ui.proxyGateReady,
        profileId: profile.id,
        sessionEpoch: this.ui.blanklessSessionEpoch,
        targetUrl: target,
        isDark: this.webIsDark,
        visualRevision: profile.fingerprint.fingerprintHash
      };
      prepared = this.blanklessSession.prepareBeforeLoad(input,
        (key: string): BlanklessInfoLike => queryBlanklessInfoSafe(this.controller, key));
    }
    this.retriedInitialGet = recovering;
    if ((this.failedTarget.length > 0 || this.dispatchFailed) && this.firstPaintSeen) {
      this.firstPaintSeen = false;
    }
    if (this.dispatchFailed) {
      this.dispatchFailed = false;
    }
    this.failedTarget = '';
    if (this.showingPreview) {
      this.showingPreview = false;
    }
    this.markStartupPhase(StartupPhase.LOAD_DISPATCH);
    try {
      this.markHandoffLoadStarted(target);
      this.controller.loadUrl(target);
    } catch (error) {
      this.handoffNav.clear();
      // Keep this as an attempted navigation. A late gate-open event must
      // not fall back to a second, unchecked initial load of currentUrl.
      if (!this.dispatchFailed) {
        this.dispatchFailed = true;
      }
      this.failedTarget = this.isRetryableDocument(target) ? target : '';
      this.refreshWebLoadState(false, true, '网页加载失败');
      this.retireRenderRecoveryCover(true);
      this.syncStatusBarContrast();
      appLogger.error('Index', 'redacted diagnostic');
      return;
    }
    if (prepared !== null) {
      this.commitBlanklessLoad(prepared);
    }
    this.syncStatusBarContrast();
  }

  /**
   * loadUrl 之后的 Blankless 配对阶段。激活成功时 ArkWeb 已经在 <Web> 表面
   * 画历史首屏；本页没有不透明加载遮罩，因此只记录激活状态（predicate 保持
   * 与参考实现一致，供未来接入遮罩时复用）。其余结果保持普通加载回退。
   */
  private commitBlanklessLoad(prepared: BlanklessPrepareResult): void {
    if (!prepared.prepared) {
      this.perfMark('blankless', 'prep=' + prepared.reason + ' sim=0 commit=none');
      return;
    }
    const commit: BlanklessCommitResult = this.blanklessSession.commitAfterLoad(
      prepared.generation,
      (key: string, isStart: boolean): number =>
        enableBlanklessLoadingSafe(this.controller, key, isStart));
    const similarityPercent: number = Math.round(prepared.info.similarity * 100);
    this.perfMark('blankless', 'prep=' + prepared.reason
      + ' sim=' + similarityPercent.toString()
      + ' commit=' + commit.reason
      + ' err=' + commit.errorCode.toString());
    const profile: MuseAccountProfile = this.ui.activeProfile;
    if (shouldDeferSpinnerForActivatedBlankless(commit.activated,
      profile.isIncognito, this.ui.proxyGateReady)) {
      if (!this.showingPreview) {
        this.showingPreview = true;
      }
      this.perfMark('blanklessActivated', 'gen=' + prepared.generation.toString());
    }
    this.syncStatusBarContrast();
  }

  /**
   * 新快照到达。
   *
   * webMountKey 变化 = 账号/指纹切换（coordinator 内部 remountWebHost）：
   * 本页的 <Web> 不重建，改为加载目标账号的 lastUrl（空则主站）。
   * 旧账号的 OAuth 弹窗/上下文菜单必须一起收掉，避免跨账号泄漏。
   */
  private onUiChanged(): void {
    // Blankless / 门禁边界必须先于 webMountKey 早退处理：主题切换、
    // 门禁开合等快照变化并不一定改变 webMountKey。
    this.syncStatusBarContrast();
    this.syncDownloadDialog();
    this.syncWebTimerBackgroundBusy(this.ui);
    const key: string = this.ui.webMountKey;
    // A single snapshot may reopen the route and replace the profile. Do
    // not dispatch the outgoing profile's failed URL using the new session.
    const changingProfile: boolean = this.lastWebMountKey.length > 0 && key !== this.lastWebMountKey;
    const interrupted: boolean = !!this.failedTarget || this.dispatchFailed ||
      this.needsReloadOnGateOpen || this.deferredDocumentRetry;
    this.syncBlanklessBoundaries(changingProfile);
    if (key === this.lastWebMountKey) {
      return;
    }
    const firstSeen: boolean = this.lastWebMountKey.length === 0;
    this.lastWebMountKey = key;
    if (firstSeen) {
      return;
    }
    // 账号/指纹切换 = 新的 Web 会话：旧账号的保留文档与待执行的主页命令一律作废。
    this.handoffNav.clear();
    this.paintedDocumentProfileId = '';
    this.paintedDocumentUrl = '';
    if (this.documentRetryTimerId >= 0) { this.cancelDocumentRetry(); }
    this.deferredDocumentRetry = false;
    this.failedTarget = '';
    if (this.dispatchFailed) {
      this.dispatchFailed = false;
    }
    this.retriedInitialGet = false;
    this.pendingHandoffHome = false;
    if (this.retainedNetworkDocument) {
      this.retainedNetworkDocument = false;
    }
    this.needsReloadOnGateOpen = false;
    this.handoffReloadUrl = '';
    this.resumeWebNetworkIfSuspended();
    // Tear down every overlay belonging to the OUTGOING account.
    if (this.oauthVisible) {
      this.oauthVisible = false;
    }
    this.popupController = undefined;
    this.cancelWebOverlayBackRequest();
    this.webOverlayOpen = false;
    this.hideMenu();
    if (!this.webAttached || this.pageDisposed || this.benchMode) {
      return;
    }
    // 引导发布与深链可能都在等首份脚本，显式启动目标优先于上次浏览地址。
    if (!this.initialNavigationStarted && this.coldStartUrl && this.currentUrl === this.coldStartUrl) {
      this.tryStartInitialNavigation();
      return;
    }
    const profile: MuseAccountProfile = this.ui.activeProfile;
    const target: string = profile.lastUrl.length > 0 ? profile.lastUrl : url;
    // Cold start: init() bumps webMountKey once after bootstrap, while the
    // first document (chatgpt.com) is already loading. Reloading it for the
    // same URL would double the startup navigation for no visible gain, so
    // only navigate when the target actually differs. A real account switch
    // first loads about:blank, so the live document is blank and we DO load.
    let liveUrl: string = '';
    try {
      liveUrl = this.controller.getUrl();
    } catch (err) {
      // controller 未绑定：按需要导航处理
    }
    const liveBlank: boolean = liveUrl.length === 0 || liveUrl === 'about:blank';
    if (!interrupted && !liveBlank && this.currentUrl === target) {
      return;
    }
    this.currentUrl = target;
    if (!this.initialNavigationStarted) {
      this.tryStartInitialNavigation();
      return;
    }
    // 等待本次脚本下发，避免重载时仍使用上个账号的指纹和存储恢复脚本。
    this.pendingScriptNavigation = (): void => {
      if (this.pageDisposed || !this.webAttached || this.benchMode || this.lastWebMountKey !== key) {
        return;
      }
      try {
        this.dispatchBlanklessLoad(target);
        this.perfMark('profileRemountLoad', target);
      } catch (err) {
        appLogger.error('Index', 'redacted diagnostic');
      }
    };
  }

  private pxToVp(px: number): number {
    if (!Number.isFinite(px) || px <= 0) {
      return 0;
    }
    try {
      return this.uiContext.px2vp(px);
    } catch (err) {
      return px / FALLBACK_DENSITY;
    }
  }

  private topInsetVp(): number {
    return this.pxToVp(this.insetsTopPx);
  }

  private bottomInsetVp(): number {
    return this.pxToVp(this.insetsBottomPx);
  }

  private screenWidthVp(): number {
    const vp: number = this.pxToVp(this.winWidthPx);
    return vp > 0 ? vp : 400;
  }

  private screenHeightVp(): number {
    const vp: number = this.pxToVp(this.winHeightPx);
    return vp > 0 ? vp : 800;
  }

  private palette(): Palette {
    return getPalette(this.sysIsDark);
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast(systemToastOptions(message));
    } catch (err) {
      appLogger.error('Index', 'redacted diagnostic');
    }
  }

  /** 网页加载状态统一入口：更新本页投影并同步给 coordinator（捕获/通知用）。 */
  private refreshWebLoadState(isLoading: boolean, hasError: boolean, description?: string): void {
    let canGoBack: boolean = false;
    let canGoForward: boolean = false;
    if (this.webAttached) {
      try {
        canGoBack = this.controller.accessStep(-1);
        canGoForward = this.controller.accessStep(1);
      } catch (err) {
        // controller 未绑定（17100001）：保持 false
      }
    }
    const state: WebLoadState = {
      currentUrl: this.currentUrl,
      title: '',
      progress: isLoading ? 50 : 100,
      isLoading: isLoading,
      canGoBack: canGoBack,
      canGoForward: canGoForward,
      hasError: hasError,
      errorDescription: description !== undefined ? description : ''
    };
    const previous: WebLoadState = this.webLoadState;
    const changed: boolean = previous.currentUrl !== state.currentUrl ||
      previous.title !== state.title || previous.progress !== state.progress ||
      previous.isLoading !== state.isLoading || previous.canGoBack !== state.canGoBack ||
      previous.canGoForward !== state.canGoForward || previous.hasError !== state.hasError ||
      previous.errorDescription !== state.errorDescription;
    if (changed) {
      this.webLoadState = state;
    }
    try {
      this.coordinator.noteWebLoadState(state);
    } catch (err) {
      appLogger.error('Index', 'redacted diagnostic');
    }
  }

  /** History-only publication after navigation; retain loading/error progress. */
  private refreshWebHistoryState(): void {
    const previous: WebLoadState = this.webLoadState;
    const canGoBack: boolean = this.controller.accessStep(-1);
    const canGoForward: boolean = this.controller.accessStep(1);
    if (previous.currentUrl === this.currentUrl && previous.canGoBack === canGoBack &&
      previous.canGoForward === canGoForward) {
      return;
    }
    const state: WebLoadState = {
      currentUrl: this.currentUrl, title: previous.title, progress: previous.progress,
      isLoading: previous.isLoading, canGoBack: canGoBack, canGoForward: canGoForward,
      hasError: previous.hasError, errorDescription: previous.errorDescription
    };
    this.webLoadState = state;
    this.coordinator.noteWebLoadState(state);
  }

  /** Hub 头部的前进/后退/刷新/主页/指纹自检命令。 */
  private handleNavCommand(command: WebNavCommand): void {
    if (!this.webAttached) {
      return;
    }
    try {
      if (command === WebNavCommand.BACK) {
        if (this.controller.accessStep(-1)) {
          this.controller.backward();
        }
      } else if (command === WebNavCommand.FORWARD) {
        if (this.controller.accessStep(1)) {
          this.controller.forward();
        }
      } else if (command === WebNavCommand.RELOAD) {
        if (!this.ui.proxyGateReady && !this.benchMode) { return; }
        if (this.handoffNav.hasFailed() && this.handoffNav.hasContent) {
          this.showToast('请从原页面重新操作');
          return;
        }
        if (this.failedTarget.length > 0 || this.dispatchFailed) {
          this.retryUnpaintedDocument(true);
          return;
        } else { this.controller.refresh(); }
      } else if (command === WebNavCommand.HOME) {
        if (!this.benchMode && WebEgressGate.isWaitingForRoute()) {
          // 网络切换等待中：主页导航会被原生入口挂起，记下来在门禁重开时执行一次。
          this.pendingHandoffHome = true;
          return;
        }
        this.currentUrl = url;
        this.dispatchBlanklessLoad(url);
      } else if (command === WebNavCommand.OPEN_FP_TEST) {
        const fpUrl: string = 'resource://rawfile/fp_selftest.html';
        this.currentUrl = fpUrl;
        this.markHandoffLoadStarted(fpUrl);
        this.controller.loadUrl(fpUrl);
      }
      this.refreshWebHistoryState();
      this.perfMark('navCommand', command);
    } catch (err) {
      appLogger.error('Index', 'redacted diagnostic');
    }
  }

  /** True only while the local fingerprint self-test page is on screen. */
  private selfTestBarVisible(): boolean {
    return isFingerprintSelfTestUrl(this.webLoadState.currentUrl);
  }

  /**
   * coordinator 重建指纹或移除一次性存储恢复脚本时会替换源数组。
   * 普通发布复用原引用；即使挂载键不变，脚本替换也会通知 Web。
   */
  private syncComposedStartScripts(snapshot: AppUiSnapshot): void {
    const source: Array<ScriptItem> = snapshot.documentStartScripts;
    const profileId: string = snapshot.activeProfile.id;
    const fingerprintVersion: string = snapshot.activeProfile.fingerprint.fingerprintHash;
    const themeFlags: number = (this.sysIsDark ? 1 : 0) + (this.webIsDark ? 2 : 0) + (this.benchMode ? 4 : 0);
    const cacheable: boolean = snapshot.documentStartScriptsCacheable;
    const mountKey: string = snapshot.webMountKey;
    if (this.composedStartScriptsSource === source &&
      this.composedStartScriptsProfileId === profileId &&
      this.composedStartScriptsFingerprintVersion === fingerprintVersion &&
      this.composedStartScriptsThemeFlags === themeFlags &&
      this.composedStartScriptsCacheable === cacheable &&
      this.composedStartScriptsMountKey === mountKey) {
      return;
    }
    this.composedStartScriptsCache = getOrBuildDocumentStartScripts(profileId, fingerprintVersion,
      themeFlags, source, DOC_START_SCRIPTS, cacheable);
    this.composedStartScriptsSource = source;
    this.composedStartScriptsProfileId = profileId;
    this.composedStartScriptsFingerprintVersion = fingerprintVersion;
    this.composedStartScriptsThemeFlags = themeFlags;
    this.composedStartScriptsCacheable = cacheable;
    this.composedStartScriptsMountKey = mountKey;
    this.webScriptsRevision++;
  }

  private startScriptsForWeb(revision: number): Array<ScriptItem> {
    return this.benchMode ? BENCH_START_SCRIPTS : this.composedStartScriptsCache;
  }

  /**
   * Called from the Web modifier on the initial build and on each dirty update
   * that reads webScriptsRevision. ArkUI V1 does not call onDidBuild for those
   * incremental updates, so the pending navigation drain must stay on this
   * modifier path while startScriptsForWeb remains a pure getter.
   */
  private consumeStartScripts(revision: number): Array<ScriptItem> {
    this.renderedScriptsRevision = revision;
    if (this.pendingScriptNavigation !== null && this.scriptNavigationTimerId < 0 && !this.pageDisposed) {
      this.scriptNavigationTimerId = setTimeout((): void => {
        this.scriptNavigationTimerId = -1;
        if (this.pageDisposed || this.renderedScriptsRevision < this.webScriptsRevision) { return; }
        const navigate = this.pendingScriptNavigation;
        this.pendingScriptNavigation = null;
        if (navigate !== null) { navigate(); }
      }, 0);
    }
    return this.startScriptsForWeb(revision);
  }

  private composedEndScripts(): Array<ScriptItem> {
    return this.benchMode ? BENCH_END_SCRIPTS : DOC_END_SCRIPTS;
  }
  // 脚本版本或键盘外观变化时复用同一份桥配置，必须在 jsBridge 和 controller 之后初始化。
  private jsProxyConfig: JavaScriptProxy = {
    object: this.jsBridge,
    name: 'ohosBridge',
    methodList: ['onWebTheme', 'onPullRefresh', 'onWebOverlayState', 'onWebTimerActivity'],
    controller: this.controller,
    permission: buildChatGptBridgePermission()
  };
  @StorageProp(WEB_DARK_MODE) @Watch('onWebDarkChanged') private webIsDark: boolean = resolveColdStartDark();

  // 性能埋点：hilog 自带毫秒时间戳，PERF 序列即可还原冷启动时间线
  private perfMark(stage: string, detail?: string): void {
    appLogger.info('Index', 'performance checkpoint');
  }

  // 状态栏高度换算成 vp，供容器顶部让位使用。
  // 兜底两层：
  //   ① insets.top 正常（EntryAbility 已写）→ 直接换算；
  //   ② 读不到（0）→ 用 FALLBACK_STATUS_BAR_VP，宁可多让几 vp 也不能让网页压到状态栏上
  //      （多让只是顶部留一点白，少让则是时间/电量被内容盖住，后者明显更糟）。
  private statusBarTopVp(): number {
    const px: number = this.insetsTopPx;
    if (px <= 0) {
      return FALLBACK_STATUS_BAR_VP;
    }
    try {
      return this.uiContext.px2vp(px);
    } catch (err) {
      return FALLBACK_STATUS_BAR_VP;
    }
  }

  /**
   * 窗口宽度（px）换算成 vp。
   *
   * UA 判定用 vp 而不是 px：1260px 的手机在 3.0 密度下只有 420vp，
   * 直接拿 1260 和 600 比较会把它当成桌面设备。
   * px2vp 在极早期理论上可能失败，兜底按 3.0 密度粗算 ——
   * 数量级与真值一致，不会把手机误判成桌面。
   */
  private windowWidthVp(widthPx: number): number {
    if (widthPx <= 0) {
      return 0;
    }
    try {
      return this.uiContext.px2vp(widthPx);
    } catch (err) {
      return widthPx / FALLBACK_DENSITY;
    }
  }

  // 首次导航：UA 必须在 loadUrl 之前设置（官方文档：先 setCustomUserAgent，再通过 loadUrl 加载页面），
  // 否则整页会被加载两遍 —— 基线 hilog 中 chatgpt.com 的加载正好出现了两次。
  // 窗口宽高由 EntryAbility 写入 AppStorage（px），这里同步读取，冷启动路径上不再有异步 getWindow。
  private tryStartInitialNavigation(): void {
    if (this.pageDisposed || !this.webAttached || this.initialNavigationStarted) {
      return;
    }
    // applyProxyOverride is asynchronous. A request sent before its callback
    // can hit the closed ingress and fail after the UI already reports ready.
    // Join controller attachment and the authoritative gate without a timer.
    if (!this.benchMode && (!this.ui.proxyGateReady || !WebEgressGate.isOpen())) {
      return;
    }
    // 冷启动可能在同一份快照中同时打开门禁并替换占位脚本。
    if (this.renderedScriptsRevision < this.webScriptsRevision) {
      this.pendingScriptNavigation = (): void => { this.tryStartInitialNavigation(); };
      return;
    }
    this.initialNavigationStarted = true;
    this.applyUaAndLoad();
  }

  private applyUaAndLoad(): void {
    const widthPx: number = AppStorage.get<number>('win.widthPx') ?? 0;
    // UA 判定必须换算成 vp：物理像素在高 DPI 手机上远大于 600，
    // 直接比较会把手机误判成桌面（详见 resolveUserAgent 上方注释）。
    const widthVp: number = this.windowWidthVp(widthPx);
    const ua: string = resolveUserAgent(widthVp);
    try {
      this.controller.setCustomUserAgent(ua);
      this.perfMark('uaSet', ua.indexOf('Mobile') >= 0 ? 'mobile' : 'pc');
    } catch (error) {
      appLogger.error('Index', 'redacted diagnostic');
    }
    try {
      // 网络可用只需在加载前声明一次；原先放在 onPageEnd 会随每次导航重复通知内核
      this.controller.setNetworkAvailable(true);
    } catch (error) {
      appLogger.error('Index', 'redacted diagnostic');
    }
    // 【已移除：对当前页面的 prefetchPage】
    // 原实现在 loadUrl 之前调用 prefetchPage(currentUrl)，期望主文档命中缓存。
    // 模拟器实测证明这条路走不通：
    //   prefetchLead（预取→loadUrl 间隔）实测 12~53ms
    //   而 loadUrl→pageBegin 需要 735ms（旧真机基线 879ms）
    //   预取自己也要走 DNS+TCP+TLS+TTFB，12ms 时缓存必然为空，loadUrl 只能重新发起整条请求。
    // 要让它命中就得等它完整返回（约 700ms），那还不如直接 loadUrl。
    // prefetchPage 的正确用途是"预取稍后才会打开的页面"，而不是马上要 loadUrl 的同一个 URL。
    try {
      // Blankless：门禁就绪且目标是 chatgpt.com 时，loadUrl 前 get、后 set；
      // 其余情况退化为普通 loadUrl（行为与改动前完全一致）。
      this.dispatchBlanklessLoad(this.currentUrl);
      this.perfMark('loadUrlCalled');
    } catch (error) {
      appLogger.error('Index', 'redacted diagnostic');
    }
  }

  private syncDownloadDialog(): void {
    if (this.ui.downloadState.visible) {
      if (this.downloadDialogOpen) { return; }
      this.downloadWebLoading = new CustomDialogController({
        builder: CoordinatorDownloadConfirmDialog({
          downloadState: this.ui.downloadState,
          onStartRequested: (): boolean => this.coordinator.confirmDownloadDialog(),
          onSaveRequested: (): void => { void this.coordinator.resolveDownloadDialog(true); },
          onCancelRequested: (): void => { void this.coordinator.resolveDownloadDialog(false); }
        }),
        customStyle: true,
        alignment: DialogAlignment.Bottom,
        autoCancel: false,
        isModal: false,
        // P1-2: a system Back used to close the dialog with downloadDialogOpen
        // still true, suppressing every later download dialog and keeping the
        // temp file. Back now discards through the coordinator.
        onWillDismiss: (action: DismissDialogAction): void => {
          if (action.reason === DismissReason.PRESS_BACK) {
            this.dismissDownloadDialog();
            void this.coordinator.resolveDownloadDialog(false);
          }
        },
        openAnimation: { duration: 200, curve: Curve.Ease, delay: 0, playMode: PlayMode.Normal }
      });
      this.downloadWebLoading.open();
      this.downloadDialogOpen = true;
    } else if (this.downloadDialogOpen) {
      this.dismissDownloadDialog();
    }
  }

  /** Close the download dialog and clear the open flag so the next state reopens it. */
  private dismissDownloadDialog(): void {
    this.downloadDialogOpen = false;
    const dialog: CustomDialogController | null = this.downloadWebLoading;
    this.downloadWebLoading = null;
    if (dialog !== null) {
      try {
        dialog.close();
      } catch (err) {
        // Already closed by the framework (back-press) or by the dialog itself.
      }
    }
  }

  // BFCache（前进/后退缓存）容量配置。
  // 背景：enableBackForwardCache 只负责"打开开关"，不改配置时容量默认 1、过期时间默认 600s。
  // 容量 1 意味着只有栈顶那一页能整实例缓存，往前多退一步就要重新完整加载 —— 这是网页应用
  // "返回键很慢、且回来丢了滚动位置"的典型原因。调到 3 是覆盖最常见的两跳返回，同时限制内存占用。
  // 该 API 要求 controller 已绑定（未绑定抛 17100001），所以只能在 onControllerAttached 里调用。
  private applyBackForwardCacheOptions(): void {
    try {
      let options: webview.BackForwardCacheOptions = new webview.BackForwardCacheOptions();
      options.size = BF_CACHE_SIZE;
      options.timeToLive = BF_CACHE_TTL_SECONDS;
      this.controller.setBackForwardCacheOptions(options);
      this.perfMark('bfCacheConfigured', 'size=' + BF_CACHE_SIZE);
    } catch (error) {
      // 配置失败只是回到默认容量（行为与改动前一致），不影响页面加载
      appLogger.error('Index', 'redacted diagnostic');
    }
  }

  // 渲染进程退出后的重载：统一入口，保证"可见才加载 + 加载失败不抛到回调外"
  private reloadAfterRenderExit(): void {
    if (this.dispatchFailed || this.handoffNav.hasFailed()) {
      this.retireRenderRecoveryCover(true);
      return;
    }
    this.perfMark('renderReload');
    try {
      this.dispatchBlanklessLoad(this.renderRecoveryTarget(), true);
    } catch (error) {
      appLogger.error('Index', 'redacted diagnostic');
      // loadUrl 失败（如 controller 未绑定）：留到下次可见时再补，避免彻底白屏
      this.needReloadWhenVisible = true;
    }
  }

  private noteRenderPageEnd(): void {
    this.lastRenderPageEndAtMs = monotonicNowMs();
  }

  private resetRenderReloadCountsAfterStablePage(): void {
    const pageEndAtMs: number = this.lastRenderPageEndAtMs;
    this.lastRenderPageEndAtMs = -1;
    if (pageEndAtMs < 0 || monotonicNowMs() - pageEndAtMs < RENDER_RELOAD_STABLE_WINDOW_MS) { return; }
    this.renderReloadCountForCrashed = 0;
    this.renderReloadCountForOthers = 0;
    this.renderOomReloadCount = 0;
  }

  private recordRenderExitForRecovery(reason: RenderExitReason): boolean {
    this.resetRenderReloadCountsAfterStablePage();
    if (reason === RenderExitReason.ProcessCrashed) {
      if (this.renderReloadCountForCrashed >= this.renderReloadMaxForCrashed) { return false; }
      this.renderReloadCountForCrashed++;
      this.renderReloadDelayMs = renderReloadBackoffMs(this.renderReloadCountForCrashed);
    } else {
      if (this.renderReloadCountForOthers >= this.renderReloadMaxForOthers) { return false; }
      this.renderReloadCountForOthers++;
      this.renderReloadDelayMs = renderReloadBackoffMs(this.renderReloadCountForOthers);
    }
    if (reason === RenderExitReason.ProcessOom) {
      this.renderOomReloadCount++;
      AppCoordinator.dispatchMemoryLevel(AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL);
    }
    return true;
  }

  private renderRecoveryTarget(): string {
    return this.renderOomReloadCount >= RENDER_OOM_HOME_FALLBACK_COUNT ? HOME_ORIGIN : this.currentUrl;
  }

  /**
   * 渲染进程退出后的重载入口。
   *
   * Stage 3: proxy acquisition/recovery is owned by AppCoordinator (the
   * manager re-applies the application proxy on its own lifecycle events), so
   * the page only has to reload. Kept as a separate entry point because the
   * visibility gate / render-exit backoff call it from several paths.
   */
  private reloadAfterRenderExitChecked(): void {
    if (this.pageDisposed || this.filePickerActiveCount > 0 || !this.pageVisible ||
      !this.webIsVisible || !this.webAttached) {
      this.needReloadWhenVisible = true;
      return;
    }
    if (!this.benchMode && (!this.ui.proxyGateReady || !WebEgressGate.isOpen())) {
      this.needReloadWhenVisible = true;
      this.armRenderRecoveryCoverTimer();
      return;
    }
    if (this.renderReloadTimerId >= 0) { return; }
    if (this.renderReloadDelayMs > 0) {
      const delayMs: number = this.renderReloadDelayMs;
      this.renderReloadDelayMs = 0;
      const epoch: number = ++this.renderReloadTimerEpoch;
      this.renderReloadTimerId = setTimeout((): void => {
        if (epoch !== this.renderReloadTimerEpoch) { return; }
        this.renderReloadTimerId = -1;
        this.reloadAfterRenderExitChecked();
      }, delayMs);
      return;
    }
    this.needReloadWhenVisible = false;
    this.armRenderRecoveryCoverTimer();
    if (this.recoveryCoverVisible) {
      this.recoveryMeaningfulPaint = false;
      this.recoveryLoadStarted = false;
      this.recoveryFrameEpoch++;
    }
    this.recoveryNavigation = true;
    try { this.reloadAfterRenderExit(); } finally { this.recoveryNavigation = false; }
  }

  // 文件选择被取消/异常时的收尾：回填空列表让网页的 <input type=file> 结束等待态。
  // 不回填的话网页会一直以为"用户还在选文件"，后续点击上传没有任何反应。
  private notifyFileSelectorAbort(event: OnShowFileSelectorEvent): void {
    try {
      event.result.handleFileList([]);
    } catch (err) {
      appLogger.error('Index', 'redacted diagnostic');
    }
  }

  /** Keep the renderer alive across a short system picker hop. */
  private beginFilePicker(): void {
    if (this.filePickerActiveCount === 0) {
      this.filePickerNetworkKey = this.coordinator.getCurrentNetworkKey();
    }
    this.filePickerActiveCount++;
    AppStorage.setOrCreate(WEB_TIMER_PICKER_ACTIVE_KEY, true);
    this.syncWebTimerBackgroundBusy(this.ui);
    if (this.filePickerSafetyTimerId >= 0) {
      clearTimeout(this.filePickerSafetyTimerId);
    }
    this.filePickerSafetyTimerId = setTimeout((): void => {
      this.filePickerSafetyTimerId = -1;
      this.filePickerActiveCount = 0;
      AppStorage.setOrCreate(WEB_TIMER_PICKER_ACTIVE_KEY, true);
      this.syncWebTimerBackgroundBusy(this.ui);
      this.filePickerNetworkKey = '';
      const lifecycleWasSkipped: boolean = this.filePickerLifecycleSkipped;
      this.filePickerLifecycleSkipped = false;
      // A crashed picker must not leave the coordinator in the foreground
      // state forever if onPageHide skipped its normal handoff.
      if (!this.pageVisible && lifecycleWasSkipped) {
        this.setWebActive(false);
        this.coordinator.onPageHide();
      }
    }, this.filePickerSafetyTimeoutMs);
  }

  /** Finish one picker request, including cancellation and rejection paths. */
  private endFilePicker(): void {
    if (this.filePickerActiveCount > 0) {
      this.filePickerActiveCount--;
    }
    if (this.filePickerActiveCount === 0 && this.filePickerSafetyTimerId >= 0) {
      clearTimeout(this.filePickerSafetyTimerId);
      this.filePickerSafetyTimerId = -1;
    }
    AppStorage.setOrCreate(WEB_TIMER_PICKER_ACTIVE_KEY, this.filePickerActiveCount > 0);
    this.syncWebTimerBackgroundBusy(this.ui);
    if (this.filePickerActiveCount === 0) {
      if (this.pageVisible || !this.filePickerLifecycleSkipped) {
        this.filePickerNetworkKey = '';
      }
      if (this.pageVisible) {
        this.filePickerLifecycleSkipped = false;
      }
      this.reloadDeferredRenderExit();
    }
  }

  /** Complete a renderer exit only after the picker hop has fully returned. */
  private reloadDeferredRenderExit(): void {
    if (!this.needReloadWhenVisible || this.filePickerActiveCount > 0 || this.pageDisposed ||
      !this.pageVisible || !this.webIsVisible || !this.webAttached) {
      return;
    }
    this.needReloadWhenVisible = false;
    this.reloadAfterRenderExitChecked();
  }

  // 【已移除：启动后预申请权限】
  // 原实现会在 onPageEnd 后立刻 requestPermissionsFromUser(CAMERA, MICROPHONE)，
  // 也就是用户刚打开应用、还没打算用语音/拍照时，就先被两个系统权限框挡一下。
  // 这既打断首屏体验，也让用户在毫无语境的情况下作出授权决定。
  // 现在改为完全按需：网页真正请求麦克风/相机（onPermissionRequest）时才申请，
  // 权限请求统一交给 AppCoordinator 的 WebPermissionCoordinator。

  // 冷启动/热启动深链：EntryAbility 写入 AppStorage 'coldStartUrl' 后触发
  onColdStartUrlChange(): void {
    if (!this.coldStartUrl || this.coldStartUrl.length === 0) {
      return;
    }
    if (this.coldStartUrl === this.currentUrl) {
      return;
    }
    this.currentUrl = this.coldStartUrl;
    // 首次加载统一等待 controller 与门禁，期间只更新深链目标。
    if (!this.initialNavigationStarted) {
      this.tryStartInitialNavigation();
      return;
    }
    if (!this.webAttached) {
      return;
    }
    try {
      this.dispatchBlanklessLoad(this.currentUrl);
    } catch (error) {
      appLogger.error('Index', 'redacted diagnostic');
    }
  }

  private onNotificationRouteChanged(): void {
    const routeJson: string = this.notificationRouteJson;
    if (routeJson.length === 0) { return; }
    AppStorage.setOrCreate(NOTIFICATION_ROUTE_KEY, '');
    this.coordinator.handleNotificationRoute(routeJson).catch((err: Error): void => {
      appLogger.error('Index', 'redacted diagnostic');
    });
  }

  // 从网络URL加载并保存图片到相册
  async saveNetworkImageToGallery(url: string): Promise<boolean> {
    if (!url) {
      appLogger.error('Index', 'redacted diagnostic');
      return false;
    }

    // 资源句柄声明在 try 之外：异常路径上也要能释放（原先失败分支直接 return，pixelMap/http 全泄漏，
    // 反复保存长会话图片后内存涨上去，表现为越来越卡）
    let httpInstance: http.HttpRequest | undefined = undefined;
    let pixelMap: image.PixelMap | undefined = undefined;
    let imageSource: image.ImageSource | undefined = undefined;
    let imagePackerApi: image.ImagePacker | undefined = undefined;
    let fileFd: number = -1;
    const decision = resolveImageDownloadProxy({
      proxyRequired: this.ui.proxyRequired,
      proxyPort: this.ui.proxySnapshot.state === ProxyRuntimeState.RUNNING
        ? this.ui.proxySnapshot.mixedPort : 0,
      gateOpen: WebEgressGate.isOpen(),
      gateWaiting: WebEgressGate.isWaitingForRoute(),
      proxyGateReady: this.ui.proxyGateReady
    });
    if (!decision.allow) {
      appLogger.error('Index', 'redacted diagnostic');
      return false;
    }
    try {
      // 1. 通过HTTP请求下载图片
      httpInstance = http.createHttp();
      // 显式要 ArrayBuffer：不设 expectDataType 时默认按 Content-Type 解析，
      // 图片可能被当成 string 返回，createImageSource 会直接抛错（保存图片失败的隐蔽根因）
      const requestOptions: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        connectTimeout: 60000,
        readTimeout: 60000,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        maxLimit: 20 * 1024 * 1024,
        usingProxy: decision.useLocalProxy ? {
          host: '127.0.0.1',
          port: decision.proxyPort,
          exclusionList: []
        } : false,
        usingCache: false,
        reuseConnections: false
      };
      const response = await httpInstance.request(url, requestOptions);

      if (response.responseCode !== http.ResponseCode.OK) {
        appLogger.error('Index', 'redacted diagnostic');
        return false;
      }

      const imageData: ArrayBuffer = response.result as ArrayBuffer;
      if (!imageData || imageData.byteLength === 0) {
        appLogger.error('Index', 'redacted diagnostic');
        return false;
      }

      // 2. 创建图片源并获取PixelMap
      imageSource = image.createImageSource(imageData);
      pixelMap = await imageSource.createPixelMap();

      // 3. 打包为JPEG格式
      imagePackerApi = image.createImagePacker();
      const packOpts: image.PackingOption = { format: 'image/jpeg', quality: 98 };
      const buffer: ArrayBuffer = await imagePackerApi.packToData(pixelMap, packOpts);

      // 4. 保存到相册
      const helper = photoAccessHelper.getPhotoAccessHelper(this.context);
      const uri = await helper.createAsset(photoAccessHelper.PhotoType.IMAGE, 'jpg');
      const file = await fs.open(uri, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE);
      fileFd = file.fd;
      await fs.write(file.fd, buffer);

      return true;
    } catch (error) {
      const err: BusinessError = error as BusinessError;
      appLogger.error('Index', 'redacted diagnostic');
      return false;
    } finally {
      // 5. 无论成功失败都释放：文件句柄 → PixelMap → ImageSource → ImagePacker → HTTP
      if (fileFd >= 0) {
        try {
          await fs.close(fileFd);
        } catch (err) {
          appLogger.error('Index', 'redacted diagnostic');
        }
      }
      if (pixelMap !== undefined) {
        try {
          await pixelMap.release();
        } catch (err) {
          appLogger.error('Index', 'redacted diagnostic');
        }
      }
      if (imageSource !== undefined) {
        try {
          await imageSource.release();
        } catch (err) {
          appLogger.error('Index', 'redacted diagnostic');
        }
      }
      if (imagePackerApi !== undefined) {
        try {
          await imagePackerApi.release();
        } catch (err) {
          appLogger.error('Index', 'redacted diagnostic');
        }
      }
      if (httpInstance !== undefined) {
        try {
          httpInstance.destroy();
        } catch (err) {
          appLogger.error('Index', 'redacted diagnostic');
        }
      }
    }
  }

  // 图片菜单构建器 - 直接包含 SaveButton
  //
  // 【为什么要改】旧实现是"100×45 的 Column + backgroundColor(Color.Black)"，
  // 再叠一个被强制成 #000000 底色的 SaveButton：整块就是一块纯黑方块浮在网页上，
  // 既不是系统菜单样式，深色主题下也完全看不出边界。用户看到的"右下角黑色区域"
  // 就是它（长按图片时出现在手指附近）。
  // 现在：容器改用 Muse 外壳的卡片底色 + 细边框（跟随深浅色），
  // SaveButton 用主题前景色 + 透明底，整块不再是黑色。
  @Builder
  ImageMenuBuilder() {
    Column() {
      // 使用系统安全控件 SaveButton，点击直接保存
      SaveButton()
        .fontSize(14)
        .fontColor(this.sysIsDark ? '#FFFFFF' : '#0D0D0D')
        .backgroundColor(Color.Transparent)
        .width(100)
        .height(45)
        .onClick(async (event: ClickEvent, result: SaveButtonOnClickResult) => {
          this.showMenu = false;
          if (result === SaveButtonOnClickResult.SUCCESS) {
            const success = await this.saveNetworkImageToGallery(this.menuState.imageUrl);
            if (success) {
              this.showToast('已保存至相册！');
            } else {
              this.showToast('保存失败，请重试');
            }
          } else {
            this.showToast('授权失败');
          }
        })
    }
    .width(100)
    // 与 Muse 外壳一致的卡片底 + 细边框，替掉原来的纯黑方块。
    .backgroundColor(this.palette().bgCard)
    .border({ width: 1, color: this.palette().border })
    .borderRadius(8)
    .shadow({
      radius: 10,
      color: '#33000000',
      offsetX: 0,
      offsetY: 2
    })
  }

  // 链接菜单构建器（复制链接 + 系统浏览器打开）
  @Builder
  LinkMenuBuilder() {
    Menu() {
      MenuItem({ content: '复制链接' })
        .width(160)
        .height(50)
        .onClick(() => {
          const targetLink: string = this.menuState.linkUrl;
          this.hideMenu();
          if (targetLink.length === 0) {
            return;
          }
          try {
            const pasteData = pasteboard.createData('text/plain', targetLink);
            pasteboard.getSystemPasteboard().setData(pasteData).catch((error: BusinessError) => {
              appLogger.error('Index', 'redacted diagnostic');
            });
          } catch (error) {
            appLogger.error('Index', 'redacted diagnostic');
          }
        })
      MenuItem({ content: '在系统浏览器打开' })
        .width(160)
        .height(50)
        .onClick(() => {
          const targetLink: string = this.menuState.linkUrl;
          this.hideMenu();
          this.openInSystemBrowser(targetLink);
        })
    }
    .width(160)
    .height(100)
  }

  // 用系统浏览器打开链接
  private openInSystemBrowser(targetUrl: string): void {
    if (!targetUrl) {
      return;
    }
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      let want: Want = {
        action: 'ohos.want.action.viewData',
        entities: ['entity.system.browsable'],
        uri: targetUrl
      };
      context.startAbility(want).then((data) => {
        appLogger.info('Index', 'redacted diagnostic');
      }).catch((err: BusinessError) => {
        appLogger.error('Index', 'redacted diagnostic');
        this.showToast('打开系统浏览器失败');
      });
    } catch (error) {
      appLogger.error('Index', 'redacted diagnostic');
      this.showToast('打开系统浏览器失败');
    }
  }

  // 外链 scheme 统一分发：从 onLoadIntercept 里抽出来，让导航回调只做"查表 + 返回 bool"，
  // 回调体短、无重复 getHostContext，热路径上分配更少。
  // tel: 的边界：digits 可能带 + 与 -，直接传原始尾串给 makeCall。
  private dispatchExternalScheme(scheme: string, requestUrl: string): void {
    if (scheme === 'tel://' || scheme === SCHEME_TEL) {
      const phoneNumber: string = requestUrl.substring(scheme.length);
      try {
        call.makeCall(phoneNumber, (err) => {
          if (!err) {
            appLogger.info('Index', 'redacted diagnostic');
          } else {
            appLogger.error('Index', 'redacted diagnostic');
            this.showToast('拉起拨号界面失败');
          }
        });
      } catch (error) {
        appLogger.error('Index', 'redacted diagnostic');
        this.showToast('拉起拨号界面失败');
      }
      return;
    }
    let want: Want;
    if (scheme === SCHEME_MAILTO) {
      want = { action: 'ohos.want.action.sendToData', uri: requestUrl };
    } else if (scheme === SCHEME_SMS) {
      want = { bundleName: 'com.ohos.mms', action: 'ohos.want.action.viewData', uri: requestUrl };
    } else if (scheme === SCHEME_WEIXIN) {
      want = { bundleName: 'com.tencent.wechat', action: 'ohos.want.action.viewData', uri: requestUrl };
    } else {
      // SCHEME_QQ_LOGIN（https 前缀的 QQ 登录链接）
      want = { action: 'ohos.want.action.viewData', entities: ['entity.system.browsable'], uri: requestUrl };
    }
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      context.startAbility(want).then(() => {
        appLogger.info('Index', 'redacted diagnostic');
      }).catch((err: BusinessError) => {
        appLogger.error('Index', 'redacted diagnostic');
        this.showToast(scheme === SCHEME_MAILTO ? '拉起邮件应用失败，请检查是否安装邮件应用' : '拉起外部应用失败');
      });
    } catch (error) {
      appLogger.error('Index', 'redacted diagnostic');
      this.showToast('拉起外部应用失败');
    }
  }

  // 可编辑区域菜单构建器
  @Builder
  EditableMenuBuilder() {
    Menu() {
      MenuItem({ content: '剪切' })
        .width(100)
        .height(50)
        .onClick(() => {
          this.hideMenu();
          this.result?.cut();
        })
      MenuItem({ content: '复制' })
        .width(100)
        .height(50)
        .onClick(() => {
          this.hideMenu();
          this.result?.copy();
        })
      MenuItem({ content: '粘贴' })
        .width(100)
        .height(50)
        .onClick(() => {
          this.hideMenu();
          this.result?.paste();
        })
      MenuItem({ content: '全选' })
        .width(100)
        .height(50)
        .onClick(() => {
          this.hideMenu();
          this.result?.selectAll();
        })
    }
    .width(100)
    .height(200)
  }

  // 选中文本菜单构建器
  @Builder
  SelectionMenuBuilder() {
    Menu() {
      MenuItem({ content: '复制' })
        .width(100)
        .height(50)
        .onClick(() => {
          this.hideMenu();
          this.result?.copy();
        })
    }
    .width(100)
    .height(50)
  }

  // 关菜单：showMenu 已经为 false 时不重复赋值（@State 重复赋同值也会走一次状态刷新）
  private hideMenu(): void {
    if (this.showMenu) {
      this.showMenu = false;
    }
  }

  // 动态菜单构建器
  @Builder
  MenuBuilder() {
    if (this.menuState.currentType === WebContextMenuType.IMAGE) {
      this.ImageMenuBuilder();
    } else if (this.menuState.currentType === WebContextMenuType.LINK) {
      this.LinkMenuBuilder();
    } else if (this.menuState.currentType === WebContextMenuType.EDITABLE) {
      this.EditableMenuBuilder();
    } else if (this.menuState.currentType === WebContextMenuType.SELECTION) {
      this.SelectionMenuBuilder();
    }
  }

  // 半屏预览沿用原项目的纯网页内容。
  @Builder
  OAuthSheetBuilder() {
    OAuthSheet({
      targetUrl: this.oauthUrl,
      isDark: this.sysIsDark,
      controller: this.previewController,
      onSheetWebAttached: (ctl: webview.WebviewController) => {
        this.popupController = ctl;
      },
      onRequestClose: () => { this.oauthVisible = false; },
      onSheetClosed: () => {
        this.popupController = undefined;
      }
    })
  }

  private dismissCapsuleSettings(): boolean {
    if (!this.hubVisible || this.hubTab !== HubTab.ACCOUNTS ||
      AppStorage.get<boolean>(CAPSULE_SETTINGS_OPEN_KEY) !== true) {
      return false;
    }
    AppStorage.setOrCreate(CAPSULE_SETTINGS_OPEN_KEY, false);
    return true;
  }

  private dismissWebOverlay(): boolean {
    if (!this.webOverlayOpen || !this.webAttached || this.pageDisposed) {
      return false;
    }
    if (this.webOverlayBackTimerId >= 0) {
      return true;
    }
    const requestId: number = ++this.webOverlayBackRequestId;
    this.webOverlayBackTimerId = setTimeout((): void => {
      if (requestId !== this.webOverlayBackRequestId) {
        return;
      }
      this.webOverlayBackTimerId = -1;
      this.finishWebOverlayBackRequest(requestId, false);
    }, 500);
    try {
      this.controller.runJavaScript(DISMISS_WEB_OVERLAY_JS, (err: BusinessError, result: string): void => {
        if (err) {
          appLogger.warn('Index', 'redacted diagnostic');
        }
        this.finishWebOverlayBackRequest(requestId, !err && result === 'true');
      });
      return true;
    } catch (err) {
      appLogger.warn('Index', 'redacted diagnostic');
      this.finishWebOverlayBackRequest(requestId, false);
      return true;
    }
  }

  private finishWebOverlayBackRequest(requestId: number, handled: boolean): void {
    if (requestId !== this.webOverlayBackRequestId) {
      return;
    }
    if (this.webOverlayBackTimerId >= 0) {
      clearTimeout(this.webOverlayBackTimerId);
      this.webOverlayBackTimerId = -1;
    }
    this.webOverlayBackRequestId += 1;
    if (this.pageDisposed || !this.webAttached || handled) {
      return;
    }
    this.webOverlayOpen = false;
    this.fallbackWebOverlayBack();
  }

  private cancelWebOverlayBackRequest(): void {
    this.webOverlayBackRequestId += 1;
    if (this.webOverlayBackTimerId >= 0) {
      clearTimeout(this.webOverlayBackTimerId);
      this.webOverlayBackTimerId = -1;
    }
  }

  private fallbackWebOverlayBack(): boolean {
    if (this.webAttached && !this.pageDisposed) {
      try {
        if (this.controller.accessStep(-1)) {
          this.controller.backward();
          return true;
        }
      } catch (err) {
        appLogger.error('Index', 'redacted diagnostic');
      }
    }
    if (this.selfTestBarVisible()) {
      this.handleNavCommand(WebNavCommand.HOME);
      return true;
    }
    return false;
  }

  onBackPress() {
    // 最上层模态优先关闭（与 ArkWeb-Muse 参考实现一致）：
    // 指纹详情 > 订阅管理 > Control Hub > OAuth 半模态 > 网页后退。
    if (this.fpVisible) { this.fpVisible = false; return true; }
    if (this.subVisible) { this.subVisible = false; return true; }
    if (this.dismissCapsuleSettings()) { return true; }
    if (this.hubVisible) { this.hubVisible = false; return true; }
    if (this.oauthVisible) {
      let wentBack: boolean = false;
      if (this.popupController !== undefined) {
        try {
          if (this.popupController.accessBackward()) {
            this.popupController.backward();
            wentBack = true;
          }
        } catch (err) {
          appLogger.error('Index', 'redacted diagnostic');
        }
      }
      if (!wentBack) {
        if (this.oauthVisible) {
          this.oauthVisible = false;
        }
      }
      return true;
    }
    if (this.showMenu) { this.hideMenu(); return true; }
    if (this.dismissWebOverlay()) { return true; }
    return this.fallbackWebOverlayBack();
  }

  // Main-document errors can be followed by a normal-looking pageEnd/FCP.
  // Freeze the failed revision synchronously, before scheduling a retry.
  private handleDocumentFailure(failUrl: string, code: number, request: WebResourceRequest): void {
    if (this.pageDisposed || this.benchMode) { return; }
    if (!this.handoffErrorIsCurrent(failUrl, code, request)) {
      if (!this.ui.proxyGateReady && this.handoffNav.canReplay(request)) {
        this.noteHandoffNavigationCut(failUrl);
      }
      return;
    }
    const safeGet: boolean = this.handoffNav.canReplay(request) && this.isRetryableDocument(failUrl);
    const epoch: number = WebEgressGate.generation();
    if (!this.handoffNav.fail(failUrl, epoch, request)) { return; }
    this.cancelDocumentRetry();
    const revision: number = this.handoffNav.revision();
    this.failedTarget = safeGet && !this.handoffNav.hasContent ? failUrl : '';
    this.refreshWebLoadState(false, true, '加载失败 (' + code + ')');
    // Publishing state may synchronously deliver a replacement profile/route.
    if (this.pageDisposed || this.handoffNav.revision() !== revision ||
      epoch !== WebEgressGate.generation() || !this.handoffNav.hasFailed()) { return; }
    const transient: boolean = code === -100 || code === -101 || code === -21 || code === -118 || code === -324;
    if (transient && this.hasPaintedChatGptDocument(failUrl)) {
      this.retainedNetworkDocument = true;
      if (this.pageVisible) { this.showToast('网络中断，已保留当前页面'); }
      return;
    }
    this.retireRenderRecoveryCover(true);
    if (this.handoffNav.hasContent) {
      if (this.pageVisible) { this.showToast('新页面加载失败'); }
      return;
    }
    if (!safeGet || !transient || this.retriedInitialGet) {
      // Native recovery also works if a local HTML error document cannot load.
      // Never send the failed URL or form details to an error page.
      if (!this.dispatchFailed) { this.dispatchFailed = true; }
      return;
    }
    if (!this.pageVisible) {
      this.deferredDocumentRetry = true;
      return;
    }
    this.documentRetryTimerId = setTimeout((): void => {
      if (this.pageDisposed || this.handoffNav.revision() !== revision ||
        !this.handoffNav.hasFailed() || this.failedTarget !== failUrl) { return; }
      this.documentRetryTimerId = -1;
      if (epoch === WebEgressGate.generation()) { this.retryUnpaintedDocument(); }
    }, 180);
  }

  aboutToAppear(): void {
    this.pageDisposed = false;
    this.setWebTimerActivityState('unknown');
    if (AppStorage.get<boolean>(WEB_TIMER_PICKER_ACTIVE_KEY) !== true) {
      AppStorage.setOrCreate(WEB_TIMER_PICKER_ACTIVE_KEY, false);
    }
    this.syncWebTimerBackgroundBusy(this.ui);
    const pendingNotificationRoute: string | undefined = AppStorage.get<string>(NOTIFICATION_ROUTE_KEY);
    if (pendingNotificationRoute !== undefined && pendingNotificationRoute.length > 0) {
      AppStorage.setOrCreate(NOTIFICATION_ROUTE_KEY, '');
      this.coordinator.handleNotificationRoute(pendingNotificationRoute).catch((err: Error): void => {
        appLogger.error('Index', 'redacted diagnostic');
      });
    }
    this.cancelWebOverlayBackRequest();
    this.webOverlayOpen = false;
    // 网络切换状态从干净状态开始（页面重建 = 新的 Web 会话）。
    this.handoffNav.clear();
    this.pendingHandoffHome = false;
    if (this.retainedNetworkDocument) {
      this.retainedNetworkDocument = false;
    }
    this.needsReloadOnGateOpen = false;
    this.handoffReloadUrl = '';
    this.webNetworkSuspended = false;
    setProxyUiDark(this.sysIsDark);
    // 网页长距离下拉 -> 刷新当前页。桥对象在构建期就存在，这里只注入回调，
    // 不在回调里捕获 this 之外的东西，避免页面销毁后仍被引用。
    this.jsBridge.active = true;
    this.jsBridge.onPullRefreshRequest = (): boolean => this.onPullRefresh();
    this.jsBridge.onWebOverlayChanged = (open: boolean): void => {
      if (!this.pageDisposed && this.webAttached) {
        if (!open) {
          this.cancelWebOverlayBackRequest();
        }
        this.webOverlayOpen = open;
      }
    };
    this.jsBridge.onWebTimerActivityChanged = (busy: boolean): void => {
      if (!this.pageDisposed) {
        this.setWebTimerActivityState(busy ? 'busy' : 'idle');
      }
    };
    // ===== Stage 3: bind the process-shared coordinator =====
    // EntryAbility.onCreate 已经启动引导；这里只绑 UIContext、订阅快照
    // （subscribe 会立即回放最新快照，不会丢状态），再 join 同一个 init promise。
    this.coordinator.bindUiContext(this.uiContext);
    this.coordinatorUnsub = this.coordinator.subscribe((snap: AppUiSnapshot): void => {
      this.syncComposedStartScripts(snap);
      this.ui = snap;
      this.syncWebTimerBackgroundBusy(snap);
      this.handoffToast.update(this.uiContext, snap.proxyGateReady,
        snap.proxySnapshot.networkTransitionPending === true, snap.proxyGateError.length > 0);
    });
    // 冷启动加速基线：以当前快照为准。门禁若已打开（例如 DIRECT / 已恢复），
    // 挂载即分配一个 gate-open epoch，后续 FCP/onPageEnd 才能排程预连接。
    this.lastBlanklessTransitionTick = this.ui.blanklessTransitionTick;
    this.lastGateReady = this.ui.proxyGateReady;
    if (this.ui.proxyGateReady) {
      this.gateOpenEpoch = beginPostGatePrewarmEpoch();
    }
    const host = this.uiContext.getHostContext();
    if (host !== undefined) {
      this.coordinator.init(host as common.UIAbilityContext, this.uiContext).catch((err: Error): void => {
        appLogger.error('Index', 'redacted diagnostic');
      });
    }
    this.perfMark('aboutToAppear');
    this.perfMark('webBg', this.webIsDark ? '#000000' : '#FFFFFF');
    // 冷启动深链：记录目标 URL，实际加载在 onControllerAttached 里设完 UA 后发起
    if (this.coldStartUrl && this.coldStartUrl.length > 0) {
      this.currentUrl = this.coldStartUrl;
    }
    // 基准模式（Stage 3）：EntryAbility 从 want 参数解析后写入 AppStorage。
    // 优先级高于深链/默认 URL；只影响本页 URL、注入规则与 onConsole 注册。
    this.benchMode = AppStorage.get<boolean>('benchMode') === true;
    if (this.benchMode) {
      this.benchConsoleModifier = new BenchConsoleModifier(true);
      this.currentUrl = BENCH_PAGE_URL;
      this.perfMark('benchMode', BENCH_PAGE_URL);
    }
  }

  // ==================== 前后台生命周期：让 Web 内核跟随应用状态暂停/恢复 ====================
  // 页面切后台后若不暂停，网页里的定时器、动画、流式回复仍在出帧抢 CPU，
  // 回到前台那一下（以及之后的第一批点击）就要排在它们后面 —— 这是"切出去再回来一顿"的常见来源。
  // onPageHide / onPageShow 是 @Entry 组件的页面级回调，语义已经是"页面不可见 / 重新可见"，
  // 不需要再额外订阅 Ability 生命周期。
  // 注意：这里只做 controller 的一次轻量调用（内核侧挂起/恢复），不在回调里做任何耗时操作。
  onPageShow(): void {
    this.handoffToast.setVisible(true);
    this.perfMark('pageShow');
    // Camera/photo/document pickers briefly hide the page without a real app
    // background transition. Keep the already-live Web surface and proxy
    // session untouched so the returned frame can paint immediately.
    if (this.filePickerLifecycleSkipped) {
      this.pageVisible = true;
      this.firstShowDone = true;
      const pickerNetworkKey: string = this.filePickerNetworkKey;
      const networkUnchanged: boolean = pickerNetworkKey.length > 0 &&
        this.coordinator.getCurrentNetworkKey() === pickerNetworkKey;
      // Preserve the cheap picker return when its verified route is still
      // live; a network/gate transition still gets the normal foreground path.
      if (!networkUnchanged || !this.ui.proxyGateReady || !WebEgressGate.isOpen()) {
        this.coordinator.onPageShow();
      }
      if (this.filePickerActiveCount === 0) {
        this.filePickerLifecycleSkipped = false;
        this.filePickerNetworkKey = '';
      }
      this.reloadDeferredRenderExit();
      if (this.deferredDocumentRetry) { this.retryUnpaintedDocument(); }
      return;
    }
    this.pageVisible = true;
    AppStorage.setOrCreate(APP_FOREGROUND_KEY, true);
    // Stage 3: coordinator 负责代理恢复 / 后台保活释放 / 流量轮询重启。
    this.coordinator.onPageShow();
    this.setWebActive(true);
    this.noteGatePresentation();
    this.finishRenderRecoveryCover();
    this.reloadDeferredRenderExit();
    if (this.deferredDocumentRetry) { this.retryUnpaintedDocument(); }
    // 通知权限不在这里请求：本移植版没有接入 museNotifyBridge（网页通知桥），
    // 申请通知权限只会弹一个无用的系统框并挡住首屏交互。等真正接入通知桥后再开启。
    // 回到前台先重建到主站的连接：后台期间原有 socket 多半已被系统回收或 NAT 超时，
    // 等网页自己发现"连接已死→重连"要多花一个 RTT 甚至一次超时。预连接不产生页面请求，
    // 只是把 DNS/TCP/TLS 提前做好，页面下一个请求直接复用。
    //
    // 冷启动的第一次 onPageShow 要跳过：MyAbilityStage 在 loadUrl 之前已经对同样两个域
    // 做过预连接，这里再发一遍既不会更快（同一次冷启动的调用配额），又白白多占 2 次配额。
    if (this.firstShowDone && this.ui.proxyGateReady && WebEgressGate.isOpen() && this.firstPaintSeen) {
      this.warmConnections();
    }
    this.firstShowDone = true;
  }

  /**
   * 网页长距离下拉 -> 重新加载当前页面。
   *
   * 只刷新 http(s) 页面：错误页、about:blank、还在加载中的页面都不重载 ——
   * 加载中重载会把正在进行的首屏导航打断，反而更慢。
   */
  private onPullRefresh(): boolean {
    if (this.pageDisposed || !this.pageVisible || !this.webIsVisible) {
      return false;
    }
    if (this.dispatchFailed || this.handoffNav.hasFailed() || this.webLoadState.isLoading) { return false; }
    const previousPullRefreshAt: number = this.lastPullRefreshAt;
    const now: number = Date.now();
    if (now - previousPullRefreshAt < this.pullRefreshCooldownMs) {
      return false;
    }
    if (!this.webAttached || !this.initialNavigationStarted) {
      return false;
    }
    try {
      const current: string = this.controller.getUrl();
      if (!/^https?:\/\//i.test(current)) {
        return false;
      }
      this.lastPullRefreshAt = now;
      this.perfMark('pullRefresh');
      this.controller.refresh();
      return true;
    } catch (err) {
      this.lastPullRefreshAt = previousPullRefreshAt;
      appLogger.error('Index', 'redacted diagnostic');
      return false;
    }
  }

  /**
   * 回前台/后台的代理恢复、健康探测、订阅更新全部由 AppCoordinator 接管
   * （proxy/core/ProxyManager + NetworkWatcher + SubscriptionUpdater 在
   * coordinator 的 onPageShow/onPageHide 里统一调度），页面不再持有这些服务。
   */
  onPageHide(): void {
    this.handoffToast.setVisible(false);
    this.perfMark('pageHide');
    this.pageVisible = false;
    if (this.documentRetryTimerId >= 0) {
      this.cancelDocumentRetry();
      this.deferredDocumentRetry = true;
    }
    const pickerHop: boolean = this.filePickerActiveCount > 0;
    if (this.postGatePrewarmTimerId >= 0) {
      clearTimeout(this.postGatePrewarmTimerId);
      this.postGatePrewarmTimerId = -1;
    }
    if (this.warmConnectionsTimerId >= 0) {
      clearTimeout(this.warmConnectionsTimerId);
      this.warmConnectionsTimerId = -1;
    }
    if (this.anrTimerId >= 0) {
      clearTimeout(this.anrTimerId);
      this.anrTimerId = -1;
      // A hidden renderer is intentionally paused; discard any in-flight ANR
      // episode so the next visible report can arm a fresh grace window.
      this.anrPolicy.onResponding();
    }
    this.frameBoostGestureActive = false;
    this.lastTouchDownXvp = -1;
    this.lastTouchDownYvp = -1;
    // 页面不可见后不再需要 120Hz：立即停泵，不等 1.6s 空闲超时（省电）。
    this.frameBooster?.stop();
    if (pickerHop) {
      // Do not suspend Chromium or churn the coordinator for a short picker
      // hop. The safety timer handles a picker that never returns.
      this.filePickerLifecycleSkipped = true;
      return;
    }
    this.setWebActive(false);
    // coordinator：停流量轮询 / 健康探测，按需申请后台保活。
    this.coordinator.onPageHide();
  }

  private setWebTimerActivityState(state: WebTimerActivityState): void {
    this.webTimerActivityState = state;
    AppStorage.setOrCreate(WEB_TIMER_ACTIVITY_STATE_KEY, state);
    this.syncWebTimerBackgroundBusy(this.ui);
  }

  private syncWebTimerBackgroundBusy(snapshot: AppUiSnapshot): void {
    const pickerState: boolean | undefined = AppStorage.get<boolean>(WEB_TIMER_PICKER_ACTIVE_KEY);
    const retentionState: boolean | undefined = AppStorage.get<boolean>(DEFER_INACTIVE_BACKGROUND_KEY);
    const transferBusy: boolean = snapshot.downloadState.visible || snapshot.downloadState.isDownloading;
    const busy: boolean = this.webTimerActivityState !== 'idle' || this.filePickerActiveCount > 0 ||
      pickerState !== false || transferBusy || retentionState !== false;
    AppStorage.setOrCreate(WEB_TIMER_BACKGROUND_BUSY_KEY, busy);
  }

  private installWebTimerActivityMonitor(): void {
    this.setWebTimerActivityState('unknown');
    try {
      this.controller.runJavaScript(WEB_TIMER_ACTIVITY_MONITOR_JS, (error: BusinessError, _result: string): void => {
        if (error) {
          appLogger.warn('Index', 'web activity monitor injection failed');
        }
      });
    } catch (error) {
      appLogger.warn('Index', 'web activity monitor unavailable');
    }
  }

  private releaseWebBridge(): void {
    this.jsBridge.active = false;
    this.jsBridge.onPullRefreshRequest = (): boolean => false;
    this.jsBridge.onWebOverlayChanged = (_open: boolean): void => {};
    this.jsBridge.onWebTimerActivityChanged = (_busy: boolean): void => {};
    if (!this.webAttached) {
      return;
    }
    this.webAttached = false;
    try {
      this.controller.deleteJavaScriptRegister(this.jsProxyConfig.name);
    } catch (error) {
      appLogger.warn('Index', 'web bridge unregister unavailable');
    }
  }

  /**
   * 预连接主站与登录域。
   *
   * 官方约束：同一次冷启动调用不超过 5 次，且两次调用间隔需大于 150ms。
   * 所以第二个域必须延后发出，不能和第一个背靠背（间隔 0ms 会违反约束）。
   * 回到前台是低频事件，这点延迟无感；失败只记日志，预连接本身只是优化。
   */
  private warmConnections(): void {
    if (this.pageDisposed || !this.pageVisible || this.benchMode || !this.ui.proxyGateReady ||
      !WebEgressGate.isOpen()) {
      return;
    }
    const epoch: number = WebEgressGate.generation();
    if (epoch === this.warmConnectionsEpoch) { return; }
    this.warmConnectionsEpoch = epoch;
    this.clearWarmConnectionsTimer();
    try {
      webview.WebviewController.prepareForPageLoad(HOME_ORIGIN, true, 1);
      this.perfMark('warmConnections', HOME_ORIGIN);
    } catch (error) {
      appLogger.warn('Index', 'redacted diagnostic');
    }
    this.warmConnectionsTimerId = setTimeout(() => {
      this.warmConnectionsTimerId = -1;
      if (this.pageDisposed || !this.pageVisible || this.benchMode || !this.ui.proxyGateReady ||
        !WebEgressGate.isOpen() || epoch !== WebEgressGate.generation()) {
        return;
      }
      try {
        webview.WebviewController.prepareForPageLoad(AUTH_ORIGIN, true, 1);
      } catch (error) { /* 预热失败不影响功能 */ }
    }, 200);
  }

  private clearWarmConnectionsTimer(): void {
    if (this.warmConnectionsTimerId >= 0) {
      clearTimeout(this.warmConnectionsTimerId);
      this.warmConnectionsTimerId = -1;
    }
  }

  // onInactive may pause animations, not JS timers. A/B retention never pauses global timers.
  private setWebActive(active: boolean): void {
    if (!this.webAttached) { return; }
    try {
      if (active && this.weMarkedItInactive) {
        this.controller.onActive();
        this.weMarkedItInactive = false;
        if (this.inactiveAt >= 0) { Wave3Telemetry.phase(9, monotonicNowMs() - this.inactiveAt); }
        this.inactiveAt = -1;
      } else if (!active && !this.weMarkedItInactive &&
        AppStorage.get<boolean>(DEFER_INACTIVE_BACKGROUND_KEY) !== true) {
        this.controller.onInactive();
        this.weMarkedItInactive = true;
        this.inactiveAt = monotonicNowMs();
      }
    } catch (error) {
      appLogger.error('Index', 'redacted diagnostic');
    }
  }

  /**
   * 零 IPC 的 120Hz 交互窗口。
   *
   * Down 立即锁 600ms，Up/Cancel 延长至 1600ms（惯性滑动）。Move 由纯函数
   * shouldRearmFrameBoost 合并到 250ms 一次 —— 120Hz 采样下
   * 快速拖动也只产生约 4 次定时器操作/秒，而不是 120 次。
   *
   * Previewer / 没有 displaySync 的引擎：第一次失败即标记 unavailable，之后不再重试。
   */
  private armFrameRateBoost(touchKind: number): void {
    if (this.frameBoostUnavailable || this.pageDisposed) {
      return;
    }
    const nowMs: number = Date.now();
    if (!shouldRearmFrameBoost(touchKind, this.lastFrameBoostArmMs, nowMs)) {
      return;
    }
    this.lastFrameBoostArmMs = nowMs;
    let booster: DisplaySync120HzBooster | null = this.frameBooster;
    if (booster === null) {
      try {
        booster = new DisplaySync120HzBooster();
        this.frameBooster = booster;
      } catch (err) {
        this.frameBoostUnavailable = true;
        return;
      }
    }
    const budgetMs: number = isFrameBoostReleaseTouch(touchKind)
      ? FRAME_BOOST_FLING_MS
      : this.frameBoostIdleMs;
    booster.boostFor(budgetMs);
    if (!booster.isRunning()) {
      // 引擎拒绝 displaySync（Previewer 等）：不要在每次 Move 上重试。
      this.frameBoostUnavailable = true;
    }
  }

  /**
   * <Web> 触摸采样：Down 立即启动 120Hz 窗口，Move 按现有节流策略续期，
   * Up/Cancel 留出惯性尾窗。坐标仍供侧栏手势裁判使用。
   */
  private onWebTouch(event: TouchEvent): void {
    if (this.pageDisposed || this.pageVisible === false || this.webIsVisible === false) {
      return;
    }
    const kind: number = event.type;
    if (kind === TOUCH_KIND_DOWN) {
      this.lastUserGestureAtMs = Date.now();
      this.frameBoostGestureActive = true;
      this.lastTouchDownXvp = -1;
      this.lastTouchDownYvp = -1;
      if (event.touches.length > 0) {
        const t: TouchObject = event.touches[0];
        // TouchObject.x/y 已经是相对组件左上角的 vp 坐标（SDK common.d.ts）。
        this.lastTouchDownXvp = t.x;
        this.lastTouchDownYvp = t.y;
      }
      this.armFrameRateBoost(kind);
      return;
    }
    if (kind === TOUCH_KIND_MOVE) {
      if (!this.frameBoostGestureActive) {
        return;
      }
      this.armFrameRateBoost(kind);
      return;
    }
    if (isFrameBoostReleaseTouch(kind) && this.frameBoostGestureActive) {
      this.frameBoostGestureActive = false;
      this.armFrameRateBoost(kind);
    }
  }

  /**
   * 本次手势是否从左侧栏区域起手。
   *
   * 旧实现无条件拒绝 PAN/DRAG/LONG_PRESS，连正文的长按选词、链接预览也一起
   * 被改掉了；真正需要 ArkUI 手势让路的只有 dnd-kit 侧栏。
   */
  private isSidebarGesture(): boolean {
    return this.lastTouchDownXvp >= 0 && this.lastTouchDownXvp <= this.sidebarMaxVp;
  }

  aboutToDisappear(): void {
    this.handoffToast.dispose();
    this.setWebTimerActivityState('unknown');
    AppStorage.setOrCreate(WEB_TIMER_PICKER_ACTIVE_KEY, true);
    this.pageDisposed = true;
    this.clearRenderReloadTimer();
    this.retireRenderRecoveryCover();
    continuitySnapshot.invalidate();
    this.recoveryPixels = undefined;
    this.syncStatusBarContrast();
    this.cancelDocumentRetry();
    this.handoffNav.clear();
    this.failedTarget = '';
    this.pendingScriptNavigation = null;
    if (this.scriptNavigationTimerId >= 0) {
      clearTimeout(this.scriptNavigationTimerId);
      this.scriptNavigationTimerId = -1;
    }
    this.cancelWebOverlayBackRequest();
    this.webOverlayOpen = false;
    this.releaseWebBridge();
    // 冷启动加速：销毁后绝不能再打开预连接 socket；迟到的 Blankless commit
    // 也必须在 generation 上失效（不需要清全局缓存——销毁不是隐私边界）。
    this.clearPostGatePrewarmTimer();
    this.clearWarmConnectionsTimer();
    this.invalidateBlankless('unmount', false);
    // ANR 宽限定时器必须随页面销毁取消：否则定时器到期会对已销毁页面调用 terminate。
    if (this.anrTimerId >= 0) {
      clearTimeout(this.anrTimerId);
      this.anrTimerId = -1;
    }
    if (this.filePickerSafetyTimerId >= 0) {
      clearTimeout(this.filePickerSafetyTimerId);
      this.filePickerSafetyTimerId = -1;
    }
    this.filePickerActiveCount = 0;
    this.filePickerLifecycleSkipped = false;
    this.filePickerNetworkKey = '';
    // 120Hz 泵永久拆除：dispose 之后即使有迟到的异步续体也无法再启动。
    this.frameBooster?.dispose();
    this.frameBooster = null;
    // 内存压力桥解除对本页控制器的引用，避免 Ability 回调持有已销毁页面。
    WebMemoryTrimSink.detach(this.controller);
    // Stage 3: only detach THIS page's UI listener. The coordinator is
    // process-shared and still owns the live proxy/web session; a page
    // rebuild must not tear it down. EntryAbility.onDestroy() disposes it.
    if (this.coordinatorUnsub !== null) {
      this.coordinatorUnsub();
      this.coordinatorUnsub = null;
    }
    if (this.downloadDialogOpen) {
      this.downloadDialogOpen = false;
      this.downloadWebLoading?.close();
      this.downloadWebLoading = null;
    }
    webview.WebCookieManager.saveCookieAsync((error) => {
      if (error) {
        appLogger.error('Index', 'redacted diagnostic');
      }
    })
  }

  build() {
    // 外层用 Stack：底层是原有的 Web 容器，上层叠一个贴右边缘的账号/代理浮窗。
    // 为什么用 Stack 而不是在 Column 里加子节点：
    //   浮窗要"浮"在网页之上、贴右边缘、且不参与 Web 的布局计算。
    //   若放进 Column，会挤占 Web 的 layoutWeight 空间、改变网页视口宽度，
    //   进而触发网页重排（ChatGPT 是响应式的，宽度变化会重算布局）。
    Stack({ alignContent: Alignment.TopEnd }) {
      Column() {
      // 指纹自检页的原生返回条：只在该本地页面显示，普通浏览保持全屏沉浸。
      if (this.selfTestBarVisible()) {
        this.selfTestTopBar()
      }
      // src 置空：首次导航延后到 onControllerAttached 里设完 UA 再用 loadUrl 发起，
      // 避免"先按默认 UA 加载一遍、再设 UA 刷新一遍"的整页二次加载。
      // renderMode: SYNC_RENDER —— Web Surface 与 ArkUI 输入帧同步提交，
      // 减少触控和滚动路径上的异步 Surface commit 延迟。OAuth 半模态的
      // 次级 WebView 保留 OAuthSheet.ets 自己的独立渲染配置。
      Web({ src: '', controller: this.controller, renderMode: RenderMode.SYNC_RENDER })
            .id('chatgpt-primary-web')
            .layoutWeight(1)
            // 【手势拦截：修复"侧边栏/列表滑动不滚动、像在用鼠标拖拽"】
            //
            // 真机实测链条（Pura 80 Ultra / API 26）：
            //   · 在侧边栏列表里上下滑 -> 网页侧一个 scroll 事件都不产生（注入探针实测）
            //   · hilog 里出现 LongPressRecognizer 命中、"LongPress move over max threshold"，
            //     随后 "AceDrag Trigger pan onReject / Drag event canceled"
            //   · 触摸事件本身是正常的（OnTouchPress/OnTouchMove 齐全，pointerType=touch）
            // 结论：网页没坏，是 ArkUI 在 Web 组件上**内置的拖拽(PAN)/长按手势识别器**
            //       抢先接受了这串触摸，事件被判给手势系统，Web 内部的滚动就不再发生，
            //       表现就是"用手指拖着一个东西移动"，而不是手机原生的滚动。
            //
            // 修法：用 onGestureRecognizerJudgeBegin 做手势裁判 ——
            //   只对"从左侧栏区域起手"的 PAN（拖拽）/ DRAG / LONG_PRESS 返回 REJECT，
            //   让触摸完整回流给 Web 内核，由内核按移动端规则处理滚动与长按。
            //   【Stage 2 / P1-6】旧实现无条件拒绝这三类手势，把正文消息区的
            //   长按选词、链接预览也一起改掉了；真正需要 ArkUI 让路的只有 dnd-kit 侧栏。
            //   起手点复用 onTouch 记录的 Down 坐标（vp），不产生额外 IPC。
            //   点击(TAP)、滑动翻页(SWIPE)、缩放(PINCH) 等手势始终 CONTINUE。
            //
            // 【为什么不继续用 monopolizeEvents】之前试过它，真机上实测
            //   "monopolize on by node id:secure_field" —— 作用到了输入框的安全字段上，
            //   侧边栏滚动依旧不生效，说明它解决的不是这条链路。
            .onGestureRecognizerJudgeBegin((event: BaseGestureEvent, current: GestureRecognizer) => {
              try {
                // 先做零 IPC 的起手区域判断：非左侧栏起手直接放行，
                // 不必为每次普通点击/顶栏点击调用 current.getType()。
                if (!this.isSidebarGesture()) {
                  return GestureJudgeResult.CONTINUE;
                }
                const t: number = current.getType();
                if (t === GestureControl.GestureType.PAN_GESTURE ||
                    t === GestureControl.GestureType.DRAG ||
                    t === GestureControl.GestureType.LONG_PRESS_GESTURE) {
                  return GestureJudgeResult.REJECT;
                }
              } catch (err) {
                // 取类型失败时不做拦截，保持系统默认行为
              }
              return GestureJudgeResult.CONTINUE;
            })
            // --- 120Hz 交互窗口（Stage 2 / P1-7，零 IPC、触摸驱动）---
            // 刻意不接 .onScroll：OnScrollEvent 每滚动帧跨 ArkWeb→ArkTS 桥，
            // 正是 ArkWeb-Muse 已经移除的那类 IPC。窗口完全由 onTouch 采样推导：
            // Down 锁 600ms；Move 每 250ms 合并续期；Up/Cancel 锁 1600ms（惯性滑动）。
            .onTouch((event: TouchEvent): void => {
              this.onWebTouch(event);
            })
            // 【顶部避让状态栏】
            // 系统状态栏是**显示**的（EntryAbility 里 setSpecificSystemBarEnabled('status', true)），
            // 必须给它让出高度，否则网页顶栏会被时间/电量压住 —— 这正是最初报告的"顶部重叠"问题。
            // 父容器（下面的 Column）默认避开顶部安全区，Web 作为子节点继承该内缩，
            // 所以布局上 Web 已经从 y=状态栏高度 开始（真机实测 bounds=[0,133][1276,2848]）。
            //
            // 【为什么不再写任何 expandSafeArea / ignoreLayoutSafeArea】
            // expandSafeArea 只改变"绘制区域"，不改变布局。在 Web（独立合成层）上使用它，
            // 会让内核把图层向上/向下扩张后重绘，合成时出现内容回填 ——
            // 真机像素分析证实：布局起点 y=133 正确，但 y=80~100 仍有横跨全屏的网页内容，
            // 与状态栏图标（y=64~112）重叠。去掉这两个修饰器后，Web 就老老实实只画在自己的布局框内。
            // 代价：网页底色不再延伸到最底部导航条后面。相比"顶部内容被状态栏压住"，这个取舍是值得的。
            // ==================== 处理url scheme跳转外部应用 ====================
            .onLoadIntercept((event) => {
              if (!event) {
                return false;
              }
              const requestUrl: string = event.data.getRequestUrl();
              const mainFrame: boolean = event.data.isMainFrame();
              if (shouldBlockUrlForProxyGate(requestUrl,
                this.ui.proxyGateReady && WebEgressGate.isOpen())) {
                return true;
              }
              // Top-level navigation is fail-closed. Keep HTTPS auth/ChatGPT,
              // resource/about/blob pages and known external hand-offs; block
              // javascript:, file:, data: and every unknown scheme. Subresources
              // are not intercepted so legitimate downloads keep working.
              if (mainFrame && shouldBlockUnsafeTopLevelNavigation(requestUrl)) {
                appLogger.warn('Index', 'redacted diagnostic');
                return true;
              }
              // 首字母预判：绝大多数导航(https 开头的 h、r 等)在这里直接短路，不再跑 6 次 indexOf。
              // 注意 'h' 仍要放行，因为 QQ 登录链接是 https 前缀，需要往下走一次比较。
              if (!mayBeExternalScheme(requestUrl)) {
                // 放行的导航：主框架 http(s) 记入切换归属（当前 epoch）。
                return this.allowHandoffNavigation(requestUrl, mainFrame, event.data);
              }
              // 只取一次子串做前缀比较，避免对整条 URL 反复做 indexOf(0)
              const head: string = (requestUrl.length > 32 ? requestUrl.substring(0, 32) : requestUrl).toLowerCase();
              // tel:// 必须先判，否则会被 tel: 分支吞掉（原实现用两次 indexOf 做排除，语义等价的表驱动写法）
              let scheme: string = '';
              if (head.indexOf(SCHEME_MAILTO) === 0) {
                scheme = SCHEME_MAILTO;
              } else if (head.indexOf('tel://') === 0) {
                scheme = 'tel://';
              } else if (head.indexOf(SCHEME_TEL) === 0) {
                scheme = SCHEME_TEL;
              } else if (head.indexOf(SCHEME_SMS) === 0) {
                scheme = SCHEME_SMS;
              } else if (head.indexOf(SCHEME_WEIXIN) === 0) {
                scheme = SCHEME_WEIXIN;
              } else if (head.indexOf(SCHEME_QQ_LOGIN) === 0) {
                scheme = SCHEME_QQ_LOGIN;
              }
              if (scheme.length === 0) {
                // 命中首字母但不在 scheme 表里：放行，不做任何分配（主框架 http(s) 记入切换归属）。
                return this.allowHandoffNavigation(requestUrl, mainFrame, event.data);
              }
              if (mainFrame && event.data.isRequestGesture() &&
                Date.now() - this.lastUserGestureAtMs <= this.userGestureWindowMs) {
                this.dispatchExternalScheme(scheme, requestUrl);
              }
              return true;
            })
            // ==================== 处理url scheme跳转外部应用 处理结束 ====================
            .onContextMenuShow((event) => {
              try {
                if (!event) {
                  return false;
                }
                // 先在普通字段里算好全部内容，最后一次 showMenu=true 触发唯一一次 UI 刷新。
                // 原实现逐项写 6 个 @State，长按一次要触发 6 轮状态通知与重建。
                const st: WebContextMenuState = this.menuState;
                st.linkUrl = event.param.getLinkUrl();
                const srcUrl: string = event.param.getSourceUrl();
                if (srcUrl) {
                  st.imageUrl = srcUrl;
                }
                const classification = classifyWebContextMenu(event.param.isEditable(),
                  event.param.getMediaType(), event.param.getSelectionText(),
                  event.param.getUnfilteredLinkUrl());
                if (classification === null) {
                  // 空白处长按：交给系统默认菜单，不弹自定义菜单（也就不触发任何状态更新）
                  return false;
                }
                st.currentType = classification.type;
                st.menuHeight = classification.height;
                this.result = event.result;
                const winWidth: number = AppStorage.get<number>('win.widthPx') ?? 0;
                const winHeight: number = AppStorage.get<number>('win.heightPx') ?? 0;
                // 位置直接算给 @State（popup 的 offset 绑定它们），最后一次性打开 showMenu，
                // 避免 offset 先用旧值闪一帧。
                this.menuOffsetX = this.uiContext.px2vp(event.param.x() - winWidth / 2) + 50;
                this.menuOffsetY = this.uiContext.px2vp(event.param.y() - (winHeight - titleBlankHeight) / 2) + st.menuHeight / 2;
                this.showMenu = true;
                return true;
              } catch (error) {
                appLogger.error('Index', 'redacted diagnostic');
                return false;
              }
            })
            // 【注意】上下文菜单的 bindPopup 已从 Web 上移到外层 Column（见 build 末尾）。
            // 原因：bindPopup 是 Web 的修饰器时，showMenu 每次变化都会让整个 build() 重跑，
            // 而 build() 里挂了 19 个 Web 事件回调，全部要重新创建闭包并重新下发原生侧 ——
            // 长按一次（开+关）就是两轮这样的重建，是"长按菜单有点卡"的直接原因。
            // 移到外层容器后，菜单开合只重建 popup 挂载点，Web 子树保持不动。
            .onControllerAttached(() => {
              this.perfMark('controllerAttached');
              this.markStartupPhase(StartupPhase.WEB_MOUNT);
              this.markStartupPhase(StartupPhase.ATTACH);
              this.webAttached = true;
              // 第三方 Cookie 放开（auth.openai.com 登录态依赖）——必须在 loadUrl 之前
              try {
                webview.WebCookieManager.putAcceptThirdPartyCookieEnabled(true);
              } catch (error) {
                appLogger.error('Index', 'redacted diagnostic');
              }
              // BFCache 容量：enableBackForwardCache 已在 MyAbilityStage 里打开了 BFCache，
              // 但**只开开关不改配置时容量默认是 1**（SDK：Default is 1, max is 50），
              // 也就是说前进/后退栈里只有最近一页能被整个实例缓存住，再往前的页面就得重新走
              // 完整加载（网络 + 解析 + JS 执行）——表现出来就是"点返回要等好几秒、还丢滚动位置"。
              // 这里把容量调到 3：覆盖"主页 → 会话 A → 会话 B 再返回"这种最常见的两跳场景，
              // 又不至于把整棵页面树留太多份（每份都是真实内存占用）。
              this.applyBackForwardCacheOptions();
              // 内存压力桥：把本页控制器交给 EntryAbility.onMemoryLevel 的静态 sink。
              // 压力过后（30s）用同一份正常配置恢复 BFCache，避免长期停在 1 页容量。
              WebMemoryTrimSink.attach(this.controller, (): void => {
                if (!this.pageDisposed) {
                  this.applyBackForwardCacheOptions();
                }
              });
              // Stage 3: hand the live controller to the shared coordinator
              // (profile capture/switch, notification routing, downloads).
              // AppCoordinator is the sole download delegate owner; its snapshot
              // drives the confirmation/progress dialog mounted by this page.
              try {
                this.coordinator.attachController(this.controller);
              } catch (err) {
                appLogger.error('Index', 'redacted diagnostic');
              }

              // UA → loadUrl：一次到位。原先 setCustomUserAgent 后延迟 300ms refresh()
              // 会让 chatgpt.com 整页加载两遍（基线 hilog 已证实），是冷启动最大的浪费。
              // Remote navigation joins attachment with the confirmed native
              // route; the local benchmark can start immediately.
              this.tryStartInitialNavigation();
              // The coordinator delegate is already attached before navigation starts.
            })
            .onPageBegin((event) => {
              this.cancelWebOverlayBackRequest();
              this.setWebTimerActivityState('unknown');
              this.webOverlayOpen = false;
              // about:blank（账号切换时由 coordinator 下发）不是会话文档：直接忽略。
              if (event.url === 'about:blank') {
                this.jsBridge.onNavigation(event.url);
                return;
              }
              // 纯埋点放在门禁判断之前，保留切换期间的导航时间线。
              this.perfMark('pageBegin');
              this.markStartupPhase(StartupPhase.PAGE_BEGIN);
              // 门禁未确认打开时的页面开始不算数：切换期间只有原生入口在把关，
              // 归属与加载状态都不更新（benchMode 只跑本地页，与门禁无关）。
              if (!this.benchMode && (!this.ui.proxyGateReady || !WebEgressGate.isOpen())) {
                return;
              }
              const httpDocument: boolean = isHttpOrHttpsUrl(event.url);
              if (this.pageDisposed || (httpDocument && this.handoffNav.hasFailed())) { return; }
              // A redirect without an intercept has no known HTTP method.
              if (!this.benchMode && httpDocument && !this.handoffNav.matches(event.url)) {
                if (this.dispatchFailed) { return; }
                if (this.handoffNav.wasPrevious(event.url) && this.handoffNav.matches(this.currentUrlSafe())) { return; }
                this.noteHandoffNavigation(event.url);
              }
              if (!this.benchMode && httpDocument && !this.handoffNav.begin(event.url, WebEgressGate.generation())) { return; }
              if (this.recoveryCoverVisible) { this.recoveryLoadStarted = true; }
              this.jsBridge.onNavigation(event.url);
              if (httpDocument) { this.currentUrl = event.url; }
              this.refreshWebLoadState(true, false);
            })
            .onRefreshAccessedHistory((event) => {
              if (this.pageDisposed || event.isMainFrame !== true) { return; }
              const route: string = canonicalHandoffUrl(event.url);
              if (route !== this.continuityRoute) {
                this.advanceContinuityRoute(event.url);
              }
            })
            .onPageEnd((event) => {
              // about:blank 加载完成不算"有可见文档"，也不做任何首屏记账。
              if (event.url === 'about:blank') {
                return;
              }
              const httpDocument: boolean = isHttpOrHttpsUrl(event.url);
              if (this.pageDisposed || (!this.benchMode && (!this.ui.proxyGateReady || !WebEgressGate.isOpen() ||
                (httpDocument && !this.handoffNav.present(event.url, WebEgressGate.generation()))))) { return; }
              this.perfMark('pageEnd');
              if (isChatGptOrigin(event.url)) {
                this.installWebTimerActivityMonitor();
              }
              if (this.recoveryLoadStarted) {
                this.dispatchFailed = false;
                this.recoveryPageEnded = true;
              }
              this.noteRenderPageEnd();
              this.markStartupPhase(StartupPhase.PAGE_END);
              // onPageEnd is the preferred idle warm-up trigger.
              if (!this.firstPaintSeen) {
                this.firstPaintSeen = true;
              }
              if (isChatGptOrigin(event.url)) {
                this.paintedDocumentProfileId = this.ui.activeProfile.id;
                this.paintedDocumentUrl = event.url;
              }
              this.schedulePostPaintPrewarm(true);
              this.refreshWebLoadState(false, false);
              // onPageEnd 只触发受门禁和前台状态保护的轻量 post-paint 预连接。
            })
            .onTitleReceive((event) => {
              try {
                this.coordinator.handleTitleChange(event.title);
              } catch (err) {
                // 标题只用于未读通知，失败不影响页面
              }
            })
            .onFirstContentfulPaint((event) => {
              // 首屏绘制即"有可见文档"（早于 onPageEnd）：切换时可以被保留。
              const currentUrl: string = this.currentUrlSafe();
              const httpDocument: boolean = isHttpOrHttpsUrl(currentUrl);
              if (this.pageDisposed || (!this.benchMode && (!this.ui.proxyGateReady || !WebEgressGate.isOpen() ||
                (httpDocument && !this.handoffNav.present(currentUrl, WebEgressGate.generation()))))) { return; }
              appLogger.info('Index', 'redacted diagnostic');
              this.perfMark('FCP', 'fcp=' + event.firstContentfulPaintMs + 'ms navTick=' + event.navigationStartTick);
              this.markStartupPhase(StartupPhase.FCP);
              // FCP starts only the bounded fallback; onPageEnd replaces it with idle work.
              if (!this.firstPaintSeen) {
                this.firstPaintSeen = true;
              }
              if (isChatGptOrigin(currentUrl)) {
                this.paintedDocumentProfileId = this.ui.activeProfile.id;
                this.paintedDocumentUrl = currentUrl;
              }
              this.markStartupPhase(StartupPhase.OVERLAY_RETIRED);
              this.markStartupPhase(StartupPhase.INTERACTIVE);
              this.schedulePostPaintPrewarm();
            })
            .onFirstMeaningfulPaint((event) => {
              if (this.pageDisposed || !this.pageVisible || !this.webIsVisible ||
                (this.recoveryCoverVisible && !this.recoveryLoadStarted) ||
                this.dispatchFailed || this.handoffNav.hasFailed()) { return; }
              Wave3Telemetry.meaningfulPaint();
              this.recoveryMeaningfulPaint = true;
              this.firstPaintSeen = true;
              this.finishRenderRecoveryCover();
              this.noteGatePresentation();
              void this.captureContinuityFrame();
            })
            .onPermissionRequest((event) => {
              if (event) {
                appLogger.info('Index', 'redacted diagnostic');
                // Every request is origin-checked and resource-filtered by the
                // process-shared coordinator; never use a global grant flag.
                this.coordinator.handlePermissionRequest(event);
              }
            })
            .backgroundColor(this.webIsDark ? '#000000' : '#FFFFFF')
            .darkMode(WebDarkMode.Auto)
            // ==================== 渲染/滚动平滑（按本工程 SDK 核对） ====================
            // 工程 targetSdkVersion / compatibleSdkVersion 均为 26.0.0
            // （build-profile.json5），以下属性全部可用（旧注释“兼容 API 23”已过时删除）。
            //   · optimizeParserBudget(@since 15)：按已解析 token 数分段解析，
            //     FCP 前更早进入渲染，长文档首屏更早出现；
            //   · enableFollowSystemFontWeight(@since 18)：字重跟随系统，
            //     避免网页自行合成粗体带来的额外绘制。
            // Keep the engine's default VSync scheduling. API 26 crashes in
            // VizCompositorTh resolve to OnSetBypassVsyncCondition during
            // frame-sink replacement, so do not send bypassVsyncCondition.
            .optimizeParserBudget(true)
            .enableFollowSystemFontWeight(true)
            // Keep the layout viewport stable; only the visual viewport follows the IME.
            .keyboardAvoidMode(WebKeyboardAvoidMode.RESIZE_VISUAL)
            // ---- API 26：输入法皮肤跟随深浅色，切换主题不再闪出反色键盘 ----
            .keyboardAppearance(this.webIsDark
              ? WebKeyboardAppearanceMode.DARK_IMMERSIVE
              : WebKeyboardAppearanceMode.LIGHT_IMMERSIVE)
            // ---- API 26：媒体（HLS）走 ArkWeb 网络栈，代理覆盖同样生效 ----
            .enableMediaNetworkProxy(true)
            // Tap-latency audit: do not override zoomAccess here. The SDK default is
            // true, which preserves pinch-zoom for images and other accessible content;
            // TOUCH_RESPONSE_CSS removes the double-tap wait on controls without
            // disabling the Web-level zoom recognizer for the whole page.
            // ---- API 26：ArkUI 内置拖拽不再和网页自身 pan/滚动竞争 ----
            // 侧栏 dnd-kit 的手势让路仍由上面的 judge 兜底（仅左侧栏起手时 REJECT）。
            .enableDrag(false)
            .defaultFocus(ENABLE_IDLE_FOCUS_PREWARM)
            .gestureFocusMode(GestureFocusMode.GESTURE_TAP_AND_LONG_PRESS)
            // ---- API 26：显式声明嵌套滚动方向锁（文档默认值，仅表达意图）----
            // 不要改成 ALL：横向代码块滚动在 ALL 下可能被锁死。
            .enableScrollDirectionalLock(true, ScrollDirectionalLockType.NESTED_SCROLL)
            // 2in1 门控属性：手机/平板生效，2in1 上不应用（避免静态检查告警）
            .attributeModifier(FULLSCREEN_VIDEO_OVERLAY)
            // 只在 benchMode 下注册 onConsole（正常启动 console 消息不过桥）
            .attributeModifier(this.benchConsoleModifier)
            // 复用 HTTP 磁盘/内存缓存（JS bundle、头像、图片），避免每次导航重新下载
            .cacheMode(CacheMode.Default)
            // 双指缩放交给合成器动画，不触发页面重排
            .pinchSmooth(true)
            .domStorageAccess(true)
            .onlineImageAccess(true)
            .imageAccess(true)
            .fileAccess(false)
            .javaScriptAccess(true)
            // 已移除 databaseAccess(true)：它是 Web SQL Database 的开关，
            // 而 SDK 文档明确写"ArkWeb 内核升级到 M132 后该 API 对 Web SQL 的控制已失效（内核已移除 Web SQL）"。
            // 也就是说这一行在新内核上是个空操作，留着只会让人误以为它在生效。
            // 注意：真正被 chatgpt.com 依赖的存储是 localStorage / IndexedDB —— 前者由上面的
            // domStorageAccess(true) 负责（默认关闭，必须显式打开），后者默认可用，都不受这行影响。
            .copyOptions(CopyOptions.LocalDevice)
            .mixedMode(MixedMode.None)
            .horizontalScrollBarAccess(false)
            .verticalScrollBarAccess(false)
            // 过滚回弹：显式钉死为 NEVER（关闭）。
            // 注意：SDK 文档写明该属性**默认值就是 NEVER**，所以这一行本身不产生新的性能收益，
            // 它的价值是把"边界回弹动画 + 边缘光效会额外出帧"这个坑钉住，避免以后有人为了手感
            // 改成 ALWAYS 却不知道代价（滑到头会多一层回弹动画，观感上像卡一下）。
            .overScrollMode(OverScrollMode.NEVER)
            // JS 桥：网页通过 window.ohosBridge 调用原生。
            // 传的是成员字段（创建一次），不是内联字面量 —— 见 jsProxyConfig 的注释。
            .javaScriptProxy(this.jsProxyConfig)
            // documentStart：主题上报
            // 用 runJavaScriptOnDocumentStart（API 15+）而不是 javaScriptOnDocumentStart：
            // 后者按字典序执行脚本，前者严格按数组顺序，注入顺序才是确定可控的。
            // Stage 3: the coordinator's per-profile fingerprint + localStorage
            // restore scripts run FIRST (index 0..n), then the host patches.
            // benchMode 下只跑生产脚本的 resource:// 版本（本地基准页）。
            .runJavaScriptOnDocumentStart(this.consumeStartScripts(this.webScriptsRevision))
            // documentEnd：视口补丁 + 隐藏横幅 + 长会话渲染减负
            .runJavaScriptOnDocumentEnd(this.composedEndScripts())
            // 多窗口：OAuth 登录弹窗承载 window.open
            .multiWindowAccess(true)
            .allowWindowOpenMethod(true)
            .onWindowNew((event) => {
              if (!event) {
                return;
              }
              const targetUrl: string = event.targetUrl;
              const blankPopupTarget: boolean = isBlankPopupTarget(targetUrl);
              const denyPopup = (): void => {
                try { event.handler.setWebController(null); } catch (err) { appLogger.warn('Index', 'popup release failed'); }
              };
              if (this.pageDisposed || this.oauthVisible || !this.ui.initialized ||
                isProfileSwitchActive(this.ui.switchProgress.stage) || !this.ui.proxyGateReady ||
                !WebEgressGate.isOpen() || WebEgressGate.isWaitingForRoute() ||
                (!blankPopupTarget && strictHttpsHost(targetUrl).length === 0) ||
                shouldBlockUnsafeTopLevelNavigation(targetUrl)) {
                denyPopup();
                return;
              }
              const sequence: number = this.popupSequence + 1;
              this.popupSequence = sequence;
              const controller: webview.WebviewController = new webview.WebviewController();
              try {
                event.handler.setWebController(controller);
              } catch (err) {
                denyPopup();
                return;
              }
              if (sequence !== this.popupSequence || this.pageDisposed || !this.ui.proxyGateReady ||
                !WebEgressGate.isOpen() || WebEgressGate.isWaitingForRoute()) {
                denyPopup();
                return;
              }
              this.previewController = controller;
              this.oauthUrl = targetUrl;
              this.oauthVisible = true;
            })
            // 文件/图片/拍照选择器
            .onShowFileSelector((event) => {
              if (!event) {
                return false;
              }
              let pickerStarted: boolean = false;
              try {
                const acceptTypes: Array<string> = event.fileSelector.getAcceptType();
                let hasImage: boolean = false;
                let hasVideo: boolean = false;
                let hasOther: boolean = false;
                for (let i = 0; i < acceptTypes.length; i++) {
                  const t: string = acceptTypes[i].toLowerCase();
                  if (t.indexOf('image/') === 0 || t === 'image/*') {
                    hasImage = true;
                  } else if (t.indexOf('video/') === 0) {
                    hasVideo = true;
                  } else if (t.length > 1 && t.charAt(0) === '.') {
                    const ext: string = t.substring(1);
                    // Set.has 是 O(1)：原先 Array.indexOf 在 accept 有两三百项时会退化成 O(n²)
                    if (IMAGE_EXTS.has(ext)) {
                      hasImage = true;
                    } else if (VIDEO_EXTS.has(ext)) {
                      hasVideo = true;
                    } else {
                      hasOther = true;
                    }
                  } else {
                    hasOther = true;
                  }
                }
                const isCapture: boolean = event.fileSelector.isCapture();
                appLogger.info('Index', 'redacted diagnostic');
                if (isCapture) {
                  // 网页带 capture 属性：直接拉起系统相机拍照（无需相机权限，安全控件机制）
                  const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
                  const profile: cameraPicker.PickerProfile = new cameraPicker.PickerProfile();
                  this.beginFilePicker();
                  pickerStarted = true;
                  cameraPicker.pick(context, [cameraPicker.PickerMediaType.PHOTO], profile).then((result: cameraPicker.PickerResult) => {
                    try {
                      if (result.resultCode === 0 && result.resultUri && result.resultUri.length > 0) {
                        event.result.handleFileList([result.resultUri]);
                      } else {
                        // Cancel/empty URI must release the web input's
                        // pending file-selection state.
                        this.notifyFileSelectorAbort(event);
                      }
                    } catch (err) {
                      appLogger.error('Index', 'redacted diagnostic');
                      this.notifyFileSelectorAbort(event);
                    } finally {
                      this.endFilePicker();
                    }
                  }).catch((err: BusinessError) => {
                    appLogger.error('Index', 'redacted diagnostic');
                    // 拍照异常必须回填空列表：否则网页的 <input type=file> 会一直处于"等待选择"状态，
                    // 后续点击再无反应（观感就是"点上传没反应/卡死"）
                    this.notifyFileSelectorAbort(event);
                    this.endFilePicker();
                  });
                } else if (shouldUsePhotoViewPicker(hasImage, hasVideo, hasOther)) {
                  // 图片/视频选择：PhotoViewPicker（系统相册，含图片+视频混合列表）
                  const photoPicker = new photoAccessHelper.PhotoViewPicker();
                  const photoOptions = new photoAccessHelper.PhotoSelectOptions();
                  photoOptions.MIMEType = hasVideo
                    ? photoAccessHelper.PhotoViewMIMETypes.IMAGE_VIDEO_TYPE
                    : photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
                  photoOptions.maxSelectNumber = 9;
                  this.beginFilePicker();
                  pickerStarted = true;
                  photoPicker.select(photoOptions).then((result: photoAccessHelper.PhotoSelectResult) => {
                    try {
                      if (result.photoUris.length > 0) {
                        event.result.handleFileList(result.photoUris);
                      } else {
                        this.notifyFileSelectorAbort(event);
                      }
                    } catch (e) {
                      appLogger.error('Index', 'redacted diagnostic');
                      this.notifyFileSelectorAbort(event);
                    } finally {
                      this.endFilePicker();
                    }
                  }).catch((err: BusinessError) => {
                    appLogger.error('Index', 'redacted diagnostic');
                    this.notifyFileSelectorAbort(event);
                    this.endFilePicker();
                  });
                } else {
                  // 文档选择：DocumentViewPicker
                  const docPicker = new picker.DocumentViewPicker();
                  const docOptions = new picker.DocumentSelectOptions();
                  docOptions.maxSelectNumber = 9;
                  this.beginFilePicker();
                  pickerStarted = true;
                  docPicker.select(docOptions).then((uris: Array<string>) => {
                    try {
                      if (uris.length > 0) {
                        event.result.handleFileList(uris);
                      } else {
                        this.notifyFileSelectorAbort(event);
                      }
                    } catch (e) {
                      appLogger.error('Index', 'redacted diagnostic');
                      this.notifyFileSelectorAbort(event);
                    } finally {
                      this.endFilePicker();
                    }
                  }).catch((err: BusinessError) => {
                    appLogger.error('Index', 'redacted diagnostic');
                    this.notifyFileSelectorAbort(event);
                    this.endFilePicker();
                  });
                }
              } catch (error) {
                appLogger.error('Index', 'redacted diagnostic');
                if (pickerStarted) {
                  this.endFilePicker();
                }
                this.notifyFileSelectorAbort(event);
                return false;
              }
              return true;  // 同步返回 true，异步回填选择结果
            })
            .onVisibleAreaChange([0, 1.0], (isExpanding: boolean, currentRatio: number) => {
              const isVisible: boolean = currentRatio > 0;
              if (this.webIsVisible === isVisible) {
                return;
              }
              this.webIsVisible = isVisible;
              // 滚出可视区域/页面被遮挡后不需要 120Hz：立即停泵。
              if (!isVisible) {
                this.frameBoostGestureActive = false;
                this.lastTouchDownXvp = -1;
                this.lastTouchDownYvp = -1;
                this.frameBooster?.stop();
              }
              // 可见性变化回调里不能保证 controller 已绑定：未绑定就 loadUrl 会抛 17100001
              if (isVisible && this.needReloadWhenVisible && this.webAttached &&
                this.filePickerActiveCount === 0) {
                // 与 onRenderExited 走同一入口：重载前复核代理（网络栈可能已随渲染进程重建）
                this.reloadDeferredRenderExit();
              }
            })
            .onRenderExited((event) => {
              if (!event) {
                return;
              }
              try {
                this.perfMark('renderExited', 'reason=' + event.renderExitReason.toString());
                this.clearRenderReloadTimer();
                this.showRenderRecoveryCover(false);
                if (!this.recordRenderExitForRecovery(event.renderExitReason)) {
                  appLogger.error('Index', 'redacted diagnostic');
                  this.retireRenderRecoveryCover(true);
                  return;
                }
                if (this.filePickerActiveCount > 0) {
                  this.needReloadWhenVisible = true;
                  return;
                }
                if (event.renderExitReason === RenderExitReason.ProcessCrashed) {
                  appLogger.warn('Index', 'redacted diagnostic');
                } else {
                  appLogger.warn('Index', 'redacted diagnostic');
                }
                // 页面不可见时 loadUrl 会被内核丢弃：先记账，回到可见再补，避免"回来一片空白"
                if (!this.webIsVisible) {
                  this.needReloadWhenVisible = true;
                  return;
                }
                // 重载前复核代理：渲染进程退出常伴随网络栈重建，
                // 应用级代理设置可能已丢失（代理仍在 RUNNING 时尤其要确认）。
                this.reloadAfterRenderExitChecked();
              } catch (err) {
                appLogger.error('Index', 'redacted diagnostic');
              }
            })
            // ==================== 渲染进程 ANR（Stage 2 / B.9.4）====================
            // 引擎判定渲染进程无响应 -> 给 15s 宽限期（短暂卡顿可能自行恢复）->
            // 仍然无响应才终止一次渲染进程；重载仍由上面 onRenderExited 的退避逻辑负责。
            // 策略层还有 30s 冷却 + 5 分钟窗口内最多 3 次的防抖，
            // 页面持续卡死时不会陷入 terminate/reload 风暴。
            .onRenderProcessNotResponding((data: RenderProcessNotRespondingData) => {
              try {
                if (this.filePickerActiveCount > 0 || this.pageDisposed || !this.pageVisible) {
                  this.anrPolicy.onResponding();
                  return;
                }
                if (!this.anrPolicy.onNotResponding(data.reason)) {
                  return;
                }
                if (this.anrTimerId >= 0) {
                  clearTimeout(this.anrTimerId);
                }
                this.anrTimerId = setTimeout(() => {
                  this.anrTimerId = -1;
                  if (this.pageDisposed || !this.pageVisible || this.filePickerActiveCount > 0) {
                    this.anrPolicy.onResponding();
                    return;
                  }
                  if (!this.anrPolicy.onGraceElapsed()) {
                    return;
                  }
                  let terminated: boolean = false;
                  try {
                    terminated = this.controller.terminateRenderProcess();
                  } catch (err) {
                    appLogger.error('Index', 'redacted diagnostic');
                  }
                  if (terminated) {
                    this.anrPolicy.onRecoveryPerformed();
                    this.perfMark('anrTerminate', 'renderer terminated after grace');
                  }
                }, ANR_GRACE_PERIOD_MS);
              } catch (err) {
                appLogger.error('Index', 'redacted diagnostic');
              }
            })
            .onRenderProcessResponding(() => {
              try {
                this.anrPolicy.onResponding();
                if (this.anrTimerId >= 0) {
                  clearTimeout(this.anrTimerId);
                  this.anrTimerId = -1;
                }
              } catch (err) {
                appLogger.error('Index', 'redacted diagnostic');
              }
            })
            // 主框架 HTTP 5xx 错误
            .onHttpErrorReceive((event) => {
              if (!event) {
                return;
              }
              try {
                if (event.request.isMainFrame() && event.response.getResponseCode() >= 500) {
                  const code: number = event.response.getResponseCode();
                  const failUrl: string = event.request.getRequestUrl();
                  this.handleDocumentFailure(failUrl, code, event.request);
                }
              } catch (error) {
                appLogger.error('Index', 'redacted diagnostic');
              }
            })
            // 主框架加载错误
            .onErrorReceive((event) => {
              if (!event) {
                return;
              }
              try {
                // 子资源请求失败也会回调这里：原先无条件 JSON.stringify(event) 发生在主线程，
                // 重载页面（长会话）时失败请求很多，会直接放大卡顿。改为主框架才处理。
                if (event.request.isMainFrame()) {
                  const code: number = event.error.getErrorCode();
                  const failUrl: string = event.request.getRequestUrl();
                  // 瞬时错误最先忽略：ERR_ABORTED（导航被新加载取消）与 ERR_CACHE_MISS
                  // 都不是页面真正加载失败，不能弹错误页。
                  if (code === ERR_ABORTED || code === ERR_CACHE_MISS) {
                    return;
                  }
                  appLogger.error('Index', 'redacted diagnostic');
                  this.handleDocumentFailure(failUrl, code, event.request);
                }
              } catch (error) {
                appLogger.error('Index', 'redacted diagnostic');
              }
            })
            // 【注意】OAuth 半模态的 bindSheet 也已移到外层 Column（见 build 末尾）。
            // 与 bindPopup 同理：挂在 Web 上时，oauthVisible 每次变化都会让 build() 重跑，
            // 把 Web 上 19 个事件回调全部重建并重新下发。而 OAuth 的 open/close
            // 恰好发生在"点击登录按钮 -> 等待弹窗"这个最敏感的交互上，代价更高。
      }
      // 容器布局：占满整屏；顶部显式让出系统状态栏高度。
      //
      // 【历史坑，勿重蹈】
      // 1) 曾用 .padding({ bottom: '100%' })：百分比基准是**父容器宽度**（1256px），
      //    与 height('100%') 叠加后容器高达 1.45 屏 —— "下半部分空白"就是这么来的，已删除。
      // 2) 曾以为"父容器默认会避开安全区"就够了：真机实测**不成立** ——
      //    UI 树里 Web 的 bounds 确实是 [0,133][…]（布局正确），但截图里网页顶栏「聊天」
      //    却画在 y≈70，即【布局坐标对、渲染内容上移约 63px】，直接压到状态栏时间/电量上。
      //    根因是 ArkWeb 的视口高度按"整屏"计算，容器没有真正内缩它。
      // 3) 现在的做法：读取状态栏高度（EntryAbility 已写入 AppStorage 'insets.top'，单位 px），
      //    换算成 vp 后作为容器顶部内边距。这是唯一能同时约束【布局】和【Web 视口尺寸】的方式，
      //    网页拿到的是"整屏减去状态栏"的正确高度，顶栏自然落在状态栏下方。
      //    benchMode 也保留同一让位：基准脚本通过 -TopInsetPx 把页面坐标换算成
      //    屏幕像素，页面顶部目标不会被状态栏盖住（否则侧栏开关点不到）。
      .padding({ top: this.statusBarTopVp() })
      .width('100%')
      .height('100%')
      .backgroundColor(this.webIsDark ? '#000000' : '#FFFFFF')
      // 上下文菜单挂在外层容器上（不再挂在 Web 上）。
      // 位置用 @State 承载（menuOffsetX/Y），只有它变化时才重建这里，Web 子树完全不受影响。
      .bindPopup(this.showMenu,
        {
          builder: this.MenuBuilder(),
          enableArrow: false,
          placement: Placement.RightBottom,
          offset: { x: this.menuOffsetX, y: this.menuOffsetY },
          mask: false,
          onStateChange: (e) => {
            if (!e.isVisible) {
              this.hideMenu();
              // 原实现用 this.result! 非空断言：result 尚未赋值时（极端时序）会直接崩。
              // 这里判空后关闭，并把引用置空，避免握住已经失效的结果对象。
              const r: WebContextMenuResult | undefined = this.result;
              this.result = undefined;
              if (r !== undefined) {
                try {
                  r.closeContextMenu();
                } catch (err) {
                  appLogger.error('Index', 'redacted diagnostic');
                }
              }
            }
          }
        })
      // OAuth 半模态也挂在外层容器上（同样不再挂在 Web 上）。
      // oauthVisible 变化只会影响这里的 sheet，不会牵动 Web 及其 19 个回调。
      .bindSheet($$this.oauthVisible, this.OAuthSheetBuilder(), {
        onAppear: (): void => { this.oauthSheetPresented = true; },
        height: SheetSize.MEDIUM,
        detents: [SheetSize.MEDIUM, SheetSize.LARGE],
        dragBar: true,
        showClose: true,
        backgroundColor: this.sysIsDark ? '#171717' : '#FFFFFF',
        onDisappear: () => {
          this.oauthSheetPresented = false;
          this.oauthVisible = false;
          this.popupController = undefined;
        }
      })

      if (!this.ui.proxyGateReady && !this.benchMode && this.retainedNetworkDocument &&
        !this.hubVisible && this.ui.proxyGateError.length > 0) {
        Column() {
          Button('网络暂停 · 重试')
            .height(36).fontSize(13).fontColor(this.palette().textPrimary)
            .backgroundColor(this.palette().bgCard)
            .accessibilityText(this.ui.proxyGateError + '，点击重试')
            .onClick((): void => { this.coordinator.retryProxyGate(); })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.End)
        .alignItems(HorizontalAlign.Center)
        .padding({ bottom: 24 })
        .hitTestBehavior(HitTestMode.Transparent)
      }

      if (this.recoveryCoverVisible) {
        Stack() {
          if (this.recoveryPixels !== undefined) {
            Image(this.recoveryPixels).width('100%').height('100%').objectFit(ImageFit.Fill)
          } else {
            Column({ space: 18 }) {
              Row().width('55%').height(18).borderRadius(9)
                .backgroundColor(this.webIsDark ? '#303030' : '#E9E9E9')
              Row().width('80%').height(12).borderRadius(6)
                .backgroundColor(this.webIsDark ? '#242424' : '#F2F2F2')
            }.width('100%').padding(32)
          }
        }
        .width('100%').height('100%').padding({ top: this.statusBarTopVp() })
        .backgroundColor(this.webIsDark ? '#000000' : '#FFFFFF')
        .hitTestBehavior(HitTestMode.Block).accessibilityText('正在恢复页面')
      }
      if (this.nativeChromeCover()) {
        Row().width('100%').height(this.statusBarTopVp())
          .backgroundColor(this.sysIsDark ? '#000000' : '#FFFFFF')
          .position({ x: 0, y: 0 }).hitTestBehavior(HitTestMode.None)
      }

      // ===== 账号/代理浮窗（叠在 Web 之上，贴右边缘）=====
      // 与 ArkWeb-Muse 1:1：收起时是带状态环的 G1/G2 徽章，
      // 第一次点击展开为账号名 + 路由摘要，第二次点击打开 Control Hub。
      // Hub 打开时隐藏浮窗（不压在遮罩上），与参考实现一致。
      if (!this.recoveryCoverVisible && shouldShowStartupLoading(this.benchMode, this.ui.proxyGateError.length,
        this.retainedNetworkDocument, this.ui.proxyGateReady, this.firstPaintSeen,
        this.showingPreview, this.dispatchFailed)) {
        StartupLoadingView({ dark: this.sysIsDark, topInset: this.topInsetVp(),
          connecting: !this.ui.proxyGateReady, failed: this.dispatchFailed && this.ui.proxyGateReady,
          retryLoadsHome: this.failedTarget.length === 0,
          onRetry: (): void => { this.retryUnpaintedDocument(true); },
          onSettings: (): void => { this.hubTab = HubTab.PROXY; this.hubVisible = true; } })
      }
      if (this.ui.initialized && !this.hubVisible && !this.selfTestBarVisible()) {
        EdgeControlPill({
          activeProfileBadge: this.ui.activeProfile.badgeText,
          activeProfileName: this.ui.activeProfile.name,
          activeProfileAccent: this.ui.activeProfile.accentColor,
          isIncognito: this.ui.activeProfile.isIncognito,
          proxyState: this.ui.proxySnapshot.state,
          proxyMode: this.ui.proxySnapshot.mode,
          verifiedExitReady: this.ui.proxySnapshot.verifiedExitReady === true &&
            this.ui.proxySnapshot.activeNode.trim().length > 0,
          networkTransitionPending: this.ui.proxySnapshot.networkTransitionPending === true,
          operationText: this.ui.proxySnapshot.networkTransitionPending ? '切网验证' :
            this.ui.autoSelecting ? '正在选优' :
            this.ui.batchTesting ? '正在测速' :
            (this.ui.screeningProgress.phase === ScreeningPhase.NETWORK ||
              this.ui.screeningProgress.phase === ScreeningPhase.SCREEN ||
              this.ui.screeningProgress.phase === ScreeningPhase.PLANNING ||
              this.ui.screeningProgress.phase === ScreeningPhase.VERIFY) ? '正在筛查' :
            this.ui.proxySnapshot.state === CapsuleProxyState.STARTING ? '正在连接' :
            (this.ui.proxySnapshot.state === CapsuleProxyState.RUNNING &&
              this.ui.proxySnapshot.mode !== ProxyMode.DIRECT &&
              (!this.ui.proxySnapshot.verifiedExitReady ||
                this.ui.proxySnapshot.activeNode.trim().length === 0)) ? '验证出口' : '',
          // Crisp 8vp accent dot whenever a non-dismissed release is waiting.
          hasAppUpdate: shouldShowUpdateBadge(this.ui.updateState),
          isDark: this.sysIsDark,
          topInsetVp: this.topInsetVp(),
          bottomInsetVp: this.bottomInsetVp(),
          screenHeightVp: this.screenHeightVp(),
          screenWidthVp: this.screenWidthVp(),
          initialSide: this.ui.edgePillSide,
          initialYRatio: this.ui.edgePillYRatio,
          onPositionCommitted: (side: string, yRatio: number): void => {
            this.coordinator.persistEdgePillPosition(side, yRatio);
          },
          onOpenHub: (): void => { this.hubVisible = true; }
        })
      }

      // 平板 / 2in1：Control Hub 停靠为右侧 380vp 面板（手机走下面的 bindSheet）。
      if (this.hubVisible && this.screenWidthVp() >= PHONE_BREAKPOINT_VP) {
        Column() { this.hubModalBuilder() }
          .width(TABLET_HUB_WIDTH_VP)
          .height('100%')
          .backgroundColor(this.palette().bgPage)
          .shadow({ radius: 24, color: '#33000000', offsetX: -4, offsetY: 0 })
      }

      // 手机：Control Hub 半模态（半屏起步，可上滑到全屏）。
      if (this.screenWidthVp() < PHONE_BREAKPOINT_VP) {
        Stack() {}
          .width(1).height(1).opacity(0)
          .bindSheet($$this.hubVisible, this.hubModalBuilder, {
            onAppear: (): void => {
              this.hubSheetDismissing = false;
              this.hubSheetPresented = true;
            },
            onWillDismiss: (action: DismissSheetAction): void => {
              if (action.reason !== DismissReason.PRESS_BACK || !this.dismissCapsuleSettings()) {
                this.hubSheetDismissing = true;
                action.dismiss();
              }
            },
            onWillSpringBackWhenDismiss: (_action: SpringBackAction): void => {},
            detents: [SheetSize.MEDIUM, SheetSize.LARGE],
            detentSelection: this.hubSheetSize(),
            preferType: SheetType.BOTTOM,
            scrollSizeMode: ScrollSizeMode.CONTINUOUS,
            dragBar: true,
            // ControlHubSheet 自带标题栏 ✕，系统关闭按钮会重复。
            showClose: false,
            enableOutsideInteractive: false,
            backgroundColor: this.palette().bgPage,
            // 跨过 700vp 断点时手机 sheet 被销毁会触发 onDisappear，
            // 不能把 hubVisible 清掉（平板停靠面板接管）；只有手机布局内的真实消失才关闭。
            onDisappear: (): void => {
              this.hubSheetPresented = false;
              this.hubSheetDismissing = false;
              this.hubKeyboardHeight = 0;
              if (this.screenWidthVp() < PHONE_BREAKPOINT_VP) {
                this.hubVisible = false;
              }
            }
          })
      }

      // 指纹详情半模态。
      Stack() {}
        .width(1).height(1).opacity(0)
        .bindSheet($$this.fpVisible, this.fingerprintSheetBuilder, {
          onAppear: (): void => { this.fpSheetPresented = true; },
          height: SheetSize.LARGE,
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          dragBar: true,
          showClose: true,
          title: { title: this.fingerprintSheetTitleText() },
          backgroundColor: this.palette().bgPage,
          onDisappear: (): void => { this.fpSheetPresented = false; this.fpVisible = false; }
        })

      // 订阅管理半模态。
      Stack() {}
        .width(1).height(1).opacity(0)
        .bindSheet($$this.subVisible, this.subscriptionSheetBuilder, {
          onAppear: (): void => { this.subSheetPresented = true; },
          height: SheetSize.LARGE,
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          dragBar: true,
          // SubscriptionSheet 自带标题 + 完成按钮。
          showClose: false,
          backgroundColor: this.palette().bgPage,
          onDisappear: (): void => { this.subSheetPresented = false; this.subVisible = false; }
        })

      if (!this.ui.proxyGateReady && !this.benchMode) {
        if (!this.hubVisible && this.ui.proxyGateError.length > 0 && !this.retainedNetworkDocument) {
          Column({ space: 12 }) {
            Text('代理不可用').fontSize(18).fontWeight(FontWeight.Medium)
              .fontColor(this.palette().textPrimary).textAlign(TextAlign.Center)
            Text(this.ui.proxyGateError).fontSize(14).fontColor(this.palette().textSecondary)
              .textAlign(TextAlign.Center)
            Row({ space: 12 }) {
              Button('重试').onClick((): void => { this.coordinator.retryProxyGate(); })
              Button('代理设置').onClick((): void => { this.hubTab = HubTab.PROXY; this.hubVisible = true; })
            }
          }
          .padding(20).width('88%').backgroundColor(this.palette().bgCard).borderRadius(20)
          .position({ x: '6%', y: '35%' })
        }
      }
    }
    // 【重要】关闭裁剪：浮窗贴在最右边缘，边框与阴影会有 1~6vp 的视觉外扩。
    // Stack 默认 clip(true) 会把超出边界的部分裁掉，之前"浮窗右半看不见"就是这个原因。
    // 关掉裁剪后，浮窗完整可见、点击区域也正确。
    .clip(false)
  }

  /**
   * 指纹自检页的原生返回条。只在该本地页面显示，占用状态栏下方的 44vp；
   * 普通 chatgpt.com 浏览保持全屏沉浸。
   */
  @Builder
  private selfTestTopBar() {
    Row() {
      Text('‹ 返回主页')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.sysIsDark ? '#93C5FD' : this.palette().accent)
        .height(44)
        .padding({ left: 16, right: 12 })
        .textAlign(TextAlign.Center)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick(() => {
          this.handleNavCommand(WebNavCommand.HOME);
        })
        .accessibilityText('返回主页')

      Text('指纹与 WebRTC 自检')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.palette().textPrimary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.End)
        .layoutWeight(1)
        .padding({ right: 16 })
    }
    .width('100%')
    .height(44)
    .backgroundColor(this.sysIsDark ? this.palette().bgPage : this.palette().bgCard)
    .border({ width: { bottom: 1 }, color: this.palette().border })
  }

  /** Control Hub 容器：3 页签（账号 / 代理 / 高级）由 host 统一持有快照。 */
  @Builder
  private hubModalBuilder() {
    ControlHubModalHost({
      onHubKeyboard: (height: number): void => {
        if (this.hubVisible && this.hubKeyboardHeight !== height) { this.hubKeyboardHeight = height; }
      },
      coordinator: this.coordinator,
      isDark: this.sysIsDark,
      surfaceWidthVp: this.screenWidthVp() < PHONE_BREAKPOINT_VP
        ? this.screenWidthVp() : TABLET_HUB_WIDTH_VP,
      webLoadState: this.webLoadState,
      currentTab: $hubTab,
      onNavCommand: (command: WebNavCommand): void => { this.handleNavCommand(command); },
      onClose: (): void => { this.hubVisible = false; },
      onEditFingerprint: (profileId: string): void => {
        this.fpProfileId = profileId;
        this.fpVisible = true;
      },
      onManageSubscriptions: (): void => { this.subVisible = true; }
    })
    .height('100%')
    .padding({ bottom: this.hubKeyboardInset() })
  }

  /** Profile targeted by the fingerprint sheet. */
  private editedFingerprintProfile(): MuseAccountProfile {
    for (let i = 0; i < this.ui.profiles.length; i++) {
      if (this.ui.profiles[i].id === this.fpProfileId) {
        return this.ui.profiles[i];
      }
    }
    return this.ui.activeProfile;
  }

  /** Dynamic sheet title: Chinese persona → '移动指纹详情', else US label. */
  private fingerprintSheetTitleText(): string {
    const profile: MuseAccountProfile = this.editedFingerprintProfile();
    return fingerprintSheetTitle(profile.fingerprint.locale, profile.fingerprint.timezone);
  }

  @Builder
  private fingerprintSheetBuilder() {
    FingerprintSheetHost({
      profileId: this.fpProfileId,
      isDark: this.sysIsDark,
      coordinator: this.coordinator,
      onDone: (): void => { this.fpVisible = false; },
      // 先关 Hub 再导航到自检页，否则 Hub sheet 会盖住 WebView。
      onSelfTest: (): void => {
        this.hubVisible = false;
        this.handleNavCommand(WebNavCommand.OPEN_FP_TEST);
      }
    })
  }

  @Builder
  private subscriptionSheetBuilder() {
    SubscriptionSheetHost({
      coordinator: this.coordinator,
      onClose: (): void => { this.subVisible = false; }
    })
  }
}
