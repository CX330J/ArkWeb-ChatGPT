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
import { pasteboard } from '@kit.BasicServicesKit';
import {
  ProxyDiagnostics,
  ProxyDiagEntry,
  formatDiagEntryLine
} from '../../proxy/core/ProxyDiagnostics';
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
  CARD_RADIUS,
  FONT_BADGE,
  FONT_BODY_SM,
  FONT_CAPTION,
  FONT_CONTROL,
  FONT_SECTION,
  FONT_TITLE,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI
} from '../theme/DesignTokens';
import { DEFAULT_LANDING_NAME } from '../../proxy/chain/ChainModel';
import { DEFAULT_CONTROLLER_PORT, DEFAULT_MIXED_PORT } from '../../proxy/core/ProxyConstants';
import { NodeExplorerView, NodePurityEntry } from './NodeExplorerView';
import { NetworkAutomationCard, defaultAutomationState, defaultNetworkEnv } from './NetworkAutomationCard';
import {
  ErrorBanner,
  GhostButton,
  StatusPill,
  ToggleRow
} from './ProxyUiWidgets';
import {
  animateAt120Hz,
  DisplaySync120HzBooster,
  FRAME_RATE_120HZ
} from '../../core/performance/FrameRateHelper';

/** 120 Hz interpolation window shared by all collapsible drawers. */
const DRAWER_ANIM_MS: number = 180;

/**
 * Human label for a proxy mode. CHAINED must always read `链式出口` — the
 * hero card must never degrade to `直连` while a chain is active.
 */
export function modeLabel(mode: ProxyMode): string {
  if (mode === ProxyMode.STANDARD) {
    return '普通';
  }
  if (mode === ProxyMode.CHAINED) {
    return '链式出口';
  }
  return '直连';
}

/**
 * Hero-card mode pill label — state-aware dual-mode parity with the Control
 * Hub status line:
 *   RUNNING + CHAINED  → `链式 · <landingName>` (amber) or `链式代理`
 *   RUNNING + STANDARD → `普通 · Clash`         (blue)
 *   RUNNING + DIRECT   → `直连`                 (neutral)
 *   not RUNNING + chained configured → `链式待启` (calm amber — NEVER 直连)
 *   not RUNNING + STANDARD           → `普通代理`
 *   not RUNNING + DIRECT             → `直连`
 *
 * `landingName` is the user's configured `landing.name` with the legacy
 * `落地出口` filler already stripped (a blank name resolves to the landing
 * server IP upstream), so the pill reads `链式 · 203.0.113.7` or
 * `链式 · Webshare` and never the noisy `落地出口` prefix.
 *
 * `isChainedMode` mirrors the hub's `chainedConfigured` (mode CHAINED or a
 * saved chain config), so an idle app with a configured chain can never show
 * a contradictory `直连` badge next to the hub's `未开启 · 链式出口`.
 */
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
    return '链式待启';
  }
  if (mode === ProxyMode.STANDARD) {
    return '普通代理';
  }
  return '直连';
}

/** True when the hero pill must render with the chained amber treatment. */
function heroModeIsChained(mode: ProxyMode, isChainedMode: boolean): boolean {
  return isChainedMode || mode === ProxyMode.CHAINED;
}

/** Hero mode pill ink: chained amber, standard blue, direct neutral. */
export function heroModeColor(mode: ProxyMode, state: ProxyRuntimeState,
  isChainedMode: boolean, dark: boolean): string {
  if (heroModeIsChained(mode, isChainedMode)) {
    return ProxyUiColors.warn(dark);
  }
  if (mode === ProxyMode.STANDARD) {
    return ProxyUiColors.primary(dark);
  }
  return ProxyUiColors.textTertiary(dark);
}

