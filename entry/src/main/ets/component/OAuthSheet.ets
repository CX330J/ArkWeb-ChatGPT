import { webview } from '@kit.ArkWeb';
import { getThemePalette, ThemePalette, RADIUS_INPUT, SPACE_MD, SPACE_SM, SPACE_XS } from './DesignTokens';

import { AppCoordinator, AppUiSnapshot } from '../app/AppCoordinator';
import { strictHttpsHost } from '../app/WebSecurityPolicy';
import { WebEgressGate } from '../proxy/core/WebEgressGate';
import { appLogger } from '../core/logging/SafeLogger';
import { buildFingerprintDocumentStartScript } from '../fingerprint/FingerprintScriptBuilder';
import { buildArkWebUserAgentMetadata } from '../fingerprint/FingerprintGenerator';

/**
 * 保留原项目的纯网页半屏预览，新窗口由宿主预先关联 controller。
 *
 * HarmonyOS 7 沉浸光感改造：在 <Web> 上方加一条 44vp 玻璃顶栏，展示
 * 锁形图标 + 当前域名/页面标题 + 2vp 细进度条 + 刷新/关闭按钮，
 * 让第三方 SSO 登录页也有原生 HarmonyOS 的观感。
 * 对外接口（targetUrl / isDark / controller / 三个回调）保持 100% 不变。
 */
@Component
export struct OAuthSheet {
  @Prop @Watch('onTargetUrlChanged') targetUrl: string = '';
  @Prop isDark: boolean = false;
  controller: webview.WebviewController = new webview.WebviewController();
  onSheetWebAttached: (controller: webview.WebviewController) => void = () => {};
  onSheetClosed: () => void = () => {};
  onRequestClose: () => void = () => {};

  @State private progress: number = 0;
  @State private pageTitle: string = '';
  @State private host: string = '';
  private attached: boolean = false;
  private disposed: boolean = false;
  private unsubscribe: (() => void) | null = null;
  private profileKey: string = '';
  private pendingUrl: string = '';
  private acceptLanguage: string = 'en-US,en;q=0.9';
  @State private gateReady: boolean = false;
  @State private incognito: boolean = true;
  @State private startScripts: Array<ScriptItem> = [];

  private onSnapshot(snap: AppUiSnapshot): void {
    if (this.disposed) { return; }
    if (this.profileKey.length > 0 && this.profileKey !== snap.webMountKey) {
      this.disposed = true;
      this.gateReady = false;
      this.stopPage();
      this.onRequestClose();
      return;
    }
    if (this.profileKey.length === 0) {
      this.profileKey = snap.webMountKey;
      this.incognito = snap.activeProfile.isIncognito;
      this.acceptLanguage = snap.activeProfile.fingerprint.acceptLanguage;
      // Never copy pending localStorage restore scripts into a third-party origin.
      this.startScripts = [{ script: buildFingerprintDocumentStartScript(snap.activeProfile.fingerprint),
        scriptRules: ['*'] }];
    }
    const wasLoadable: boolean = this.gateReady && this.canLoad();
    this.gateReady = snap.proxyGateReady && WebEgressGate.isProtected() && WebEgressGate.isOpen();
    if (!this.gateReady) { this.stopPage(); }
    if (!wasLoadable && this.canLoad() && this.pendingUrl.length > 0) {
      this.loadTarget(this.pendingUrl);
    }
  }

  private canLoad(): boolean {
    if (this.disposed) { return false; }
    const coordinator: AppCoordinator | null = AppCoordinator.peekShared();
    return coordinator !== null && coordinator.getSnapshot().webMountKey === this.profileKey &&
      coordinator.getSnapshot().proxyGateReady && WebEgressGate.isProtected() && WebEgressGate.isOpen();
  }

  private stopPage(): void {
    if (!this.attached) { return; }
    try { this.controller.stop(); } catch (err) { appLogger.warn('OAuthSheet', 'stop failed'); }
  }

