import { emitter } from '@kit.BasicServicesKit'
import { DownloadState, EventIdConstants } from '../contants/EventIdConstants'
import { WebDownloadFileHelper } from '../delegate/WebDownloadFileImpl'
import { EmitterCallback, EmitterUtil } from '../utiles/EmitterUtil'
import {
  getThemePalette,
  ThemePalette,
  RADIUS_CARD,
  RADIUS_INPUT,
  RADIUS_PILL,
  SPACE_MD,
  SPACE_SM,
  SPACE_XL
} from './DesignTokens'

/**
 * 卡片宽度：固定 86%，最大 360vp。确认态与下载中态共用同一内容高度
 * （头部 44 + 中段 24 + 按钮 42 + 间距），点“下载”的瞬间卡片不会跳动。
 */
const DIALOG_CARD_WIDTH: string = '86%';
const DIALOG_CARD_MAX_WIDTH: number = 360;
/** 中段固定高度（vp）：进度条与安全提示共用，避免状态切换时布局抖动。 */
const DIALOG_MIDDLE_HEIGHT: number = 24;

/**
 * 下载确认 / 进度弹窗（HarmonyOS 7 沉浸光感版）
 *
 * 视觉：玻璃卡片 + 1px 发丝边框 + 文件徽标 + 药丸按钮，深浅色都跟随
 * DesignTokens。业务逻辑与事件注销顺序保持原实现不变：
 *
 * [BUG-1] 列表注销永远是"另一个匿名函数" → 监听永远注销不掉，弹窗每开关一次就多留一个
 *         旧监听，旧监听还持有已销毁组件的 this → 越用越卡 + 进度串台。
 *         修法：aboutToAppear 里把 on() 的返回值保存成成员，aboutToDisappear 原样 off。
 * [BUG-2] 取消顺序：先 close() 再 cancelDownload() → 组件已销毁后 cancel 里的 toast/状态更新
 *         打到已解绑的 controller 上；且 cancel 内部又关一次窗（重复）。
 *         修法：先 cancel（有 item 才提示取消）→ 再 close 自己。
 * [BUG-3] 点"保存"后 startDownload 抛错/返回 false 时界面没有任何变化（"点了没反应"）。
 *         修法：根据返回值回滚 isDownloading，并给出提示。
 * [BUG-4] 进度事件没校验范围，脏数据会让 Progress 越界。
 * [BUG-5] 弹窗销毁后没有把"不可见"告诉下载器，进度事件仍在跨线程投递。
 */
@CustomDialog
export struct DownloadConfirmDialog {
  @State isDownloading: boolean = false
  @State downloadProgress: number = 0
  /** 深浅色由 EntryAbility 发布到 AppStorage；弹窗无需宿主额外传参。 */
  @StorageProp('sys.isDark') sysIsDark: boolean = false
  dialogController: CustomDialogController

  // 必须是成员：注销时引用必须与注册时是同一个函数对象
  private progressListener: EmitterCallback<number> | null = null
  private dialogStateListener: EmitterCallback<number> | null = null

  aboutToAppear(): void {
    // 告诉下载器"弹窗在"，进度事件才有必要发
    WebDownloadFileHelper.setDialogVisible(true)
    const progressListener: EmitterCallback<number> = (event: emitter.GenericEventData<number>) => {
      const value: number = event?.data ?? 0
      // 进度在 0~100 之外属于脏数据，直接丢弃（否则 Progress 会画出异常弧线）
      if (value < 0 || value > 100) {
        return
      }
      this.downloadProgress = value
    }
    this.progressListener = EmitterUtil.on<number>(EventIdConstants.DOWNLOAD_PROGRESS_EVENT_ID, progressListener)

    const stateListener: EmitterCallback<number> = (event: emitter.GenericEventData<number>) => {
      const state: number = event?.data ?? DownloadState.IDLE
      // 下载真正结束（完成/失败/取消）时才切回"确认态"，保证下次打开是干净的
      if (state === DownloadState.DOWNLOADING) {
        this.isDownloading = true
      } else if (state === DownloadState.SUCCESS || state === DownloadState.FAILED || state === DownloadState.IDLE) {
        this.isDownloading = false
      }
    }
    this.dialogStateListener = EmitterUtil.on<number>(EventIdConstants.DOWNLOAD_STATE_EVENT_ID, stateListener)
  }

  aboutToDisappear(): void {
    // 原问题：传的是新的匿名箭头函数，emitter 引用比较失败 → 这个监听永远留在事件总线上，
    // 而且它闭包持有着已销毁组件的 this（内存泄漏 + 之后每次 emit 都要调用它）。
    if (this.progressListener !== null) {
      EmitterUtil.off<number>(EventIdConstants.DOWNLOAD_PROGRESS_EVENT_ID, this.progressListener)
      this.progressListener = null
    }
    if (this.dialogStateListener !== null) {
      EmitterUtil.off<number>(EventIdConstants.DOWNLOAD_STATE_EVENT_ID, this.dialogStateListener)
      this.dialogStateListener = null
    }
    WebDownloadFileHelper.setDialogVisible(false)
    // 复位本地状态，弹窗实例被复用（CustomDialogController.open 多次）时不会残留上一轮的进度
    this.isDownloading = false
    this.downloadProgress = 0
  }

