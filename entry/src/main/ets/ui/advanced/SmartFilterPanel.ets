/**
 * SmartFilterPanel.ets — plain-language smart node filtering.
 *
 * Radical simplification for normal users:
 *   - Card 1 `智能筛选`: one primary action, compact progress, apply button.
 *   - Card 2 `常用偏好`: only three plain-language controls + save.
 *   - Card 3: a default-collapsed `高级设置` drawer that folds every
 *     router-grade rule (blocked regions, dedupe, multiplier, ISP,
 *     strict-unknown penalty, scoring weights).
 *
 * The screening engine, static filter engine and scoring pipeline are
 * untouched; this file only projects the same @Prop / callback contract
 * with zero subtitles and zero horizontal overflow.
 */

import { curves } from '@kit.ArkUI';
import {
  NodeFilterConfig,
  ScreeningPhase,
  ScreeningProgress,
  ScoreWeights
} from '../../contracts/ProxyContracts';
import { defaultFilterConfig } from '../../proxy/filter/FilterEngine';
import { FONT_CAPTION } from '../theme/DesignTokens';
import { animateAt120Hz, FRAME_RATE_120HZ } from '../../core/performance/FrameRateHelper';
import {
  formatDelayText,
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  isProxyUiDark,
  screeningPercent,
  normalizeScoreWeightsSum,
  ScreenedNodeBrief,
  stripInvisibleTwFlag
} from '../proxy/ProxyUiModels';
import {
  FilterChip,
  ToggleRow,
  NumberFieldRow,
  PrimaryButton,
  ErrorBanner,
  WeightSliderRow
} from '../proxy/ProxyUiWidgets';

/** Immutable chip definition pairing a value with its label. */
class ChipDef {
  readonly value: string;
  readonly label: string;

  constructor(value: string, label: string) {
    this.value = value;
    this.label = label;
  }
}

/** Blocked-region chip set (OpenWrt BLOCKED_RULE coverage). */
const BLOCKED_REGIONS: Array<string> =
  ['HK', 'MO', 'CN', 'RU', 'IR', 'KP', 'CU', 'SY', 'BY', 'VE', 'MM', 'SD'];

/** Dedupe mode chips (values match the filter engine's canonical keys). */
const DEDUPE_CHIPS: Array<ChipDef> = [
  new ChipDef('name', '按名称'),
  new ChipDef('server_port', '按地址'),
  new ChipDef('exit_ip', '按出口IP')
];

/** ISP allow-list chips (empty value = no ISP filter). */
const ISP_CHIPS: Array<ChipDef> = [
  new ChipDef('', '不限'),
  new ChipDef('电信', '电信'),
  new ChipDef('联通', '联通'),
  new ChipDef('移动', '移动'),
  new ChipDef('CN2', 'CN2')
];

/** Preferred-region presets (plain-language, no region jargon). */
const PREF_US: Array<string> = ['US', 'JP', 'SG'];
const PREF_APAC: Array<string> = ['JP', 'SG', 'US'];
const PREF_NONE: Array<string> = [];

/** 120 Hz interpolation windows for chips and the expert drawer. */
const CHIP_ANIM_MS: number = 140;
const DRAWER_ANIM_MS: number = 180;

/** Order-sensitive region list equality for preset selection. */
function regionsEqual(a: Array<string>, b: Array<string>): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      return false;
    }
  }
  return true;
}

@Component
export struct SmartFilterPanel {
  // ---- data ---------------------------------------------------------------
  @Prop @Watch('onFilterConfigPropChanged') filterConfig: NodeFilterConfig = defaultFilterConfig();
  @Prop progress: ScreeningProgress = defaultProgress();
  @Prop screeningActive: boolean = false;
  @Prop hasPendingResult: boolean = false;
  /** Top-3 winners of the last completed screening (empty before any run). */
  @Prop topNodes: Array<ScreenedNodeBrief> = [];
  @Prop lastError: string = '';
  @Prop saving: boolean = false;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  // ---- callbacks ----------------------------------------------------------
  onStartScreening: () => void = () => {};
  onCancelScreening: () => void = () => {};
  onApplyResult: () => void = () => {};
  /** One-tap switch straight to a Top-3 winner. */
  onApplyScreenedNode: (nodeName: string) => void = () => {};
  onConfigChange: (config: NodeFilterConfig) => void = () => {};
  onSave: () => void = () => {};

  // ---- local state --------------------------------------------------------
  @State private expertExpanded: boolean = false;
  @State multiplierText: string = '';

  /** True while the 倍率上限 field has focus (external sync paused). */
  private multiplierEditing: boolean = false;

