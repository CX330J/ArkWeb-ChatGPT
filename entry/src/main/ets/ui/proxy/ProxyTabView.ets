/**
 * ProxyTabView.ets — Tab 2 (代理网络) container.
 *
 * Assembles:
 *   1. Master proxy hero card (status, mode, exit node, latency, traffic,
 *      enable/disable, 自动选优, 测速, error banner).
 *   2. Active subscription bar (name + node count + 订阅 + 刷新).
 *   3. NetworkAutomationCard (collapsible; live network summary always shown).
 *   4. NodeExplorerView (search / filter / sort / select / ping).
 *
 * The host (shell) owns the IProxyManager; this view is a pure projection
 * of ProxySnapshot + subscription list + automation state with callbacks.
 */

import { curves } from '@kit.ArkUI';
import {
  ProxyMode,
  ProxyRuntimeState,
  ProxySnapshot,
  ProxyTraffic,
  ProxyNode,
  HopAttributionResult,
  HopAttributionStatus,
  SubscriptionRecord
} from '../../contracts/ProxyContracts';
import {
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  formatByteSize,
  formatDelayText,
  delayStatusFill,
  hasVerifiedProxyRoute,
  isProxyStatusTransitional,
  isProxyUiDark,
  readableForegroundOn,
  resolveHeroProxyStateText,
  stripInvisibleTwFlag,
  toUserFacingProxyError,
  UiNetworkAutomationState,
  UiNetworkEnv,
  UiWifiSsidRule
} from './ProxyUiModels';
import {
  DROPDOWN_ANIM_MS,
  dropdownAnimation,
  DROPDOWN_SLIDE_Y_VP,
  SPACE_XS,
  SPACE_SM,
  SPACE_MD,
  SPACE_LG,
  CARD_RADIUS,
  CARD_BORDER,
  CARD_PADDING,
  CARD_GAP,
  TITLE_SECTION,
  TITLE_ROW,
  BUTTON_PRIMARY,
  BUTTON_COMPACT,
  CAPTION,
  BADGE,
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
import { DEFAULT_LANDING_NAME } from '../../proxy/chain/ChainModel';
import {
  DEFAULT_AUTO_PROBE_INTERVAL_SEC, DEFAULT_AUTO_SWITCH_COOLDOWN_SEC, DEFAULT_AUTO_GAIN_MS
} from '../../proxy/core/ProxySettings';
import { SELECTION_BUSY_ERROR } from '../../proxy/core/ProxyManager';
import { DEFAULT_CONTROLLER_PORT, DEFAULT_MIXED_PORT } from '../../proxy/core/ProxyConstants';
import { NodeExplorerView, NodePurityEntry } from './NodeExplorerView';
import { NetworkAutomationCard, defaultAutomationState, defaultNetworkEnv } from './NetworkAutomationCard';
import {
  DropdownLabel,
  ErrorBanner,
  GhostButton,
  StatusPill
} from './ProxyUiWidgets';
import {
  animateAt120Hz,
  DisplaySync120HzBooster,
  FRAME_BOOST_SCROLL_COALESCE_MS,
  FRAME_BOOST_SCROLL_MS,
  shouldAllowScrollBoost
} from '../../core/performance/FrameRateHelper';
import { APP_FOREGROUND_KEY } from '../../core/notifications/NotificationModels';

// Show the active route, without a second badge for a saved, inactive chain.
export function heroModeLabel(mode: ProxyMode, state: ProxyRuntimeState,
  isChainedMode: boolean, landingName?: string): string {
  if (state === ProxyRuntimeState.RUNNING) {
    if (mode === ProxyMode.CHAINED) {
      const name: string = landingName !== undefined ? landingName.trim() : '';
      if (name.length > 0 && name !== DEFAULT_LANDING_NAME) {
        return '链式 · ' + name;
      }
      return '链式代理';
    }
    if (mode === ProxyMode.STANDARD) {
      return '普通 · Clash';
    }
    return '直连';
  }
  if (isChainedMode || mode === ProxyMode.CHAINED) {
    return '';
  }
  if (mode === ProxyMode.STANDARD) {
    return '普通代理';
  }
  return '直连';
}

/** Runtime snapshot to hero status dot color (green only on verified exit). */
function heroStateColor(snapshot: ProxySnapshot, dark: boolean): string {
  if (snapshot.state === ProxyRuntimeState.ERROR) {
    return ProxyUiColors.danger(dark);
  }
  if (isProxyStatusTransitional(snapshot)) {
    return ProxyUiColors.warn(dark);
  }
  if (hasVerifiedProxyRoute(snapshot)) {
    return ProxyUiColors.success(dark);
  }
  return ProxyUiColors.textTertiary(dark);
}

/**
 * Hero exit-node text. In CHAINED mode a missing node — or a stray direct
 * marker left over from a previous mode — must never surface `直连`.
 */
export function heroNodeText(mode: ProxyMode, activeNode: string): string {
  const directLabel: boolean = activeNode === '直连' || activeNode === 'DIRECT';
  if (mode === ProxyMode.CHAINED) {
    return activeNode.length === 0 || directLabel ? '未选择链式出口' : activeNode;
  }
  return activeNode.length > 0 ? activeNode : '未选择节点';
}

/** Neutral contract-shaped defaults so @Prop initializers stay type-clean. */
function defaultTraffic(): ProxyTraffic {
  const traffic: ProxyTraffic = { uploadBytes: 0, downloadBytes: 0, activeConnections: 0 };
  return traffic;
}

/**
 * Count of saved subscriptions that are members of the chained transit pool.
 *
 * The host's `enabledSubscriptionIds` is AUTHORITATIVE even when empty: with
 * saved subscriptions an empty list means the user disabled every one, so the
 * tab must report 0 instead of silently expanding it back to "all enabled"
 * (which showed `3 订阅 · 181 节点` while chain start failed with
 * `请至少启用 1 个订阅`).
 */
export function countEnabledSubscriptions(subscriptions: Array<SubscriptionRecord>,
  enabledIds: Array<string>): number {
  let count: number = 0;
  for (let i = 0; i < subscriptions.length; i++) {
    if (enabledIds.indexOf(subscriptions[i].id) >= 0) {
      count++;
    }
  }
  return count;
}

/**
 * Chained subscription-bar title with an accurate all-disabled state:
 *  - no saved subscriptions           → `未设置订阅`
 *  - none enabled (`[]` or stale ids) → `已停用全部订阅`
 *  - whole registry enabled           → `<name> 等 X 订阅` / single `name`
 *  - partial selection                → `已启用 X/Y 订阅`
 */
export function chainedSubscriptionDisplayName(subscriptions: Array<SubscriptionRecord>,
  enabledIds: Array<string>, activeSubscriptionName: string): string {
  if (subscriptions.length === 0) {
    return '未设置订阅';
  }
  const enabled: number = countEnabledSubscriptions(subscriptions, enabledIds);
  if (enabled === 0) {
    return '已停用全部订阅';
  }
  if (enabled === subscriptions.length) {
    if (subscriptions.length === 1) {
      return subscriptions[0].name;
    }
    const lead: string = activeSubscriptionName.length > 0
      ? activeSubscriptionName : subscriptions[0].name;
    return lead + ' 等 ' + enabled.toString() + ' 订阅';
  }
  return '已启用 ' + enabled.toString() + '/' + subscriptions.length.toString() + ' 订阅';
}

/**
 * Node total for the chained subscription bar: the sum across ENABLED
 * subscriptions only. An all-disabled pool reports a truthful 0 rather than
 * falling back to the active subscription's count (which made a fully
 * disabled pool look populated).
 */
export function chainedSubscriptionNodeCount(subscriptions: Array<SubscriptionRecord>,
  enabledIds: Array<string>, activeSubscriptionNodeCount: number): number {
  if (subscriptions.length === 0) {
    return activeSubscriptionNodeCount;
  }
  let total: number = 0;
  for (let i = 0; i < subscriptions.length; i++) {
    const record: SubscriptionRecord = subscriptions[i];
    if (enabledIds.indexOf(record.id) >= 0) {
      total += record.nodeCount;
    }
  }
  return total;
}

function defaultAttribution(): HopAttributionResult {
  const attribution: HopAttributionResult = {
    status: HopAttributionStatus.UNKNOWN,
    chainDelayMs: -1,
    frontDelayMs: -1,
    overheadMs: -1,
    activeChainName: '',
    activeFrontName: '',
    checkedAt: 0
  };
  return attribution;
}

export function defaultSnapshot(): ProxySnapshot {
  const snapshot: ProxySnapshot = {
    state: ProxyRuntimeState.IDLE,
    mode: ProxyMode.DIRECT,
    activeSubscriptionId: '',
    activeGroup: '',
    activeNode: '',
    activeDelayMs: -1,
    mixedPort: DEFAULT_MIXED_PORT,
    controllerPort: DEFAULT_CONTROLLER_PORT,
    traffic: defaultTraffic(),
    attribution: defaultAttribution(),
    lastError: ''
  };
  return snapshot;
}

/** Preset probe intervals (seconds) matching the chip row. */
const PROBE_INTERVAL_PRESETS: Array<number> = [20, 60, 180, 300, 600];
const SWITCH_GAIN_PRESETS: Array<number> = [10, 20, 30, 50, 80];
/** Preset switch cooldowns (seconds) matching the chip row. */
const SWITCH_COOLDOWN_PRESETS: Array<number> = [60, 180, 300, 900, 1800];

/** Compact chip label: `20秒` / `1分钟` / `3分钟`. */
export function autoSchedulePresetLabel(seconds: number): string {
  if (seconds < 60) {
    return seconds.toString() + '秒';
  }
  return Math.round(seconds / 60).toString() + '分钟';
}

/**
 * One-line status for the collapsed 自动切换 card.
 * `固定当前节点与 IP` when the 自动切换 switch is OFF: the runtime keeps the
 * user's chosen route strictly fixed (no proactive upgrade AND no failover).
 */
function autoScheduleLongLabel(seconds: number): string {
  if (seconds < 60) {
    return seconds.toString() + ' 秒';
  }
  return Math.round(seconds / 60).toString() + ' 分钟';
}

export function autoScheduleStatusText(probeIntervalSec: number, switchCooldownSec: number,
  autoSwitchEnabled: boolean): string {
  if (!autoSwitchEnabled) {
    return '固定当前节点与 IP';
  }
  return '每 ' + autoScheduleLongLabel(probeIntervalSec) + '测速 · '
    + autoScheduleLongLabel(switchCooldownSec) + '切换冷却';
}

const HERO_ACTION_INSETS: Padding = { left: SPACE_XS, right: SPACE_XS };

/** Precomputed hero-card labels/flags (one snapshot pass per rebuild). */
interface HeroCardModel {
  showStatusPill: boolean;
  statusText: string;
  statusDotColor: string;
  statusSolid: boolean;
  modeText: string;
  nodeText: string;
  delayText: string;
  delayInk: string;
  delayBackground: string;
  trafficText: string;
  connectionsText: string;
  showErrorBanner: boolean;
  errorMessage: string;
  running: boolean;
  canToggle: boolean;
  toggleLabel: string;
  toggleInk: string;
  autoSelectLabel: string;
  autoSelectAccessibility: string;
  batchLabel: string;
  batchAccessibility: string;
  canAutoSelect: boolean;
  canBatchTest: boolean;
  busy: boolean;
  progressText: string;
  idleSummary: string;
  rootAccessibility: string;
}

@Component
export struct ProxyTabView {
  // ---- data ---------------------------------------------------------------
  @Prop snapshot: ProxySnapshot = defaultSnapshot();
  @Prop subscriptions: Array<SubscriptionRecord> = [];
  /** IDs of subscriptions currently inside the chained transit pool. */
  @Prop enabledSubscriptionIds: Array<string> = [];
  @Prop activeSubscriptionName: string = '';
  @Prop activeSubscriptionNodeCount: number = 0;
  @Prop batchTesting: boolean = false;
  /**
   * Optional live batch-test progress / last summary, e.g.
   * `测速完成：38 / 60 可用`. Empty by default so existing hosts compile
   * unchanged; while testing it replaces the generic `正在测速…` label.
   */
  @Prop batchTestStatusText: string = '';
  @Prop batchResumeText: string = '';
  /**
   * Live "auto-select in flight" flag (Wave 1B wires it from the coordinator).
   * Safe default keeps every existing host call site compiling untouched.
   */
  @Prop autoSelecting: boolean = false;
  /** Name of the node whose single-node probe is in flight ('' = none). */
  @Prop pingingNodeName: string = '';
  /** Read-only node-list projection; keep the host array identity intact. */
  @ObjectLink nodes: Array<ProxyNode>;
  @Prop purityEntries: Array<NodePurityEntry> = [];
  @Prop automationState: UiNetworkAutomationState = defaultAutomationState();
  @Prop networkEnv: UiNetworkEnv = defaultNetworkEnv();
  /**
   * Live chained-pool membership, passed straight to NodeExplorerView so the
   * node list can badge the ~60 nodes that are in the live chained pool.
   * Optional (empty default) — existing hosts compile unchanged.
   */
  @Prop chainedEligibleNames: Array<string> = [];
  @Prop isChainedMode: boolean = false;
  /** True when a dedicated chained exit is saved (dual-mode hero label). */
  @Prop chainConfigured: boolean = false;
  /**
   * Resolved landing exit name (`landing.name`, or the landing server IP when
   * the user set none), appended to the RUNNING + CHAINED hero pill
   * (`链式 · <name>`). Optional with an empty default so existing hosts
   * compile unchanged; blank renders the clean `链式代理` label.
   */
  @Prop landingDisplayName: string = '';
  /** Persisted auto-probe / auto-switch schedule (live-tunable). */
  @Prop autoProbeIntervalSec: number = DEFAULT_AUTO_PROBE_INTERVAL_SEC;
  @Prop autoSwitchCooldownSec: number = DEFAULT_AUTO_SWITCH_COOLDOWN_SEC;
  @Prop autoSwitchGainMs: number = DEFAULT_AUTO_GAIN_MS;
  @Prop autoScheduleSaving: boolean = false;
  @Prop autoSwitchEnabled: boolean = true;
  @Prop refreshAfterSwitch: boolean = true;
  @Prop autoSelectOnStart: boolean = true;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  // ---- callbacks ----------------------------------------------------------
  onAutoScheduleChange: (probeIntervalSec: number, switchCooldownSec: number,
    autoSwitchEnabled: boolean, minGainMs: number) => void = () => {};
  onRefreshAfterSwitchChange: (enabled: boolean) => void = () => {};
  onAutoSelectOnStartChange: (enabled: boolean) => void = () => {};
  onToggleProxy: () => void = () => {};
  onSmartSelect: () => void = () => {};
  onBatchTest: () => void = () => {};
  /**
   * Empty-state `立即筛查测速`: the host runs ONE gentle silent pool screen
   * (not the full 60-target batch).
   */
  onRequestAutoScreen: () => void = () => {};
  onRefreshSubscription: () => void = () => {};
  onSelectNode: (nodeName: string) => void = () => {};
  onPingNode: (nodeName: string) => void = () => {};
  // Network automation passthrough
  onAutomationMasterToggle: (enabled: boolean) => void = () => {};
  onAutomationBaseChange: (transport: string, action: string) => void = () => {};
  onAutomationSaveRule: (rule: UiWifiSsidRule) => void = () => {};
  onAutomationDeleteRule: (ruleId: string) => void = () => {};
  onAutomationToggleRule: (ruleId: string, enabled: boolean) => void = () => {};
  onAutomationOverrideToggle: (enabled: boolean) => void = () => {};
  onAutomationRunOnce: () => void = () => {};
  /** Host-owned subscription manager sheet (Index.ets / SubscriptionSheetHost). */
  onManageSubscriptions: () => void = () => {};

  // ---- local state --------------------------------------------------------
  /** 自动切换 expanded? Collapsed by default (one calm line). */
  @State private scheduleExpanded: boolean = false;

  /**
   * Holds the vsync pump at 120 Hz while the tab scrolls; the idle timeout
   * relaxes it as soon as the finger lifts, and explicit releases fire on
   * scroll stop, hidden surface and app background.
   */
  private scrollBooster: DisplaySync120HzBooster = new DisplaySync120HzBooster();
  /** App foreground state published by EntryAbility (false = background). */
  @StorageProp(APP_FOREGROUND_KEY) @Watch('onAppForegroundChanged')
  private appForeground: boolean = true;
  /** Latest visible-area ratio reported by onVisibleAreaChange (0 = hidden). */
  private scrollVisibleRatio: number = 1;
  /** Propagates the outer vertical Scroll state to the paginated node view. */
  @State private nodeExplorerScrollActive: boolean = false;

  private disposed: boolean = false;
  private lifecycleEpoch: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
    // A reused/re-appeared instance gets a fresh pump after teardown.
    if (this.scrollBooster.isDisposed()) {
      this.scrollBooster = new DisplaySync120HzBooster();
    }
    this.scrollVisibleRatio = 1;
    this.nodeExplorerScrollActive = false;
  }

  aboutToDisappear(): void {
    this.scrollBooster.dispose();
    this.disposed = true;
    this.lifecycleEpoch++;
    this.nodeExplorerScrollActive = false;
  }

  /** Backgrounding must drop the 120 Hz request immediately. */
  private onAppForegroundChanged(): void {
    if (!shouldAllowScrollBoost(this.appForeground, this.scrollVisibleRatio)) {
      this.scrollBooster.stop();
    }
  }

  /** Hidden tab / dismissed sheet (visible area 0) drops the pump at once. */
  private onScrollSurfaceVisibilityChanged(currentRatio: number): void {
    if (this.scrollVisibleRatio === currentRatio) {
      return;
    }
    this.scrollVisibleRatio = currentRatio;
    if (!shouldAllowScrollBoost(this.appForeground, this.scrollVisibleRatio)) {
      this.scrollBooster.stop();
    }
  }

  /**
   * Subscription bar title, mode-aware:
   *  - STANDARD: the single active subscription only (`<name>`);
   *  - CHAINED: the enabled-pool summary — `<name> 等 X 订阅` when the whole
   *    registry is enabled, `已启用 X/Y 订阅` for a partial selection, and
   *    `已停用全部订阅` when the authoritative selection is empty.
   */
  private subscriptionDisplayName(): string {
    if (this.isChainedMode) {
      return chainedSubscriptionDisplayName(this.subscriptions,
        this.enabledSubscriptionIds, this.activeSubscriptionName);
    }
    return this.activeSubscriptionName.length > 0 ? this.activeSubscriptionName : '未设置订阅';
  }

  /** Node count for the bar: chained = enabled-pool sum, else active sub. */
  private subscriptionNodeCount(): number {
    if (!this.isChainedMode) {
      return this.activeSubscriptionNodeCount;
    }
    return chainedSubscriptionNodeCount(this.subscriptions,
      this.enabledSubscriptionIds, this.activeSubscriptionNodeCount);
  }

  /** In-flight caption: live batch-test progress, else auto-select. */
  private progressStatusText(): string {
    if (this.batchTesting) {
      return this.batchTestStatusText.length > 0 ? this.batchTestStatusText : '正在测速…';
    }
    return '正在自动选优…';
  }

  /**
   * Chained configuration as the hub sees it: live chained mode OR a saved
   * chain config. Keeps the hero pill and the Control Hub status line honest
   * about an idle-but-configured chain.
   */
  private heroChainedConfigured(): boolean {
    return this.isChainedMode || this.chainConfigured;
  }

  /** Share one projection between the card's visible and accessibility labels. */
  private heroCardModel(): HeroCardModel {
    const snapshot: ProxySnapshot = this.snapshot;
    const hasSource: boolean = this.batchTesting || (this.nodes?.length ?? 0) > 0 ||
      (this.subscriptions?.length ?? 0) > 0;
    const dark: boolean = this.darkMode;
    const verified: boolean = hasVerifiedProxyRoute(snapshot);
    const running: boolean = snapshot.state === ProxyRuntimeState.RUNNING;
    const showLiveCounters: boolean = running || snapshot.state === ProxyRuntimeState.STARTING;
    const idleDirect: boolean = snapshot.state === ProxyRuntimeState.IDLE &&
      snapshot.mode === ProxyMode.DIRECT;
    const statusText: string = resolveHeroProxyStateText(snapshot);
    const modeText: string = heroModeLabel(snapshot.mode, snapshot.state,
      this.heroChainedConfigured(), this.landingDisplayName);
    const hasDelay: boolean = verified && snapshot.activeDelayMs > 0;
    let delayText: string = '未测速';
    if (running && snapshot.mode !== ProxyMode.DIRECT && !verified) {
      delayText = '待验证';
    } else if (hasDelay) {
      delayText = formatDelayText(snapshot.activeDelayMs);
    }
    const delayBackground: string = hasDelay
      ? delayStatusFill(snapshot.activeDelayMs, dark)
      : ProxyUiColors.neutralSurfaceAlt(dark);
    const delayInk: string = hasDelay
      ? readableForegroundOn(delayBackground)
      : ProxyUiColors.neutralText(dark);
    const busy: boolean = this.autoSelecting || this.batchTesting;
    const resume: boolean = !!this.batchResumeText && hasSource;
    const showErrorBanner: boolean = snapshot.lastError.length > 0 &&
      !(busy && snapshot.lastError === SELECTION_BUSY_ERROR);
    const model: HeroCardModel = {
      showStatusPill: !idleDirect,
      statusText: statusText,
      statusDotColor: heroStateColor(snapshot, dark),
      statusSolid: verified,
      modeText: modeText,
      nodeText: stripInvisibleTwFlag(heroNodeText(snapshot.mode, snapshot.activeNode)),
      delayText: delayText,
      delayInk: delayInk,
      delayBackground: delayBackground,
      // Node selection is durable UI intent; traffic counters belong to a live session.
      trafficText: '↑ ' + formatByteSize(showLiveCounters ? snapshot.traffic.uploadBytes : 0)
        + '  ↓ ' + formatByteSize(showLiveCounters ? snapshot.traffic.downloadBytes : 0),
      connectionsText: (showLiveCounters ? snapshot.traffic.activeConnections : 0).toString() + ' 连接',
      showErrorBanner: showErrorBanner,
      errorMessage: showErrorBanner ? toUserFacingProxyError(snapshot.lastError) : '',
      running: running,
      canToggle: snapshot.state !== ProxyRuntimeState.STARTING
        && snapshot.state !== ProxyRuntimeState.STOPPING,
      toggleLabel: running ? '关闭代理' : '开启代理',
      toggleInk: running ? readableForegroundOn(ProxyUiColors.danger(dark)) : '#FFFFFF',
      autoSelectLabel: this.autoSelecting ? '选优中' : '立即选优',
      autoSelectAccessibility: this.autoSelecting ? '正在自动选优' : '自动选优',
      batchLabel: this.batchTesting ? '停止' : (resume ? '继续测速' : '测速'),
      batchAccessibility: this.batchTesting ? '停止测速' : (resume ? '继续测速，' + this.batchResumeText : '测速'),
      canAutoSelect: running && !this.autoSelecting && !this.batchTesting,
      canBatchTest: !this.autoSelecting && hasSource,
      busy: busy,
      progressText: busy ? this.progressStatusText() : '',
      idleSummary: busy ? '' : (this.batchTestStatusText || (resume ? this.batchResumeText : '')),
      rootAccessibility: '代理主控卡片' + (idleDirect ? '' : '，状态' + statusText)
        + (modeText.length > 0 ? '，模式' + modeText : '')
    };
    return model;
  }

  @Builder
  subscriptionBar() {
    // ONE crisp row: subscription name + node-count caption inline. The old
    // `当前订阅` eyebrow line was redundant and cost a full caption row.
    Row({ space: 8 }) {
      Text(this.subscriptionDisplayName() + ' · ' + this.subscriptionNodeCount().toString() + ' 节点')
        .fontSize(TITLE_ROW)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.text(this.darkMode))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      Row({ space: 6 }) {
        GhostButton({
          label: '订阅',
          onButtonClick: () => {
            this.onManageSubscriptions();
          }
        })
        if (this.subscriptions.length > 0) {
          GhostButton({
            label: this.subscriptions.length > 1 ? '全部刷新' : '刷新',
            onButtonClick: () => this.onRefreshSubscription()
          })
        }
      }
    }
    .width('100%')
    .padding(CARD_PADDING)
    .backgroundColor(ProxyUiColors.card(this.darkMode))
    .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
    .borderRadius(CARD_RADIUS)
    .alignItems(VerticalAlign.Center)
    .accessibilityText('订阅栏，' + this.subscriptionDisplayName() + '，' + this.subscriptionNodeCount().toString() + '个节点')
  }

  @Builder
  probePresetChip(seconds: number, label: string) {
    Text(label)
      .fontSize(BUTTON_COMPACT)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(this.autoProbeIntervalSec === seconds ? '#FFFFFF'
        : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(this.autoProbeIntervalSec === seconds
        ? ProxyUiColors.chipSelected(this.darkMode) : ProxyUiColors.chipRest(this.darkMode))
      .textAlign(TextAlign.Center)
      .layoutWeight(1)
      .maxLines(1)
      .height(BUTTON_COMPACT_HEIGHT)
      .borderRadius(BUTTON_COMPACT_RADIUS)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
      .onClick(() => {
        this.onAutoScheduleChange(seconds, this.autoSwitchCooldownSec,
          this.autoSwitchEnabled, this.autoSwitchGainMs);
      })
      .accessibilityText('巡检间隔 ' + label
        + (this.autoProbeIntervalSec === seconds ? '，已选中' : ''))
  }

  @Builder
  cooldownPresetChip(seconds: number, label: string) {
    Text(label)
      .fontSize(BUTTON_COMPACT)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(this.autoSwitchCooldownSec === seconds ? '#FFFFFF'
        : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(this.autoSwitchCooldownSec === seconds
        ? ProxyUiColors.chipSelected(this.darkMode) : ProxyUiColors.chipRest(this.darkMode))
      .textAlign(TextAlign.Center)
      .layoutWeight(1)
      .maxLines(1)
      .height(BUTTON_COMPACT_HEIGHT)
      .borderRadius(BUTTON_COMPACT_RADIUS)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
      .onClick(() => {
        this.onAutoScheduleChange(this.autoProbeIntervalSec, seconds,
          this.autoSwitchEnabled, this.autoSwitchGainMs);
      })
      .accessibilityText('切换冷却时间 ' + label
        + (this.autoSwitchCooldownSec === seconds ? '，已选中' : ''))
  }

  @Builder
  gainPresetChip(gain: number) {
    Text(gain.toString())
      .fontSize(BUTTON_COMPACT)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(this.autoSwitchGainMs === gain ? '#FFFFFF'
        : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(this.autoSwitchGainMs === gain
        ? ProxyUiColors.chipSelected(this.darkMode) : ProxyUiColors.chipRest(this.darkMode))
      .textAlign(TextAlign.Center)
      .layoutWeight(1)
      .maxLines(1)
      .height(BUTTON_COMPACT_HEIGHT)
      .borderRadius(BUTTON_COMPACT_RADIUS)
      .padding(COMPACT_INSETS)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
      .onClick(() => {
        this.onAutoScheduleChange(this.autoProbeIntervalSec, this.autoSwitchCooldownSec,
          this.autoSwitchEnabled, gain);
      })
      .accessibilityText('至少快 ' + gain + ' 毫秒时切换'
        + (this.autoSwitchGainMs === gain ? '，已选中' : ''))
  }

  /**
   * 自动切换 — one collapsed status line; expands into the proactive
   * switch toggle and three preset chip rows. Every tap applies LIVE (heartbeat
   * re-arm only, zero kernel restart / zero disconnect).
   */
  @Builder
  autoScheduleCard() {
    Column({ space: 0 }) {
      Row({ space: SPACE_SM }) {
        Text('自动切换')
          .fontSize(TITLE_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .maxLines(1)
        Text(this.autoSwitchEnabled ? '≥ ' + this.autoSwitchGainMs + ' ms' : '固定节点')
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .maxLines(1)
          .layoutWeight(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Toggle({ type: ToggleType.Switch, isOn: this.autoSwitchEnabled })
          .selectedColor(ProxyUiColors.primary(this.darkMode))
          .enabled(!this.autoScheduleSaving)
          .accessibilityText('自动选优切换')
          .onChange((on: boolean) => {
            if (this.disposed || on === this.autoSwitchEnabled) { return; }
            this.onAutoScheduleChange(this.autoProbeIntervalSec, this.autoSwitchCooldownSec, on, this.autoSwitchGainMs);
          })
        DropdownLabel({ isOpen: this.scheduleExpanded, closedLabel: '调整',
          ink: ProxyUiColors.primary(this.darkMode) })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
          .responseRegion({ x: 0, y: -6, width: '100%', height: 44 })
          .onClick(() => {
            if (this.disposed) { return; }
            const epoch: number = this.lifecycleEpoch;
            animateAt120Hz(this.getUIContext(), DROPDOWN_ANIM_MS,
              curves.responsiveSpringMotion(0.3, 0.9), (): void => {
                if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
                this.scheduleExpanded = !this.scheduleExpanded;
              });
          })
          .accessibilityText('自动切换，' + autoScheduleStatusText(this.autoProbeIntervalSec,
            this.autoSwitchCooldownSec, this.autoSwitchEnabled) + (this.scheduleExpanded ? '，收起' : '，调整'))
      }
      .width('100%')
      .constraintSize({ minHeight: BUTTON_COMPACT_HEIGHT })
      .alignItems(VerticalAlign.Center)

      if (this.scheduleExpanded) {
        Column({ space: SPACE_SM }) {
          Row({ space: SPACE_SM }) {
            Text('切换后刷新网页')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.refreshAfterSwitch })
              .selectedColor(ProxyUiColors.primary(this.darkMode))
              .onChange((on: boolean) => this.onRefreshAfterSwitchChange(on))
              .accessibilityText('切换后刷新网页')
          }
          .width('100%')
          Row({ space: SPACE_SM }) {
            Text('启动时自动选优')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.autoSelectOnStart })
              .selectedColor(ProxyUiColors.primary(this.darkMode))
              .onChange((on: boolean) => this.onAutoSelectOnStartChange(on))
              .accessibilityText('启动时自动选优')
          }
          .width('100%')
          Column({ space: 5 }) {
            Text('延迟至少降低（毫秒）')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .width('100%')
            Row({ space: SPACE_XS }) {
              ForEach(SWITCH_GAIN_PRESETS, (gain: number) => {
                this.gainPresetChip(gain)
              }, (gain: number) => 'g_' + gain.toString() + (this.autoSwitchGainMs === gain ? '_on' : '_off'))
            }
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 5 }) {
            Text('巡检间隔')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .width('100%')
            Row({ space: SPACE_XS }) {
              ForEach(PROBE_INTERVAL_PRESETS, (seconds: number) => {
                this.probePresetChip(seconds, autoSchedulePresetLabel(seconds))
              }, (seconds: number) => 'p_' + seconds.toString()
                + (this.autoProbeIntervalSec === seconds ? '_on' : '_off'))
            }
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 5 }) {
            Text('切换冷却时间')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .width('100%')
            Row({ space: SPACE_XS }) {
              ForEach(SWITCH_COOLDOWN_PRESETS, (seconds: number) => {
                this.cooldownPresetChip(seconds, autoSchedulePresetLabel(seconds))
              }, (seconds: number) => 'c_' + seconds.toString()
                + (this.autoSwitchCooldownSec === seconds ? '_on' : '_off'))
            }
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding({ top: SPACE_SM })
        .enabled(!this.autoScheduleSaving)
        .alignItems(HorizontalAlign.Start)
        .clip(true)
        .transition(TransitionEffect.translate({ y: DROPDOWN_SLIDE_Y_VP }).animation(dropdownAnimation()))
      }
    }
    .width('100%')
    .padding(CARD_PADDING)
    .backgroundColor(ProxyUiColors.card(this.darkMode))
    .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
    .borderRadius(CARD_RADIUS)
    .clip(true)
  }

  build() {
    Column() {
      // ONE vertical scroll container for the whole tab. A single ListItem
      // taller than the viewport (40+ node rows ≈ 2113px) breaks ArkUI's
      // lazy List layout on HarmonyOS 7 and renders a giant blank area, so
      // the tab uses a plain Scroll + Column instead. NodeExplorerView is
      // deliberately non-scrollable (paginated Column) — still exactly one
      // vertical scroll container, zero nested scroll conflicts.
      // REGRESSION GUARD: no descendant of this Scroll may use
      // `.height('100%')` — an unbounded Scroll resolves it against the
      // viewport, stretching each node row to ~2113px on HarmonyOS 7.
      Scroll() {
        Column({ space: CARD_GAP }) {
          ProxyHeroCard({
            model: this.heroCardModel(),
            darkMode: this.darkMode,
            onToggleProxy: (): void => this.onToggleProxy(),
            onSmartSelect: (): void => this.onSmartSelect(),
            onBatchTest: (): void => this.onBatchTest()
          })

          this.subscriptionBar()

          NetworkAutomationCard({
            state: this.automationState,
            currentEnv: this.networkEnv,
            onMasterToggle: (enabled: boolean) => this.onAutomationMasterToggle(enabled),
            onBaseActionChange: (transport: string, action: string) =>
              this.onAutomationBaseChange(transport, action),
            onSaveSsidRule: (rule: UiWifiSsidRule) => this.onAutomationSaveRule(rule),
            onDeleteSsidRule: (ruleId: string) => this.onAutomationDeleteRule(ruleId),
            onToggleSsidRule: (ruleId: string, enabled: boolean) =>
              this.onAutomationToggleRule(ruleId, enabled),
            onManualOverrideToggle: (enabled: boolean) =>
              this.onAutomationOverrideToggle(enabled),
            onRunOnceNow: () => this.onAutomationRunOnce()
          })

          // 自动切换 sits between network automation and the node list:
          // collapsed to one line by default, live-tuning when expanded.
          this.autoScheduleCard()

          // NodeExplorerView owns its compact `节点列表` + `仅看可用` top
          // row, so this wrapper deliberately renders no duplicate title.
          Column({ space: 8 }) {
            NodeExplorerView({
              nodes: this.nodes,
              activeNodeName: this.snapshot.activeNode,
              purityEntries: this.purityEntries,
              pingingNodeName: this.pingingNodeName,
              chainedEligibleNames: this.chainedEligibleNames,
              isChainedMode: this.isChainedMode,
              landingDisplayName: this.landingDisplayName,
              batchTesting: this.batchTesting,
              scrollActive: this.nodeExplorerScrollActive,
              // Empty-state recovery: one tap runs the silent pool screen
              // (the host wires the coordinator; the fallback keeps older
              // hosts functional through the batch test).
              onRequestAutoScreen: (): void => {
              if (this.nodes.length === 0) { this.onManageSubscriptions(); }
              else { this.onRequestAutoScreen(); }
            },
              onSelectNode: (nodeName: string) => this.onSelectNode(nodeName),
              onPingNode: (nodeName: string) => this.onPingNode(nodeName)
            })
          }
          .width('100%')
          .padding(CARD_PADDING)
          .backgroundColor(ProxyUiColors.card(this.darkMode))
          .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
          .borderRadius(CARD_RADIUS)
          .alignItems(HorizontalAlign.Start)

          Blank().height(12).width('100%')
        }
        .width('100%')
        .padding({ left: SPACE_LG, right: SPACE_LG, top: 6, bottom: SPACE_MD })
      }
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      // Let the half-screen sheet own the downward edge gesture. A spring
      // here consumes the first pixels and visibly bounces before handoff.
      .edgeEffect(EdgeEffect.None)
      .onScrollStart(() => {
        this.nodeExplorerScrollActive = true;
      })
      // 120 Hz pump while the list scrolls (coalesced; idle-relaxed).
      // The coalesce gap is shorter than the idle window so a continuous
      // scroll extends the deadline instead of letting it expire mid-drag.
      .onDidScroll(() => {
        this.nodeExplorerScrollActive = true;
        if (shouldAllowScrollBoost(this.appForeground, this.scrollVisibleRatio)) {
          this.scrollBooster.coalescedBoostFor(FRAME_BOOST_SCROLL_MS,
            FRAME_BOOST_SCROLL_COALESCE_MS);
        }
      })
      // Release on the exact frame the gesture/fling stops (power saving).
      .onScrollStop(() => {
        this.scrollBooster.stop();
        this.nodeExplorerScrollActive = false;
      })
      // Official sheet gesture handoff: swipe up expands the sheet to
      // full-screen first, then scrolls the tab content.
      .nestedScroll({
        scrollForward: NestedScrollMode.PARENT_FIRST,
        scrollBackward: NestedScrollMode.SELF_FIRST
      })
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ProxyUiColors.bg(this.darkMode))
    .clip(true)
    // Hidden hub tab / dismissed sheet reports visible area 0 → stop boost.
    .onVisibleAreaChange([0.0, 0.5, 1.0], (_isExpanding: boolean, currentRatio: number): void => {
      this.onScrollSurfaceVisibilityChanged(currentRatio);
    })
  }
}