/** Hero mode pill background: amber-soft, blue-soft or neutral chip rest. */
export function heroModePillBackground(mode: ProxyMode, state: ProxyRuntimeState,
  isChainedMode: boolean, dark: boolean): string {
  if (heroModeIsChained(mode, isChainedMode)) {
    return ProxyUiColors.warnSoft(dark);
  }
  if (mode === ProxyMode.STANDARD) {
    return ProxyUiColors.primarySoft(dark);
  }
  return ProxyUiColors.chipRest(dark);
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
 * Hero delay badge text. A stopped proxy — or a snapshot without a positive
 * measured delay — never renders the scary red `超时` pill; an unverified
 * running route shows `待验证` instead of stale latency or `未测速`.
 */
function heroDelayText(snapshot: ProxySnapshot): string {
  if (snapshot.state === ProxyRuntimeState.RUNNING && snapshot.mode !== ProxyMode.DIRECT &&
    !hasVerifiedProxyRoute(snapshot)) {
    return '待验证';
  }
  if (!hasVerifiedProxyRoute(snapshot) || snapshot.activeDelayMs <= 0) {
    return '未测速';
  }
  return formatDelayText(snapshot.activeDelayMs);
}

/** Hero delay badge background: neutral slate unless a verified live delay exists. */
function heroDelayBackground(snapshot: ProxySnapshot, dark: boolean): string {
  if (!hasVerifiedProxyRoute(snapshot) || snapshot.activeDelayMs <= 0) {
    return ProxyUiColors.neutralSurfaceAlt(dark);
  }
  // Theme-aware fill: deepened light-mode bands (white ink >= 4.5:1) vs the
  // bright dark-mode pastels (near-black ink >= 7:1).
  return delayStatusFill(snapshot.activeDelayMs, dark);
}

/**
 * Hero delay badge foreground. The latency fill is a solid band color, so the
 * ink must be chosen per fill: light mode uses crisp WHITE on the deepened
 * green/amber/red bands (the live light-mode screenshot showed muddy dark ink
 * on `269 ms`), while the bright dark-mode pastels keep near-black ink.
 */
function heroDelayForeground(snapshot: ProxySnapshot, dark: boolean): string {
  if (!hasVerifiedProxyRoute(snapshot) || snapshot.activeDelayMs <= 0) {
    return ProxyUiColors.neutralText(dark);
  }
  return readableForegroundOn(delayStatusFill(snapshot.activeDelayMs, dark));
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
 * One-line status for the collapsed 自动优选巡检 card.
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

/** Concise helper caption under the 自动切换 switch (strict fixed-IP copy). */
export function autoSwitchCaption(autoSwitchEnabled: boolean): string {
  return autoSwitchEnabled
    ? '延迟过高或断线时自动优选切换'
    : '已关闭自动切换，严格固定当前节点与 IP';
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
  /**
   * Live "auto-select in flight" flag (Wave 1B wires it from the coordinator).
   * Safe default keeps every existing host call site compiling untouched.
   */
  @Prop autoSelecting: boolean = false;
  /** Name of the node whose single-node probe is in flight ('' = none). */
  @Prop pingingNodeName: string = '';
  @Prop nodes: Array<ProxyNode> = [];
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
  @Prop autoProbeIntervalSec: number = 60;
  @Prop autoSwitchCooldownSec: number = 180;
  @Prop autoSwitchEnabled: boolean = true;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  // ---- callbacks ----------------------------------------------------------
  onAutoScheduleChange: (probeIntervalSec: number, switchCooldownSec: number,
    autoSwitchEnabled: boolean) => void = () => {};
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
  /** 自动优选巡检 expanded? Collapsed by default (one calm line). */
  @State private scheduleExpanded: boolean = false;
  /** 本地诊断日志 expanded? Collapsed by default, loaded on demand. */
  @State private diagExpanded: boolean = false;
  @State private diagLines: Array<string> = [];
  @State private diagCount: number = 0;
  @State private diagCopied: boolean = false;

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
    this.diagCount = ProxyDiagnostics.count();
  }

  private refreshDiagnostics(): void {
    const entries: Array<ProxyDiagEntry> = ProxyDiagnostics.list(30);
    const lines: Array<string> = [];
    for (let i = 0; i < entries.length; i++) {
      lines.push(formatDiagEntryLine(entries[i]));
    }
    this.diagLines = lines;
    this.diagCount = ProxyDiagnostics.count();
    this.diagCopied = false;
  }

  private copyDiagnostics(): void {
    const text: string = ProxyDiagnostics.exportText(80);
    if (text.length === 0) {
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      pasteboard.getSystemPasteboard().setData(data).then((): void => {
        this.diagCopied = true;
      }).catch((): void => {
        this.diagCopied = false;
      });
    } catch (err) {
      this.diagCopied = false;
    }
  }

  private clearDiagnostics(): void {
    ProxyDiagnostics.clear();
    this.diagLines = [];
    this.diagCount = 0;
    this.diagCopied = false;
  }

  aboutToDisappear(): void {
    this.scrollBooster.dispose();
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

  @Builder
  heroCard() {
    Column({ space: 6 }) {
      // Status line: status pill + mode pill
      Row({ space: 8 }) {
        if (this.snapshot.state !== ProxyRuntimeState.IDLE || this.snapshot.mode !== ProxyMode.DIRECT) {
          StatusPill({
            text: resolveHeroProxyStateText(this.snapshot),
            dotColor: heroStateColor(this.snapshot, this.darkMode),
            solid: hasVerifiedProxyRoute(this.snapshot)
          })
        }
        Text(heroModeLabel(this.snapshot.mode, this.snapshot.state,
          this.heroChainedConfigured(), this.landingDisplayName))
          .layoutWeight(1)
          .textAlign(TextAlign.End)
          .fontSize(FONT_CONTROL)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .borderRadius(8)
          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      // Status pill (dot + label) and the mode badge share one center line.
      .alignItems(VerticalAlign.Center)

      // Active exit node (CHAINED never renders a 直连 fallback). Display-only
      // strip: the CN ROM paints a raw 🇹🇼 pair as a blank gap, so composite
      // names like `203.0.113.7 | example-airport | 🇹🇼 V-TW 01` must not leave one.
      Text(stripInvisibleTwFlag(heroNodeText(this.snapshot.mode, this.snapshot.activeNode)))
        // Hero card primary title tier (16fp semibold).
        .fontSize(FONT_TITLE)
        .fontWeight(WEIGHT_SEMI)
        .lineHeight(21)
        .fontColor(ProxyUiColors.text(this.darkMode))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      // Latency + traffic counters
      Row({ space: 8 }) {
        Text(heroDelayText(this.snapshot))
          // Delay badge tier (11fp).
          .fontSize(FONT_BADGE)
          .fontWeight(FontWeight.Medium)
          .fontColor(heroDelayForeground(this.snapshot, this.darkMode))
          .backgroundColor(heroDelayBackground(this.snapshot, this.darkMode))
          .borderRadius(8)
          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
          .maxLines(1)

        Blank()

        Text('↑ ' + formatByteSize(this.snapshot.traffic.uploadBytes)
          + '  ↓ ' + formatByteSize(this.snapshot.traffic.downloadBytes))
          // Traffic counter tier (11fp caption).
          .fontSize(FONT_CAPTION)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.snapshot.traffic.activeConnections.toString() + ' 连接')
          // Connection counter tier (11fp caption).
          .fontSize(FONT_CAPTION)
          .fontColor(ProxyUiColors.textTertiary(this.darkMode))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // Error banner — raw English engine errors never reach the user, and a
      // transient busy notice does not stack a red banner onto the active spinner.
      if (this.snapshot.lastError.length > 0 &&
        !((this.autoSelecting || this.batchTesting) &&
          this.snapshot.lastError === '正在测速或切换中，请稍候再试')) {
        ErrorBanner({ message: toUserFacingProxyError(this.snapshot.lastError) })
      }

      // Actions: three equal-width buttons, zero clipping on narrow phones
      Row({ space: 8 }) {
        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.power'))
              .fontSize(FONT_CONTROL)
              .fontColor(['#FFFFFF'])
            Text(this.snapshot.state === ProxyRuntimeState.RUNNING ? '关闭代理' : '开启代理')
              // Control CTA tier (12fp) — balanced single-line at 320-360vp.
              .fontSize(FONT_CONTROL)
              .fontWeight(WEIGHT_SEMI)
              .fontColor('#FFFFFF')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
        .backgroundColor(this.snapshot.state === ProxyRuntimeState.RUNNING
          ? ProxyUiColors.danger(this.darkMode)
          : ProxyUiColors.chipSelected(this.darkMode))
        .borderRadius(8)
        .height(34)
        .layoutWeight(1)
        // Zero horizontal padding: the three labels must never clip on a
        // 320-360vp phone.
        .padding({ left: 0, right: 0 })
        .enabled(this.snapshot.state !== ProxyRuntimeState.STARTING
          && this.snapshot.state !== ProxyRuntimeState.STOPPING)
        // 34vp visual, 36vp minimum touch band; press feedback on touch-down.
        .responseRegion({ x: 0, y: -1, width: '100%', height: 36 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .accessibilityText(this.snapshot.state === ProxyRuntimeState.RUNNING
          ? '关闭代理' : '开启代理')
        .onClick(() => this.onToggleProxy())

        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.wand_and_stars'))
              .fontSize(FONT_CONTROL)
              .fontColor([ProxyUiColors.primary(this.darkMode)])
            Text(this.autoSelecting ? '选优中' : '自动选优')
              // Control CTA tier (12fp).
              .fontSize(FONT_CONTROL)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.primary(this.darkMode))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
        .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
        .borderRadius(8)
        .height(34)
        .layoutWeight(1)
        .padding({ left: 0, right: 0 })
        // Never run two selection passes at once.
        .enabled(!this.autoSelecting && !this.batchTesting)
        .stateEffect(true)
        .responseRegion({ x: 0, y: -1, width: '100%', height: 36 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .accessibilityText(this.autoSelecting ? '正在自动选优' : '自动选优')
        .onClick(() => this.onSmartSelect())

        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.stopwatch'))
              .fontSize(FONT_CONTROL)
              .fontColor([ProxyUiColors.primary(this.darkMode)])
            Text(this.batchTesting ? '测速中' : '测速')
              // Control CTA tier (12fp).
              .fontSize(FONT_CONTROL)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.primary(this.darkMode))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
        .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
        .borderRadius(8)
        .height(34)
        .layoutWeight(1)
        .padding({ left: 0, right: 0 })
        .enabled(!this.batchTesting && !this.autoSelecting)
        .stateEffect(true)
        .responseRegion({ x: 0, y: -1, width: '100%', height: 36 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .accessibilityText(this.batchTesting ? '正在测速' : '测速')
        .onClick(() => this.onBatchTest())
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.batchTesting || this.autoSelecting) {
        Row({ space: 8 }) {
          LoadingProgress()
            .width(14)
            .height(14)
            .color(ProxyUiColors.primary(this.darkMode))
          Text(this.progressStatusText())
            // Live progress line tier (11fp caption).
            .fontSize(FONT_CAPTION)
            .fontColor(ProxyUiColors.textSecondary(this.darkMode))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }

      // Idle summary of the last batch test (e.g. `测速完成：38 / 60 可用`).
      if (!this.batchTesting && !this.autoSelecting && this.batchTestStatusText.length > 0) {
        Text(this.batchTestStatusText)
          // Idle summary tier (11fp caption).
          .fontSize(FONT_CAPTION)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
    }
    .width('100%')
    .padding(10)
    .borderRadius(CARD_RADIUS)
    .backgroundColor(ProxyUiColors.card(this.darkMode))
    .accessibilityText('代理主控卡片' + (this.snapshot.state === ProxyRuntimeState.IDLE &&
      this.snapshot.mode === ProxyMode.DIRECT ? '' : '，状态' + resolveHeroProxyStateText(this.snapshot))
      + '，模式' + heroModeLabel(this.snapshot.mode, this.snapshot.state,
        this.heroChainedConfigured(), this.landingDisplayName))
  }

  /**
   * One-line subscription bar caption: `<name> · <N> 节点`.
   *
   * The name and the node count used to be two separate `Text`s with
   * `.layoutWeight(1)` on the first only, which pushed the count to the far
   * right and left a huge awkward middle gap (`ExampleAirport 等 3 订阅        · 181 节点`).
   * They are now composed into ONE string so they read naturally side by side.
   */
  private subscriptionBarText(): string {
    return this.subscriptionDisplayName() + ' · '
      + this.subscriptionNodeCount().toString() + ' 节点';
  }

  @Builder
  subscriptionBar() {
    // ONE crisp row: subscription name + node-count caption inline. The old
    // `当前订阅` eyebrow line was redundant and cost a full caption row.
    Row({ space: 8 }) {
      Text(this.subscriptionBarText())
        // Subscription bar primary line → body-sm tier (13fp semibold).
        .fontSize(FONT_BODY_SM)
        .fontWeight(WEIGHT_SEMI)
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
        GhostButton({
          label: '刷新',
          onButtonClick: () => this.onRefreshSubscription()
        })
      }
    }
    .width('100%')
    .padding({ left: 12, right: 10, top: 7, bottom: 7 })
    .borderRadius(10)
    .backgroundColor(ProxyUiColors.card(this.darkMode))
    .alignItems(VerticalAlign.Center)
    .accessibilityText('订阅栏，' + this.subscriptionDisplayName() + '，'
      + this.subscriptionNodeCount().toString() + '个节点')
  }

  @Builder
  probePresetChip(seconds: number) {
    Text(autoSchedulePresetLabel(seconds))
      // Preset chip tier (12fp control).
      .fontSize(FONT_CONTROL)
      .fontWeight(this.autoProbeIntervalSec === seconds ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.autoProbeIntervalSec === seconds ? '#FFFFFF'
        : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(this.autoProbeIntervalSec === seconds
        ? ProxyUiColors.chipSelected(this.darkMode) : ProxyUiColors.chipRest(this.darkMode))
      .borderRadius(7)
      .height(30)
      .textAlign(TextAlign.Center)
      .layoutWeight(1)
      .maxLines(1)
      // 30vp visual, 36vp minimum touch band; instant press feedback.
      .responseRegion({ x: 0, y: -3, width: '100%', height: 36 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
      .onClick(() => {
        this.onAutoScheduleChange(seconds, this.autoSwitchCooldownSec,
          this.autoSwitchEnabled);
      })
      .accessibilityText('自动测速间隔 ' + autoSchedulePresetLabel(seconds)
        + (this.autoProbeIntervalSec === seconds ? '，已选中' : ''))
  }

  @Builder
  cooldownPresetChip(seconds: number) {
    Text(autoSchedulePresetLabel(seconds))
      // Preset chip tier (12fp control).
      .fontSize(FONT_CONTROL)
      .fontWeight(this.autoSwitchCooldownSec === seconds
        ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.autoSwitchCooldownSec === seconds ? '#FFFFFF'
        : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(this.autoSwitchCooldownSec === seconds
        ? ProxyUiColors.chipSelected(this.darkMode) : ProxyUiColors.chipRest(this.darkMode))
      .borderRadius(7)
      .height(30)
      .textAlign(TextAlign.Center)
      .layoutWeight(1)
      .maxLines(1)
      // 30vp visual, 36vp minimum touch band; instant press feedback.
      .responseRegion({ x: 0, y: -3, width: '100%', height: 36 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
      .onClick(() => {
        this.onAutoScheduleChange(this.autoProbeIntervalSec, seconds,
          this.autoSwitchEnabled);
      })
      .accessibilityText('切换冷却时间 ' + autoSchedulePresetLabel(seconds)
        + (this.autoSwitchCooldownSec === seconds ? '，已选中' : ''))
  }

  /**
   * 自动优选巡检 — one collapsed status line; expands into the proactive
   * switch toggle + two preset chip rows. Every tap applies LIVE (heartbeat
   * re-arm only, zero kernel restart / zero disconnect).
   */
  @Builder
  autoScheduleCard() {
    Column({ space: 0 }) {
      Row({ space: 8 }) {
        Text('自动优选巡检')
          // Card title tier (14fp semibold).
          .fontSize(FONT_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .maxLines(1)
        Text(autoScheduleStatusText(this.autoProbeIntervalSec,
          this.autoSwitchCooldownSec, this.autoSwitchEnabled))
          // Status description tier (11fp caption).
          .fontSize(FONT_CAPTION)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .maxLines(1)
          .textAlign(TextAlign.End)
          .layoutWeight(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.scheduleExpanded ? '收起 ▴' : '调整 ▾')
          // Compact inline action tier (12fp control).
          .fontSize(FONT_CONTROL)
          .fontColor(ProxyUiColors.primary(this.darkMode))
          .maxLines(1)
      }
      .width('100%')
      .height(38)
      .alignItems(VerticalAlign.Center)
      // Press feedback lands on touch-down; the drawer flips on the same
      // tap frame inside the 120 Hz animator.
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .onClick(() => {
        animateAt120Hz(this.getUIContext(), DRAWER_ANIM_MS,
          curves.responsiveSpringMotion(0.3, 0.9), (): void => {
            this.scheduleExpanded = !this.scheduleExpanded;
          });
      })
      .accessibilityText('自动优选巡检，' + autoScheduleStatusText(this.autoProbeIntervalSec,
        this.autoSwitchCooldownSec, this.autoSwitchEnabled)
        + (this.scheduleExpanded ? '，已展开' : '，点按调整'))

      if (this.scheduleExpanded) {
        Column({ space: 8 }) {
          ToggleRow({
            label: '自动切换',
            isOn: this.autoSwitchEnabled,
            onToggle: (on: boolean) => {
              if (on === this.autoSwitchEnabled) {
                return;
              }
              this.onAutoScheduleChange(this.autoProbeIntervalSec,
                this.autoSwitchCooldownSec, on);
            }
          })

          // Reassurance caption: OFF = strict fixed node/IP (no proactive
          // upgrade, no failover jump); ON = automatic preferred switching.
          Text(autoSwitchCaption(this.autoSwitchEnabled))
            // Status description tier (11fp caption).
            .fontSize(FONT_CAPTION)
            .fontColor(ProxyUiColors.textTertiary(this.darkMode))
            .maxLines(2)
            .width('100%')
            .accessibilityText(autoSwitchCaption(this.autoSwitchEnabled))

          Column({ space: 5 }) {
            Text('自动测速间隔')
              // Form field label tier (13fp body-sm).
              .fontSize(FONT_BODY_SM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .width('100%')
            Row({ space: 6 }) {
              ForEach(PROBE_INTERVAL_PRESETS, (seconds: number) => {
                this.probePresetChip(seconds)
              }, (seconds: number) => 'p_' + seconds.toString()
                + (this.autoProbeIntervalSec === seconds ? '_on' : '_off'))
            }
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 5 }) {
            Text('切换冷却时间')
              // Form field label tier (13fp body-sm).
              .fontSize(FONT_BODY_SM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .width('100%')
            Row({ space: 6 }) {
              ForEach(SWITCH_COOLDOWN_PRESETS, (seconds: number) => {
                this.cooldownPresetChip(seconds)
              }, (seconds: number) => 'c_' + seconds.toString()
                + (this.autoSwitchCooldownSec === seconds ? '_on' : '_off'))
            }
            .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding({ top: 2, bottom: 10 })
        .alignItems(HorizontalAlign.Start)
        .transition(TransitionEffect.OPACITY.animation({
          duration: DRAWER_ANIM_MS,
          curve: curves.responsiveSpringMotion(0.3, 0.9),
          expectedFrameRateRange: FRAME_RATE_120HZ
        }))
      }
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 2, bottom: 2 })
    .borderRadius(CARD_RADIUS)
    .backgroundColor(ProxyUiColors.card(this.darkMode))
  }

  /**
   * 本地诊断日志 — collapsed by default; expands on demand to inspect, copy or
   * clear sanitized local proxy diagnostic events (never uploaded).
   */
  @Builder
  diagnosticsCard() {
    Column({ space: 0 }) {
      Row({ space: 8 }) {
        Text('本地诊断日志')
          .fontSize(FONT_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .maxLines(1)
        Text(this.diagCount > 0 ? this.diagCount.toString() + ' 条记录' : '暂无记录')
          .fontSize(FONT_CAPTION)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .maxLines(1)
          .textAlign(TextAlign.End)
          .layoutWeight(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.diagExpanded ? '收起 ▴' : '查看 ▾')
          .fontSize(FONT_CONTROL)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.primary(this.darkMode))
      }
      .width('100%')
      .height(40)
      .alignItems(VerticalAlign.Center)
      // Same 120 Hz spring recipe as 自动优选巡检 / NodeExplorerView.
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .onClick(() => {
        animateAt120Hz(this.getUIContext(), DRAWER_ANIM_MS,
          curves.responsiveSpringMotion(0.3, 0.9), (): void => {
            this.diagExpanded = !this.diagExpanded;
          });
        if (this.diagExpanded) {
          this.refreshDiagnostics();
        }
      })

      if (this.diagExpanded) {
        Column({ space: 6 }) {
          Row({ space: 8 }) {
            Text('仅本地记录脱敏事件与耗时，不含节点/地址/聊天')
              .fontSize(FONT_CAPTION)
              .fontColor(ProxyUiColors.textTertiary(this.darkMode))
              .layoutWeight(1)
              .maxLines(2)
            Text('刷新')
              .fontSize(FONT_CONTROL)
              .fontColor(ProxyUiColors.primary(this.darkMode))
              .padding({ left: 6, right: 6, top: 4, bottom: 4 })
              .onClick(() => this.refreshDiagnostics())
            Text(this.diagCopied ? '已复制' : '复制')
              .fontSize(FONT_CONTROL)
              .fontColor(ProxyUiColors.primary(this.darkMode))
              .padding({ left: 6, right: 6, top: 4, bottom: 4 })
              .onClick(() => this.copyDiagnostics())
            Text('清空')
              .fontSize(FONT_CONTROL)
              .fontColor(ProxyUiColors.danger(this.darkMode))
              .padding({ left: 6, right: 6, top: 4, bottom: 4 })
              .onClick(() => this.clearDiagnostics())
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          if (this.diagLines.length === 0) {
            Text('暂无代理诊断事件')
              .fontSize(FONT_CAPTION)
              .fontColor(ProxyUiColors.textTertiary(this.darkMode))
              .width('100%')
              .padding({ top: 4, bottom: 4 })
          } else {
            Column({ space: 3 }) {
              ForEach(this.diagLines, (line: string, idx: number) => {
                Text(line)
                  .fontSize(10)
                  .lineHeight(14)
                  .fontColor(line.indexOf('[ERR]') >= 0
                    ? ProxyUiColors.danger(this.darkMode)
                    : ProxyUiColors.textSecondary(this.darkMode))
                  .width('100%')
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }, (line: string, idx: number) => idx.toString() + ':' + line)
            }
            .width('100%')
            .padding(8)
            .borderRadius(8)
            .backgroundColor(ProxyUiColors.neutralSurfaceAlt(this.darkMode))
          }
        }
        .width('100%')
        .padding({ top: 2, bottom: 10 })
        .alignItems(HorizontalAlign.Start)
        .transition(TransitionEffect.OPACITY.animation({
          duration: DRAWER_ANIM_MS,
          curve: curves.responsiveSpringMotion(0.3, 0.9),
          expectedFrameRateRange: FRAME_RATE_120HZ
        }))
      }
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 2, bottom: 2 })
    .borderRadius(CARD_RADIUS)
    .backgroundColor(ProxyUiColors.card(this.darkMode))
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
        Column({ space: 6 }) {
          this.heroCard()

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

          // 自动优选巡检 sits between network automation and the node list:
          // collapsed to one line by default, live-tuning when expanded.
          this.autoScheduleCard()

          // 本地诊断日志: collapsed by default, on-demand sanitized events.
          this.diagnosticsCard()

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
              // Empty-state recovery: one tap runs the silent pool screen
              // (the host wires the coordinator; the fallback keeps older
              // hosts functional through the batch test).
              onRequestAutoScreen: (): void => this.onRequestAutoScreen(),
              onSelectNode: (nodeName: string) => this.onSelectNode(nodeName),
              onPingNode: (nodeName: string) => this.onPingNode(nodeName)
            })
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 8, bottom: 10 })
          .borderRadius(CARD_RADIUS)
          .backgroundColor(ProxyUiColors.card(this.darkMode))
          .alignItems(HorizontalAlign.Start)

          Blank().height(12).width('100%')
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 6, bottom: 14 })
      }
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      // 120 Hz pump while the list scrolls (coalesced; idle-relaxed).
      .onDidScroll(() => {
        this.scrollBooster.coalescedBoostFor(120);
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
  }
}