  private loadTarget(target: string): void {
    if (strictHttpsHost(target).length === 0) { return; }
    if (!this.attached || !this.canLoad()) { this.pendingUrl = target; return; }
    try {
      this.pendingUrl = '';
      this.controller.loadUrl(target, [{ headerKey: 'Accept-Language', headerValue: this.acceptLanguage }]);
    } catch (err) { appLogger.warn('OAuthSheet', 'load failed'); }
  }

  private blockedResponse(): WebResourceResponse {
    const response: WebResourceResponse = new WebResourceResponse();
    response.setResponseCode(403);
    response.setReasonMessage('Forbidden');
    response.setResponseMimeType('text/plain');
    response.setResponseEncoding('utf-8');
    response.setResponseData('');
    response.setResponseHeader([{ headerKey: 'Cache-Control', headerValue: 'no-store' }]);
    response.setResponseIsReady(true);
    return response;
  }

  aboutToAppear(): void {
    this.host = strictHttpsHost(this.targetUrl);
    const coordinator: AppCoordinator | null = AppCoordinator.peekShared();
    if (coordinator !== null) {
      this.unsubscribe = coordinator.subscribe((snap: AppUiSnapshot): void => this.onSnapshot(snap));
    }
  }

  aboutToDisappear(): void {
    this.disposed = true;
    if (this.unsubscribe !== null) { this.unsubscribe(); this.unsubscribe = null; }
    this.stopPage();
    if (this.attached) {
      try {
        const cacheOptions: webview.BackForwardCacheOptions = new webview.BackForwardCacheOptions();
        cacheOptions.size = 0;
        cacheOptions.timeToLive = 0;
        this.controller.setBackForwardCacheOptions(cacheOptions);
      } catch (err) { appLogger.warn('OAuthSheet', 'cache cleanup failed'); }
      try {
        this.controller.loadUrl('about:blank');
      } catch (err) { appLogger.warn('OAuthSheet', 'blank navigation failed'); }
    }
    this.attached = false;
    this.onSheetClosed();
  }

  private onTargetUrlChanged(): void {
    this.host = strictHttpsHost(this.targetUrl);
  }

  private palette(): ThemePalette {
    return getThemePalette(this.isDark);
  }

  private reloadPage(): void {
    if (!this.attached || !this.canLoad()) {
      return;
    }
    if (this.pendingUrl.length > 0) { this.loadTarget(this.pendingUrl); return; }
    try {
      this.controller.refresh();
    } catch (err) {
      appLogger.warn('OAuthSheet', 'refresh failed');
    }
  }

  @Builder
  private topBarIcon(icon: Resource, label: string, action: () => void) {
    Button({ type: ButtonType.Circle, stateEffect: true }) {
      SymbolGlyph(icon)
        .fontSize(14)
        .fontColor([this.palette().textSecondary])
    }
    .width(32)
    .height(32)
    .backgroundColor(this.palette().inputBg)
    .onClick(action)
    .accessibilityText(label)
  }

