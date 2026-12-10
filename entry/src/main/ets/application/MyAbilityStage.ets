import { AbilityStage } from '@kit.AbilityKit';
import { deviceInfo, SuppressWarnings, SuppressWarningsType } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { webview } from '@kit.ArkWeb';
import { describeFoundation, FoundationSummary } from '../stage1/FoundationReadiness';

const DOMAIN = 0x0000;
const TAG = 'WebWarmup';

// 需要预连接的站点：主站 + SSO 登录域（登录后跳转最吃这一跳的握手时间）
const PRECONNECT_URLS: string[] = ['https://chatgpt.com', 'https://auth.openai.com'];

// ===== API 26 引擎级参数 =====
// 连接超时（秒）：默认 30s。代理链路首包慢时，15s 更早暴露失败并触发重试，
// 避免页面在"看似加载中"的状态里白等半分钟。
const WEB_CONNECTION_TIMEOUT_S: number = 15;
// socket 空闲回收（秒）：SDK 允许范围 [30, 300]，默认 300。
// 90s 让长会话里闲置的连接更早释放，减少代理内核侧的连接堆积。
const WEB_SOCKET_IDLE_TIMEOUT_S: number = 90;
// 空白加载缓存容量（MB）：SDK 范围 0~100，默认 30。
// 只对"整文档导航"（登录跳转、错误页重载、冷启动）生效，SPA 会话切换不重载文档。
const BLANKLESS_CACHE_CAPACITY_MB: number = 64;

/**
 * 设置空白加载缓存容量。
 *
 * 该 API 的系统能力只覆盖手机：tablet / 2in1 / wearable 上静态检查会告警，
 * 运行时抛 801（不支持）。用 SuppressWarnings 包住并 try/catch ——
 * 非手机设备自动退化为引擎默认行为，不影响启动。
 * 返回生效值（MB），不支持时返回 -1。
 */
@SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
function applyBlanklessCacheCapacity(capacityMb: number): number {
  try {
    return webview.WebviewController.setBlanklessLoadingCacheCapacity(capacityMb);
  } catch (err) {
    return -1;
  }
}

