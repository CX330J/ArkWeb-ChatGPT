import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { KeyboardAvoidMode, window } from '@kit.ArkUI';
import { webview } from '@kit.ArkWeb';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
// Stage 3: process-shared AppCoordinator (profiles / proxy / sessions).
// EntryAbility.onCreate() preloads it BEFORE loadContent, so CoreServices,
// ProfileRepository and the proxy runtime overlap window chrome setup.
// onDestroy() disposes it (which also shuts the mihomo kernel + keeper down).
import { AppCoordinator, AppUiSnapshot } from '../app/AppCoordinator';
import { shouldPauseWebTimers, WEB_TIMER_ACTIVITY_STATE_KEY, WEB_TIMER_BACKGROUND_BUSY_KEY,
  WEB_TIMER_PICKER_ACTIVE_KEY, WebTimerActivityState, WebTimerBackgroundGate } from '../app/WebLifecycle';
import { strictHttpsHost } from '../app/WebSecurityPolicy';
import { STAGE_STARTED_AT_MS, WEB_DARK_MODE, WEB_THEME_EVENT } from '../core/constants/StorageKeys';
import { APP_FOREGROUND_KEY, NOTIFICATION_ROUTE_KEY, NotificationRoute,
  serializeNotificationRoute } from '../core/notifications/NotificationModels';
import { appLogger } from '../core/logging/SafeLogger';
import { SystemBarStyleQueue, resolveChromeDark } from '../web/WindowChromePolicy';
import { TransientTailTask } from '../web/TransientTailTask';
import { STATUS_BAR_OVERLAY_COVERS_KEY, STATUS_BAR_OVERLAY_DARK_KEY, STATUS_BAR_OVERLAY_EVENT,
  TRANSIENT_TAIL_COMPLETED_EVENT, HIGH_REFRESH_REQUESTS_KEY, DEFER_INACTIVE_BACKGROUND_KEY } from '../core/constants/StorageKeys';
import appRecovery from '@ohos.app.ability.appRecovery';
import { CAPSULE_RESTORE_REJECTED_EVENT } from '../core/backup/CapsuleBackupService';
import { systemToastOptions } from '../ui/shell/SystemToast';

const TAG = 'EntryAbility';
// Index 承载闸门遮罩和「重试」，loadContent 失败时窗口只剩空白。按此退避重试，
// 全部失败后结束本 Ability，下次启动重新建窗，不会一直白屏到用户强制停止。
const LOAD_CONTENT_RETRY_DELAYS_MS: number[] = [100, 400];
const RESTORE_REJECTED_NOTICE: string = '上次导入的备份无法恢复，已跳过，可重新导入';
const RESTORE_REJECTED_TOAST_MS: number = 3500;
const ALLOWED_DEEP_LINK_HOSTS: string[] = ['chatgpt.com', 'auth.openai.com', 'chat.openai.com', 'ab.chatgpt.com'];
// 状态栏兜底高度（px）。仅在"取不到 TYPE_SYSTEM.topRect"时使用：全屏沉浸式下页面若拿到 0，
// Web 顶栏就会钻到系统状态栏底下与时间/电量图标重叠。常见手机状态栏约 32~40vp，
// 取 38vp 量级（密度 3~3.5 时约 114~133px）宁多勿少：多出的部分只是页面顶部留白，
// 少掉的部分则是"内容被状态栏压住"。
const FALLBACK_STATUS_BAR_PX: number = 126;
const MAX_NOTIFICATION_ID: number = 2147483647;
const MAX_SAFE_NONCE: number = 9007199254740991;