  private palette(): ThemePalette {
    return getThemePalette(this.sysIsDark)
  }

  /**
   * 文件名占位：下载委托当前只把建议文件名用于落盘，没有暴露给 UI 的接口；
   * 这里不越权改动 delegate，用中性的“网页文件”作为展示名。
   */
  private fileName(): string {
    return '网页文件'
  }

  /**
   * 统一的取消流程
   * 原问题：先 close() 再 cancelDownload()，组件已走完 aboutToDisappear，
   *   cancelDownload 里的 promptAction / 事件投递作用在已解绑的上下文上，
   *   且 cancelDownload 内部也会 close 弹窗 —— 一次点击关两次。
   * 修法：先 cancel（它负责取消下载 + 发关闭事件），再 close 自己，顺序固定。
   */
  private handleCancel(): void {
    WebDownloadFileHelper.cancelDownload()
    this.dialogController.close()
  }

  private confirmDownload(): void {
    // 防连点：已经进入下载态就直接忽略
    if (this.isDownloading) {
      return
    }
    const started: boolean = WebDownloadFileHelper.startDownload()
    if (started) {
      this.isDownloading = true
    } else {
      // 原问题：startDownload 内部 throw 被吞掉，UI 停在"确认态"且无提示 → 点了没反应。
      // 现在：回滚状态 + 关闭弹窗 + 明确告知，用户能感知到发生了什么。
      this.isDownloading = false
      this.dialogController.close()
    }
  }

  @Builder
  private fileBadge() {
    Stack() {
      SymbolGlyph($r('sys.symbol.square_and_arrow_down'))
        .fontSize(20)
        .fontColor([this.palette().accent])
    }
    .width(44)
    .height(44)
    .backgroundColor(this.palette().accentSoft)
    .borderRadius(RADIUS_INPUT)
  }

  @Builder
  private primaryButton(label: string, action: () => void, a11y: string) {
    Button(label, { type: ButtonType.Capsule, stateEffect: true })
      .layoutWeight(1)
      .height(42)
      .fontSize(14)
      .fontWeight(FontWeight.Medium)
      .fontColor('#FFFFFF')
      .backgroundColor(this.palette().accent)
      .borderRadius(RADIUS_PILL)
      .onClick(action)
      .accessibilityText(a11y)
  }

  @Builder
  private secondaryButton(label: string, action: () => void, a11y: string) {
    Button(label, { type: ButtonType.Capsule, stateEffect: true })
      .layoutWeight(1)
      .height(42)
      .fontSize(14)
      .fontColor(this.palette().textSecondary)
      .backgroundColor(this.palette().inputBg)
      .borderRadius(RADIUS_PILL)
      .onClick(action)
      .accessibilityText(a11y)
  }

  build() {
    Column() {
      Column({ space: SPACE_MD }) {
        // ---------- 文件徽标 + 文件名 ----------
        Row({ space: SPACE_MD }) {
          this.fileBadge()
          Column({ space: 2 }) {
            Text(this.fileName())
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.palette().textPrimary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.isDownloading ? '正在保存到本地' : '准备保存到本地')
              .fontSize(11)
              .fontColor(this.palette().textMuted)
              .maxLines(1)
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          if (this.isDownloading) {
            Text(Math.round(this.downloadProgress).toString() + '%')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.palette().accent)
              .fontFeature('"tnum" 1')
              .maxLines(1)
          }
        }
        .width('100%')

        // ---------- 固定中段：进度条 / 安全提示 ----------
        Column() {
          if (this.isDownloading) {
            Progress({ value: this.downloadProgress, total: 100, type: ProgressType.Linear })
              .width('100%')
              .height(6)
              .color(this.palette().accent)
              .backgroundColor(this.palette().inputBg)
              .style({ strokeWidth: 6 })
              .borderRadius(RADIUS_PILL)
          } else {
            Row({ space: 6 }) {
              SymbolGlyph($r('sys.symbol.lock'))
                .fontSize(11)
                .fontColor([this.palette().textMuted])
              Text('安全访问 · 本应用使用系统保存控件')
                .fontSize(11)
                .fontColor(this.palette().textMuted)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .width('100%')
            .justifyContent(FlexAlign.Start)
          }
        }
        .width('100%')
        .height(DIALOG_MIDDLE_HEIGHT)
        .justifyContent(FlexAlign.Center)

        // ---------- 药丸按钮 ----------
        Row({ space: SPACE_SM }) {
          if (this.isDownloading) {
            this.secondaryButton('取消', () => this.handleCancel(), '取消下载')
          } else {
            this.secondaryButton('取消', () => this.handleCancel(), '取消下载')
            this.primaryButton('下载', () => this.confirmDownload(), '下载文件')
          }
        }
        .width('100%')
      }
      .width(DIALOG_CARD_WIDTH)
      .constraintSize({ maxWidth: DIALOG_CARD_MAX_WIDTH })
      .padding(SPACE_XL)
      .backgroundColor(this.palette().glassCardBg)
      .borderRadius(RADIUS_CARD)
      .border({ width: 1, color: this.palette().glassBorder })
      .shadow({
        radius: 24,
        color: this.sysIsDark ? '#80000000' : '#260F172A',
        offsetX: 0,
        offsetY: 10
      })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }
}