  aboutToAppear(): void {
    this.syncFromConfig(this.filterConfig);
  }

  /**
   * Host config echo arrived (e.g. another card saved): adopt its multiplier
   * unless the user is mid-edit in that exact field.
   */
  private onFilterConfigPropChanged(): void {
    if (!this.multiplierEditing) {
      this.syncFromConfig(this.filterConfig);
    }
  }

  private syncFromConfig(config: NodeFilterConfig): void {
    this.multiplierText = config.maxMultiplier > 0 ? config.maxMultiplier.toString() : '0';
  }

  /**
   * A focused numeric field commits on blur; blur it before a save/start so
   * a value typed moments earlier is not left behind in the draft field.
   */
  private flushPendingEdits(): void {
    try {
      this.getUIContext().getFocusController().clearFocus();
    } catch (err) {
      // No focused field — nothing to flush.
    }
  }

  /**
   * Emits the draft config. Legacy defaults are normalized first: the engine
   * treats an empty ISP string as "no ISP filter" (not the literal `any`) and
   * `server_port` as the address dedupe key (not `host_port`).
   */
  private emitConfig(): void {
    if (this.filterConfig.ispFilter === 'any') {
      this.filterConfig.ispFilter = '';
    }
    if (this.filterConfig.dedupeMode === 'host_port') {
      this.filterConfig.dedupeMode = 'server_port';
    }
    this.onConfigChange(this.filterConfig);
  }

  private isIspSelected(value: string): boolean {
    if (value.length === 0) {
      return this.filterConfig.ispFilter.length === 0 || this.filterConfig.ispFilter === 'any';
    }
    return this.filterConfig.ispFilter === value;
  }

  private isDedupeSelected(value: string): boolean {
    if (value === 'name') {
      return this.filterConfig.dedupeMode === 'name'
        || this.filterConfig.dedupeMode === 'none';
    }
    if (value === 'server_port') {
      return this.filterConfig.dedupeMode === 'server_port'
        || this.filterConfig.dedupeMode === 'host_port';
    }
    return this.filterConfig.dedupeMode === value;
  }

  private toggleBlockedRegion(code: string): void {
    const regions: Array<string> = this.filterConfig.blockedRegions;
    const index: number = regions.indexOf(code);
    if (index >= 0) {
      regions.splice(index, 1);
    } else {
      regions.push(code);
    }
    // Visual chip flip first (tap frame), host config echo after.
    animateAt120Hz(this.getUIContext(), CHIP_ANIM_MS,
      curves.responsiveSpringMotion(0.3, 0.9), (): void => {
        this.filterConfig.blockedRegions = regions;
      });
    this.emitConfig();
  }

  private isRegionBlocked(code: string): boolean {
    return this.filterConfig.blockedRegions.indexOf(code) >= 0;
  }

  private applyPreferredPreset(order: Array<string>): void {
    const copy: Array<string> = [];
    for (let i = 0; i < order.length; i++) {
      copy.push(order[i]);
    }
    animateAt120Hz(this.getUIContext(), CHIP_ANIM_MS,
      curves.responsiveSpringMotion(0.3, 0.9), (): void => {
        this.filterConfig.preferredRegions = copy;
      });
    this.emitConfig();
  }

  /** Normalized share (0-100) of one weight dimension for the slider row. */
  private normalizedShare(weight: number): number {
    const w: ScoreWeights = this.filterConfig.weights;
    const total: number = w.ai + w.ipure + w.quality + w.ipcece
      + w.social + w.streaming + w.gaming + w.ecommerce + w.email;
    if (total <= 0 || weight <= 0) {
      return 0;
    }
    return Math.round((weight / total) * 100);
  }

  private setWeight(key: string, value: number): void {
    const w: ScoreWeights = this.filterConfig.weights;
    if (key === 'ai') {
      w.ai = value;
    } else if (key === 'ipure') {
      w.ipure = value;
    } else if (key === 'quality') {
      w.quality = value;
    } else if (key === 'ipcece') {
      w.ipcece = value;
    }
    normalizeScoreWeightsSum(w);
    this.filterConfig.weights = w;
    this.emitConfig();
  }

  private weightOf(key: string): number {
    const w: ScoreWeights = this.filterConfig.weights;
    if (key === 'ai') {
      return w.ai;
    }
    if (key === 'ipure') {
      return w.ipure;
    }
    if (key === 'quality') {
      return w.quality;
    }
    if (key === 'ipcece') {
      return w.ipcece;
    }
    return 0;
  }