// A by-value builder argument would retain the initial labels. Bind a single
// projection so the three actions and the progress text update together.
@Component
struct ProxyHeroCard {
  @Prop model: HeroCardModel;
  @Prop darkMode: boolean = false;
  onToggleProxy: () => void = () => {};
  onSmartSelect: () => void = () => {};
  onBatchTest: () => void = () => {};

  build() {
    Column({ space: 6 }) {
      if (this.model.showStatusPill || this.model.modeText.length > 0) {
        Row({ space: 8 }) {
          if (this.model.showStatusPill) {
            StatusPill({
              text: this.model.statusText,
              dotColor: this.model.statusDotColor,
              solid: this.model.statusSolid
            })
          }
          if (this.model.modeText.length > 0) {
            Text(this.model.modeText)
              .layoutWeight(1)
              .textAlign(TextAlign.End)
              .fontSize(BADGE)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .borderRadius(8)
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }

      // Active exit node (CHAINED never renders a 直连 fallback). Display-only
      // strip: the CN ROM paints a raw 🇹🇼 pair as a blank gap, so composite
      // names like `203.0.113.7 | example-airport | 🇹🇼 V-TW 01` must not leave one.
      Text(this.model.nodeText)
        .fontSize(TITLE_SECTION)
        .fontWeight(WEIGHT_SEMI)
        .fontColor(ProxyUiColors.text(this.darkMode))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      // Latency + traffic counters
      Row({ space: 8 }) {
        Text(this.model.delayText)
          .fontSize(BADGE)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.model.delayInk)
          .backgroundColor(this.model.delayBackground)
          .borderRadius(8)
          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
          .maxLines(1)

        Text(this.model.trafficText)
          .layoutWeight(1)
          .textAlign(TextAlign.End)
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.model.connectionsText)
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.textTertiary(this.darkMode))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // Error banner — raw English engine errors never reach the user, and a
      // transient busy notice does not stack a red banner onto the active spinner.
      if (this.model.showErrorBanner) {
        ErrorBanner({ message: this.model.errorMessage })
      }

      // Keep the three actions equal at every supported font scale.
      Row({ space: SPACE_XS }) {
        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Row({ space: 3 }) {
            SymbolGlyph($r('sys.symbol.power'))
              .fontSize(BUTTON_PRIMARY)
              .fontColor([this.model.toggleInk])
            Text(this.model.toggleLabel)
              .fontSize(BUTTON_PRIMARY)
              .fontWeight(WEIGHT_MEDIUM)
              .minFontSize(BADGE)
              .maxFontSize(BUTTON_PRIMARY)
              .fontColor(this.model.toggleInk)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
        .backgroundColor(this.model.running
          ? ProxyUiColors.danger(this.darkMode)
          : ProxyUiColors.chipSelected(this.darkMode))
        .layoutWeight(1)
        .enabled(this.model.canToggle)
        .height(BUTTON_PRIMARY_HEIGHT)
        .borderRadius(BUTTON_PRIMARY_RADIUS)
        .padding(HERO_ACTION_INSETS)
        .responseRegion({ x: 0, y: -2, width: '100%', height: 44 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .accessibilityText(this.model.toggleLabel)
        .onClick(() => this.onToggleProxy())

        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Row({ space: 3 }) {
            SymbolGlyph($r('sys.symbol.wand_and_stars'))
              .fontSize(BUTTON_PRIMARY)
              .fontColor([ProxyUiColors.primary(this.darkMode)])
            Text(this.model.autoSelectLabel)
              .fontSize(BUTTON_PRIMARY)
              .fontWeight(WEIGHT_MEDIUM)
              .minFontSize(BADGE)
              .maxFontSize(BUTTON_PRIMARY)
              .fontColor(ProxyUiColors.primary(this.darkMode))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
        .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
        .layoutWeight(1)
        // Never run two selection passes at once.
        .enabled(this.model.canAutoSelect)
        .stateEffect(true)
        .height(BUTTON_PRIMARY_HEIGHT)
        .borderRadius(BUTTON_PRIMARY_RADIUS)
        .padding(HERO_ACTION_INSETS)
        .responseRegion({ x: 0, y: -2, width: '100%', height: 44 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .accessibilityText(this.model.autoSelectAccessibility)
        .onClick(() => this.onSmartSelect())

        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Row({ space: 3 }) {
            SymbolGlyph($r('sys.symbol.stopwatch'))
              .fontSize(BUTTON_PRIMARY)
              .fontColor([ProxyUiColors.primary(this.darkMode)])
            Text(this.model.batchLabel)
              .fontSize(BUTTON_PRIMARY)
              .fontWeight(WEIGHT_MEDIUM)
              .minFontSize(BADGE)
              .maxFontSize(BUTTON_PRIMARY)
              .fontColor(ProxyUiColors.primary(this.darkMode))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
        .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
        .layoutWeight(1)
        .enabled(this.model.canBatchTest)
        .stateEffect(true)
        .height(BUTTON_PRIMARY_HEIGHT)
        .borderRadius(BUTTON_PRIMARY_RADIUS)
        .padding(HERO_ACTION_INSETS)
        .responseRegion({ x: 0, y: -2, width: '100%', height: 44 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .accessibilityText(this.model.batchAccessibility)
        .onClick(() => this.onBatchTest())
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.model.busy) {
        Row({ space: 8 }) {
          LoadingProgress()
            .width(14)
            .height(14)
            .color(ProxyUiColors.primary(this.darkMode))
          Text(this.model.progressText)
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(ProxyUiColors.textSecondary(this.darkMode))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }

      // Idle summary of the last batch test (e.g. `测速完成：38 / 60 可用`).
      if (this.model.idleSummary.length > 0) {
        Text(this.model.idleSummary)
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
    }
    .width('100%')
    .padding(CARD_PADDING)
    .backgroundColor(ProxyUiColors.card(this.darkMode))
    .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
    .borderRadius(CARD_RADIUS)
    .accessibilityText(this.model.rootAccessibility)
  }
}