export default class EntryAbility extends UIAbility {
  private mainWindow: window.Window | null = null;
  private mainWindowStage: window.WindowStage | null = null;
  private onWindowStageEventCallback: ((event: window.WindowStageEventType) => void) | null = null;
  private contentReady: boolean = false;
  private webTimersPausedByAbility: boolean = false;
  private webTheme: string = 'system';
  private readonly systemBarWriter: SystemBarStyleQueue = new SystemBarStyleQueue();
  private readonly transientTail: TransientTailTask = new TransientTailTask();
  private backgroundDark: boolean | undefined = undefined;
  private chromeEpoch: number = 0;
  private readonly onNativeCover = (): void => { this.queueWindowChromeReapply(); };
  private readonly onTailCompleted = (): void => { this.transientTail.cancel(); };
  // Bumped per window stage; a stale loadContent callback or retry timer sees a newer epoch and stops.
  private contentLoadEpoch: number = 0;
  private contentRetryTimer: number = -1;
  private restoreNoticePending: boolean = false;
  private readonly onRestoreRejected = (): void => {
    this.restoreNoticePending = true;
    this.showRestoreNotice();
  };
  private readonly onWebTheme = (mode: string): void => {
    if (this.mainWindow === null) {
      return;
    }
    this.webTheme = mode;
    this.queueWindowChromeReapply();
  };
  // 监听回调保存为具名成员：window.off 只有在传入同一个函数引用时才能精确注销，
  // 否则重复进入 UIAbility 时监听器会不断累积（长时间使用后越来越卡的主因之一）。
  private onAvoidAreaChangeCallback: ((data: window.AvoidAreaOptions) => void) | null = null;
  private onWindowSizeChangeCallback: ((size: window.Size) => void) | null = null;
  // 软键盘高度监听：浮窗（EdgeControlPill）靠它滑到键盘上方。
  private onKeyboardHeightChangeCallback: ((heightPx: number) => void) | null = null;
  // AppStorage 里已发布的像素值，用于“值没变就不写”，避免无谓的 AppStorage 通知扩散
  private publishedTop: number = -1;
  private publishedBottom: number = -1;
  private publishedWidth: number = -1;
  private publishedHeight: number = -1;
  private publishedImeHeightPx: number = -1;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      this.logError('setColorMode exception', err);
    }
    appLogger.info('EntryAbility', 'redacted diagnostic');

    // Web 引擎预热与 BFCache 已前移到 MyAbilityStage.onCreate（更早，且不占 UIAbility 关键路径）
    this.context.eventHub.on(WEB_THEME_EVENT, this.onWebTheme);
    this.context.eventHub.on(STATUS_BAR_OVERLAY_EVENT, this.onNativeCover);
    this.context.eventHub.on(TRANSIENT_TAIL_COMPLETED_EVENT, this.onTailCompleted);
    // Registered before the coordinator preload below, which is what may set a pending restore aside.
    this.context.eventHub.on(CAPSULE_RESTORE_REJECTED_EVENT, this.onRestoreRejected);
    try {
      // API 14 runtime opt-in; onWindowStageCreate always loads a clean shell.
      this.context.setRestoreEnabled(true);
      // A fixed restart target excludes the original deep link and its parameters.
      const restartWant: Want = { bundleName: this.context.abilityInfo.bundleName,
        abilityName: this.context.abilityInfo.name };
      appRecovery.setRestartWant(restartWant);
    } catch (_) { /* Recovery is optional on unsupported devices. */ }
    AppStorage.setOrCreate('abilityWant', want);
    this.publishNotificationRoute(want);
    // 首次收到键盘高度前，EdgeControlPill 按键盘收起处理。
    this.publishedImeHeightPx = 0;
    AppStorage.setOrCreate('ime.heightPx', 0);

    // ===== Stage 3: preload the process-shared coordinator before loadContent =====
    // init() is single-flight: Index.aboutToAppear() joins the same promise.
    try {
      AppCoordinator.preloadForAbility(this.context, this.resolveLaunchAnchorMs());
    } catch (err) {
      this.logError('coordinator preload exception', err);
    }

    // ===== 流畅度基准模式（Stage 3 用）=====
    // 启动参数：aa start -b com.bowen.chatgpt -a EntryAbility --ps benchMode 1
    // 置位后 Index 页改为加载 rawfile 的 chatgpt_fluency_bench.html，
    // 并对该页执行同一套生产注入脚本 + 打开 onConsole 日志通道。
    // 正常启动路径（无该参数）完全不受影响。
    const benchMode: boolean = this.readBenchModeParam(want) === '1';
    this.applyWave3Flags(want);
    AppStorage.setOrCreate(WEB_TIMER_BACKGROUND_BUSY_KEY, true);
    AppStorage.setOrCreate(WEB_TIMER_ACTIVITY_STATE_KEY, 'unknown');
    AppStorage.setOrCreate(WEB_TIMER_PICKER_ACTIVE_KEY, false);
    AppStorage.setOrCreate('benchMode', benchMode);
    if (benchMode) {
      appLogger.info('EntryAbility', 'redacted diagnostic');
    }

    // 冷启动深链：解析出允许域名的 https 链接时写入 AppStorage，供 Index 页读取
    let coldStartUrl: string = this.extractUrlFromWant(want);
    if (coldStartUrl.length > 0) {
      AppStorage.setOrCreate('coldStartUrl', coldStartUrl);
      appLogger.info('EntryAbility', 'redacted diagnostic');
    }
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    appLogger.info('EntryAbility', 'redacted diagnostic');
    this.applyWave3Flags(want);
    this.publishNotificationRoute(want);
    // benchMode 热启动切换：显式带参数才改写，未带参数的普通 aa start
    // 不会把已开启的 benchMode 清掉（否则基准脚本的后续 aa start 会打断基准页）。
    const benchParam: string = this.readBenchModeParam(want);
    if (benchParam.length > 0) {
      const benchMode: boolean = benchParam === '1';
      AppStorage.setOrCreate('benchMode', benchMode);
      appLogger.info('EntryAbility', 'redacted diagnostic');
    }
    // 热启动深链：Index 页通过 @StorageLink+@Watch 感知 coldStartUrl 变化
    let deepLinkUrl: string = this.extractUrlFromWant(want);
    if (deepLinkUrl.length > 0) {
      AppStorage.setOrCreate('coldStartUrl', deepLinkUrl);
      appLogger.info('EntryAbility', 'redacted diagnostic');
    }
  }

  onDestroy(): void {
    appLogger.info('EntryAbility', 'redacted diagnostic');
    // onWindowStageDestroy 不一定先于 onDestroy 到达，这里兜底注销，确保监听器不随 UIAbility 回收残留
    this.context.eventHub.off(WEB_THEME_EVENT, this.onWebTheme);
    this.context.eventHub.off(STATUS_BAR_OVERLAY_EVENT, this.onNativeCover);
    this.context.eventHub.off(TRANSIENT_TAIL_COMPLETED_EVENT, this.onTailCompleted);
    this.context.eventHub.off(CAPSULE_RESTORE_REJECTED_EVENT, this.onRestoreRejected);
    this.transientTail.cancel();
    this.systemBarWriter.invalidate();
    this.invalidateContentLoad();
    this.detachWindowListeners();
    this.detachWindowStageListener();
    this.mainWindow = null;
    this.mainWindowStage = null;
    this.contentReady = false;
    // 真正的 Ability 退出：销毁进程共享 coordinator（代理管理器监听、流量定时器、
    // emitter 处理器、后台保活任务），并清空单例，使重建的 Ability 重新预载。
    // Index.aboutToDisappear() 只解绑本页的 UI 监听，不会销毁共享引导。
    try {
      AppCoordinator.disposeShared();
    } catch (err) {
      this.logError('coordinator dispose exception', err);
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    appLogger.info('EntryAbility', 'redacted diagnostic');

    // === 关键顺序：先同步拿主窗口并发布首帧所需的 AppStorage 状态，再 loadContent ===
    // loadContent 的回调代表页面已经构建完成（aboutToAppear 早已执行），
    // 旧实现在回调里才第一次写 insets.top / sys.isDark，导致页面首帧读不到值：
    // 顶部内容被状态栏压住（深链/沉浸式下表现为“先重合、再跳一下”），深色模式首帧闪白。
    let windowClass: window.Window | null = null;
    try {
      windowClass = windowStage.getMainWindowSync();
    } catch (err) {
      this.logError('getMainWindowSync exception', err);
    }

    if (windowClass !== null) {
      this.contentReady = false;
      this.webTheme = 'system';
      // Unbind callbacks from the previous window before replacing the field;
      // otherwise detachWindowListeners() would only see the new window.
      this.detachWindowListeners();
      this.mainWindow = windowClass;
      this.subscribeWindowStageEvents(windowStage);
      this.backgroundDark = undefined;
      // 纯读取、不产生同步 IPC 的部分（尺寸 / 深浅色 / 安全区）在 loadContent 之前完成；
      // 写系统栏样式等会同步 IPC 的部分延后到 loadContent 回调里，避免拉长首帧关键路径。
      this.publishWindowSize(windowClass);
      this.publishDarkMode();
      this.queueWindowChromeReapply();
      this.publishAvoidAreaInsets(windowClass);
      this.subscribeWindowListeners(windowClass);
      this.applyImmersiveLayout(windowClass);
      // 窗口装饰（标题栏）必须在首帧之前关掉：
      // 它由系统绘制在状态栏那一行，与状态栏图标重叠；如果等到 loadContent 回调再关，
      // 用户会先看到一帧"应用名 + 页面标题 + 时间电量"叠在一起的画面。
      this.applyWindowDecoration(windowClass);
    }

    this.invalidateContentLoad();
    this.loadIndexContent(windowStage, windowClass, this.contentLoadEpoch, 0);
  }

  private loadIndexContent(windowStage: window.WindowStage, windowClass: window.Window | null,
    epoch: number, attempt: number): void {
    let settled: boolean = false;
    try {
      windowStage.loadContent('pages/Index', (err: BusinessError) => {
        settled = true;
        if (epoch !== this.contentLoadEpoch) {
          return;
        }
        if (err && err.code) {
          this.retryIndexContent(windowStage, windowClass, epoch, attempt, err.code);
          return;
        }
        appLogger.info('EntryAbility', 'redacted diagnostic');
        if (windowClass === null || windowClass !== this.mainWindow) {
          return;
        }
        this.contentReady = true;
        // 页面已加载：系统栏样式这类较重的同步 IPC 放在这里，不占首帧关键路径
        this.applyChromeAfterContent(windowClass);
        this.queueWindowChromeReapply();
        this.showRestoreNotice();
      });
    } catch (err) {
      // A synchronous throw normally means the callback never runs; if it already ran, it owns the outcome.
      if (!settled && epoch === this.contentLoadEpoch) {
        const code: number = typeof (err as BusinessError).code === 'number' ? (err as BusinessError).code : -1;
        this.retryIndexContent(windowStage, windowClass, epoch, attempt, code);
      }
    }
  }

  private retryIndexContent(windowStage: window.WindowStage, windowClass: window.Window | null,
    epoch: number, attempt: number, code: number): void {
    if (attempt >= LOAD_CONTENT_RETRY_DELAYS_MS.length) {
      appLogger.error('EntryAbility', 'loadContent failed code=' + code.toString() + ' attempts='
        + (attempt + 1).toString() + '; ending ability');
      try {
        this.context.terminateSelf().catch((err: BusinessError) => {
          this.logError('terminateSelf failed', err);
        });
      } catch (err) {
        this.logError('terminateSelf exception', err);
      }
      return;
    }
    const delayMs: number = LOAD_CONTENT_RETRY_DELAYS_MS[attempt];
    appLogger.warn('EntryAbility', 'loadContent failed code=' + code.toString() + '; retry in '
      + delayMs.toString() + 'ms');
    this.contentRetryTimer = setTimeout((): void => {
      this.contentRetryTimer = -1;
      if (epoch === this.contentLoadEpoch) {
        this.loadIndexContent(windowStage, windowClass, epoch, attempt + 1);
      }
    }, delayMs);
  }

  /** Cancels a pending loadContent retry and makes every in-flight callback stale. */
  private invalidateContentLoad(): void {
    this.contentLoadEpoch++;
    if (this.contentRetryTimer !== -1) {
      clearTimeout(this.contentRetryTimer);
      this.contentRetryTimer = -1;
    }
  }

  /** One toast per set-aside restore, deferred until Index content can host it. */
  private showRestoreNotice(): void {
    const win: window.Window | null = this.mainWindow;
    if (!this.restoreNoticePending || !this.contentReady || win === null) {
      return;
    }
    this.restoreNoticePending = false;
    try {
      win.getUIContext().getPromptAction().showToast(
        systemToastOptions(RESTORE_REJECTED_NOTICE, RESTORE_REJECTED_TOAST_MS));
    } catch (err) {
      this.logError('restore notice toast exception', err);
    }
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    appLogger.info('EntryAbility', 'redacted diagnostic');
    const mode = newConfig.colorMode;
    if (mode !== ConfigurationConstant.ColorMode.COLOR_MODE_DARK &&
      mode !== ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT) {
      return;
    }
    const isDark: boolean = mode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    if (AppStorage.get<boolean>('sys.isDark') !== isDark) {
      AppStorage.setOrCreate('sys.isDark', isDark);
    }
    // 系统栏可能被系统重置，即使布尔值没有变化也必须重写。
    this.queueWindowChromeReapply();
  }

  private queueWindowChromeReapply(): void {
    this.chromeEpoch++;
    this.reapplyWindowChrome(this.chromeEpoch);
  }

  private reapplyWindowChrome(epoch: number): void {
    if (epoch !== this.chromeEpoch) {
      return;
    }
    this.syncWindowTheme(true);
  }

  private syncWindowTheme(force: boolean): void {
    const dark: boolean = this.webTheme === 'dark' ||
      (this.webTheme === 'system' && AppStorage.get<boolean>('sys.isDark') === true);
    const changed: boolean = AppStorage.get<boolean>(WEB_DARK_MODE) !== dark;
    if (changed) {
      AppStorage.setOrCreate(WEB_DARK_MODE, dark);
    }
    const win: window.Window | null = this.mainWindow;
    if (win !== null && this.contentReady) {
      const cover: boolean = AppStorage.get<boolean>(STATUS_BAR_OVERLAY_COVERS_KEY) === true;
      const coverDark: boolean = AppStorage.get<boolean>(STATUS_BAR_OVERLAY_DARK_KEY) === true;
      const chromeDark: boolean = resolveChromeDark(dark, cover, coverDark);
      if (this.backgroundDark !== chromeDark || force) {
        this.applyWindowBackground(win, chromeDark);
        this.backgroundDark = chromeDark;
      }
      this.applySystemBarStyle(win, chromeDark);
    }
  }

  onWindowStageDestroy(): void {
    appLogger.info('EntryAbility', 'redacted diagnostic');
    // 注销全部窗口监听，避免重复进入时监听器累积
    this.invalidateContentLoad();
    this.detachWindowListeners();
    this.detachWindowStageListener();
    this.systemBarWriter.invalidate();
    this.mainWindow = null;
    this.mainWindowStage = null;
    this.contentReady = false;
  }

  onForeground(): void {
    appLogger.info('EntryAbility', 'redacted diagnostic');
    try {
      webview.WebviewController.resumeAllTimers();
    } catch (err) {
      this.logError('resume WebView timers exception', err);
    } finally {
      this.webTimersPausedByAbility = false;
    }
    this.transientTail.cancel();
    // 长时任务的申请/释放由 AppCoordinator 统一管理（onPageShow/onPageHide +
    // disposeShared），Ability 层不再直接持有 BackgroundKeeper：
    // 页面若在后台被销毁/重建，coordinator 的 onPageShow 仍会无条件释放。
    if (this.contentReady) {
      this.refreshForegroundAvoidArea();
      this.publishDarkMode();
      this.queueWindowChromeReapply();
    }
    AppStorage.setOrCreate(APP_FOREGROUND_KEY, true);
  }

  private subscribeWindowStageEvents(windowStage: window.WindowStage): void {
    this.detachWindowStageListener();
    const callback: (event: window.WindowStageEventType) => void =
      (event: window.WindowStageEventType): void => {
        if (event === window.WindowStageEventType.ACTIVE ||
          event === window.WindowStageEventType.SHOWN) {
          this.refreshForegroundAvoidArea();
        }
      };
    try {
      windowStage.on('windowStageEvent', callback);
      this.mainWindowStage = windowStage;
      this.onWindowStageEventCallback = callback;
    } catch (err) {
      this.logError('windowStageEvent subscribe exception', err);
    }
  }

  private detachWindowStageListener(): void {
    const stage: window.WindowStage | null = this.mainWindowStage;
    const callback: ((event: window.WindowStageEventType) => void) | null =
      this.onWindowStageEventCallback;
    if (stage !== null && callback !== null) {
      try {
        stage.off('windowStageEvent', callback);
      } catch (err) {
        this.logError('windowStageEvent unsubscribe exception', err);
      }
    }
    this.mainWindowStage = null;
    this.onWindowStageEventCallback = null;
  }

  private refreshForegroundAvoidArea(): void {
    const windowClass: window.Window | null = this.mainWindow;
    if (windowClass !== null) {
      this.publishAvoidAreaInsets(windowClass);
    }
  }

  onBackground(): void {
    appLogger.info('EntryAbility', 'redacted diagnostic');
    AppStorage.setOrCreate(APP_FOREGROUND_KEY, false);
    const coordinator: AppCoordinator | null = AppCoordinator.peekShared();
    let transferActive: boolean | undefined = undefined;
    let transientWork: boolean | undefined = undefined;
    if (coordinator !== null) {
      const snapshot: AppUiSnapshot = coordinator.getSnapshot();
      transferActive = snapshot.downloadState.visible || snapshot.downloadState.isDownloading;
      transientWork = coordinator.hasTransientTailWork();
    }
    const storedActivity: WebTimerActivityState | undefined =
      AppStorage.get<WebTimerActivityState>(WEB_TIMER_ACTIVITY_STATE_KEY);
    const gate: WebTimerBackgroundGate = {
      appIsBackground: AppStorage.get<boolean>(APP_FOREGROUND_KEY) === false,
      busySignal: AppStorage.get<boolean>(WEB_TIMER_BACKGROUND_BUSY_KEY),
      activityState: storedActivity ?? 'unknown',
      pickerActive: AppStorage.get<boolean>(WEB_TIMER_PICKER_ACTIVE_KEY),
      transferActive: transferActive,
      backgroundRetention: AppStorage.get<boolean>(DEFER_INACTIVE_BACKGROUND_KEY),
      transientWork: transientWork
    };
    if (shouldPauseWebTimers(gate) && !this.webTimersPausedByAbility) {
      try {
        webview.WebviewController.pauseAllTimers();
        this.webTimersPausedByAbility = true;
      } catch (err) {
        this.logError('pause WebView timers exception', err);
      }
    }
    this.transientTail.onBackground((): boolean => {
      return AppStorage.get<boolean>(APP_FOREGROUND_KEY) === false &&
        AppCoordinator.peekShared()?.hasTransientTailWork() === true;
    });
    // 窗口监听也保持不动：回到前台时系统会重新上报 avoidArea/size，
    // 提前注销反而会让回前台首帧拿不到最新安全区。
  }

  onSaveState(reason: AbilityConstant.StateType, wantParam: Record<string, Object>): AbilityConstant.OnSaveResult {
    // No route, draft, pixels, account/session data or credentials are exported.
    if (reason !== AbilityConstant.StateType.APP_RECOVERY) { return AbilityConstant.OnSaveResult.ALL_REJECT; }
    wantParam['wave3Schema'] = 1;
    wantParam['pageStack'] = '';
    return AbilityConstant.OnSaveResult.RECOVERY_AGREE;
  }

  /** UIAbility fallback shares the module-level AbilityStage trim bridge. */
  onMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    AppCoordinator.dispatchMemoryLevel(level);
  }

  /** Device A/B via aa start --ps highRefreshRequests system-default|adaptive
   * and --ps deferInactiveOnBackground 1|0. Never persisted. */
  private applyWave3Flags(want: Want): void {
    if (AppStorage.get<boolean>(DEFER_INACTIVE_BACKGROUND_KEY) === undefined) {
      AppStorage.setOrCreate(DEFER_INACTIVE_BACKGROUND_KEY, false);
    }
    const params: Record<string, Object> | undefined = want.parameters;
    if (params === undefined) { return; }
    const refresh: string = params['highRefreshRequests']?.toString() ?? '';
    if (refresh === 'adaptive' || refresh === 'system-default') {
      AppStorage.setOrCreate(HIGH_REFRESH_REQUESTS_KEY, refresh);
    }
    const defer: string = params['deferInactiveOnBackground']?.toString() ?? '';
    if (defer === '1' || defer === '0') { AppStorage.setOrCreate(DEFER_INACTIVE_BACKGROUND_KEY, defer === '1'); }
  }

  /** Reads the benchMode launch parameter ('' when absent, '1' / '0' otherwise). */
  private readBenchModeParam(want: Want): string {
    const wantParams: Record<string, Object> | undefined = want.parameters;
    if (wantParams === undefined) {
      return '';
    }
    const rawBench: Object | undefined = wantParams['benchMode'];
    if (rawBench === undefined) {
      return '';
    }
    const text: string = rawBench.toString();
    return text === '1' ? '1' : '0';
  }

  /**
   * Monotonic anchor for the shared coordinator's startup timeline.
   * MyAbilityStage.onCreate() always runs first and publishes the real
   * process-entry timestamp; the ability's own clock is the fallback.
   */
  private resolveLaunchAnchorMs(): number {
    try {
      const stageAtMs: number | undefined = AppStorage.get<number>(STAGE_STARTED_AT_MS);
      if (stageAtMs !== undefined && Number.isFinite(stageAtMs) && stageAtMs > 0) {
        return stageAtMs;
      }
    } catch (err) {
      // Non-UI harness: fall through to the local clock.
    }
    return Date.now();
  }

  // 解析 want 中的深链 URL，仅接受允许域名列表内的 https 链接
  private extractUrlFromWant(want: Want): string {
    let uri: string = want.uri ?? '';
    const host: string = strictHttpsHost(uri);
    if (host.length > 0 && ALLOWED_DEEP_LINK_HOSTS.includes(host)) {
      return uri;
    }
    return '';
  }

  /** Validate and serialize the notification WantAgent contract for Index. */
  private extractNotificationRoute(want: Want): string {
    const params: Record<string, Object> | undefined = want.parameters;
    if (params === undefined) { return ''; }
    const profileId: string = params['chatgpt.profileId']?.toString() ?? '';
    const sessionId: string = params['chatgpt.sessionId']?.toString() ?? '';
    const url: string = params['chatgpt.url']?.toString() ?? '';
    const action: string = params['chatgpt.action']?.toString() ?? '';
    const rawNotificationId: Object | undefined = params['chatgpt.notificationId'];
    const rawNonce: Object | undefined = params['chatgpt.nonce'];
    if (profileId.length === 0 || profileId.length > 128 || sessionId.length === 0 || sessionId.length > 256 ||
      action !== 'open' || rawNotificationId === undefined || rawNonce === undefined) { return ''; }
    const notificationId: number = Number(rawNotificationId.toString());
    const nonce: number = Number(rawNonce.toString());
    if (!Number.isInteger(notificationId) || notificationId <= 0 || notificationId > MAX_NOTIFICATION_ID ||
      !Number.isInteger(nonce) || nonce <= 0 || nonce > MAX_SAFE_NONCE) { return ''; }
    const host: string = strictHttpsHost(url);
    if (host.length === 0 || !ALLOWED_DEEP_LINK_HOSTS.includes(host)) { return ''; }
    const route: NotificationRoute = { profileId: profileId, sessionId: sessionId, url: url,
      notificationId: notificationId, action: action, nonce: nonce };
    return serializeNotificationRoute(route);
  }

  private publishNotificationRoute(want: Want): void {
    const routeJson: string = this.extractNotificationRoute(want);
    if (routeJson.length > 0) { AppStorage.setOrCreate(NOTIFICATION_ROUTE_KEY, routeJson); }
  }

  // ==================== 首帧前（loadContent 之前）发布的 AppStorage 契约 ====================
  // 单位契约：'insets.top' / 'insets.bottom' / 'win.widthPx' / 'win.heightPx' 全部是物理像素 px（Index 侧用 px2vp 换算）

  // 窗口宽高（px）。窗口宽高决定 Index 侧 UA（移动/桌面）判定，必须首帧前进 AppStorage
  private publishWindowSize(windowClass: window.Window): void {
    try {
      let rect: window.Rect = windowClass.getWindowProperties().windowRect;
      this.writeSize(rect.width, rect.height);
    } catch (err) {
      this.logError('getWindowProperties exception', err);
    }
  }

  // 深浅色。Index 页 aboutToAppear 里用它决定 Web 底色（深色启动白闪的根因就是这里写晚了）
  private publishDarkMode(): void {
    let isDark: boolean = this.resolveIsDarkMode();
    let previous: boolean | undefined = AppStorage.get<boolean>('sys.isDark');
    if (previous !== isDark) {
      AppStorage.setOrCreate('sys.isDark', isDark);
    }
  }

  // 安全区 insets（px）。关心两个值：
  // - 顶部(TYPE_SYSTEM.topRect)：状态栏高度，页面据此让位，避免网页顶栏与系统状态栏重叠；
  // - 底部(TYPE_NAVIGATION_INDICATOR / TYPE_SYSTEM.bottomRect)：作为兜底写入，页面当前只避让顶部。
  // 关键：顶部必须"永远写一个大于 0 的值"。部分设备在窗口还没完成布局、旋转过程中、
  // 或手持姿态下 topRect 会返回 0；这种情况下直接写 0，页面就会整块钻到状态栏下面（重叠）。
  // 因此 0 视为"暂时取不到"，改用上一次的有效值，再退回固定兜底高度；只有拿到真实值才覆盖。
  private publishAvoidAreaInsets(windowClass: window.Window): void {
    try {
      let systemArea: window.AvoidArea = windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      let top: number = systemArea.topRect.height;
      this.writeTopInset(top);
      let bottom: number = systemArea.bottomRect.height;
      if (bottom > 0) {
        this.writeBottomInset(bottom);
      }
    } catch (err) {
      this.logError('getWindowAvoidArea TYPE_SYSTEM exception', err);
      // 读取异常时也要保证页面有一个可用的顶部安全区（否则就是状态栏重叠）
      this.writeTopInset(FALLBACK_STATUS_BAR_PX);
    }
    try {
      let indicatorArea: window.AvoidArea =
        windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      let bottom: number = indicatorArea.bottomRect.height;
      if (bottom > 0) {
        this.writeBottomInset(bottom);
      }
    } catch (err) {
      this.logError('getWindowAvoidArea TYPE_NAVIGATION_INDICATOR exception', err);
    }
  }

  // 顶部安全区统一入口：px <= 0 表示"暂时取不到"，用固定兜底值顶上；真实值到达后覆盖。
  // 值没变就不写 AppStorage，避免通知扩散到页面。
  private writeTopInset(px: number): void {
    let top: number = px > 0 ? px : FALLBACK_STATUS_BAR_PX;
    if (top === this.publishedTop) {
      return;
    }
    this.publishedTop = top;
    AppStorage.setOrCreate('insets.top', top);
  }

  private writeBottomInset(px: number): void {
    if (px === this.publishedBottom) {
      return;
    }
    this.publishedBottom = px;
    AppStorage.setOrCreate('insets.bottom', px);
  }

  // 值没变就不写，避免 AppStorage 通知扩散到所有 @StorageProp 订阅者
  private writeSize(width: number, height: number): void {
    if (width === this.publishedWidth && height === this.publishedHeight) {
      return;
    }
    this.publishedWidth = width;
    this.publishedHeight = height;
    AppStorage.setOrCreate('win.widthPx', width);
    AppStorage.setOrCreate('win.heightPx', height);
  }

  /**
   * 软键盘高度（px）。负值/非法样本按 0 处理；值没变不写。
   * EdgeControlPill 独立订阅 'ime.heightPx' 并换算为 vp。
   */
  private writeImeHeight(px: number): void {
    let height: number = (Number.isFinite(px) && px > 0) ? px : 0;
    if (height === this.publishedImeHeightPx) {
      return;
    }
    this.publishedImeHeightPx = height;
    AppStorage.setOrCreate('ime.heightPx', height);
  }

  // ==================== 监听器：具名回调 + 精确注销 ====================

  private subscribeWindowListeners(windowClass: window.Window): void {
    // 先注销旧监听，保证重复进入时不重复订阅
    this.detachWindowListeners();

    let avoidAreaCb: (data: window.AvoidAreaOptions) => void = (data: window.AvoidAreaOptions): void => {
      // 旋转/分屏/折叠态变化时也会上报，此时 topRect 可能短暂为 0；统一走 writeXxxInset，
      // 由它们把 0 解释为"暂时取不到"并保留上一次的有效值，页面不会突然失去顶部避让。
      if (data.type === window.AvoidAreaType.TYPE_SYSTEM) {
        this.writeTopInset(data.area.topRect.height);
        let bottom: number = data.area.bottomRect.height;
        if (bottom > 0) {
          this.writeBottomInset(bottom);
        }
      } else if (data.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
        let bottom: number = data.area.bottomRect.height;
        if (bottom > 0) {
          this.writeBottomInset(bottom);
        }
      } else if (data.type === window.AvoidAreaType.TYPE_KEYBOARD) {
        // 键盘候选条/表情面板的高度变化有时只走 avoidAreaChange，不再触发
        // keyboardHeightChange；两个信号都写同一个去重入口，重复样本零成本。
        this.writeImeHeight(data.area.bottomRect.height);
      }
    };
    let sizeCb: (size: window.Size) => void = (size: window.Size): void => {
      this.writeSize(size.width, size.height);
    };
    // 软键盘高度只用于抬升浮窗，不参与根页面布局。
    let keyboardCb: (heightPx: number) => void = (heightPx: number): void => {
      this.writeImeHeight(heightPx);
    };

    try {
      windowClass.on('avoidAreaChange', avoidAreaCb);
      this.onAvoidAreaChangeCallback = avoidAreaCb;
    } catch (err) {
      this.logError('avoidAreaChange subscribe exception', err);
    }
    try {
      windowClass.on('windowSizeChange', sizeCb);
      this.onWindowSizeChangeCallback = sizeCb;
    } catch (err) {
      this.logError('windowSizeChange subscribe exception', err);
    }
    try {
      windowClass.on('keyboardHeightChange', keyboardCb);
      this.onKeyboardHeightChangeCallback = keyboardCb;
    } catch (err) {
      this.logError('keyboardHeightChange subscribe exception', err);
    }
  }

  private detachWindowListeners(): void {
    let windowClass: window.Window | null = this.mainWindow;
    if (windowClass === null) {
      this.onAvoidAreaChangeCallback = null;
      this.onWindowSizeChangeCallback = null;
      this.onKeyboardHeightChangeCallback = null;
      return;
    }
    let avoidAreaCb: ((data: window.AvoidAreaOptions) => void) | null = this.onAvoidAreaChangeCallback;
    if (avoidAreaCb !== null) {
      try {
        windowClass.off('avoidAreaChange', avoidAreaCb);
      } catch (err) {
        this.logError('avoidAreaChange unsubscribe exception', err);
      }
      this.onAvoidAreaChangeCallback = null;
    }
    let sizeCb: ((size: window.Size) => void) | null = this.onWindowSizeChangeCallback;
    if (sizeCb !== null) {
      try {
        windowClass.off('windowSizeChange', sizeCb);
      } catch (err) {
        this.logError('windowSizeChange unsubscribe exception', err);
      }
      this.onWindowSizeChangeCallback = null;
    }
    let keyboardCb: ((heightPx: number) => void) | null = this.onKeyboardHeightChangeCallback;
    if (keyboardCb !== null) {
      try {
        windowClass.off('keyboardHeightChange', keyboardCb);
      } catch (err) {
        this.logError('keyboardHeightChange unsubscribe exception', err);
      }
      this.onKeyboardHeightChangeCallback = null;
    }
  }

  // ==================== 沉浸式布局（loadContent 之前，纯下发，不阻塞首帧） ====================

  // 沉浸式布局：让内容延伸到状态栏/导航条下，配合 Index 侧 expandSafeArea + insets 避让达到原有效果。
  // 注意：window.Window.setWindowLayoutFullScreen 在新的 SDK 中并未废弃（废弃的是 API 9 的全局
  // window.setWindowLayoutFullScreen），因此保留该调用，观感与原来一致。
  private applyImmersiveLayout(windowClass: window.Window): void {
    try {
      windowClass.setWindowLayoutFullScreen(true).catch((err: BusinessError) => {
        this.logError('setWindowLayoutFullScreen failed', err);
      });
    } catch (err) {
      this.logError('setWindowLayoutFullScreen exception', err);
    }
    this.showStatusBar(windowClass);
  }

  // 明确要求系统状态栏"显示"（顶部时间/电量/信号那一条）。
  //
  // 【背景】此前这里曾调用 setSpecificSystemBarEnabled('status', false) 去隐藏状态栏，
  // 目的是消除"网页顶栏被状态栏压住"的重叠感 —— 但那是**方向错了**：
  // 用户要保留状态栏（看时间电量），只是不希望网页内容跑到它下面去。
  // 已改回 true：状态栏正常显示，网页内容通过安全区避让让出它的高度（见 Index 的顶部安全区处理）。
  //
  // 显式传 true 而不是"删掉不调用"：如果系统或其他代码路径改过这个开关，
  // 这里主动恢复可以保证进入本应用时状态栏一定是显示的。
  //
  // 该 API 属于 SystemCapability.Window.SessionManager，部分设备（如 2in1）不生效；
  // 失败只降级为"维持系统默认（通常就是显示）"，不影响任何功能。
  private showStatusBar(windowClass: window.Window): void {
    try {
      windowClass.setSpecificSystemBarEnabled('status', true, false).catch((err: BusinessError) => {
        this.logError('show status bar failed', err);
      });
    } catch (err) {
      this.logError('show status bar exception', err);
    }
  }

  // ==================== 页面内容加载完成后再做（不占首帧关键路径） ====================

  // 标题栏装饰：隐藏系统绘制的窗口标题栏。
  //
  // 【原实现的错误假设】这里曾写着"仅 2in1（PC）需要；手机/平板调用无意义"，于是手机上直接 return。
  // 但真机实测（Pura 80 Ultra / API 26）证明这个假设是错的：
  //   截图显示状态栏那一行同时出现【应用名「北矿课业」+ 系统时间 14:32 + 页面标题「聊天」】三样东西叠在一起，
  //   其中"应用名 + 页面标题"正是系统窗口装饰（window decor）画出来的，它占据 y≈63~112 这段区域，
  //   与状态栏（y≈64~112）完全重叠 —— 这才是用户看到的"顶栏冲突/重叠"的真正来源，
  //   而不是网页内容跑到状态栏下面（UI 树已证明网页顶栏在 y=133 以下是干净的）。
  //
  // 修法：不再按设备类型跳过，所有设备都尝试隐藏窗口装饰。
  // setWindowDecorHeight 只在 2in1 有意义（其合法区间 [37,112] vp），仍按设备类型限制；
  // 两个调用都各自 try/catch —— 不支持的设备上失败只记日志，不影响启动与任何功能。
  private applyWindowDecoration(windowClass: window.Window): void {
    try {
      windowClass.setWindowDecorVisible(false);
    } catch (err) {
      this.logError('setWindowDecorVisible exception', err);
    }
    // 仅 2in1 需要且能设置装饰高度
    if (deviceInfo.deviceType !== '2in1') {
      return;
    }
    try {
      windowClass.setWindowDecorHeight(40);
    } catch (err) {
      this.logError('setWindowDecorHeight exception', err);
    }
  }

  private applyChromeAfterContent(windowClass: window.Window): void {
    this.queueWindowChromeReapply();

    // 保持根布局尺寸和顶部位置，避免 ArkUI 随键盘缩放 Web Surface。
    // 网页由 ArkWeb 避让，bindSheet 沿用各自的键盘策略。
    try {
      windowClass.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.NONE);
    } catch (err) {
      this.logError('setKeyboardAvoidMode exception', err);
    }
  }

  // 窗口背景与状态栏下方的 Web 容器保持一致。
  private applyWindowBackground(windowClass: window.Window, isDark: boolean): void {
    try {
      windowClass.setWindowBackgroundColor(isDark ? '#000000' : '#FFFFFF');
    } catch (err) {
      this.logError('setWindowBackgroundColor exception', err);
    }
  }

  // 系统栏透明，前景色跟随深浅色。
  // 原实现用的是已废弃的 callback 重载（'setWindowSystemBarProperties' has been deprecated），
  // 改用 Promise 重载（SDK 中未标注废弃）；该 API 对 2in1 不生效，故 2in1 上跳过以避免无效 IPC 与 WARN。
  private applySystemBarStyle(windowClass: window.Window, isDark: boolean): void {
    if (deviceInfo.deviceType === '2in1') {
      return;
    }
    this.systemBarWriter.request(windowClass, isDark);
  }

  // 未显式设置时跟随系统；Configuration 文档标注默认浅色，故仅 DARK 视为深色
  private resolveIsDarkMode(): boolean {
    let config: Configuration = this.context.config;
    return config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
  }

  // 统一异常处理：console 只保留该模块的 hilog 日志，避免 JSON.stringify 在循环引用错误上二次抛异常
  private logError(message: string, err: Object | BusinessError): void {
    appLogger.error('EntryAbility', 'redacted diagnostic');
  }
}