  @Builder
  private glassTopBar() {
    Row({ space: SPACE_SM }) {
      Stack() {
        SymbolGlyph($r('sys.symbol.lock'))
          .fontSize(14)
          .fontColor([this.palette().accent])
      }
      .width(28)
      .height(28)
      .backgroundColor(this.palette().accentSoft)
      .borderRadius(RADIUS_INPUT)

      Column({ space: 1 }) {
        Text(this.host.length > 0 ? this.host : '安全登录')
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.palette().textPrimary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.pageTitle.length > 0) {
          Text(this.pageTitle)
            .fontSize(9)
            .fontColor(this.palette().textMuted)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      this.topBarIcon($r('sys.symbol.arrow_clockwise'), '刷新登录页面', () => this.reloadPage())
      this.topBarIcon($r('sys.symbol.xmark'), '关闭登录页面', () => this.onRequestClose())
    }
    .width('100%')
    .height(44)
    .padding({ left: SPACE_MD, right: SPACE_XS, top: SPACE_XS, bottom: SPACE_XS })
    .backgroundColor(this.palette().glassCardBg)
    .border({ width: { bottom: 1 }, color: this.palette().glassBorder })
  }

  build() {
    Column() {
      this.glassTopBar()
      if (!this.gateReady) {
        Text('代理未就绪，已拦截直连；就绪后请刷新登录页面')
          .fontSize(12).fontColor(this.palette().textPrimary)
          .padding(SPACE_MD).width('100%').backgroundColor(this.palette().inputBg)
      }
      Progress({ value: this.progress, total: 100, type: ProgressType.Linear })
        .width('100%')
        .height(2)
        .color(this.palette().accent)
        .backgroundColor(this.palette().inputBg)
        .style({ strokeWidth: 2 })
      Web({ src: '', controller: this.controller, incognitoMode: this.incognito, renderMode: RenderMode.ASYNC_RENDER })
        .enableMediaNetworkProxy(true)
        .optimizeParserBudget(true)
        .cacheMode(this.incognito ? CacheMode.None : CacheMode.Default)
        .overScrollMode(OverScrollMode.NEVER)
        .enableDrag(false)
        .javaScriptAccess(true).domStorageAccess(true).onlineImageAccess(true).imageAccess(true)
        .fileAccess(false).geolocationAccess(false)
        .darkMode(this.isDark ? WebDarkMode.On : WebDarkMode.Off).mixedMode(MixedMode.None)
        .runJavaScriptOnDocumentStart(this.startScripts)
        .backgroundColor(this.palette().canvasBg)
        .onControllerAttached(() => {
          this.attached = true;
          try {
            const coordinator: AppCoordinator | null = AppCoordinator.peekShared();
            if (coordinator === null) { this.stopPage(); return; }
            const snap: AppUiSnapshot = coordinator.getSnapshot();
            this.controller.setCustomUserAgent(snap.activeProfile.fingerprint.userAgent);
            this.controller.setUserAgentMetadata(snap.activeProfile.fingerprint.userAgent,
              buildArkWebUserAgentMetadata(snap.activeProfile.fingerprint));
          } catch (err) {
            appLogger.warn('OAuthSheet', 'identity setup failed');
            this.disposed = true;
            this.stopPage();
            this.onRequestClose();
            return;
          }
          this.onSheetWebAttached(this.controller);
          if (!this.canLoad()) { this.stopPage(); }
        })
        .multiWindowAccess(true).allowWindowOpenMethod(true)
        .onWindowNew((event) => {
          if (!event) { return; }
          // 二级链接在当前预览打开；及时完成 handler，释放发起页面。
          try { event.handler.setWebController(null); }
          catch (err) { appLogger.warn('OAuthSheet', 'popup handler release failed'); }
          this.loadTarget(event.targetUrl);
        })
        .onLoadIntercept((event) => {
          try {
            const target: string = event.data.getRequestUrl();
            if (this.disposed) { return target !== 'about:blank'; }
            if (strictHttpsHost(target).length === 0) { return true; }
            if (!this.canLoad()) { this.pendingUrl = target; this.gateReady = false; return true; }
            return false;
          } catch (err) { return true; }
        })
        .onInterceptRequest((event) => {
          if (!this.canLoad()) { return this.blockedResponse(); }
          return null;
        })
        .onWindowExit(() => this.onRequestClose())
        .onPermissionRequest((event: OnPermissionRequestEvent) => event.request.deny())
        .onPageBegin((event: OnPageBeginEvent) => {
          // 新页面开始加载：先清掉上一页标题，避免顶栏短暂显示旧标题。
          this.pageTitle = '';
          if (!this.canLoad() || strictHttpsHost(event.url).length === 0) {
            this.host = '';
            this.stopPage();
            return;
          }
          if (event.url.indexOf('http') === 0) {
            const nextHost: string = strictHttpsHost(event.url);
            if (nextHost.length > 0) {
              this.host = nextHost;
            }
          }
        })
        .onTitleReceive((event: OnTitleReceiveEvent) => {
          this.pageTitle = event.title ?? '';
        })
        .onProgressChange((event: OnProgressChangeEvent) => {
          this.progress = event.newProgress;
        })
        .width('100%')
        .layoutWeight(1)
    }.width('100%').height('100%').backgroundColor(this.palette().canvasBg)
  }
}