// 冷启动能碰到的最早业务时机。把内核加载与 DNS/TCP/TLS 预连接放在这里，
// 让它们与 ArkUI 首帧构建并行，而不是等页面 attach 完才开始。
//
// 官方约束核对结论：
// - initializeWebEngine：不可在子线程调用，全局只需要一次 -> 放在 AbilityStage.onCreate（主线程、早于 UIAbility）正确；
// - enableBackForwardCache：必须在 initializeWebEngine 之前设置 -> 当前顺序正确；
// - prepareForPageLoad(url, preconnect, socketPoolSize)：同步 API，无 await 语义。
//   官方另有一条建议：“请勿在同一次冷启动中调用超过 5 次，且两次调用间隔需 > 150ms”，
//   所以第二个域用 200ms 定时器延后发出 —— 早先两个域背靠背调用，间隔 0ms，违反了该约束。
//   是否“比实际加载提前 150ms 以上”由调用时机决定：AbilityStage.onCreate 远早于 UIAbility 的
//   onWindowStageCreate -> onControllerAttached -> loadUrl，因此冷启动链路天然满足。
export default class MyAbilityStage extends AbilityStage {
  onCreate(): void {
    let startMs: number = Date.now();
    try {
      // Stage 1 foundation smoke anchor: keeps the ported contracts/core/proxy
      // module graph compiled and logs the resolved group/port constants.
      const foundation: FoundationSummary = describeFoundation();
      hilog.info(DOMAIN, TAG, 'foundation groups=%{public}s ports=%{public}s modules=%{public}d checks=%{public}d/%{public}d',
        foundation.groups, foundation.ports, foundation.modules,
        foundation.checksPassed, foundation.checksTotal);
      // 选择系统最新常青内核（@since 23，本工程 target 26.0.0 可用）。
      // 必须早于 initializeWebEngine；设备不支持该版本时设置自动失效，
      // 回落到系统默认内核，不影响功能。
      // x86_64 模拟器上的常青内核在 VizCompositor 线程有 NULL 解引用崩溃，
      // 因此模拟器保持系统默认内核（真机 arm64 仍启用常青内核）。
      try {
        if (deviceInfo.abiList.indexOf('x86_64') < 0) {
          webview.WebviewController.setActiveWebEngineVersion(webview.ArkWebEngineVersion.ARKWEB_EVERGREEN);
        }
      } catch (engineErr) {
        hilog.warn(DOMAIN, TAG, 'setActiveWebEngineVersion failed: %{public}s', JSON.stringify(engineErr));
      }
      let features: webview.BackForwardCacheSupportedFeatures = new webview.BackForwardCacheSupportedFeatures();
      features.nativeEmbed = true;
      features.mediaTakeOver = true;
      webview.WebviewController.enableBackForwardCache(features);
      webview.WebviewController.initializeWebEngine();
      // ===== API 26 引擎级默认值（每项独立 try/catch：模拟器/旧设备缺 API 时只降级）=====
      // 多渲染进程模式：每个 <Web> 组件使用独立渲染子进程。
      // 严格站点隔离（STRICT）要求先进入多进程模式，顺序不能反；
      // 反过来的话 setSiteIsolationMode 会抛 17100001（已在下面单独兜住）。
      try {
        webview.WebviewController.setRenderProcessMode(webview.RenderProcessMode.MULTIPLE);
        hilog.info(DOMAIN, TAG, 'render process mode = MULTIPLE');
      } catch (renderModeErr) {
        hilog.warn(DOMAIN, TAG, 'setRenderProcessMode failed: %{public}s', JSON.stringify(renderModeErr));
      }
      try {
        webview.WebviewController.setSiteIsolationMode(webview.SiteIsolationMode.STRICT);
        hilog.info(DOMAIN, TAG, 'site isolation mode = STRICT');
      } catch (isolationErr) {
        hilog.warn(DOMAIN, TAG, 'setSiteIsolationMode failed: %{public}s', JSON.stringify(isolationErr));
      }
      try {
        webview.WebviewController.setConnectionTimeout(WEB_CONNECTION_TIMEOUT_S);
        hilog.info(DOMAIN, TAG, 'connection timeout = %{public}ds', WEB_CONNECTION_TIMEOUT_S);
      } catch (connErr) {
        hilog.warn(DOMAIN, TAG, 'setConnectionTimeout failed: %{public}s', JSON.stringify(connErr));
      }
      try {
        webview.WebviewController.setSocketIdleTimeout(WEB_SOCKET_IDLE_TIMEOUT_S);
        hilog.info(DOMAIN, TAG, 'socket idle timeout = %{public}ds', WEB_SOCKET_IDLE_TIMEOUT_S);
      } catch (idleErr) {
        hilog.warn(DOMAIN, TAG, 'setSocketIdleTimeout failed: %{public}s', JSON.stringify(idleErr));
      }
      // 空白加载（blankless loading）持久缓存：整文档导航的首帧直接画缓存帧，
      // 不再先白屏再绘制。容量 64MB（默认 30MB，SDK 上限 100MB）。
      const blanklessEffective: number = applyBlanklessCacheCapacity(BLANKLESS_CACHE_CAPACITY_MB);
      if (blanklessEffective >= 0) {
        hilog.info(DOMAIN, TAG, 'blankless cache capacity = %{public}dMB', blanklessEffective);
      } else {
        hilog.warn(DOMAIN, TAG, 'blankless cache capacity unsupported on this device');
      }
      // CDP 调试端口保持关闭（默认）。
      // 它会让同机任意进程读取网页的全部内容与登录态（Cookie/Storage），
      // 正式包绝不能开。排障时临时改成 true 即可，不要提交。
      webview.WebviewController.setWebDebuggingAccess(false);
      let initDoneMs: number = Date.now();
      // 第一个域立即预连接（此时离 loadUrl 还远）。
      let preconnected: number = MyAbilityStage.preconnect(PRECONNECT_URLS[0]);
      // 其余域按 >150ms 的间隔依次延后，既满足官方约束，又不用把 onCreate 拖住。
      for (let i = 1; i < PRECONNECT_URLS.length; i++) {
        const url: string = PRECONNECT_URLS[i];
        setTimeout(() => {
          MyAbilityStage.preconnect(url);
        }, 200 * i);
      }
      let endMs: number = Date.now();
      hilog.info(DOMAIN, TAG, 'web engine warmed, preconnect issued for %{public}d hosts', preconnected);
      // 性能埋点：hilog 自带毫秒时间戳，PERF 序列即可还原冷启动时间线（initDone 为内核初始化耗时，
      // total 为内核初始化 + 首个预连接下发耗时；这两段与 ArkUI 首帧并行，不阻塞页面）
      console.info('PERF warmup | init=' + (initDoneMs - startMs) + 'ms total=' + (endMs - startMs) +
        'ms preconnect=' + preconnected);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'web warmup exception: %{public}s', JSON.stringify(err));
      console.info('PERF warmup | failed total=' + (Date.now() - startMs) + 'ms');
    }
  }

  /** 单个域预连接；失败只记日志，预连接本身只是优化。 */
  private static preconnect(url: string): number {
    try {
      webview.WebviewController.prepareForPageLoad(url, true, 6);
      return 1;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'prepareForPageLoad failed for %{public}s: %{public}s',
        url, JSON.stringify(err));
      return 0;
    }
  }
}