  @Builder
  runnerCard() {
    Column({ space: 10 }) {
      Text('智能筛选')
        .fontSize(14)
        .fontWeight(600)
        .fontColor(ProxyUiColors.text(this.darkMode))

      PrimaryButton({
        label: this.screeningActive ? '停止筛选' : '一键智能筛选',
        // 停止筛选 is destructive: danger tint instead of the primary blue.
        danger: this.screeningActive,
        onButtonClick: () => {
          if (this.screeningActive) {
            this.onCancelScreening();
          } else {
            // Push the normalized draft first so the pipeline never starts
            // with a legacy `any` ISP filter.
            this.flushPendingEdits();
            this.emitConfig();
            this.onStartScreening();
          }
        }
      })

      Text('已筛 ' + this.progress.completed.toString() + ' / '
        + this.progress.total.toString() + ' · 合格 '
        + this.progress.qualifiedCount.toString())
        .fontSize(11)
        .fontColor(ProxyUiColors.textSecondary(this.darkMode))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      // Live runner message (phase / per-node status) — never swallowed.
      if (this.progress.message.length > 0) {
        Text(this.progress.message)
          .fontSize(FONT_CAPTION)
          .fontColor(ProxyUiColors.textTertiary(this.darkMode))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .accessibilityText('筛选进度 ' + this.progress.message)
      }

      Progress({
        value: screeningPercent(this.progress.completed, this.progress.total),
        total: 100,
        type: ProgressType.Linear
      })
        .width('100%')
        .height(6)
        .color(ProxyUiColors.primary(this.darkMode))
        .backgroundColor(ProxyUiColors.field(this.darkMode))

      // Actionable Top-3 winners: the user can jump straight to a screened
      // node without opening the explorer and hunting for the name.
      if (this.topNodes.length > 0) {
        Column({ space: 6 }) {
          Text('筛选胜出节点（Top 3）')
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.text(this.darkMode))
            .width('100%')

          ForEach(this.topNodes, (node: ScreenedNodeBrief) => {
            Row({ space: 8 }) {
              Column({ space: 2 }) {
                // Display-only: the CN ROM paints a raw 🇹🇼 pair as a blank
                // gap, so the visible copy drops it; the callback below still
                // receives the RAW node name.
                Text(stripInvisibleTwFlag(node.name))
                  .fontSize(12)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(ProxyUiColors.text(this.darkMode))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')
                Text((node.regionLabel.length > 0 ? node.regionLabel + ' · ' : '')
                  + formatDelayText(node.delayMs) + ' · 评分 '
                  + Math.round(node.score).toString())
                  .fontSize(FONT_CAPTION)
                  .fontColor(ProxyUiColors.textTertiary(this.darkMode))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Button('切到此节点')
                .fontSize(11)
                .fontWeight(FontWeight.Medium)
                .fontColor(ProxyUiColors.primary(this.darkMode))
                .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
                .borderRadius(7)
                .height(28)
                .padding({ left: 8, right: 8 })
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .stateEffect(true)
                // 28vp visual, 36vp minimum touch band.
                .responseRegion({ x: 0, y: -4, width: '100%', height: 36 })
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
                .onClick(() => this.onApplyScreenedNode(node.name))
                .accessibilityText('切换到筛选胜出节点 ' + node.name)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }, (node: ScreenedNodeBrief) => node.name + '_' + node.delayMs.toString()
            + '_' + Math.round(node.score).toString())
        }
        .width('100%')
        .padding(8)
        .borderRadius(8)
        .backgroundColor(ProxyUiColors.field(this.darkMode))
        .alignItems(HorizontalAlign.Start)
      }

      if (this.hasPendingResult) {
        Button('应用筛选结果')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.primary(this.darkMode))
          .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
          .borderRadius(8)
          .height(36)
          .width('100%')
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .accessibilityText('应用筛选结果')
          .onClick(() => this.onApplyResult())
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  prefChip(label: string, selected: boolean, order: Array<string>) {
    Text(label)
      .fontSize(12)
      .fontWeight(selected ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(selected ? '#FFFFFF' : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(selected ? ProxyUiColors.chipSelected(this.darkMode)
        : ProxyUiColors.chipRest(this.darkMode))
      .borderRadius(8)
      .height(32)
      .textAlign(TextAlign.Center)
      .layoutWeight(1)
      // 32vp visual, 36vp minimum touch band.
      .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
      .onClick(() => this.applyPreferredPreset(order))
      .accessibilityText('地区偏好 ' + label + (selected ? '，已选中' : '，未选中'))
  }

  @Builder
  preferenceCard() {
    Column({ space: 10 }) {
      Text('常用偏好')
        .fontSize(14)
        .fontWeight(600)
        .fontColor(ProxyUiColors.text(this.darkMode))

      ToggleRow({
        label: '过滤无效节点',
        isOn: this.filterConfig.excludeMetadataNodes,
        onToggle: (on: boolean) => {
          this.filterConfig.excludeMetadataNodes = on;
          this.emitConfig();
        }
      })

      Column({ space: 6 }) {
        Text('地区偏好')
          .fontSize(13)
          .fontColor(ProxyUiColors.text(this.darkMode))

        Row({ space: 8 }) {
          this.prefChip('美区优先',
            regionsEqual(this.filterConfig.preferredRegions, PREF_US), PREF_US)
          this.prefChip('亚太优先',
            regionsEqual(this.filterConfig.preferredRegions, PREF_APAC), PREF_APAC)
          this.prefChip('不限',
            this.filterConfig.preferredRegions.length === 0, PREF_NONE)
        }
        .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      ToggleRow({
        label: '仅原生 / 家宽',
        isOn: this.filterConfig.nativeOnly,
        onToggle: (on: boolean) => {
          this.filterConfig.nativeOnly = on;
          this.emitConfig();
        }
      })

      // Secondary tinted action: the ONE bold blue CTA in this panel is
      // `一键智能筛选` above, so saving preferences must not compete.
      Button(this.saving ? '保存中…' : '保存偏好')
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.saving ? ProxyUiColors.textSecondary(this.darkMode)
          : ProxyUiColors.primary(this.darkMode))
        .backgroundColor(this.saving ? ProxyUiColors.divider(this.darkMode)
          : ProxyUiColors.primarySoft(this.darkMode))
        .borderRadius(10)
        .height(38)
        .width('100%')
        .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
        .enabled(!this.saving)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .accessibilityText('保存筛选偏好' + (this.saving ? '，保存中' : ''))
        .onClick(() => {
          this.flushPendingEdits();
          this.emitConfig();
          this.onSave();
        })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  regionChip(code: string) {
    Text(code)
      .fontSize(11)
      .fontWeight(this.isRegionBlocked(code) ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.isRegionBlocked(code) ? '#FFFFFF'
        : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(this.isRegionBlocked(code)
        ? ProxyUiColors.chipSelected(this.darkMode) : ProxyUiColors.chipRest(this.darkMode))
      .borderRadius(8)
      .height(28)
      .padding({ left: 9, right: 9 })
      .margin({ right: 5, bottom: 5 })
      .textAlign(TextAlign.Center)
      // 28vp visual, 36vp minimum touch band (extends into the 5vp gap).
      .responseRegion({ x: 0, y: -4, width: '100%', height: 36 })
      // Screen readers announce the STATE, not just the bare code.
      .accessibilityText('屏蔽地区 ' + code + (this.isRegionBlocked(code) ? '，已屏蔽' : '，未屏蔽'))
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
      .onClick(() => this.toggleBlockedRegion(code))
  }

  @Builder
  dedupeChip(label: string, value: string) {
    Text(label)
      .fontSize(12)
      .fontWeight(this.isDedupeSelected(value)
        ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.isDedupeSelected(value) ? '#FFFFFF'
        : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(this.isDedupeSelected(value)
        ? ProxyUiColors.chipSelected(this.darkMode) : ProxyUiColors.chipRest(this.darkMode))
      .borderRadius(8)
      .height(32)
      .textAlign(TextAlign.Center)
      .layoutWeight(1)
      // 32vp visual, 36vp minimum touch band.
      .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
      .accessibilityText('去重方式 ' + label + (this.isDedupeSelected(value) ? '，已选中' : ''))
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
      .onClick(() => {
        animateAt120Hz(this.getUIContext(), CHIP_ANIM_MS,
          curves.responsiveSpringMotion(0.3, 0.9), (): void => {
            this.filterConfig.dedupeMode = value;
          });
        this.emitConfig();
      })
  }

  @Builder
  weightRow(label: string, key: string) {
    WeightSliderRow({
      label: label,
      weightValue: this.weightOf(key),
      normalizedPct: this.normalizedShare(this.weightOf(key)),
      onWeightChange: (value: number) => this.setWeight(key, value)
    })
  }

  @Builder
  expertCard() {
    Column({ space: 10 }) {
      Row() {
        Text(this.expertExpanded ? '高级设置 ▴' : '高级设置 ▾')
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.primary(this.darkMode))
        Blank()
      }
      .width('100%')
      .constraintSize({ minHeight: 40 })
      .alignItems(VerticalAlign.Center)
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .onClick(() => {
        animateAt120Hz(this.getUIContext(), DRAWER_ANIM_MS,
          curves.responsiveSpringMotion(0.3, 0.9), (): void => {
            this.expertExpanded = !this.expertExpanded;
          });
      })
      .accessibilityText(this.expertExpanded ? '收起高级设置' : '展开高级设置')

      if (this.expertExpanded) {
        Column({ space: 10 }) {
          Divider()
            .color(ProxyUiColors.divider(this.darkMode))
            .strokeWidth(0.5)

          Column({ space: 6 }) {
            Text('屏蔽地区')
              .fontSize(13)
              .fontColor(ProxyUiColors.text(this.darkMode))

            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(BLOCKED_REGIONS, (code: string) => {
                this.regionChip(code)
              }, (code: string) => code + (this.isRegionBlocked(code) ? '_1' : '_0'))
            }
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Text('去重方式')
              .fontSize(13)
              .fontColor(ProxyUiColors.text(this.darkMode))

            Row({ space: 6 }) {
              ForEach(DEDUPE_CHIPS, (chip: ChipDef) => {
                this.dedupeChip(chip.label, chip.value)
              }, (chip: ChipDef) => chip.value
                + (this.isDedupeSelected(chip.value) ? '_1' : '_0'))
            }
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          NumberFieldRow({
            label: '倍率上限',
            fieldValue: this.multiplierText,
            onEditingChange: (editing: boolean) => {
              this.multiplierEditing = editing;
            },
            onFieldChange: (value: string) => {
              this.multiplierText = value;
              const parsed: number = Number.parseFloat(value);
              if (!isNaN(parsed) && parsed >= 0) {
                this.filterConfig.maxMultiplier = parsed;
                this.emitConfig();
              }
            }
          })

          Column({ space: 6 }) {
            Text('运营商')
              .fontSize(13)
              .fontColor(ProxyUiColors.text(this.darkMode))

            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(ISP_CHIPS, (chip: ChipDef) => {
                FilterChip({
                  label: chip.label,
                  selected: this.isIspSelected(chip.value),
                  onChipClick: () => {
                    animateAt120Hz(this.getUIContext(), CHIP_ANIM_MS,
                      curves.responsiveSpringMotion(0.3, 0.9), (): void => {
                        this.filterConfig.ispFilter = chip.value;
                      });
                    this.emitConfig();
                  }
                })
              }, (chip: ChipDef) => chip.value
                + (this.isIspSelected(chip.value) ? '_1' : '_0'))
            }
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          ToggleRow({
            label: '严格未知扣分',
            isOn: this.filterConfig.requireStrictUnknownNotClean,
            onToggle: (on: boolean) => {
              this.filterConfig.requireStrictUnknownNotClean = on;
              this.emitConfig();
            }
          })

          Divider()
            .color(ProxyUiColors.divider(this.darkMode))
            .strokeWidth(0.5)

          Column({ space: 2 }) {
            Text('评分权重')
              .fontSize(13)
              .fontColor(ProxyUiColors.text(this.darkMode))

            this.weightRow('AI', 'ai')
            this.weightRow('IP纯净度', 'ipure')
            this.weightRow('线路质量', 'quality')
            this.weightRow('风险评分', 'ipcece')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .transition(TransitionEffect.OPACITY.animation({
          duration: DRAWER_ANIM_MS,
          curve: curves.responsiveSpringMotion(0.3, 0.9),
          expectedFrameRateRange: FRAME_RATE_120HZ
        }))
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Column({ space: 10 }) {
      if (this.lastError.length > 0) {
        ErrorBanner({ message: this.lastError })
      }

      Column({ space: 10 }) {
        this.runnerCard()
      }
      .width('100%')
      .padding(14)
      .borderRadius(14)
      .backgroundColor(ProxyUiColors.card(this.darkMode))
      .alignItems(HorizontalAlign.Start)

      Column({ space: 10 }) {
        this.preferenceCard()
      }
      .width('100%')
      .padding(14)
      .borderRadius(14)
      .backgroundColor(ProxyUiColors.card(this.darkMode))
      .alignItems(HorizontalAlign.Start)

      Column({ space: 10 }) {
        this.expertCard()
      }
      .width('100%')
      .padding(14)
      .borderRadius(14)
      .backgroundColor(ProxyUiColors.card(this.darkMode))
      .alignItems(HorizontalAlign.Start)

      Blank().height(8)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

/** Default progress keeps the @Prop initializer type-clean. */
export function defaultProgress(): ScreeningProgress {
  const progress: ScreeningProgress = {
    phase: ScreeningPhase.IDLE,
    completed: 0,
    total: 0,
    qualifiedCount: 0,
    message: ''
  };
  return progress;
}
