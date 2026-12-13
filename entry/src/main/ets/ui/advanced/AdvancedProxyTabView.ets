/**
 * AdvancedProxyTabView.ets — Tab 3 (高级代理) host.
 *
 * A clean 2-way sub-segment (链式代理 | 智能筛选) switching between the
 * ChainedProxyCard (dialer-proxy studio) and the SmartFilterPanel.
 * The host shell owns the config state; this view projects it with
 * callbacks upward.
 *
 * Both sub-tab bodies stay mounted (Visibility.Visible / None) so unsaved
 * form drafts survive every switch — an if/else here used to destroy the
 * chained-proxy editor (and the filter drawer) on each toggle.
 */

import {
  AutoSelectScoreWeights,
  ChainAdvancedConfig,
  HopAttributionResult,
  NodeFilterConfig,
  ProxyNode,
  ScreeningProgress
} from '../../contracts/ProxyContracts';
import {
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  isProxyUiDark,
  ScreenedNodeBrief
} from '../proxy/ProxyUiModels';
import { FONT_BADGE, FONT_BODY_SM, FONT_CAPTION, WEIGHT_SEMI } from '../theme/DesignTokens';
import { SegmentedBar, SegmentOption } from '../proxy/ProxyUiWidgets';
import { defaultFilterConfig } from '../../proxy/filter/FilterEngine';
import { DisplaySync120HzBooster } from '../../core/performance/FrameRateHelper';
import { ChainedProxyCard, defaultChainConfig, defaultAttribution } from './ChainedProxyCard';
import { SmartFilterPanel, defaultProgress } from './SmartFilterPanel';
import { PoolTargetCard } from './PoolTargetCard';
import { AutoSelectScoreCard } from './AutoSelectScoreCard';
import { normalizeAutoSelectScoreWeights } from '../../proxy/core/AutoSelectScorePolicy';

/** Sub-segment index. */
enum AdvancedSubTab {
  CHAINED = 0,
  SMART_FILTER = 1
}

/** Sub-tab segments in display order. */
const SUB_TAB_SEGMENTS: Array<SegmentOption> = [
  new SegmentOption('chained', '链式代理'),
  new SegmentOption('filter', '智能筛选')
];

@Component
export struct AdvancedProxyTabView {
  // ---- data ---------------------------------------------------------------
  @Prop chainEnabled: boolean = false;
  @Prop chainConfig: ChainAdvancedConfig = defaultChainConfigRef();
  @Prop attribution: HopAttributionResult = defaultAttributionRef();
  @Prop transitCandidates: Array<ProxyNode> = [];
  @Prop filterConfig: NodeFilterConfig = defaultFilterConfigRef();
  @Prop screeningProgress: ScreeningProgress = defaultProgressRef();
  @Prop screeningActive: boolean = false;
  @Prop hasPendingResult: boolean = false;
  @Prop screeningTopNodes: Array<ScreenedNodeBrief> = [];
  @Prop chainSaving: boolean = false;
  @Prop filterSaving: boolean = false;
  @Prop chainError: string = '';
  @Prop filterError: string = '';
  /** True while the proxy kernel is RUNNING (gates the attribution probe). */
  @Prop proxyRunning: boolean = true;
  /**
   * STANDARD vs CHAINED: drives the unmistakable `当前：…` badge and the
   * mode-specific guidance copy under both sub-tabs.
   */
  @Prop isChainedMode: boolean = false;
  /**
   * Optional screening / rules switches, forwarded verbatim to
   * SmartFilterPanel. Safe defaults keep every existing host call site
   * compiling unchanged.
   */
  @Prop autoSilentScreen: boolean = true;
  @Prop enableMultiVerify: boolean = false;
  @Prop enableScoring: boolean = false;
  @Prop enableAdvancedRules: boolean = false;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  // ---- callbacks ----------------------------------------------------------
  onChainToggle: (enabled: boolean) => void = () => {};
  onRunAttributionProbe: () => void = () => {};
  onChainConfigChange: (config: ChainAdvancedConfig) => void = () => {};
  /**
   * Optional argument carries the freshly emitted chain config, so hosts can
   * persist the exact draft the user just saved. Zero-arg callbacks remain
   * assignable (the parameter is optional).
   */
  onChainSave: (config?: ChainAdvancedConfig) => void = () => {};
  /** Optional argument carries the exact draft being screened. */
  onStartScreening: (config?: NodeFilterConfig) => void = () => {};
  onCancelScreening: () => void = () => {};
  onApplyResult: () => void = () => {};
  onApplyScreenedNode: (nodeName: string) => void = () => {};
  onFilterConfigChange: (config: NodeFilterConfig) => void = () => {};
  /** Optional argument carries the exact draft being saved. */
  onFilterSave: (config?: NodeFilterConfig) => void = () => {};
  onToggleAutoSilentScreen: (enabled: boolean) => void = () => {};
  onPoolTargetSave: (count: number) => void = () => {};
  onAutoSelectWeightsSave: (weights: AutoSelectScoreWeights) => void = () => {};
  onToggleMultiVerify: (enabled: boolean) => void = () => {};
  onToggleScoring: (enabled: boolean) => void = () => {};
  onToggleAdvancedRules: (enabled: boolean) => void = () => {};

