/**
 * SmartFilterPanel.ets — plain-language smart node filtering.
 *
 * Radical simplification for normal users:
 *   - Card 1 `智能筛选`: one primary action, compact progress, Top-3 winners,
 *     apply button and the background silent-screen toggle.
 *   - Card 2 `筛选偏好`: only the practical controls — 地区偏好 chips,
 *     过滤无效节点, 仅原生 / 家宽 and 保存偏好.
 *
 * The router-grade 20-knob `高级设置` drawer (blocked regions, dedupe,
 * multiplier, ISP, strict-unknown penalty, scoring weights, multi-verify /
 * scoring master switches) was removed from the UI. Every backend
 * `NodeFilterConfig` field, prop and callback stays on this component, so the
 * host wiring and existing persisted configs are untouched — the panel simply
 * stops projecting those advanced knobs.
 *
 * REACTIVITY CONTRACT (dead-toggle fix):
 *   ArkUI does NOT observe mutations of a @Prop object's NESTED fields. The
 *   panel owns a local `@State draftConfig`: every user edit clones the draft
 *   immutably, mutates the CLONE, reassigns it (plus `draftRev`) and emits a
 *   fresh clone to the host.
 *
 *   A `@Builder` parameter passed BY VALUE is frozen at first render, so a
 *   `prefChip(label, selected, order)` call never repainted when
 *   `preferredRegions` changed — 美区优先 / 亚太优先 / 不限 looked dead. The
 *   chip builder now receives only static values and reads `draftConfig`
 *   directly inside its body; the chip row is a `ForEach` keyed by
 *   stable preset identity, while selected state remains reactive through
 *   the local draft read inside the chip builder.
 */

import { curves } from '@kit.ArkUI';
import {
  NodeFilterConfig,
  ScreeningPhase,
  ScreeningProgress,
  ScoreWeights
} from '../../contracts/ProxyContracts';
import { defaultFilterConfig } from '../../proxy/filter/FilterEngine';
import { normalizeAutoSelectScoreWeights } from '../../proxy/core/AutoSelectScorePolicy';
import {
  DROPDOWN_ANIM_MS,
  dropdownAnimation,
  DROPDOWN_SLIDE_Y_VP,
  CARD_RADIUS,
  CARD_BORDER,
  CARD_PADDING,
  CONTROL_RADIUS,
  CARD_GAP,
  TITLE_SECTION,
  TITLE_ROW,
  BUTTON_PRIMARY,
  BUTTON_COMPACT,
  CAPTION,
  BUTTON_PRIMARY_HEIGHT,
  BUTTON_PRIMARY_RADIUS,
  BUTTON_COMPACT_HEIGHT,
  BUTTON_COMPACT_RADIUS,
  PRIMARY_INSETS,
  COMPACT_INSETS,
  WEIGHT_REGULAR,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI
} from '../theme/DesignTokens';
import { animateAt120Hz } from '../../core/performance/FrameRateHelper';
import {
  formatDelayText,
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  isProxyUiDark,
  readableForegroundOn,
  screeningPercent,
  ScreenedNodeBrief,
  stripInvisibleTwFlag
} from '../proxy/ProxyUiModels';
import { DropdownLabel, ToggleRow, ErrorBanner } from '../proxy/ProxyUiWidgets';

/** Preferred-region presets (plain-language, no region jargon). */
const PREF_US: Array<string> = ['US', 'JP', 'SG'];
const PREF_APAC: Array<string> = ['JP', 'SG', 'US'];
const PREF_NONE: Array<string> = [];

/** 120 Hz interpolation window for the preference chips. */
const CHIP_ANIM_MS: number = 140;

/** One immutable region-preset chip definition. */
class PrefPreset {
  readonly label: string;
  readonly order: Array<string>;

  constructor(label: string, order: Array<string>) {
    this.label = label;
    this.order = order;
  }
}

const PREF_PRESETS: Array<PrefPreset> = [
  new PrefPreset('美区优先', PREF_US),
  new PrefPreset('亚太优先', PREF_APAC),
  new PrefPreset('不限', PREF_NONE)
];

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

/** Deep copy of one string array (ArkTS has no object spread). */
function cloneStringArray(values: Array<string>): Array<string> {
  const copy: Array<string> = [];
  for (let i = 0; i < values.length; i++) {
    copy.push(values[i]);
  }
  return copy;
}

