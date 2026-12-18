import { bundleManager, common, Want } from '@kit.AbilityKit';
import { curves } from '@kit.ArkUI';
import { CoreServices } from '../../core/CoreServices';
import { animateAt120Hz } from '../../core/performance/FrameRateHelper';
import {
  LISTENER_STATUS, ListenerPair, ListenerView, defaultListeners, proxyListeners, validListeners
} from '../../proxy/core/ProxyListenerPorts';
import {
  Palette, getPalette, TITLE_SECTION, TITLE_ROW, CAPTION, BODY, BUTTON_COMPACT, WEIGHT_MEDIUM,
  WEIGHT_SEMI, WEIGHT_REGULAR, CARD_PADDING, CARD_BORDER, CARD_RADIUS, SPACE_SM, SPACE_MD,
  CONTROL_RADIUS, FIELD_HEIGHT, FIELD_PLACEHOLDER, DROPDOWN_ANIM_MS, BUTTON_COMPACT_HEIGHT,
  BUTTON_COMPACT_RADIUS, COMPACT_INSETS, dropdownAnimation, dropdownExpandTransition
} from '../theme/DesignTokens';

@Component
export struct ListenerPortCard {
  @Prop isDark: boolean = false;
  @StorageProp(LISTENER_STATUS) @Watch('syncStatus') private status: string = '';
  @State private view: ListenerView = proxyListeners.view();
  @State private mixed: string = '';
  @State private control: string = '';
  @State private open: boolean = false;
  @State private busy: boolean = false;
  @State private feedback: string = '';
  private dirty: boolean = false;
  private disposed: boolean = true;
  private lifecycleEpoch: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    this.busy = false;
    this.dirty = false;
    this.syncStatus();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
  }

  private palette(): Palette { return getPalette(this.isDark); }

  private syncStatus(): void {
    if (this.disposed) { return; }
    this.view = proxyListeners.view();
    if (!this.dirty) { this.fill(this.view.pending ?? this.view.selected); }
  }

  private fill(pair: ListenerPair): void {
    this.mixed = pair.mixedPort.toString();
    this.control = pair.controllerPort.toString();
    this.feedback = '';
  }

  private summary(): string {
    const pair: ListenerPair = this.view.selected;
    return '代理 ' + pair.mixedPort + ' · 控制 ' + pair.controllerPort;
  }

  private note(): string {
    if (this.view.problem) { return this.view.problem; }
    if (this.view.pending) {
      return '待重启 · 代理 ' + this.view.pending.mixedPort + ' · 控制 ' + this.view.pending.controllerPort;
    }
    if (this.view.changed) { return this.view.verified ? '已自动避开冲突，端口已验证' : '已避开冲突，待代理启动验证'; }
    return this.view.verified ? '端口已验证' : '待代理启动验证';
  }

  private toggle(): void {
    if (this.disposed || this.busy) { return; }
    const epoch: number = this.lifecycleEpoch;
    const next: boolean = !this.open;
    animateAt120Hz(this.getUIContext(), DROPDOWN_ANIM_MS,
      curves.responsiveSpringMotion(0.3, 0.9), (): void => {
        if (!this.disposed && epoch === this.lifecycleEpoch) { this.open = next; }
      });
  }

  private async save(): Promise<void> {
    if (this.busy || this.disposed) { return; }
    const ports: ListenerPair = { mixedPort: Number(this.mixed), controllerPort: Number(this.control) };
    if (!validListeners(ports)) {
      this.feedback = '请输入两个不同的端口号，范围 1–65535。';
      return;
    }
    if (!this.view.pending && this.view.verified && this.view.selected.mixedPort === ports.mixedPort &&
      this.view.selected.controllerPort === ports.controllerPort) {
      this.feedback = '正在使用这两个端口。';
      return;
    }
    const epoch: number = this.lifecycleEpoch;
    this.feedback = '';
    this.busy = true;
    try {
      const context: common.Context | undefined = this.getUIContext().getHostContext();
      if (!context) { this.feedback = '暂时无法重启，请稍后重试。'; return; }
      const choice = await this.getUIContext().getPromptAction().showDialog({
        title: '保存端口并重启应用？',
        message: '重启会中断当前连接，请先保存未发送的内容。代理启动验证成功后会记住新端口。',
        buttons: [
          { text: '取消', color: this.palette().textSecondary },
          { text: '保存并重启', color: this.palette().accent }
        ]
      });
      if (this.disposed || epoch !== this.lifecycleEpoch || choice.index !== 1) { return; }
      try {
        await proxyListeners.stage(CoreServices.prefs, ports);
      } catch (err) {
        if (!this.disposed && epoch === this.lifecycleEpoch) {
          const message: string = (err as Error).message;
          this.feedback = message === '代理端口已被占用' || message === '控制端口已被占用'
            ? message + '，请换一个。' : '检查或保存失败，原端口保持不变。';
        }
        return;
      }
      if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
      this.dirty = false;
      this.syncStatus();
      if (!this.view.pending) { return; }
      try {
        const bundle = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
        const want: Want = { bundleName: bundle.name, abilityName: 'EntryAbility' };
        context.getApplicationContext().restartApp(want);
      } catch (err) {
        this.feedback = '端口已保存，将在下次启动应用时验证。';
      }
    } catch (err) {
      // A dismissed confirmation leaves the draft available for editing.
    } finally {
      if (!this.disposed && epoch === this.lifecycleEpoch) { this.busy = false; }
    }
  }

  @Builder
  private portField(label: string, inbound: boolean) {
    Column({ space: SPACE_SM }) {
      Text(label)
        .fontSize(TITLE_ROW)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.palette().textPrimary)
      TextInput({ text: inbound ? this.mixed : this.control, placeholder: '1–65535' })
        .fontSize(BODY)
        .fontWeight(WEIGHT_REGULAR)
        .type(InputType.Number)
        .maxLength(5)
        .enableAutoFill(false)
        .height(FIELD_HEIGHT)
        .padding({ left: SPACE_MD, right: SPACE_MD })
        .fontColor(this.palette().textPrimary)
        .backgroundColor(this.palette().bgElevated)
        .borderRadius(CONTROL_RADIUS)
        .placeholderFont(FIELD_PLACEHOLDER)
        .placeholderColor(this.palette().textMuted)
        .enabled(!this.busy)
        .accessibilityText(label)
        .onChange((value: string) => {
          this.dirty = true;
          this.feedback = '';
          if (inbound) { this.mixed = value; } else { this.control = value; }
        })
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Column({ space: SPACE_SM }) {
      Row({ space: SPACE_SM }) {
        Column({ space: 4 }) {
          Text('本地监听端口')
            .fontSize(TITLE_SECTION)
            .fontWeight(WEIGHT_SEMI)
            .fontColor(this.palette().textPrimary)
          Text(this.summary())
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(this.palette().textSecondary)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        Text(this.open ? '收起' : '修改')
          .fontSize(BUTTON_COMPACT)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().accent)
        SymbolGlyph($r('sys.symbol.chevron_down'))
          .fontSize(BUTTON_COMPACT)
          .fontColor([this.palette().accent])
          .rotate({ angle: this.open ? 180 : 0 })
          .animation(dropdownAnimation())
      }
      .width('100%')
      .constraintSize({ minHeight: 44 })
      .accessibilityText('本地监听端口，' + this.summary() + (this.open ? '，收起' : '，修改'))
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .onClick(() => { this.toggle(); })

      if (this.open || this.view.problem || this.view.changed || this.view.pending) {
        Text(this.note())
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.view.problem ? this.palette().danger : this.palette().textSecondary)
          .width('100%')
      }
      if (this.open) {
        Column({ space: SPACE_MD }) {
          Row({ space: SPACE_MD }) {
            this.portField('代理端口', true)
            this.portField('控制端口', false)
          }
          .width('100%')
          Text('启动时自动检查。只有端口被占用时，才会换用空闲端口。')
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(this.palette().textSecondary)
            .width('100%')
          Text('保存后将重启应用生效')
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(this.palette().warning)
            .width('100%')
          if (this.feedback) {
            Text(this.feedback)
              .fontSize(CAPTION)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(this.palette().warning)
              .width('100%')
          }
          Row({ space: SPACE_SM }) {
            Button('填入默认值', { type: ButtonType.Normal })
              .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
              .fontSize(BUTTON_COMPACT)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(this.palette().accent)
              .backgroundColor(this.palette().bgElevated)
              .borderRadius(BUTTON_COMPACT_RADIUS)
              .height(BUTTON_COMPACT_HEIGHT)
              .padding(COMPACT_INSETS)
              .layoutWeight(1)
              .responseRegion({ x: 0, y: -6, width: '100%', height: 44 })
              .enabled(!this.busy)
              .onClick(() => { this.dirty = true; this.fill(defaultListeners()); })
            Button('保存并重启', { type: ButtonType.Normal })
              .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
              .fontSize(BUTTON_COMPACT)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor('#FFFFFF')
              .backgroundColor(this.palette().accentSolid)
              .borderRadius(BUTTON_COMPACT_RADIUS)
              .height(BUTTON_COMPACT_HEIGHT)
              .padding(COMPACT_INSETS)
              .layoutWeight(1)
              .responseRegion({ x: 0, y: -6, width: '100%', height: 44 })
              .enabled(!this.busy)
              .onClick(() => { this.save(); })
          }
          .width('100%')
          .padding({ top: 6, bottom: 6 })
        }
        .width('100%')
        .clip(true)
        .transition(dropdownExpandTransition())
      }
    }
    .padding(CARD_PADDING)
    .width('100%')
    .backgroundColor(this.palette().bgCard)
    .border({ width: CARD_BORDER, color: this.palette().border })
    .borderRadius(CARD_RADIUS)
    .clip(true)
  }
}