  // ---- local state --------------------------------------------------------
  @State subTab: AdvancedSubTab = AdvancedSubTab.CHAINED;

  /**
   * Holds the vsync pump at 120 Hz while the tab scrolls; the idle timeout
   * relaxes it as soon as the finger lifts (same pattern as AccountTabView).
   */
  private scrollBooster: DisplaySync120HzBooster = new DisplaySync120HzBooster();

  aboutToAppear(): void {
    // A reused/re-appeared instance gets a fresh pump after teardown.
    if (this.scrollBooster.isDisposed()) {
      this.scrollBooster = new DisplaySync120HzBooster();
    }
  }

  aboutToDisappear(): void {
    this.scrollBooster.dispose();
  }

  /**
   * Effective mode. `isChainedMode` is authoritative when a host passes it;
   * the existing `chainEnabled` switch (already wired by every host) is the
   * fallback so Tab 3 can never show `当前：普通模式` while the chain is on.
   */
  private effectiveChainedMode(): boolean {
    return this.isChainedMode || this.chainEnabled;
  }

  /**
   * Mode + sub-tab aware guidance line. The chained studio and the smart
   * filter never show the same sentence, so the active mode is unmistakable
   * on BOTH sub-tabs.
   */
  private modeGuidanceText(): string {
    if (this.subTab === AdvancedSubTab.CHAINED) {
      return this.effectiveChainedMode()
        ? '双跳链路：前置中转 → 落地出口'
        : '单跳直连：链式设置需先启用链式代理';
    }
    return this.effectiveChainedMode()
      ? '为链式代理挑选落地出口节点'
      : '为普通模式挑选单跳直连节点';
  }

  build() {
    Column({ space: 10 }) {
      // Unmistakable STANDARD vs CHAINED banner above the sub-segments.
      Row({ space: 8 }) {
        Text(this.effectiveChainedMode() ? '当前：链式代理模式' : '当前：普通模式')
          // Mode banner chip tier (11fp badge).
          .fontSize(FONT_BADGE)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(this.effectiveChainedMode() ? ProxyUiColors.warn(this.darkMode)
            : ProxyUiColors.primary(this.darkMode))
          .backgroundColor(this.effectiveChainedMode() ? ProxyUiColors.warnSoft(this.darkMode)
            : ProxyUiColors.primarySoft(this.darkMode))
          .borderRadius(8)
          .padding({ left: 9, right: 9, top: 4, bottom: 4 })
          .maxLines(1)
        Text(this.modeGuidanceText())
          .fontSize(FONT_CAPTION)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .maxLines(2)
          .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 6 })
      .alignItems(VerticalAlign.Center)
      .accessibilityText((this.effectiveChainedMode() ? '当前链式代理模式，' : '当前普通模式，')
        + this.modeGuidanceText())

      // Sub-segment bar — inset 16vp so it aligns flush with the cards below.
      Column() {
        SegmentedBar({
          options: SUB_TAB_SEGMENTS,
          selectedValue: this.subTab === AdvancedSubTab.CHAINED ? 'chained' : 'filter',
          barHeight: 36,
          // Segmented tab-bar label tier (13fp body-sm).
          segmentFontSize: FONT_BODY_SM,
          // Navigation-level bar: the shared elevated neutral style keeps it
          // from clashing with the blue action buttons below.
          onSelect: (value: string) => {
            this.subTab = value === 'chained' ? AdvancedSubTab.CHAINED : AdvancedSubTab.SMART_FILTER;
          }
        })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 2, bottom: 6 })

