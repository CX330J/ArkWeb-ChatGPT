import { normalizePoolTargetCount } from '../../proxy/core/PoolTargetPolicy';
import {
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  isProxyUiDark
} from '../proxy/ProxyUiModels';
import { NumberFieldRow, ErrorBanner } from '../proxy/ProxyUiWidgets';
import {
  CARD_RADIUS,
  CARD_BORDER,
  CARD_PADDING,
  CARD_GAP,
  TITLE_SECTION,
  BUTTON_COMPACT,
  CAPTION,
  BUTTON_COMPACT_HEIGHT,
  BUTTON_COMPACT_RADIUS,
  COMPACT_INSETS,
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
  @Prop lastError: string = '';
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onSave: (count: number) => void = () => {};
  @State private draftCount: number = 10;
  @State private expanded: boolean = false;

  aboutToAppear(): void {
    this.syncTarget();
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
        Text('目标 ' + normalizePoolTargetCount(this.targetCount).toString() + ' 个')
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .layoutWeight(1)
          .textAlign(TextAlign.End)
        Text(this.expanded ? '收起 ▴' : '展开 ▾')
          .fontSize(BUTTON_COMPACT)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.primary(this.darkMode))
          .height(BUTTON_COMPACT_HEIGHT)
          .borderRadius(BUTTON_COMPACT_RADIUS)
          .padding(COMPACT_INSETS)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
      }
        .width('100%')
        .height(40)
        .onClick(() => this.expanded = !this.expanded)
        .accessibilityText('节点池设置，' + (this.expanded ? '已展开，点击收起' : '已收起，点击展开'))

      if (this.expanded) {
        NumberFieldRow({
          label: '可用节点目标数',
          hint: '1–60 个',
          fieldValue: this.draftCount.toString(),
          onFieldChange: (value: string) => this.updateCount(value)
        })

        Text(this.autoScreenEnabled
          ? '低于目标时自动补充，已有可用节点继续保留。'
          : '开启后台自动补池后，按此数量补充可用节点。')
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .width('100%')

        if (this.lastError.length > 0) {
          ErrorBanner({ message: this.lastError })
        }

        Row() {
          Button(this.saving ? '保存中…' : '保存', { type: ButtonType.Normal })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .fontSize(BUTTON_COMPACT)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(ProxyUiColors.primary(this.darkMode))
            .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
            .enabled(!this.saving)
            .height(BUTTON_COMPACT_HEIGHT)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .padding(COMPACT_INSETS)
            .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
            .onClick(() => this.onSave(this.draftCount))
            .accessibilityText('保存节点池数量')
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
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
