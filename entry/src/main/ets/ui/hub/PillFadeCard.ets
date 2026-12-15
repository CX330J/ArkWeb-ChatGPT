import { curves } from '@kit.ArkUI';
import { CoreServices } from '../../core/CoreServices';
import { animateAt120Hz } from '../../core/performance/FrameRateHelper';
import {
  PILL_FADE_KEY, PILL_MAX_FADE, PILL_MAX_DELAY, PillFadeOptions, pillFadeOptions, readPillFade
} from '../../core/storage/PillFadeSettings';
import {
  Palette, getPalette, TITLE_SECTION, TITLE_ROW, CAPTION, BUTTON_COMPACT, WEIGHT_MEDIUM, WEIGHT_SEMI, WEIGHT_REGULAR,
  CARD_PADDING, CARD_BORDER, CARD_RADIUS, SPACE_SM, DROPDOWN_ANIM_MS,
  BUTTON_COMPACT_HEIGHT, BUTTON_COMPACT_RADIUS, COMPACT_INSETS,
  dropdownAnimation, dropdownExpandTransition
} from '../theme/DesignTokens';

enum FadeField { Docked, Idle, Seconds }

@Component
export struct PillFadeCard {
  @Prop isDark: boolean = false;
  @StorageProp(PILL_FADE_KEY) @Watch('reload') private raw: string = '';
  @State private draft: PillFadeOptions = pillFadeOptions();
  @State private open: boolean = false;
  @State private failed: boolean = false;
  private lifecycleEpoch: number = 0;
  private revision: number = 0;
  private pending: boolean = false;
  private editing: boolean = false;
  private disposed: boolean = true;

  aboutToAppear(): void {
    this.disposed = false;
    this.pending = false;
    this.editing = false;
    this.reload();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
  }

  private reload(): void {
    if (!this.disposed && !this.editing && !this.pending) {
      this.draft = readPillFade(this.raw);
    }
  }

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  private summary(): string {
    if (!this.draft.enabled) { return '已关闭，胶囊保持清晰'; }
    const edge: string = '贴边 ' + this.draft.docked + '%';
    return this.draft.idle === this.draft.docked ? edge : edge + ' · ' +
      this.draft.seconds + ' 秒后 ' + this.draft.idle + '%';
  }

  private async save(): Promise<void> {
    if (this.disposed) { return; }
    const epoch: number = this.lifecycleEpoch;
    const revision: number = ++this.revision;
    this.pending = true;
    this.failed = false;
    const raw: string = JSON.stringify(this.draft);
    try {
      // PreferencesStore serializes writes to this key. A completed save also
      // reaches a newly opened panel if the original panel has already closed.
      await CoreServices.prefs.putStringDurable(PILL_FADE_KEY, raw);
      AppStorage.setOrCreate<string>(PILL_FADE_KEY, raw);
    } catch (err) {
      if (!this.disposed && epoch === this.lifecycleEpoch && revision === this.revision) {
        this.failed = true;
        if (!this.editing) { this.draft = readPillFade(this.raw); }
      }
    } finally {
      if (!this.disposed && epoch === this.lifecycleEpoch && revision === this.revision) {
        this.pending = false;
      }
    }
  }

  private change(field: FadeField, value: number, mode: SliderChangeMode): void {
    if (this.disposed) { return; }
    const commit: boolean = mode === SliderChangeMode.End || mode === SliderChangeMode.Click;
    this.editing = !commit;
    const d: PillFadeOptions = this.draft;
    this.draft = pillFadeOptions(d.enabled, field === FadeField.Docked ? value : d.docked,
      field === FadeField.Idle ? value : d.idle, field === FadeField.Seconds ? value : d.seconds);
    if (commit) { this.save(); }
  }

  private toggleOpen(): void {
    if (this.disposed) { return; }
    const epoch: number = this.lifecycleEpoch;
    const next: boolean = !this.open;
    animateAt120Hz(this.getUIContext(), DROPDOWN_ANIM_MS,
      curves.responsiveSpringMotion(0.3, 0.9), (): void => {
        if (!this.disposed && epoch === this.lifecycleEpoch) { this.open = next; }
      });
  }

