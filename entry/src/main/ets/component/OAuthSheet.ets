import { webview } from '@kit.ArkWeb';
import { getThemePalette, ThemePalette, RADIUS_INPUT, SPACE_MD, SPACE_SM, SPACE_XS } from './DesignTokens';

/** Extracts the host from an http(s) URL without pulling in the URL kit. */
function extractHost(raw: string): string {
  let value: string = raw.trim();
  const schemeIndex: number = value.indexOf('://');
  if (schemeIndex >= 0) {
    value = value.substring(schemeIndex + 3);
  }
  const slashIndex: number = value.indexOf('/');
  if (slashIndex >= 0) {
    value = value.substring(0, slashIndex);
  }
  const queryIndex: number = value.indexOf('?');
  if (queryIndex >= 0) {
    value = value.substring(0, queryIndex);
  }
  return value;
}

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

  aboutToAppear(): void {
    this.host = extractHost(this.targetUrl);
  }

  aboutToDisappear(): void {
    if (this.attached) {
      try {
        this.controller.stop();
      } catch (err) {
        console.warn('停止预览失败:', JSON.stringify(err));
      }
    }
    this.attached = false;
    this.onSheetClosed();
  }

  private onTargetUrlChanged(): void {
    const nextHost: string = extractHost(this.targetUrl);
    if (nextHost.length > 0) {
      this.host = nextHost;
    }
  }

  private palette(): ThemePalette {
    return getThemePalette(this.isDark);
  }

  private reloadPage(): void {
    if (!this.attached) {
      return;
    }
    try {
      this.controller.refresh();
    } catch (err) {
      console.warn('刷新登录页失败:', JSON.stringify(err));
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
      Progress({ value: this.progress, total: 100, type: ProgressType.Linear })
        .width('100%')
        .height(2)
        .color(this.palette().accent)
        .backgroundColor(this.palette().inputBg)
        .style({ strokeWidth: 2 })
      Web({ src: '', controller: this.controller, renderMode: RenderMode.ASYNC_RENDER })
        .enableMediaNetworkProxy(true)
        .optimizeParserBudget(true)
        .cacheMode(CacheMode.Default)
        .overScrollMode(OverScrollMode.NEVER)
        .enableDrag(false)
        .javaScriptAccess(true).domStorageAccess(true).onlineImageAccess(true).imageAccess(true)
        .fileAccess(false).darkMode(WebDarkMode.Auto).mixedMode(MixedMode.Compatible)
        .backgroundColor(this.isDark ? '#171717' : '#FFFFFF')
        .onControllerAttached(() => {
          this.attached = true;
          this.onSheetWebAttached(this.controller);
        })
        .multiWindowAccess(true).allowWindowOpenMethod(true)
        .onWindowNew((event) => {
          if (!event) { return; }
          // 二级链接在当前预览打开；及时完成 handler，释放发起页面。
          event.handler.setWebController(null);
          if (/^https?:\/\//i.test(event.targetUrl)) { this.controller.loadUrl(event.targetUrl); }
        })
        .onWindowExit(() => this.onRequestClose())
        .onPermissionRequest((event: OnPermissionRequestEvent) => event.request.deny())
        .onPageBegin((event: OnPageBeginEvent) => {
          // 新页面开始加载：先清掉上一页标题，避免顶栏短暂显示旧标题。
          this.pageTitle = '';
          if (event.url.indexOf('http') === 0) {
            const nextHost: string = extractHost(event.url);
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
    }.width('100%').height('100%')
  }
}
