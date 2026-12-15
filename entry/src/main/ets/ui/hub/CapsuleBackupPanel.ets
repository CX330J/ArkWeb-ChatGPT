import { PillFadeCard } from './PillFadeCard';
import { ListenerPortCard } from './ListenerPortCard';
import { DropdownLabel } from '../proxy/ProxyUiWidgets';
import { curves } from '@kit.ArkUI';
import { ProxyUiColors } from '../proxy/ProxyUiModels';
import { pasteboard } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { CapsuleSnapshot } from '../../core/backup/CapsuleBackupCodec';
import {
  CapsuleImportFile, decryptCapsuleSnapshot, exportCapsule, openCapsule, scheduleCapsuleRestore
} from '../../core/backup/CapsuleBackupService';
import { CoreServices } from '../../core/CoreServices';
import { animateAt120Hz, FRAME_RATE_120HZ } from '../../core/performance/FrameRateHelper';
import { ProxyDiagnostics, ProxyDiagEntry, formatDiagEntryLine } from '../../proxy/core/ProxyDiagnostics';
import {
  DROPDOWN_ANIM_MS,
  dropdownExpandTransition,
  Palette,
  getPalette,
  SPACE_SM,
  SPACE_MD,
  SPACE_LG,
  RADIUS_MD,
  CARD_RADIUS,
  CARD_BORDER,
  CARD_PADDING,
  CARD_GAP,
  CONTROL_RADIUS,
  FIELD_HEIGHT,
  FIELD_PLACEHOLDER,
  TITLE_SHEET,
  TITLE_SECTION,
  TITLE_ROW,
  BODY,
  BUTTON_PRIMARY,
  BUTTON_COMPACT,
  CAPTION,
  FONT_ICON,
  BUTTON_PRIMARY_HEIGHT,
  BUTTON_PRIMARY_RADIUS,
  BUTTON_COMPACT_HEIGHT,
  BUTTON_COMPACT_RADIUS,
  PRIMARY_INSETS,
  COMPACT_INSETS,
  WEIGHT_REGULAR,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI,
  WEIGHT_BOLD
} from '../theme/DesignTokens';

export const CAPSULE_SETTINGS_OPEN_KEY: string = 'ui.capsule.generalSettingsOpen';

/**
 * 通用设置 enter/exit: a full-width opaque horizontal slide.
 *
 * The old 12 vp translate kept both surfaces on screen, so the account list
 * and the settings text blended during the exit and the panel only moved a
 * hair before vanishing ("退出的时候会先卡一下"). The asymmetric 120 Hz move
 * slides the whole opaque panel in from / out to the END edge: the outgoing
 * frame is visually complete on the very first frame and the clipped Stack
 * hides the teardown behind it.
 */
export function capsuleSettingsTransition(): TransitionEffect {
  return TransitionEffect.asymmetric(
    TransitionEffect.move(TransitionEdge.END).animation({
      duration: 200,
      curve: curves.cubicBezierCurve(0.2, 0.85, 0.25, 1),
      expectedFrameRateRange: FRAME_RATE_120HZ
    }),
    TransitionEffect.move(TransitionEdge.END).animation({
      duration: 160,
      curve: curves.cubicBezierCurve(0.35, 0, 0.7, 1),
      expectedFrameRateRange: FRAME_RATE_120HZ
    })
  );
}

@Component
export struct CapsuleBackupPanel {
  @Prop isDark: boolean = false;
  @BuilderParam additionalSettings: () => void = this.emptySettings;
  onBack: () => void = (): void => {};

  @State private busy: boolean = false;
  @State private legacyPassword: string = '';
  @State private legacyArchive: string = '';
  /** 本地诊断日志 expanded? Collapsed by default, loaded on demand. */
  @State private diagExpanded: boolean = false;
  @State private diagLines: Array<string> = [];
  @State private diagCount: number = 0;
  @State private diagCopied: boolean = false;

  private disposed: boolean = false;
  private lifecycleEpoch: number = 0;