  private fieldValue(field: FadeField): number {
    if (field === FadeField.Seconds) { return this.draft.seconds; }
    return field === FadeField.Idle ? this.draft.idle : this.draft.docked;
  }

  private fieldMin(field: FadeField): number {
    if (field === FadeField.Seconds) { return 1; }
    return field === FadeField.Idle && this.draft.docked < PILL_MAX_FADE ? this.draft.docked : 0;
  }

  @Builder
  private adjust(label: string, field: FadeField, unit: string, max: number, step: number) {
    Row({ space: SPACE_SM }) {
      Text(label)
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(this.palette().textSecondary)
        .constraintSize({ minWidth: 64 })
      Slider({ value: this.fieldValue(field), min: this.fieldMin(field), max: max, step: step })
        .enabled(field !== FadeField.Idle || this.draft.docked < PILL_MAX_FADE)
        .layoutWeight(1)
        .selectedColor(this.palette().accent)
        .trackColor(this.palette().border)
        .accessibilityText(label + '，' + this.fieldValue(field) + unit)
        .onChange((next: number, mode: SliderChangeMode) => { this.change(field, next, mode); })
      Text(this.fieldValue(field) + unit)
        .fontSize(TITLE_ROW)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.palette().textPrimary)
        .textAlign(TextAlign.End)
        .width(48)
    }
    .width('100%')
    .constraintSize({ minHeight: 44 })
  }

  build() {
    Column() {
      Row({ space: SPACE_SM }) {
        Column({ space: 4 }) {
          Text('胶囊透明度')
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
        Text(this.open ? '收起' : '调整')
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
      .accessibilityText('胶囊透明度，' + this.summary() + (this.open ? '，收起' : '，调整'))
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .onClick(() => { this.toggleOpen(); })

      if (this.open) {
        Column() {
          Row({ space: SPACE_SM }) {
            Text('自动变淡')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(this.palette().textPrimary)
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.draft.enabled })
              .selectedColor(this.palette().accentSolid)
              .accessibilityText('胶囊自动变淡')
              .onChange((on: boolean) => {
                if (this.disposed || on === this.draft.enabled) { return; }
                this.editing = false;
                this.draft = pillFadeOptions(on, this.draft.docked, this.draft.idle, this.draft.seconds);
                this.save();
              })
          }
          .width('100%')
          .constraintSize({ minHeight: 44 })

          if (this.draft.enabled) {
            this.adjust('贴边透明度', FadeField.Docked, '%', PILL_MAX_FADE, 5)
            this.adjust('闲置透明度', FadeField.Idle, '%', PILL_MAX_FADE, 5)
            this.adjust('闲置时间', FadeField.Seconds, ' 秒', PILL_MAX_DELAY, 1)
          }
          Row({ space: SPACE_SM }) {
            Text('数值越大越透明，触碰时恢复清晰。')
              .fontSize(CAPTION)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(this.palette().textTertiary)
              .layoutWeight(1)
            Button('恢复默认', { type: ButtonType.Normal })
              .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
              .fontSize(BUTTON_COMPACT)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(this.palette().accent)
              .backgroundColor(this.palette().bgElevated)
              .borderRadius(BUTTON_COMPACT_RADIUS)
              .height(BUTTON_COMPACT_HEIGHT)
              .padding(COMPACT_INSETS)
              .responseRegion({ x: 0, y: -6, width: '100%', height: 44 })
              .accessibilityText('恢复胶囊透明度默认值')
              .onClick(() => {
                this.editing = false;
                this.draft = pillFadeOptions();
                this.save();
              })
          }
          .width('100%')
          .padding({ top: SPACE_SM })
        }
        .width('100%')
        .padding({ top: SPACE_SM })
        .clip(true)
        .transition(dropdownExpandTransition())
      }
      if (this.failed) {
        Text('透明度未保存，请重试')
          .width('100%')
          .padding({ top: SPACE_SM })
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.palette().danger)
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
