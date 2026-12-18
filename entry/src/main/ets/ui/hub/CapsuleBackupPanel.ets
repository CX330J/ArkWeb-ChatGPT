import { systemToastOptions } from '../shell/SystemToast';
import { PillFadeCard } from './PillFadeCard';
import { ListenerPortCard } from './ListenerPortCard';
import { DropdownLabel } from '../proxy/ProxyUiWidgets';
import { curves } from '@kit.ArkUI';
import { ProxyUiColors } from '../proxy/ProxyUiModels';
import { pasteboard } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import lazy { AppCoordinator } from '../../app/AppCoordinator';
import { BackupAccountOption } from '../../core/backup/PortableAccounts';
import { CapsuleApp } from '../../core/backup/CapsuleAppPolicy';
import { PORTABLE_VERSION, validCapsulePassword } from '../../core/backup/PortableCapsule';
import { CapsuleSnapshot } from '../../core/backup/CapsuleBackupCodec';
import {
  CapsuleContents, CapsuleImportFile, CapsulePreview, CapsuleRestoreResult, decryptCapsuleSnapshot,
  exportCapsule, openCapsule, previewCapsuleRestore, scheduleCapsuleRestore, unlockPortableBackup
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
  @State private formMode: string = '';
  @State private backupPassword: string = '';
  @State private repeatPassword: string = '';
  @State private accountOptions: Array<BackupAccountOption> = [];
  @State private accountsExpanded: boolean = false;
  @State private selectedIds: Array<string> = [];
  private settingsScroller: Scroller = new Scroller();
  private lockedArchive: string = '';
  private lockedVersion: number = 0;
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
    this.busy = false;
    if (this.formMode) { this.resetTransfer(); }
    this.diagCount = ProxyDiagnostics.count();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
    // Ordinary settings exits do not touch reactive state during the slide.
    this.lockedArchive = '';
    this.lockedVersion = 0;
    if (this.backupPassword) { this.backupPassword = ''; }
    if (this.repeatPassword) { this.repeatPassword = ''; }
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
        this.getUIContext().getPromptAction().showToast(systemToastOptions(message));
      } catch (err) {
        CoreServices.logger.warn('CapsuleBackup', 'toast failed');
      }
    }
  }

  private current(epoch: number): boolean {
    return !this.disposed && epoch === this.lifecycleEpoch;
  }

  private resetTransfer(): void {
    this.backupPassword = '';
    this.repeatPassword = '';
    this.lockedArchive = '';
    this.lockedVersion = 0;
    this.formMode = '';
    this.accountOptions = [];
    this.accountsExpanded = false;
    this.selectedIds = [];
  }

  private updateForm(mode: string, file?: CapsuleImportFile): void {
    const epoch: number = this.lifecycleEpoch;
    animateAt120Hz(this.getUIContext(), DROPDOWN_ANIM_MS, curves.responsiveSpringMotion(0.3, 0.9), (): void => {
      if (!this.current(epoch)) { return; }
      this.resetTransfer();
      if (mode === 'export') {
        this.accountOptions = AppCoordinator.peekShared()?.listBackupAccounts() ?? [];
      } else if (file !== undefined) {
        this.lockedArchive = file.encryptedArchive;
        this.lockedVersion = file.version;
      }
      this.formMode = mode;
    });
  }

  private toggleBackupAccounts(): void {
    if (this.disposed || this.busy || this.formMode !== 'export') { return; }
    const epoch: number = this.lifecycleEpoch;
    animateAt120Hz(this.getUIContext(), DROPDOWN_ANIM_MS, curves.responsiveSpringMotion(0.3, 0.9), (): void => {
      if (!this.current(epoch) || this.formMode !== 'export') { return; }
      this.accountsExpanded = !this.accountsExpanded;
    });
  }

  private focusBackupPassword(): void {
    if (this.disposed || this.busy || this.formMode !== 'export' || !this.accountsExpanded) { return; }
    // The user has finished selecting. Keep the selection, release its rows
    // and remove the list's old offset before the input method covers the sheet.
    this.toggleBackupAccounts();
    try { this.settingsScroller.scrollTo({ xOffset: 0, yOffset: 0, animation: false }); }
    catch (_) { /* The sheet may have detached on the same frame. */ }
  }

  private selectAccount(id: string, selected: boolean): void {
    if (this.disposed || this.busy || this.formMode !== 'export' || selected === this.selectedIds.includes(id)) { return; }
    this.selectedIds = selected ? this.selectedIds.concat([id]) :
      this.selectedIds.filter((value: string): boolean => value !== id);
  }

  private accountLabel(account: BackupAccountOption): string {
    const service: string = account.service === 'chatgpt' ? 'ChatGPT' : account.service === 'muse' ? 'Muse' : 'Gemini';
    const prefix: string = service + ' · ';
    if (account.name.startsWith(prefix)) { return account.name; }
    return prefix + account.name;
  }

  private async confirmRestore(context: common.Context, backup: CapsuleContents): Promise<void> {
    if (this.disposed) { return; }
    const epoch: number = this.lifecycleEpoch;
    try {
      const preview: CapsulePreview = await previewCapsuleRestore(context, backup);
      if (!this.current(epoch)) { return; }
      const accounts: string = backup.skippedAccounts ? '仅导入代理和设置，已跳过其他应用的账号。' :
        backup.accountCount > 0 ? '含 ' + backup.accountCount + ' 个账号，已有账号会保留。' : '';
      if (!preview.changed && preview.conflicts === 0 && backup.accountCount === 0) {
        this.toast(backup.skippedAccounts ? '代理和设置相同，已跳过其他应用的账号' : '本机已包含这些数据');
        return;
      }
      const summary: string = '新增 ' + preview.added + ' 条订阅。' + accounts +
        (preview.changed || preview.conflicts > 0 ? '代理设置变更后将重启应用。' : '');
      let replace: boolean = false;
      if (preview.conflicts > 0) {
        const choice = await this.getUIContext().getPromptAction().showDialog({
          title: preview.conflicts + ' 项代理数据冲突',
          message: '选择如何处理冲突，其余数据会合并。' + summary,
          buttons: [
            { text: '取消', color: this.palette().textSecondary },
            { text: '保留本机', color: ProxyUiColors.primary(this.isDark) },
            { text: '采用备份', color: ProxyUiColors.primary(this.isDark) }
          ]
        });
        if (choice.index !== 1 && choice.index !== 2) { return; }
        replace = choice.index === 2;
      } else {
        const choice = await this.getUIContext().getPromptAction().showDialog({
          title: '导入备份', message: summary,
          buttons: [
            { text: '取消', color: this.palette().textSecondary },
            { text: '导入', color: ProxyUiColors.primary(this.isDark) }
          ]
        });
        if (choice.index !== 1) { return; }
      }
      if (!this.current(epoch)) { return; }
      const result: CapsuleRestoreResult = await scheduleCapsuleRestore(context, preview, replace,
        async (source: CapsuleApp, data: string): Promise<number> => {
          const coordinator: AppCoordinator | null = AppCoordinator.peekShared();
          if (!coordinator || !this.current(epoch)) { throw new Error('账号服务暂不可用'); }
          return await coordinator.importBackupAccounts(source, data);
        }, (): boolean => this.current(epoch));
      if (!this.current(epoch)) { return; }
      const added: string = '已添加 ' + result.accountsAdded + ' 个账号';
      if (result.proxy === 'failed') { this.toast(added + '，代理设置未保存，请重新导入'); }
      if (result.proxy === 'pending') { this.toast('备份将在下次打开应用时生效'); }
      if (result.proxy === 'unchanged') { this.toast(result.accountsAdded ? added : '已保留本机数据'); }
    } catch (err) {
      if (!this.current(epoch)) { return; }
      const message: string = err instanceof Error ? err.message : '';
      this.toast(message === '请先重启应用，完成上次导入' || message === '本机数据已变更，请重新导入' ?
        message : '未能导入，请检查备份文件和本机存储');
    }
  }

  private async pickBackup(exporting: boolean): Promise<void> {
    if (this.disposed || this.busy) { return; }
    const epoch: number = this.lifecycleEpoch;
    const context: common.Context | undefined = this.getUIContext().getHostContext();
    if (!context) { return; }
    if (exporting) {
      this.updateForm(this.formMode === 'export' ? '' : 'export');
      return;
    }
    this.resetTransfer();
    this.busy = true;
    try {
      const file: CapsuleImportFile | null = await openCapsule(context);
      if (!this.current(epoch) || file === null) { return; }
      if (file.snapshot === null) { this.updateForm('import', file); }
      else { await this.confirmRestore(context, { snapshot: file.snapshot, accountCount: 0, skippedAccounts: false }); }
    } catch (err) {
      if (this.current(epoch)) { this.toast('未能打开备份，请检查文件'); }
    } finally {
      if (this.current(epoch)) { this.busy = false; }
    }
  }

  private async saveBackup(): Promise<void> {
    if (this.disposed || this.busy || this.formMode !== 'export' ||
      !validCapsulePassword(this.backupPassword) || this.backupPassword !== this.repeatPassword) { return; }
    const context: common.Context | undefined = this.getUIContext().getHostContext();
    if (!context) { return; }
    const epoch: number = this.lifecycleEpoch;
    const password: string = this.backupPassword;
    const selected: Array<string> = this.selectedIds.slice();
    this.backupPassword = '';
    this.repeatPassword = '';
    this.busy = true;
    try {
      let accounts: string | undefined = undefined;
      if (selected.length > 0) {
        const coordinator: AppCoordinator | null = AppCoordinator.peekShared();
        if (!coordinator) { throw new Error('账号尚未就绪'); }
        accounts = await coordinator.exportBackupAccounts(selected, (): boolean => this.current(epoch));
      }
      if (!this.current(epoch)) { return; }
      if (await exportCapsule(context, password, accounts, (): boolean => this.current(epoch)) && this.current(epoch)) {
        this.updateForm('');
        this.toast(selected.length ? '已保存加密备份，含 ' + selected.length + ' 个账号' : '已保存加密代理备份');
      }
    } catch (err) {
      if (!this.current(epoch)) { return; }
      this.toast(selected.length ? '未能导出，请确认所选账号已加载并检查存储位置' : '未能导出，请检查存储位置');
    } finally {
      if (this.current(epoch)) { this.busy = false; }
    }
  }

  private async unlockLegacy(password: string): Promise<CapsuleContents> {
    const snapshot: CapsuleSnapshot = await decryptCapsuleSnapshot(this.lockedArchive, password);
    return { snapshot: snapshot, accountCount: 0, skippedAccounts: false };
  }

  private async unlockBackup(): Promise<void> {
    if (this.disposed || this.busy || this.formMode !== 'import' || !this.backupPassword || !this.lockedArchive) { return; }
    const context: common.Context | undefined = this.getUIContext().getHostContext();
    if (!context) { return; }
    const epoch: number = this.lifecycleEpoch;
    this.busy = true;
    const password: string = this.backupPassword;
    this.backupPassword = '';
    try {
      const backup: CapsuleContents = this.lockedVersion === PORTABLE_VERSION ?
        await unlockPortableBackup(this.lockedArchive, password) : await this.unlockLegacy(password);
      if (!this.current(epoch)) { return; }
      this.resetTransfer();
      await this.confirmRestore(context, backup);
    } catch (err) {
      if (this.current(epoch)) { this.toast('密码不正确或备份文件已损坏'); }
    } finally {
      if (this.current(epoch)) { this.busy = false; }
    }
  }

  @Builder
  private backupRow() {
    Row({ space: SPACE_SM }) {
      Text('加密备份')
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
        .accessibilityText('导出代理和账号备份')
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
        .accessibilityText('导入代理和账号备份')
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
  private passwordField(repeat: boolean) {
    TextInput({ text: repeat ? this.repeatPassword : this.backupPassword,
      placeholder: repeat ? '再次输入密码' : this.formMode === 'export' ? '设置备份密码（至少 8 位）' : '输入备份密码' })
      .fontSize(BODY)
      .fontWeight(WEIGHT_REGULAR)
      .type(InputType.Password)
      .onFocus(() => { this.focusBackupPassword(); })
      .maxLength(256)
      .enableAutoFill(false)
      .enabled(!this.busy)
      .height(FIELD_HEIGHT)
      .padding({ left: SPACE_MD, right: SPACE_MD })
      .fontColor(this.palette().textPrimary)
      .backgroundColor(this.palette().bgElevated)
      .borderRadius(CONTROL_RADIUS)
      .placeholderFont(FIELD_PLACEHOLDER)
      .placeholderColor(this.palette().textMuted)
      .onChange((value: string): void => {
        if (this.disposed || this.busy) { return; }
        if (repeat) { this.repeatPassword = value; } else { this.backupPassword = value; }
      })
  }

  @Builder
  private transferForm() {
    Column({ space: SPACE_SM }) {
      if (this.formMode === 'export' && this.accountOptions.length > 0) {
        Row({ space: SPACE_SM }) {
          Text(this.selectedIds.length ? '账号及登录会话 · 已选 ' + this.selectedIds.length + ' 个' : '账号及登录会话（可选）')
            .fontSize(TITLE_ROW)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(this.palette().textPrimary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          DropdownLabel({ isOpen: this.accountsExpanded, closedLabel: '选择',
            ink: ProxyUiColors.primary(this.isDark) })
        }
        .width('100%')
        .height(40)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
        .onClick(() => { this.toggleBackupAccounts(); })
        if (this.accountsExpanded) {
          Column() {
            ForEach(this.accountOptions, (account: BackupAccountOption) => {
              Row({ space: SPACE_SM }) {
                Row() {
                  Text(this.accountLabel(account))
                    .fontSize(BODY)
                    .fontWeight(WEIGHT_REGULAR)
                    .fontColor(this.palette().textPrimary)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                }
                .layoutWeight(1)
                .height(44)
                .onClick(() => { this.selectAccount(account.id, !this.selectedIds.includes(account.id)); })
                Checkbox({ name: account.id })
                  .select(this.selectedIds.includes(account.id))
                  .selectedColor(this.palette().accentSolid)
                  .enabled(!this.busy)
                  .accessibilityText(this.accountLabel(account))
                  .onChange((checked: boolean): void => { this.selectAccount(account.id, checked); })
              }
              .width('100%')
              .height(44)
            }, (account: BackupAccountOption): string => account.id)
          }
          .width('100%')
          .clip(true)
          .transition(dropdownExpandTransition())
        }
      }
      this.passwordField(false)
      if (this.formMode === 'export') {
        this.passwordField(true)
        if (this.repeatPassword.length > 0 && this.repeatPassword !== this.backupPassword) {
          Text('两次输入的密码不一致')
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(this.palette().textSecondary)
            .width('100%')
        }
      }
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
          .onClick(() => { this.updateForm(''); })
        Button(this.busy ? '处理中…' : this.formMode === 'export' ? '加密并保存' : '解锁并预览', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor('#FFFFFF')
          .backgroundColor(this.palette().accentSolid)
          .enabled(!this.busy && (this.formMode === 'export' ?
            validCapsulePassword(this.backupPassword) && this.repeatPassword === this.backupPassword :
            this.backupPassword.length > 0))
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .onClick(() => {
            if (this.formMode === 'export') { this.saveBackup(); } else { this.unlockBackup(); }
          })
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

      Scroll(this.settingsScroller) {
        Column({ space: CARD_GAP }) {
          if (this.formMode.length > 0) {
            Column() {
              this.transferForm()
            }
            .width('100%')
            .clip(true)
            .transition(dropdownExpandTransition())
          } else {
            this.backupRow()
          }
          PillFadeCard({ isDark: this.isDark })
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