      Scroll() {
        Column({ space: 10 }) {
          // Both bodies stay alive; the hidden one is removed from layout
          // (Visibility.None) and hit-testing so it can never steal gestures.
          Stack({ alignContent: Alignment.TopStart }) {
            Column() {
              ChainedProxyCard({
                chainEnabled: this.chainEnabled,
                config: this.chainConfig,
                attribution: this.attribution,
                transitCandidates: this.transitCandidates,
                saving: this.chainSaving,
                lastError: this.chainError,
                proxyRunning: this.proxyRunning,
                onChainToggle: (enabled: boolean) => this.onChainToggle(enabled),
                onRunAttributionProbe: (): void => this.onRunAttributionProbe(),
                onConfigChange: (config: ChainAdvancedConfig) => this.onChainConfigChange(config),
                onSave: (config?: ChainAdvancedConfig): void => this.onChainSave(config)
              })
            }
            .width('100%')
            .visibility(this.subTab === AdvancedSubTab.CHAINED
              ? Visibility.Visible : Visibility.None)
            .hitTestBehavior(this.subTab === AdvancedSubTab.CHAINED
              ? HitTestMode.Default : HitTestMode.None)

            Column({ space: 10 }) {
              PoolTargetCard({
                targetCount: this.filterConfig.minAliveThreshold !== undefined
                  ? this.filterConfig.minAliveThreshold : 10,
                autoScreenEnabled: this.autoSilentScreen,
                saving: this.filterSaving,
                lastError: this.filterError,
                onSave: (count: number): void => this.onPoolTargetSave(count)
              })
              AutoSelectScoreCard({
                weights: normalizeAutoSelectScoreWeights(this.filterConfig.autoSelectWeights),
                saving: this.filterSaving,
                lastError: this.filterError,
                onSave: (weights: AutoSelectScoreWeights): void => this.onAutoSelectWeightsSave(weights)
              })
              SmartFilterPanel({
                filterConfig: this.filterConfig,
                progress: this.screeningProgress,
                screeningActive: this.screeningActive,
                hasPendingResult: this.hasPendingResult,
                topNodes: this.screeningTopNodes,
                lastError: this.filterError,
                saving: this.filterSaving,
                isChainedMode: this.effectiveChainedMode(),
                autoSilentScreen: this.autoSilentScreen,
                enableMultiVerify: this.enableMultiVerify,
                enableScoring: this.enableScoring,
                enableAdvancedRules: this.enableAdvancedRules,
                // Forward the exact draft the panel emitted (zero-arg hosts
                // remain assignable and simply ignore the argument).
                onStartScreening: (config?: NodeFilterConfig): void =>
                  this.onStartScreening(config),
                onCancelScreening: () => this.onCancelScreening(),
                onApplyResult: () => this.onApplyResult(),
                onApplyScreenedNode: (nodeName: string) =>
                  this.onApplyScreenedNode(nodeName),
                onConfigChange: (config: NodeFilterConfig) => this.onFilterConfigChange(config),
                onSave: (config?: NodeFilterConfig): void => this.onFilterSave(config),
                onToggleAutoSilentScreen: (enabled: boolean): void =>
                  this.onToggleAutoSilentScreen(enabled),
                onToggleMultiVerify: (enabled: boolean): void =>
                  this.onToggleMultiVerify(enabled),
                onToggleScoring: (enabled: boolean): void =>
                  this.onToggleScoring(enabled),
                onToggleAdvancedRules: (enabled: boolean): void =>
                  this.onToggleAdvancedRules(enabled)
              })
            }
            .width('100%')
            .visibility(this.subTab === AdvancedSubTab.SMART_FILTER
              ? Visibility.Visible : Visibility.None)
            .hitTestBehavior(this.subTab === AdvancedSubTab.SMART_FILTER
              ? HitTestMode.Default : HitTestMode.None)
          }
          .width('100%')
          .alignContent(Alignment.TopStart)

          Blank().height(24)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 4, bottom: 12 })
      }
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      // 120 Hz pump while the tab scrolls (coalesced; idle-relaxed).
      .onDidScroll(() => {
        this.scrollBooster.coalescedBoostFor(120);
      })
      // Official sheet gesture handoff: swipe up expands the sheet to
      // full-screen first, then scrolls the tab content.
      .nestedScroll({
        scrollForward: NestedScrollMode.PARENT_FIRST,
        scrollBackward: NestedScrollMode.SELF_FIRST
      })
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ProxyUiColors.bg(this.darkMode))
  }
}

/** Forwarding factories re-exported from the sibling files. */
function defaultChainConfigRef(): ChainAdvancedConfig {
  return defaultChainConfig();
}

function defaultAttributionRef(): HopAttributionResult {
  return defaultAttribution();
}

function defaultFilterConfigRef(): NodeFilterConfig {
  return defaultFilterConfig();
}

function defaultProgressRef(): ScreeningProgress {
  return defaultProgress();
}
