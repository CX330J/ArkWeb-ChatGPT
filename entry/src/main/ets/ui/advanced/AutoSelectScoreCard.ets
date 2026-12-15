import { curves } from '@kit.ArkUI';
import { animateAt120Hz } from '../../core/performance/FrameRateHelper';
import { AutoSelectScoreWeights } from '../../contracts/ProxyContracts';
import {
  defaultAutoSelectScoreWeights,
  equalAutoSelectScoreWeights,
  hasAutoSelectScoreWeight,
  latencyPreferredAutoSelectScoreWeights,
  normalizeAutoSelectScoreWeights,
  normalizeAutoSelectWeight
} from '../../proxy/core/AutoSelectScorePolicy';
import { DropdownLabel, NumberFieldRow, ErrorBanner } from '../proxy/ProxyUiWidgets';
import { PROXY_UI_DARK_KEY, ProxyUiColors, isProxyUiDark } from '../proxy/ProxyUiModels';
import {
  DROPDOWN_ANIM_MS,
  dropdownExpandTransition,
  CARD_RADIUS,
  CARD_BORDER,
  CARD_PADDING,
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

@Component
export struct AutoSelectScoreCard {
  @Prop @Watch('syncWeights') weights: AutoSelectScoreWeights = defaultAutoSelectScoreWeights();
  @Prop saving: boolean = false;
  @Prop lastError: string = '';
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onSave: (weights: AutoSelectScoreWeights) => void = () => {};
  @State private draft: AutoSelectScoreWeights = defaultAutoSelectScoreWeights();
  @State private expanded: boolean = false;
  @State private inputError: string = '';
  private adoptedWeights: AutoSelectScoreWeights = defaultAutoSelectScoreWeights();

  private disposed: boolean = false;
  private lifecycleEpoch: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
    this.syncWeights();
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

  private syncWeights(): void {
    const next: AutoSelectScoreWeights = normalizeAutoSelectScoreWeights(this.weights);
    // Background snapshots recreate the prop object. Only a real saved-value
    // change may replace an in-progress edit.
    if (!equalAutoSelectScoreWeights(next, this.adoptedWeights)) {
      this.adoptedWeights = next;
      this.draft = normalizeAutoSelectScoreWeights(next);
    }
  }

  private updateWeight(key: string, text: string): void {
    if (text.trim().length === 0 || !Number.isFinite(Number(text))) {
      return;
    }
    const next: AutoSelectScoreWeights = {
      latency: this.draft.latency,
      success: this.draft.success,
      jitter: this.draft.jitter,
      nodeFailure: this.draft.nodeFailure,
      hostFailure: this.draft.hostFailure,
      sampleConfidence: this.draft.sampleConfidence
    };
    const value: number = normalizeAutoSelectWeight(Number(text));
    if (key === 'latency') {
      next.latency = value;
    } else if (key === 'success') {
      next.success = value;
    } else if (key === 'jitter') {
      next.jitter = value;
    } else if (key === 'nodeFailure') {
      next.nodeFailure = value;
    } else if (key === 'hostFailure') {
      next.hostFailure = value;
    } else if (key === 'sampleConfidence') {
      next.sampleConfidence = value;
    }
    this.draft = next;
    this.inputError = '';
  }

  private save(): void {
    if (!hasAutoSelectScoreWeight(this.draft)) {
      this.inputError = '至少保留一项大于 0 的权重';
      return;
    }
    this.inputError = '';
    this.onSave(normalizeAutoSelectScoreWeights(this.draft));
  }

  @Builder
  compactAction(label: string, action: () => void) {
    Button(label, { type: ButtonType.Normal })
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
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
      .onClick(action)
      .accessibilityText('自动选优权重' + label)
  }

  build() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Text('自动选优评分权重')
          .fontSize(TITLE_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .layoutWeight(1)
        DropdownLabel({ isOpen: this.expanded, closedLabel: '展开',
          ink: ProxyUiColors.primary(this.darkMode) })
      }
      .width('100%')
      .height(40)
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .onClick(() => this.toggleDetails())
      .accessibilityText('自动选优评分权重，' + (this.expanded ? '已展开，点击收起' : '已收起，点击展开'))

      if (this.expanded) {
        Column({ space: 8 }) {
          Text('各项独立设置 0–300，100 为原始权重，0 表示忽略；不需要合计 100。')
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(ProxyUiColors.textSecondary(this.darkMode))
            .width('100%')
          NumberFieldRow({
            label: '延迟权重', fieldValue: this.draft.latency.toString(),
            onFieldChange: (value: string) => this.updateWeight('latency', value)
          })
          NumberFieldRow({
            label: '成功率权重', fieldValue: this.draft.success.toString(),
            onFieldChange: (value: string) => this.updateWeight('success', value)
          })
          NumberFieldRow({
            label: '抖动权重', fieldValue: this.draft.jitter.toString(),
            onFieldChange: (value: string) => this.updateWeight('jitter', value)
          })
          NumberFieldRow({
            label: '近期失败权重', fieldValue: this.draft.nodeFailure.toString(),
            onFieldChange: (value: string) => this.updateWeight('nodeFailure', value)
          })
          NumberFieldRow({
            label: '共享服务器失败权重', fieldValue: this.draft.hostFailure.toString(),
            onFieldChange: (value: string) => this.updateWeight('hostFailure', value)
          })
          NumberFieldRow({
            label: '样本可信度权重', fieldValue: this.draft.sampleConfidence.toString(),
            onFieldChange: (value: string) => this.updateWeight('sampleConfidence', value)
          })
          Text('保存后用于启动、手动选优和后台切换评分。连接验证、切换冷却与候选范围仍生效。')
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(ProxyUiColors.textSecondary(this.darkMode))
            .width('100%')
          if (this.inputError.length > 0 || this.lastError.length > 0) {
            ErrorBanner({ message: this.inputError.length > 0 ? this.inputError : this.lastError })
          }
          Row({ space: 8 }) {
            this.compactAction('延迟优先', (): void => {
              this.draft = latencyPreferredAutoSelectScoreWeights();
              this.inputError = '';
            })
            this.compactAction('恢复默认', (): void => {
              this.draft = defaultAutoSelectScoreWeights();
              this.inputError = '';
            })
            Blank()
            this.compactAction(this.saving ? '保存中…' : '保存', (): void => this.save())
          }
          .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .clip(true)
        .transition(dropdownExpandTransition())
      } else {
        Text('延迟 ' + normalizeAutoSelectScoreWeights(this.weights).latency.toString()
          + ' · 成功率 ' + normalizeAutoSelectScoreWeights(this.weights).success.toString()
          + ' · 抖动 ' + normalizeAutoSelectScoreWeights(this.weights).jitter.toString())
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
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