/** Deep copy of the scoring weights (nested @Prop fields are unobservable). */
export function cloneScoreWeights(weights: ScoreWeights): ScoreWeights {
  const copy: ScoreWeights = {
    ai: weights.ai,
    ipure: weights.ipure,
    quality: weights.quality,
    ipcece: weights.ipcece,
    social: weights.social,
    streaming: weights.streaming,
    gaming: weights.gaming,
    ecommerce: weights.ecommerce,
    email: weights.email
  };
  return copy;
}

/**
 * Deep copy of a filter config.
 *
 * Every user edit goes through this clone so the panel NEVER mutates a nested
 * field of the `@Prop filterConfig` (which ArkUI cannot observe) nor of the
 * previous `draftConfig` object.
 */
export function cloneFilterConfig(config: NodeFilterConfig): NodeFilterConfig {
  const copy: NodeFilterConfig = {
    excludeMetadataNodes: config.excludeMetadataNodes,
    allowedProtocols: cloneStringArray(config.allowedProtocols),
    blockedRegions: cloneStringArray(config.blockedRegions),
    preferredRegions: cloneStringArray(config.preferredRegions),
    dedupeMode: config.dedupeMode,
    maxMultiplier: config.maxMultiplier,
    ispFilter: config.ispFilter,
    nativeOnly: config.nativeOnly,
    requireStrictUnknownNotClean: config.requireStrictUnknownNotClean,
    weights: cloneScoreWeights(config.weights),
    minSamples: config.minSamples,
    minSuccessRate: config.minSuccessRate,
    maxEwmaFail: config.maxEwmaFail,
    dwellSeconds: config.dwellSeconds,
    replacePointDelta: config.replacePointDelta,
    replaceRatio: config.replaceRatio,
    // Iter 51 additive toggles must survive every clone; dropping them here
    // would silently reset auto-screen / multi-verify / scoring / advanced
    // rules on every panel edit.
    autoSilentScreen: config.autoSilentScreen,
    minAliveThreshold: config.minAliveThreshold,
    autoSelectWeights: normalizeAutoSelectScoreWeights(config.autoSelectWeights),
    enableMultiVerify: config.enableMultiVerify,
    enableScoring: config.enableScoring,
    enableAdvancedRules: config.enableAdvancedRules
  };
  return copy;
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
  /** True while a chain is live/configured — guidance copy adapts. */
  @Prop isChainedMode: boolean = false;
  /**
   * Screening / rules switches. All optional with safe defaults so every
   * existing host call site compiles unchanged. The advanced drawer no longer
   * renders them, but the mirrors keep `normalizedDraft()` emitting EXACTLY
   * the host-provided values (no silent reset on panel edits).
   */
  @Prop @Watch('onAutoSilentScreenPropChanged') autoSilentScreen: boolean = true;
  @Prop @Watch('onMultiVerifyPropChanged') enableMultiVerify: boolean = false;
  @Prop @Watch('onScoringPropChanged') enableScoring: boolean = false;
  @Prop @Watch('onAdvancedRulesPropChanged') enableAdvancedRules: boolean = false;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  // ---- callbacks ----------------------------------------------------------
  /**
   * Optional argument carries the freshly normalized draft, so a host can
   * screen the EXACT config the user is looking at. Zero-arg callbacks remain
   * assignable (the parameter is optional).
   */
  onStartScreening: (config?: NodeFilterConfig) => void = () => {};
  onCancelScreening: () => void = () => {};
  onApplyResult: () => void = () => {};
  /** One-tap switch straight to a Top-3 winner. */
  onApplyScreenedNode: (nodeName: string) => void = () => {};
  onConfigChange: (config: NodeFilterConfig) => void = () => {};
  /** Optional argument carries the exact draft being saved. */
  onSave: (config?: NodeFilterConfig) => void = () => {};
  onToggleMultiVerify: (enabled: boolean) => void = () => {};
  onToggleScoring: (enabled: boolean) => void = () => {};
  onToggleAdvancedRules: (enabled: boolean) => void = () => {};

  // ---- local state --------------------------------------------------------
  /**
   * Local reactive draft — the ONLY object the panel edits. Reassigning it
   * (a new identity) is what makes ArkUI repaint every chip / toggle.
   */
  @State private draftConfig: NodeFilterConfig = defaultFilterConfig();
  /** Bumped on every draft publish to force local draft-dependent updates. */
  @State private draftRev: number = 0;
  @State private preferencesExpanded: boolean = false;
  /** Frame-0 mirrors of the optional host toggles. */
  @State private autoSilentScreenOn: boolean = true;
  @State private multiVerifyOn: boolean = false;
  @State private scoringOn: boolean = false;
  @State private advancedRulesOn: boolean = false;

  private disposed: boolean = false;
  private lifecycleEpoch: number = 0;

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
    this.syncFromConfig(this.filterConfig);
    this.autoSilentScreenOn = this.autoSilentScreen;
    this.multiVerifyOn = this.enableMultiVerify;
    this.scoringOn = this.enableScoring;
    this.advancedRulesOn = this.enableAdvancedRules;
  }

  /**
   * Host config echo arrived (e.g. another card saved): adopt it as the new
   * draft truth.
   */
  private onFilterConfigPropChanged(): void {
    this.syncFromConfig(this.filterConfig);
  }

  private onAutoSilentScreenPropChanged(): void {
    this.autoSilentScreenOn = this.autoSilentScreen;
  }

  private onMultiVerifyPropChanged(): void {
    this.multiVerifyOn = this.enableMultiVerify;
  }

  private onScoringPropChanged(): void {
    this.scoringOn = this.enableScoring;
  }

  private onAdvancedRulesPropChanged(): void {
    this.advancedRulesOn = this.enableAdvancedRules;
  }

  private syncFromConfig(config: NodeFilterConfig): void {
    this.draftConfig = cloneFilterConfig(config);
    this.draftRev++;
  }

  /** Publishes a new draft: repaint first, then emit a fresh clone. */
  private commitDraft(next: NodeFilterConfig): void {
    this.draftConfig = next;
    this.draftRev++;
    this.onConfigChange(cloneFilterConfig(next));
  }

  /**
   * The draft normalized for the engine. Legacy defaults are folded first:
   * the engine treats an empty ISP string as "no ISP filter" (not the literal
   * `any`) and `server_port` as the address dedupe key (not `host_port`).
   */
  private normalizedDraft(): NodeFilterConfig {
    const next: NodeFilterConfig = cloneFilterConfig(this.draftConfig);
    // Screening and saving preferences must use the same live toggle values.
    next.autoSilentScreen = this.autoSilentScreenOn;
    next.enableMultiVerify = this.multiVerifyOn;
    next.enableScoring = this.scoringOn;
    next.enableAdvancedRules = this.advancedRulesOn;
    if (next.ispFilter === 'any') {
      next.ispFilter = '';
    }
    if (next.dedupeMode === 'host_port') {
      next.dedupeMode = 'server_port';
    }
    return next;
  }

  /** Normalizes + publishes the draft and returns the emitted snapshot. */
  private emitDraft(): NodeFilterConfig {
    const next: NodeFilterConfig = this.normalizedDraft();
    this.commitDraft(next);
    return next;
  }

  /** True when `order` is the currently selected region preset. */
  private isPrefSelected(order: Array<string>): boolean {
    return regionsEqual(this.draftConfig.preferredRegions, order);
  }

  private applyPreferredPreset(order: Array<string>): void {
    const next: NodeFilterConfig = cloneFilterConfig(this.draftConfig);
    next.preferredRegions = cloneStringArray(order);
    if (this.disposed) { return; }
    const epoch: number = this.lifecycleEpoch;
    animateAt120Hz(this.getUIContext(), CHIP_ANIM_MS,
      curves.responsiveSpringMotion(0.3, 0.9), (): void => {
        if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
        this.commitDraft(next);
      });
  }

  private preferredLabel(): string {
    for (const item of PREF_PRESETS) {
      if (this.isPrefSelected(item.order)) { return item.label; }
    }
    return '自定义';
  }

  @Builder
  runnerCard() {
    Column({ space: CARD_GAP }) {
      Row({ space: CARD_GAP }) {
        Text('智能筛选')
          .fontSize(TITLE_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .layoutWeight(1)
        Button(this.screeningActive ? '停止筛选' : '开始筛选', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .constraintSize({ minWidth: 96 })
          .enabled(this.screeningActive || !this.saving)
          .fontColor(this.screeningActive ? readableForegroundOn(ProxyUiColors.danger(this.darkMode))
            : ProxyUiColors.chipSelectedText(this.darkMode))
          .backgroundColor(this.screeningActive ? ProxyUiColors.danger(this.darkMode)
            : ProxyUiColors.chipSelected(this.darkMode))
          .responseRegion({ x: 0, y: -2, width: '100%', height: 44 })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .accessibilityText(this.screeningActive ? '停止筛选' : '开始智能筛选')
          .onClick(() => {
            if (this.disposed) { return; }
            if (this.screeningActive) {
              this.onCancelScreening();
            } else {
              const config: NodeFilterConfig = this.emitDraft();
              this.onStartScreening(cloneFilterConfig(config));
            }
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.screeningActive || this.progress.total > 0 || this.progress.message.length > 0) {
        Column({ space: 6 }) {
          Text('已筛 ' + this.progress.completed.toString() + ' / '
            + this.progress.total.toString() + ' · 合格 '
            + this.progress.qualifiedCount.toString())
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(ProxyUiColors.textSecondary(this.darkMode))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')

          // Live runner message (phase / per-node status) — never swallowed.
          if (this.progress.message.length > 0) {
            Text(this.progress.message)
              .fontSize(CAPTION)
              .fontWeight(WEIGHT_REGULAR)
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
        }
        .width('100%')
        .clip(true)
        .transition(TransitionEffect.translate({ y: DROPDOWN_SLIDE_Y_VP }).animation(dropdownAnimation()))
      }

      // Actionable Top-3 winners: the user can jump straight to a screened
      // node without opening the explorer and hunting for the name.
      if (this.topNodes.length > 0) {
        Column({ space: 6 }) {
          Text('推荐节点 · Top 3')
            .fontSize(TITLE_ROW)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(ProxyUiColors.text(this.darkMode))
            .width('100%')

          ForEach(this.topNodes, (node: ScreenedNodeBrief) => {
            Row({ space: 8 }) {
              Column({ space: 2 }) {
                // Display-only: the CN ROM paints a raw 🇹🇼 pair as a blank
                // gap, so the visible copy drops it; the callback below still
                // receives the RAW node name.
                Text(stripInvisibleTwFlag(node.name))
                  .fontSize(TITLE_ROW)
                  .fontWeight(WEIGHT_MEDIUM)
                  .fontColor(ProxyUiColors.text(this.darkMode))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')
                Text((node.regionLabel.length > 0 ? node.regionLabel + ' · ' : '')
                  + formatDelayText(node.delayMs) + ' · 评分 '
                  + Math.round(node.score).toString())
                  .fontSize(CAPTION)
                  .fontWeight(WEIGHT_REGULAR)
                  .fontColor(ProxyUiColors.textTertiary(this.darkMode))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Button('切到此节点', { type: ButtonType.Normal })
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .fontSize(BUTTON_COMPACT)
                .fontWeight(WEIGHT_MEDIUM)
                .fontColor(ProxyUiColors.primary(this.darkMode))
                .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
                .stateEffect(true)
                .height(BUTTON_COMPACT_HEIGHT)
                .borderRadius(BUTTON_COMPACT_RADIUS)
                .padding(COMPACT_INSETS)
                .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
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
        .borderRadius(CONTROL_RADIUS)
        .backgroundColor(ProxyUiColors.field(this.darkMode))
        .alignItems(HorizontalAlign.Start)
        .clip(true)
        .transition(TransitionEffect.translate({ y: DROPDOWN_SLIDE_Y_VP }).animation(dropdownAnimation()))
      }

      if (this.hasPendingResult && this.topNodes.length === 0) {
        Button('应用筛选结果', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.primary(this.darkMode))
          .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
          .width('100%')
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .accessibilityText('应用筛选结果')
          .onClick(() => this.onApplyResult())
          .clip(true)
          .transition(TransitionEffect.translate({ y: DROPDOWN_SLIDE_Y_VP }).animation(dropdownAnimation()))
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /**
   * Region-preset chip. Receives only STATIC values (`label` + the constant
   * preset order); the selected state is read from `draftConfig` INSIDE the
   * builder, so a @Builder by-value boolean can never freeze the highlight.
   */
  @Builder
  prefChip(label: string, order: Array<string>) {
    Text(label)
      .fontSize(BUTTON_COMPACT)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(this.isPrefSelected(order) ? '#FFFFFF'
        : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(this.isPrefSelected(order) ? ProxyUiColors.chipSelected(this.darkMode)
        : ProxyUiColors.chipRest(this.darkMode))
      .textAlign(TextAlign.Center)
      .layoutWeight(1)
      // 32vp visual, 36vp minimum touch band.
      .height(BUTTON_COMPACT_HEIGHT)
      .borderRadius(BUTTON_COMPACT_RADIUS)
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
      .onClick(() => this.applyPreferredPreset(order))
      .accessibilityText('地区偏好 ' + label
        + (this.isPrefSelected(order) ? '，已选中' : '，未选中'))
  }

  @Builder
  preferenceCard() {
    Column({ space: CARD_GAP }) {
      Row({ space: 8 }) {
        Text('筛选偏好')
          .fontSize(TITLE_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .layoutWeight(1)
        Text(this.preferredLabel())
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .maxLines(1)
        DropdownLabel({ isOpen: this.preferencesExpanded, closedLabel: '展开',
          ink: ProxyUiColors.primary(this.darkMode) })
      }
      .width('100%')
      .height(BUTTON_PRIMARY_HEIGHT)
      .accessibilityText('筛选偏好，' + this.preferredLabel() + (this.preferencesExpanded ? '，收起' : '，展开'))
      .onClick(() => {
        if (this.disposed) { return; }
        const epoch: number = this.lifecycleEpoch;
        animateAt120Hz(this.getUIContext(), DROPDOWN_ANIM_MS,
          curves.responsiveSpringMotion(0.3, 0.9), (): void => {
            if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
            this.preferencesExpanded = !this.preferencesExpanded;
          });
      })

      if (this.preferencesExpanded) {
        Column({ space: CARD_GAP }) {
          Column({ space: 6 }) {
            Text('地区偏好')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.text(this.darkMode))

            Row({ space: 8 }) {
              // Keep preset identity stable across draft publishes; the builder
              // reads selected state from draftConfig so highlights stay reactive.
              ForEach(PREF_PRESETS, (preset: PrefPreset) => {
                this.prefChip(preset.label, preset.order)
              }, (preset: PrefPreset) => preset.label)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          ToggleRow({
            label: '过滤无效节点（公告等）',
            isOn: this.draftConfig.excludeMetadataNodes,
            onToggle: (on: boolean) => {
              if (this.disposed || this.draftConfig.excludeMetadataNodes === on) {
                return;
              }
              const next: NodeFilterConfig = cloneFilterConfig(this.draftConfig);
              next.excludeMetadataNodes = on;
              this.commitDraft(next);
            }
          })

          ToggleRow({
            label: '仅原生 / 家宽标签',
            isOn: this.draftConfig.nativeOnly,
            onToggle: (on: boolean) => {
              if (this.disposed || this.draftConfig.nativeOnly === on) {
                return;
              }
              const next: NodeFilterConfig = cloneFilterConfig(this.draftConfig);
              next.nativeOnly = on;
              this.commitDraft(next);
            }
          })

          ToggleRow({
            label: '多次验证',
            isOn: this.multiVerifyOn,
            onToggle: (on: boolean) => {
              if (this.disposed || this.multiVerifyOn === on) { return; }
              this.multiVerifyOn = on;
              this.onToggleMultiVerify(on);
            }
          })

          Button(this.saving ? '保存中…' : '保存偏好', { type: ButtonType.Normal })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .fontSize(BUTTON_PRIMARY)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(this.saving ? ProxyUiColors.textSecondary(this.darkMode)
              : ProxyUiColors.primary(this.darkMode))
            .backgroundColor(this.saving ? ProxyUiColors.divider(this.darkMode)
              : ProxyUiColors.primarySoft(this.darkMode))
            .width('100%')
            .enabled(!this.saving)
            .height(BUTTON_PRIMARY_HEIGHT)
            .borderRadius(BUTTON_PRIMARY_RADIUS)
            .padding(PRIMARY_INSETS)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .accessibilityText('保存筛选偏好' + (this.saving ? '，保存中' : ''))
            .onClick(() => {
              const config: NodeFilterConfig = this.emitDraft();
              this.onSave(cloneFilterConfig(config));
            })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .enabled(!this.saving)
        .clip(true)
        .transition(TransitionEffect.translate({ y: DROPDOWN_SLIDE_Y_VP }).animation(dropdownAnimation()))
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Column({ space: CARD_GAP }) {
      if (this.lastError.length > 0) {
        ErrorBanner({ message: this.lastError })
      }

      Column({ space: CARD_GAP }) {
        this.runnerCard()
      }
      .width('100%')
      .padding(CARD_PADDING)
      .backgroundColor(ProxyUiColors.card(this.darkMode))
      .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
      .borderRadius(CARD_RADIUS)
      .alignItems(HorizontalAlign.Start)

      Column({ space: CARD_GAP }) {
        this.preferenceCard()
      }
      .width('100%')
      .padding(CARD_PADDING)
      .backgroundColor(ProxyUiColors.card(this.darkMode))
      .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
      .borderRadius(CARD_RADIUS)
      .alignItems(HorizontalAlign.Start)

    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .backgroundColor(ProxyUiColors.bg(this.darkMode))
    .clip(true)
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