  @Builder
  private emptySettings() {}

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
    // A freshly created panel always starts with empty legacy inputs; doing
    // this here (not in aboutToDisappear) keeps the exit frame free of state
    // mutations, so the 120 Hz slide never stalls on a teardown re-render.
    this.busy = false;
    this.clearLegacy();
    this.diagCount = ProxyDiagnostics.count();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
    // No state writes / disk reads on the exit frame: the component is about
    // to be destroyed, and the opaque slide already covers its removal.
  }

  private clearLegacy(): void {
    this.legacyPassword = '';
    this.legacyArchive = '';
  }

  private refreshDiagnostics(): void {
    const entries: Array<ProxyDiagEntry> = ProxyDiagnostics.list(30);
    const lines: Array<string> = [];
    for (let i = 0; i < entries.length; i++) {
      lines.push(formatDiagEntryLine(entries[i]));
    }
    this.diagLines = lines;
    this.diagCount = ProxyDiagnostics.count();
    this.diagCopied = false;
  }

  private copyDiagnostics(): void {
    const epoch: number = this.lifecycleEpoch;
    const text: string = ProxyDiagnostics.exportText(80);
    if (text.length === 0) {
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      pasteboard.getSystemPasteboard().setData(data).then((): void => {
        if (this.disposed || epoch !== this.lifecycleEpoch || !this.diagExpanded) { return; }
        this.diagCopied = true;
      }).catch((): void => {
        if (this.disposed || epoch !== this.lifecycleEpoch || !this.diagExpanded) { return; }
        this.diagCopied = false;
      });
    } catch (err) {
      this.diagCopied = false;
    }
  }

  private clearDiagnostics(): void {
    ProxyDiagnostics.clear();
    this.diagLines = [];
    this.diagCount = 0;
    this.diagCopied = false;
  }

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  private toast(message: string): void {
    if (!this.disposed) {
      try {
        this.getUIContext().getPromptAction().showToast({ message: message });
      } catch (err) {
        CoreServices.logger.warn('CapsuleBackup', 'toast failed');
      }
    }
  }

  private async confirmRestore(context: common.Context, backup: CapsuleSnapshot): Promise<void> {
    if (this.disposed) {
      return;
    }
    const epoch: number = this.lifecycleEpoch;
    try {
      const choice = await this.getUIContext().getPromptAction().showDialog({
        title: '导入代理备份',
        message: '恢复备份中的代理设置和 ' + backup.subscriptions.length + ' 条订阅。应用会重新启动。',
        buttons: [
          { text: '取消', color: this.palette().textSecondary },
          { text: '导入', color: this.palette().accent }
        ]
      });
      if (choice.index === 1 && !this.disposed && epoch === this.lifecycleEpoch) {
        if (!await scheduleCapsuleRestore(context, backup) && epoch === this.lifecycleEpoch) {
          this.toast('备份将在下次打开应用时生效。');
        }
      }
    } catch (err) {
      throw err as Error;
    }
  }

  private async pickBackup(exporting: boolean): Promise<void> {
    if (this.disposed) { return; }
    const epoch: number = this.lifecycleEpoch;
    const context: common.Context | undefined = this.getUIContext().getHostContext();
    if (!context || this.busy) {
      return;
    }
    this.clearLegacy();
    this.busy = true;
    try {
      if (exporting) {
        if (await exportCapsule(context) && epoch === this.lifecycleEpoch) {
          this.toast('备份已保存。文件含代理凭据，请妥善保管。');
        }
      } else {
        const file: CapsuleImportFile | null = await openCapsule(context);
        if (!this.disposed && epoch === this.lifecycleEpoch && file !== null) {
          if (file.snapshot === null) {
            this.legacyArchive = file.encryptedArchive;
          } else {
            await this.confirmRestore(context, file.snapshot);
          }
        }
      }
    } catch (err) {
      CoreServices.logger.warn('CapsuleBackup', exporting ? 'export did not complete' : 'import did not complete');
      if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
      this.toast(exporting ? '未能导出备份，请检查存储位置。' : '未能导入备份，请检查文件后重试。');
    } finally {
      if (!this.disposed && epoch === this.lifecycleEpoch) { this.busy = false; }
    }
  }

  private async unlockLegacy(): Promise<void> {
    if (this.disposed) { return; }
    const epoch: number = this.lifecycleEpoch;
    const context: common.Context | undefined = this.getUIContext().getHostContext();
    if (!context || this.busy || this.legacyPassword.length === 0 || this.legacyArchive.length === 0) {
      return;
    }
    this.busy = true;
    const password: string = this.legacyPassword;
    this.legacyPassword = '';
    try {
      const backup: CapsuleSnapshot = await decryptCapsuleSnapshot(this.legacyArchive, password);
      if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
      this.clearLegacy();
      await this.confirmRestore(context, backup);
    } catch (err) {
      if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
      this.toast('无法恢复旧版备份，请核对密码和文件。');
    } finally {
      if (!this.disposed && epoch === this.lifecycleEpoch) { this.busy = false; }
    }
  }

  @Builder
  private backupRow() {
    Row({ space: SPACE_SM }) {
      Text('代理备份')
        .fontSize(TITLE_ROW)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.palette().textPrimary)
        .layoutWeight(1)
      Button('导出', { type: ButtonType.Normal })
        .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
        .fontSize(BUTTON_COMPACT)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.primary(this.isDark))
        .backgroundColor(this.palette().bgElevated)
        .responseRegion({ x: 0, y: -6, width: '100%', height: 44 })
        .enabled(!this.busy)
        .height(BUTTON_COMPACT_HEIGHT)
        .borderRadius(BUTTON_COMPACT_RADIUS)
        .padding(COMPACT_INSETS)
        .accessibilityText('导出代理备份')
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick(() => { this.pickBackup(true); })
      Button('导入', { type: ButtonType.Normal })
        .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
        .fontSize(BUTTON_COMPACT)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.primary(this.isDark))
        .backgroundColor(this.palette().bgElevated)
        .responseRegion({ x: 0, y: -6, width: '100%', height: 44 })
        .enabled(!this.busy)
        .height(BUTTON_COMPACT_HEIGHT)
        .borderRadius(BUTTON_COMPACT_RADIUS)
        .padding(COMPACT_INSETS)
        .accessibilityText('导入代理备份')
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick(() => { this.pickBackup(false); })
    }
    .width('100%')
    .padding(CARD_PADDING)
    .backgroundColor(this.palette().bgCard)
    .border({ width: CARD_BORDER, color: this.palette().border })
    .borderRadius(CARD_RADIUS)
  }

  @Builder
  private legacyUnlock() {
    Column({ space: SPACE_SM }) {
      TextInput({ text: this.legacyPassword, placeholder: '旧版备份密码' })
        .fontSize(BODY)
        .fontWeight(WEIGHT_REGULAR)
        .type(InputType.Password)
        .maxLength(128)
        .enableAutoFill(false)
        .enabled(!this.busy)
        .height(FIELD_HEIGHT)
        .padding({ left: SPACE_MD, right: SPACE_MD })
        .fontColor(this.palette().textPrimary)
        .backgroundColor(this.palette().bgElevated)
        .borderRadius(CONTROL_RADIUS)
        .placeholderFont(FIELD_PLACEHOLDER)
        .placeholderColor(this.palette().textMuted)
        .onChange((value: string) => { this.legacyPassword = value; })
      Row({ space: SPACE_SM }) {
        Button('取消', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textSecondary)
          .backgroundColor(this.palette().bgElevated)
          .enabled(!this.busy)
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => { this.clearLegacy(); })
        Button('解锁并导入', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor('#FFFFFF')
          .backgroundColor(this.palette().accentSolid)
          .enabled(!this.busy && this.legacyPassword.length > 0)
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => { this.unlockLegacy(); })
      }
      .justifyContent(FlexAlign.End)
      .width('100%')
    }
    .padding(CARD_PADDING)
    .width('100%')
    .backgroundColor(this.palette().bgCard)
    .border({ width: CARD_BORDER, color: this.palette().border })
    .borderRadius(CARD_RADIUS)
  }

  /**
   * 本地诊断日志 — collapsed by default; expands on demand to inspect, copy or
   * clear sanitized local proxy diagnostic events (never uploaded).
   */
  @Builder
  private diagnosticsCard() {
    Column({ space: 0 }) {
      Row({ space: SPACE_SM }) {
        Text('本地诊断日志')
          .fontSize(TITLE_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(this.palette().textPrimary)
          .maxLines(1)
        Text(this.diagCount > 0 ? this.diagCount.toString() + ' 条记录' : '暂无记录')
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.palette().textSecondary)
          .maxLines(1)
          .textAlign(TextAlign.End)
          .layoutWeight(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        DropdownLabel({ isOpen: this.diagExpanded, closedLabel: '查看',
          ink: ProxyUiColors.primary(this.isDark) })
      }
      .width('100%')
      .height(36)
      .alignItems(VerticalAlign.Center)
      // Same 120 Hz spring recipe as the proxy tab's collapsible drawers.
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .onClick(() => {
        if (this.disposed) { return; }
        const epoch: number = this.lifecycleEpoch;
        animateAt120Hz(this.getUIContext(), DROPDOWN_ANIM_MS,
          curves.responsiveSpringMotion(0.3, 0.9), (): void => {
            if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
            this.diagExpanded = !this.diagExpanded;
            if (this.diagExpanded) {
              this.refreshDiagnostics();
            }
          });
      })
      .accessibilityText(this.diagExpanded ? '收起本地诊断日志' : '查看本地诊断日志')

      if (this.diagExpanded) {
        Column({ space: 6 }) {
          Text('仅本地记录脱敏事件与耗时，不含节点/地址/聊天')
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(this.palette().textTertiary)
            .width('100%')
          Row({ space: SPACE_SM }) {
            Text('刷新')
              .fontSize(BUTTON_COMPACT)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.primary(this.isDark))
              .backgroundColor(this.palette().bgElevated)
              .layoutWeight(1)
              .height(BUTTON_COMPACT_HEIGHT)
              .borderRadius(BUTTON_COMPACT_RADIUS)
              .padding(COMPACT_INSETS)
              .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .textAlign(TextAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => this.refreshDiagnostics())
            Text(this.diagCopied ? '已复制' : '复制')
              .fontSize(BUTTON_COMPACT)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.primary(this.isDark))
              .backgroundColor(this.palette().bgElevated)
              .layoutWeight(1)
              .height(BUTTON_COMPACT_HEIGHT)
              .borderRadius(BUTTON_COMPACT_RADIUS)
              .padding(COMPACT_INSETS)
              .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .textAlign(TextAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => this.copyDiagnostics())
            Text('清空')
              .fontSize(BUTTON_COMPACT)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(this.palette().danger)
              .backgroundColor(this.palette().bgElevated)
              .layoutWeight(1)
              .height(BUTTON_COMPACT_HEIGHT)
              .borderRadius(BUTTON_COMPACT_RADIUS)
              .padding(COMPACT_INSETS)
              .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .textAlign(TextAlign.Center)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => this.clearDiagnostics())
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          if (this.diagLines.length === 0) {
            Text('暂无代理诊断事件')
              .fontSize(CAPTION)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(this.palette().textTertiary)
              .width('100%')
              .padding({ top: 4, bottom: 4 })
          } else {
            Column({ space: 3 }) {
              ForEach(this.diagLines, (line: string, idx: number) => {
                Text(line)
                  .fontSize(CAPTION)
                  .fontWeight(WEIGHT_REGULAR)
                  .fontColor(line.indexOf('[ERR]') >= 0
                    ? this.palette().danger
                    : this.palette().textSecondary)
                  .width('100%')
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }, (line: string, idx: number) => idx.toString() + ':' + line)
            }
            .width('100%')
            .padding(SPACE_SM)
            .borderRadius(CONTROL_RADIUS)
            .backgroundColor(this.palette().bgElevated)
          }
        }
        .width('100%')
        .padding({ top: SPACE_SM })
        .alignItems(HorizontalAlign.Start)
        .clip(true)
        .transition(dropdownExpandTransition())
      }
    }
    .width('100%')
    .padding(CARD_PADDING)
    .backgroundColor(this.palette().bgCard)
    .border({ width: CARD_BORDER, color: this.palette().border })
    .borderRadius(CARD_RADIUS)
  }

  build() {
    Column({ space: SPACE_SM }) {
      Row({ space: SPACE_SM }) {
        Button({ type: ButtonType.Normal, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.chevron_left'))
            .fontSize(FONT_ICON)
            .fontColor([this.palette().textPrimary])
        }
        .width(44)
        .height(44)
        .padding(0)
        .backgroundColor(Color.Transparent)
        .borderRadius(RADIUS_MD)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
        .accessibilityText('返回多开账号')
        .onClick(() => { this.onBack(); })

        Text('通用设置')
          .fontSize(TITLE_SHEET)
          .fontWeight(WEIGHT_BOLD)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: SPACE_SM, right: SPACE_LG })
      .alignItems(VerticalAlign.Center)

      Scroll() {
        Column({ space: CARD_GAP }) {
          PillFadeCard({ isDark: this.isDark })
          this.backupRow()
          if (this.legacyArchive.length > 0) {
            Column() {
              this.legacyUnlock()
            }
            .width('100%')
            .clip(true)
            .transition(dropdownExpandTransition())
          }
          ListenerPortCard({ isDark: this.isDark })
          this.additionalSettings()
          // 本地诊断日志: collapsed by default, on-demand sanitized events.
          this.diagnosticsCard()
        }
        .width('100%')
      }
      .layoutWeight(1)
      .width('100%')
      .padding({ left: SPACE_LG, right: SPACE_LG, bottom: SPACE_MD })
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.palette().bgPage)
  }
}
