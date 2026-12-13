import { normalizePoolTargetCount } from '../../proxy/core/PoolTargetPolicy';
import {
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  isProxyUiDark
} from '../proxy/ProxyUiModels';
import { NumberFieldRow, PrimaryButton, ErrorBanner } from '../proxy/ProxyUiWidgets';
import { CARD_RADIUS, FONT_CAPTION, FONT_SECTION, WEIGHT_SEMI } from '../theme/DesignTokens';

/** Shared across both advanced-proxy sub-tabs; saves only the pool target. */
@Component
export struct PoolTargetCard {
  @Prop @Watch('syncTarget') targetCount: number = 10;
  @Prop autoScreenEnabled: boolean = true;
  @Prop saving: boolean = false;
  @Prop lastError: string = '';
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onSave: (count: number) => void = () => {};
  @State private draftCount: number = 10;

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
    Column({ space: 10 }) {
      Text('节点池')
        .fontSize(FONT_SECTION)
        .fontWeight(WEIGHT_SEMI)
        .fontColor(ProxyUiColors.text(this.darkMode))

      NumberFieldRow({
        label: '可用节点目标数',
        hint: '1–60 个',
        fieldValue: this.draftCount.toString(),
        onFieldChange: (value: string) => this.updateCount(value)
      })

      Text(this.autoScreenEnabled
        ? '低于目标时自动补充，达到后停止筛查。已有可用节点继续保留。'
        : '开启“智能筛选”中的后台自动补池后，按此数量补充可用节点。')
        .fontSize(FONT_CAPTION)
        .fontColor(ProxyUiColors.textSecondary(this.darkMode))
        .width('100%')

      if (this.lastError.length > 0) {
        ErrorBanner({ message: this.lastError })
      }

      PrimaryButton({
        label: this.saving ? '保存中…' : '保存数量',
        isEnabled: !this.saving,
        onButtonClick: (): void => this.onSave(this.draftCount)
      })
    }
    .width('100%')
    .padding(14)
    .borderRadius(CARD_RADIUS)
    .backgroundColor(ProxyUiColors.card(this.darkMode))
    .alignItems(HorizontalAlign.Start)
  }
}
