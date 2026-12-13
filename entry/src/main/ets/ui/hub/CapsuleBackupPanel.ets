import { curves } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { CapsuleSnapshot } from '../../core/backup/CapsuleBackupCodec';
import {
  CapsuleImportFile, decryptCapsuleSnapshot, exportCapsule, openCapsule, scheduleCapsuleRestore
} from '../../core/backup/CapsuleBackupService';
import { CoreServices } from '../../core/CoreServices';
import { FRAME_RATE_120HZ } from '../../core/performance/FrameRateHelper';
import {
  FONT_BODY_SM, FONT_CONTROL, FONT_ICON, FONT_TITLE, Palette, RADIUS_MD, SPACE_LG, SPACE_MD, SPACE_SM,
  WEIGHT_MEDIUM, WEIGHT_SEMI, getPalette
} from '../theme/DesignTokens';

export const CAPSULE_SETTINGS_OPEN_KEY: string = 'ui.capsule.generalSettingsOpen';

export function capsuleSettingsTransition(): TransitionEffect {
  // Keep the page opaque so account labels never blend into the settings text.
  return TransitionEffect.translate({ x: 12 })
    .animation({ duration: 150, curve: curves.cubicBezierCurve(0.2, 0.75, 0.25, 1),
      expectedFrameRateRange: FRAME_RATE_120HZ });
}

@Component
export struct CapsuleBackupPanel {
  @Prop isDark: boolean = false;
  @BuilderParam additionalSettings: () => void = this.emptySettings;
  onBack: () => void = (): void => {};

  @State private busy: boolean = false;
  @State private legacyPassword: string = '';
  @State private legacyArchive: string = '';
  private visible: boolean = false;

  @Builder
  private emptySettings() {}

  aboutToAppear(): void {
    this.visible = true;
  }

  aboutToDisappear(): void {
    this.visible = false;
    this.clearLegacy();
  }

  private clearLegacy(): void {
    this.legacyPassword = '';
    this.legacyArchive = '';
  }

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  private toast(message: string): void {
    if (this.visible) {
      this.getUIContext().getPromptAction().showToast({ message: message });
    }
  }

  private async confirmRestore(context: common.Context, backup: CapsuleSnapshot): Promise<void> {
    if (!this.visible) {
      return;
    }
    const choice = await this.getUIContext().getPromptAction().showDialog({
      title: '导入代理备份',
      message: '恢复备份中的代理设置和 ' + backup.subscriptions.length + ' 条订阅。应用会重新启动。',
      buttons: [
        { text: '取消', color: this.palette().textSecondary },
        { text: '导入', color: this.palette().accent }
      ]
    });
    if (choice.index === 1 && this.visible) {
      if (!await scheduleCapsuleRestore(context, backup)) {
        this.toast('备份将在下次打开应用时生效。');
      }
    }
  }

  private async pickBackup(exporting: boolean): Promise<void> {
    const context: common.Context | undefined = this.getUIContext().getHostContext();
    if (!context || this.busy) {
      return;
    }
    this.clearLegacy();
    this.busy = true;
    try {
      if (exporting) {
        if (await exportCapsule(context)) {
          this.toast('备份已保存。文件含代理凭据，请妥善保管。');
        }
      } else {
        const file: CapsuleImportFile | null = await openCapsule(context);
        if (this.visible && file !== null) {
          if (file.snapshot === null) {
            this.legacyArchive = file.encryptedArchive;
          } else {
            await this.confirmRestore(context, file.snapshot);
          }
        }
      }
    } catch (err) {
      CoreServices.logger.warn('CapsuleBackup', exporting ? 'export did not complete' : 'import did not complete');
      this.toast(exporting ? '未能导出备份，请检查存储位置。' : '未能导入备份，请检查文件后重试。');
    } finally {
      this.busy = false;
    }
  }

  private async unlockLegacy(): Promise<void> {
    const context: common.Context | undefined = this.getUIContext().getHostContext();
    if (!context || this.busy || this.legacyPassword.length === 0 || this.legacyArchive.length === 0) {
      return;
    }
    this.busy = true;
    const password: string = this.legacyPassword;
    this.legacyPassword = '';
    try {
      const backup: CapsuleSnapshot = await decryptCapsuleSnapshot(this.legacyArchive, password);
      this.clearLegacy();
      await this.confirmRestore(context, backup);
    } catch (err) {
      this.toast('无法恢复旧版备份，请核对密码和文件。');
    } finally {
      this.busy = false;
    }
  }

  @Builder
  private backupRow() {
    Row({ space: SPACE_SM }) {
      Text('代理备份')
        .fontSize(FONT_BODY_SM)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.palette().textPrimary)
        .layoutWeight(1)
      Button('导出', { type: ButtonType.Normal })
        .fontSize(FONT_CONTROL)
        .fontColor(this.palette().accent)
        .backgroundColor(Color.Transparent)
        .height(44)
        .padding({ left: SPACE_SM, right: SPACE_SM })
        .enabled(!this.busy)
        .accessibilityText('导出代理备份')
        .onClick(() => { this.pickBackup(true); })
      Button('导入', { type: ButtonType.Normal })
        .fontSize(FONT_CONTROL)
        .fontColor(this.palette().accent)
        .backgroundColor(Color.Transparent)
        .height(44)
        .padding({ left: SPACE_SM, right: SPACE_SM })
        .enabled(!this.busy)
        .accessibilityText('导入代理备份')
        .onClick(() => { this.pickBackup(false); })
    }
    .width('100%')
    .height(52)
    .padding({ left: SPACE_MD, right: SPACE_SM })
    .borderRadius(RADIUS_MD)
    .backgroundColor(this.palette().bgCard)
  }

  @Builder
  private legacyUnlock() {
    Column({ space: SPACE_SM }) {
      TextInput({ text: this.legacyPassword, placeholder: '旧版备份密码' })
        .type(InputType.Password)
        .maxLength(128)
        .enableAutoFill(false)
        .enabled(!this.busy)
        .onChange((value: string) => { this.legacyPassword = value; })
      Row({ space: SPACE_SM }) {
        Button('取消', { type: ButtonType.Normal })
          .enabled(!this.busy)
          .onClick(() => { this.clearLegacy(); })
        Button('解锁并导入', { type: ButtonType.Normal })
          .enabled(!this.busy && this.legacyPassword.length > 0)
          .onClick(() => { this.unlockLegacy(); })
      }
      .justifyContent(FlexAlign.End)
      .width('100%')
    }
    .padding(SPACE_MD)
    .width('100%')
    .backgroundColor(this.palette().bgCard)
    .borderRadius(RADIUS_MD)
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
          .fontSize(FONT_TITLE)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: SPACE_SM, right: SPACE_LG })
      .alignItems(VerticalAlign.Center)

      Scroll() {
        Column({ space: SPACE_SM }) {
          this.backupRow()
          if (this.legacyArchive.length > 0) {
            this.legacyUnlock()
          }
          this.additionalSettings()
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
