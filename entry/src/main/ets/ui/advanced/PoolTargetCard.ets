import { curves } from '@kit.ArkUI';
import { animateAt120Hz } from '../../core/performance/FrameRateHelper';
import { normalizePoolTargetCount } from '../../proxy/core/PoolTargetPolicy';
import {
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  isProxyUiDark
} from '../proxy/ProxyUiModels';
import { DropdownLabel, NumberFieldRow, ToggleRow } from '../proxy/ProxyUiWidgets';
import {
  DROPDOWN_ANIM_MS,
  dropdownExpandTransition,
  CARD_RADIUS,
  CARD_BORDER,
  CARD_PADDING,
  CARD_GAP,
  TITLE_SECTION,
  BUTTON_PRIMARY,
  CAPTION,
  BUTTON_PRIMARY_HEIGHT,
  BUTTON_PRIMARY_RADIUS,
  PRIMARY_INSETS,
  WEIGHT_REGULAR,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI
} from '../theme/DesignTokens';

/** Compact, collapsible pool settings owned by the smart-filter tab. */
@Component
export struct PoolTargetCard {
  @Prop @Watch('syncTarget') targetCount: number = 10;
  @Prop autoScreenEnabled: boolean = true;
  @Prop saving: boolean = false;
  @Prop availableCount: number = 0;
  onToggleAutoSilentScreen: (enabled: boolean) => void = () => {};
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onSave: (count: number) => void = () => {};
  @State private draftCount: number = 10;
  @State private expanded: boolean = false;

  private disposed: boolean = false;
  private lifecycleEpoch: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
    this.syncTarget();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
  }

  private toggleDetails(): void {
    if (this.disposed) { return; }
    const epoch: number = this.lifecycleEpoch;
    animateAt120Hz(this.getUIContext(), DROPDOWN_ANIM_MS,
      curves.responsiveSpringMotion(0.3, 0.9), (): void => {
        if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
        this.expanded = !this.expanded;
      });
  }

  private syncTarget(): void {
    this.draftCount = normalizePoolTargetCount(this.targetCount);
  }

  private updateCount(value: string): void {
    const parsed: number = Number(value);
    if (value.trim().length > 0 && Number.isFinite(parsed)) {
      this.draftCount = normalizePoolTargetCount(parsed);
    }
  }

  build() {
    Column({ space: CARD_GAP }) {
      Row({ space: 8 }) {
        Text('节点池')
          .fontSize(TITLE_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(ProxyUiColors.text(this.darkMode))
        Text((this.autoScreenEnabled ? '可用 ' : '已暂停 · ') +
          this.availableCount.toString() + ' / ' + normalizePoolTargetCount(this.targetCount).toString())
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .layoutWeight(1)
          .textAlign(TextAlign.End)
        DropdownLabel({ isOpen: this.expanded, closedLabel: '展开',
          ink: ProxyUiColors.primary(this.darkMode) })
      }
        .width('100%')
        .height(40)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
        .onClick(() => this.toggleDetails())
        .accessibilityText('节点池设置，' + (this.expanded ? '已展开，点击收起' : '已收起，点击展开'))

      if (this.expanded) {
        Column({ space: CARD_GAP }) {
          ToggleRow({
            label: '后台自动补池',
            isOn: this.autoScreenEnabled,
            pending: this.saving,
            onToggle: (on: boolean): void => {
              if (!this.disposed && !this.saving && on !== this.autoScreenEnabled) { this.onToggleAutoSilentScreen(on); }
            }
          })
          NumberFieldRow({
            label: '目标数量（1–60）',
            fieldValue: this.draftCount.toString(),
            onFieldChange: (value: string) => this.updateCount(value)
          })

          Row() {
            Button(this.saving ? '保存中…' : '保存目标', { type: ButtonType.Normal })
              .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
              .fontSize(BUTTON_PRIMARY)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.primary(this.darkMode))
              .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
              .enabled(!this.saving)
              .height(BUTTON_PRIMARY_HEIGHT)
              .borderRadius(BUTTON_PRIMARY_RADIUS)
              .padding(PRIMARY_INSETS)
              .width('100%')
              .responseRegion({ x: 0, y: -2, width: '100%', height: 44 })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              .onClick(() => this.onSave(this.draftCount))
              .accessibilityText('保存节点池数量')
          }
          .width('100%')
          .justifyContent(FlexAlign.End)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .clip(true)
        .transition(dropdownExpandTransition())
      }
    }
    .width('100%')
    .padding(CARD_PADDING)
    .backgroundColor(ProxyUiColors.card(this.darkMode))
    .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
    .borderRadius(CARD_RADIUS)
    .alignItems(HorizontalAlign.Start)
  }
}
