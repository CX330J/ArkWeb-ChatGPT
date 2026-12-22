/**
 * SubscriptionSheet.ets — multi-subscription manager sheet for Tab 2.
 *
 * Both interaction models are exposed on EVERY saved subscription, side by
 * side, in ONE compact horizontal row:
 *   - 普通 (STANDARD): exactly one subscription is the live single-hop exit.
 *     The pill is solid blue on the active subscription; tapping another
 *     subscription's 普通 pill switches the single-select exit.
 *   - 链式 (CHAINED): every enabled subscription is a member of the merged
 *     front-transit pool. The pill is solid emerald while the subscription is
 *     enabled and toggles its pool membership (multi-select).
 *
 * The identity spans the card above four equal-width actions, so a long
 * name and a live refresh spinner cannot displace the mode selectors.
 *
 * The add form accepts BOTH a 订阅链接 URL and pasted YAML / node-URI payload,
 * with a loading state and a sanitized error banner. Crisp titles only — no
 * helper paragraphs.
 */

import { curves } from '@kit.ArkUI';
import {
  SubscriptionRecord
} from '../../contracts/ProxyContracts';
import {
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  isProxyUiDark
} from './ProxyUiModels';
import {
  ErrorBanner,
  PrimaryButton,
  SegmentedBar,
  SegmentOption
} from './ProxyUiWidgets';
import {
  EMPTY_SUBSCRIPTION_HEADER,
  computePooledNodeCount,
  didSubscriptionRefreshComplete,
  isAcceptableSubscriptionUrl,
  isSubscriptionEnabledInPool
} from './SubscriptionSheetLogic';
import {
  DROPDOWN_ANIM_MS,
  dropdownExpandTransition,
  SPACE_SM,
  SPACE_MD,
  SPACE_LG,
  CARD_RADIUS,
  CARD_BORDER,
  CARD_PADDING,
  CARD_GAP,
  CONTROL_RADIUS,
  FIELD_HEIGHT,
  FIELD_PLACEHOLDER,
  SEGMENT_BAR_HEIGHT,
  TITLE_SHEET,
  TITLE_SECTION,
  TITLE_ROW,
  BODY,
  BADGE,
  BUTTON_COMPACT,
  CAPTION,
  BUTTON_COMPACT_HEIGHT,
  BUTTON_COMPACT_RADIUS,
  COMPACT_INSETS,
  WEIGHT_REGULAR,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI,
  WEIGHT_BOLD
} from '../theme/DesignTokens';
import { redactSensitiveText } from '../../core/logging/SafeLogger';
import { animateAt120Hz, DisplaySync120HzBooster } from '../../core/performance/FrameRateHelper';

/** Source kind chosen for the add form. */
enum AddSourceKind {
  URL = 'url',
  PASTE = 'paste'
}

/** Full-width source selector segments for the add form. */
const SUBSCRIPTION_SOURCE_SEGMENTS: Array<SegmentOption> = [
  new SegmentOption(AddSourceKind.URL, '订阅链接 (Clash)'),
  new SegmentOption(AddSourceKind.PASTE, '粘贴配置 / 节点')
];

/** Safety window after which a refresh spinner clears (ms). */
const REFRESH_SPINNER_TIMEOUT_MS: number = 6000;

/** 120 Hz interpolation window for mode pills and the refresh spinner. */
const PILL_ANIM_MS: number = 160;

/** Optimistic 普通-selection window before the host echo must arrive (ms). */
const STANDARD_OPTIMISTIC_TIMEOUT_MS: number = 2000;

/**
 * Optimistic chained-pool window (ms). A BUSY / FAILED host may never echo a
 * changed `enabledSubscriptionIds`, so the local flip must not outlive it.
 */
const POOL_OPTIMISTIC_TIMEOUT_MS: number = 2000;

/**
 * WCAG-AA inks / fills for the compact single-row card controls, measured
 * against the exact surfaces they paint on:
 *   - light 更新  `#0A59F7` on `#E8F0FE`  ≈ 4.8:1
 *   - dark  更新  `#93B4F8` on `#1E2B45`  ≈ 6.8:1
 *   - light 删除  `#B91C1C` on `#FDECEC`  ≈ 5.7:1
 *   - dark  删除  `#F87171` on `#3B1D1D`  ≈ 5.5:1
 *   - white on 链式 `#15803D`             ≈ 5.0:1 (both themes)
 *
 * The chained ACTIVE fill is the deepened `#15803D` in BOTH themes: the
 * brighter `#16A34A` pairs with white ink at only ~3.3:1, which would break
 * the sheet's AA contract for a compact action.
 */
const ACTION_INK_DARK: string = '#93B4F8';
const CHAIN_ACTIVE_FILL: string = '#15803D';
const CHIP_ACTIVE_INK: string = '#FFFFFF';

/**
 * Error-banner text sanitizer.
 *
 * Subscription failures often quote the subscription URL, whose query string
 * or PATH may carry an access token. Delegate to the shared logger redactor
 * (query, userinfo and long path tokens), then cap the banner length so a
 * hostile or verbose error can never dump credentials into the UI.
 */
export function sanitizeSubscriptionErrorText(raw: string): string {
  let text: string = redactSensitiveText(raw).trim();
  if (text.length === 0) {
    return '';
  }
  if (text.length > 160) {
    text = text.substring(0, 160) + '…';
  }
  return text;
}

@Component
export struct SubscriptionSheet {
  // ---- data ---------------------------------------------------------------
  @Prop @Watch('onSubscriptionsChanged') subscriptions: Array<SubscriptionRecord> = [];
  @Prop @Watch('onActiveSubscriptionChanged') activeSubscriptionId: string = '';
  /**
   * Live chained transit-pool mode (host truth for the routing mode). Both
   * per-subscription switches (普通 / 链式) render on EVERY card regardless of
   * this flag, so the sheet never hides one mode's state behind the other.
   * Retained unchanged for host compatibility.
   */
  @Prop isChainedMode: boolean = false;
  /**
   * Subscriptions currently included in the chained front-transit pool.
   * With saved subscriptions this list is AUTHORITATIVE even when empty
   * (the user disabled every subscription), so the sheet never paints a
   * false all-green pool. Only the zero-subscription case falls back to the
   * legacy default-all helper rule.
   */
  @Prop @Watch('onEnabledIdsChanged') enabledSubscriptionIds: Array<string> = [];
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  // ---- interaction callbacks (host wires these to the manager) ------------
  onRefreshSubscription: (id: string) => void = () => {};
  onActivateSubscription: (id: string) => void = () => {};
  onDeleteSubscription: (id: string) => void = () => {};
  /** Include/exclude one subscription in the chained transit pool. */
  onToggleSubscriptionEnabled: (id: string, enabled: boolean) => void = () => {};
  onAddSubscription: (name: string, url: string, pastePayload: string) => Promise<string> =
    async (): Promise<string> => '';
  onClose: () => void = () => {};

  // ---- local state --------------------------------------------------------
  @State addSource: AddSourceKind = AddSourceKind.URL;
  @State inputName: string = '';
  @State inputUrl: string = '';
  @State inputPaste: string = '';
  @State submitting: boolean = false;
  @State errorText: string = '';
  /** Subscription id whose refresh spinner is live ('' = none). */
  @State private refreshingId: string = '';
  /**
   * Optimistic chained-pool selection.
   *
   * Local taps paint immediately and stay authoritative only until the host
   * echoes its own list. Once the host updates `enabledSubscriptionIds` it is
   * truth — even when that echo is an empty `[]` (all subscriptions disabled).
   */
  @State private poolEnabledIds: Array<string> = [];
  /** True while `poolEnabledIds` reflects local taps rather than the host. */
  @State private poolSelectionLocal: boolean = false;
  /**
   * Optimistic 普通 single-select id. Tapping 普通 paints the new pill on the
   * tap frame; the host echo (or a 2s safety timeout) retires it, so the
   * sheet never waits for a round-trip before showing the selection.
   */
  @State private optimisticActiveId: string = '';

  /** Node count / timestamp captured when the refresh started (completion). */
  private refreshStartCount: number = -1;
  private refreshStartUpdatedAt: number = -1;
  private refreshTimer: number = -1;
  /** Safety timeout that retires the optimistic 普通 selection. */
  private optimisticTimer: number = -1;
  /** Safety timeout that retires the optimistic chained-pool selection. */
  private poolOptimisticTimer: number = -1;
  /** Holds the vsync pump at 120 Hz while the subscription list scrolls. */
  private scrollBooster: DisplaySync120HzBooster = new DisplaySync120HzBooster();
  /** True after unmount — async continuations must not mutate state. */
  private disposed: boolean = false;
  /** Monotonic lifecycle epoch guarding timers and animations. */
  private lifecycleEpoch: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
    // A reused/re-appeared instance gets a fresh pump after teardown.
    if (this.scrollBooster.isDisposed()) {
      this.scrollBooster = new DisplaySync120HzBooster();
    }
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
    this.scrollBooster.dispose();
    this.clearRefreshTimer();
    this.clearOptimisticTimer();
    this.clearPoolOptimisticTimer();
  }

  private clearOptimisticTimer(): void {
    if (this.optimisticTimer !== -1) {
      clearTimeout(this.optimisticTimer);
      this.optimisticTimer = -1;
    }
  }

  private clearPoolOptimisticTimer(): void {
    if (this.poolOptimisticTimer !== -1) {
      clearTimeout(this.poolOptimisticTimer);
      this.poolOptimisticTimer = -1;
    }
  }

  /** Equality-guarded rendered @State writes. */
  private setErrorText(text: string): void {
    if (this.errorText !== text) {
      this.errorText = text;
    }
  }

  private setSubmitting(value: boolean): void {
    if (this.submitting !== value) {
      this.submitting = value;
    }
  }

  private stringArraysEqual(a: Array<string>, b: Array<string>): boolean {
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

  /** Guarded 120 Hz animation helper: stale lanes never mutate state. */
  private animateGuarded(durationMs: number, action: () => void): void {
    if (this.disposed) {
      return;
    }
    const epoch: number = this.lifecycleEpoch;
    animateAt120Hz(this.getUIContext(), durationMs,
      curves.responsiveSpringMotion(0.3, 0.9), (): void => {
        if (this.disposed || epoch !== this.lifecycleEpoch) {
          return;
        }
        action();
      });
  }

  /** Host 普通 selection echoed: the optimistic copy has done its job. */
  private onActiveSubscriptionChanged(): void {
    this.clearOptimisticTimer();
    if (!this.disposed && this.optimisticActiveId.length > 0) {
      this.optimisticActiveId = '';
    }
  }

  private clearRefreshTimer(): void {
    if (this.refreshTimer !== -1) {
      clearTimeout(this.refreshTimer);
      this.refreshTimer = -1;
    }
  }

  private finishRefresh(): void {
    this.clearRefreshTimer();
    this.setRefreshingId('');
    this.refreshStartCount = -1;
    this.refreshStartUpdatedAt = -1;
  }

  /** Equality-guarded refresh-spinner write inside the 120 Hz animator. */
  private setRefreshingId(nextId: string): void {
    if (this.refreshingId === nextId) {
      return;
    }
    this.animateGuarded(PILL_ANIM_MS, (): void => {
      if (this.refreshingId !== nextId) {
        this.refreshingId = nextId;
      }
    });
  }

  /** Equality-guarded optimistic 普通 write inside the 120 Hz animator. */
  private setOptimisticActiveId(nextId: string): void {
    if (this.optimisticActiveId === nextId) {
      return;
    }
    this.animateGuarded(PILL_ANIM_MS, (): void => {
      if (this.optimisticActiveId !== nextId) {
        this.optimisticActiveId = nextId;
      }
    });
  }

  /**
   * Host snapshot arrived: a node-count OR timestamp change (or a deleted
   * record) means the refresh completed, so the per-row spinner can stop.
   * `updatedAt` covers the common "same node count, fresh credentials" case
   * that used to keep the spinner alive until the 6 s safety timeout.
   */
  private onSubscriptionsChanged(): void {
    if (this.refreshingId.length === 0) {
      return;
    }
    for (let i = 0; i < this.subscriptions.length; i++) {
      const record: SubscriptionRecord = this.subscriptions[i];
      if (record.id === this.refreshingId) {
        if (didSubscriptionRefreshComplete(this.refreshStartCount,
          this.refreshStartUpdatedAt, record)) {
          this.finishRefresh();
        }
        return;
      }
    }
    this.finishRefresh();
  }

  private beginRefresh(record: SubscriptionRecord): void {
    this.refreshStartCount = record.nodeCount;
    this.refreshStartUpdatedAt = record.updatedAt;
    // Paint the spinner on the tap frame, then start the host refresh.
    this.setRefreshingId(record.id);
    this.onRefreshSubscription(record.id);
    this.clearRefreshTimer();
    if (!this.disposed) {
      const epoch: number = this.lifecycleEpoch;
      // The host gives no completion callback; nodeCount @Watch normally clears
      // the spinner, and this safety window covers a no-op refresh.
      this.refreshTimer = setTimeout(() => {
        if (this.disposed || epoch !== this.lifecycleEpoch) {
          return;
        }
        this.refreshTimer = -1;
        if (this.refreshingId.length > 0) {
          this.refreshingId = '';
        }
      }, REFRESH_SPINNER_TIMEOUT_MS);
    }
  }

  /** Confirms before deleting a subscription (name shown in the dialog). */
  private confirmDelete(record: SubscriptionRecord): void {
    const params: AlertDialogParamWithButtons = {
      title: '删除订阅',
      message: '确定删除「' + record.name + '」？该订阅的节点将一并移除。',
      autoCancel: true,
      primaryButton: {
        value: '取消',
        action: (): void => {
        }
      },
      secondaryButton: {
        value: '删除',
        fontColor: ProxyUiColors.danger(this.darkMode),
        action: (): void => {
          this.onDeleteSubscription(record.id);
        }
      }
    };
    this.getUIContext().showAlertDialog(params);
  }

  private async validateAndSubmit(): Promise<void> {
    const name: string = this.inputName.trim();
    this.setErrorText('');
    if (name.length === 0) {
      this.setErrorText('请先填写订阅名称');
      return;
    }
    let url: string = '';
    let payload: string = '';
    if (this.addSource === AddSourceKind.URL) {
      url = this.inputUrl.trim();
      if (url.length === 0) {
        this.setErrorText('请粘贴订阅链接');
        return;
      }
      const lowerUrl: string = url.toLowerCase();
      if (!isAcceptableSubscriptionUrl(lowerUrl)) {
        this.setErrorText('订阅链接必须以 http:// 或 https:// 开头');
        return;
      }
    } else {
      payload = this.inputPaste.trim();
      if (payload.length === 0) {
        this.setErrorText('请粘贴 YAML 配置或节点 URI');
        return;
      }
    }
    this.setSubmitting(true);
    const epoch: number = this.lifecycleEpoch;
    try {
      const err: string = await this.onAddSubscription(name, url, payload);
      if (this.disposed || epoch !== this.lifecycleEpoch) {
        return;
      }
      if (err.length > 0) {
        this.setErrorText(sanitizeSubscriptionErrorText(err));
      } else {
        if (this.inputName.length > 0) {
          this.inputName = '';
        }
        if (this.inputUrl.length > 0) {
          this.inputUrl = '';
        }
        if (this.inputPaste.length > 0) {
          this.inputPaste = '';
        }
      }
    } catch (e) {
      if (!this.disposed && epoch === this.lifecycleEpoch) {
        // Code/message only — never JSON.stringify (it can embed the URL).
        this.setErrorText(sanitizeSubscriptionErrorText(
          e instanceof Error ? e.message : '添加订阅失败'));
      }
    } finally {
      if (!this.disposed && epoch === this.lifecycleEpoch) {
        this.setSubmitting(false);
      }
    }
  }

  // ---- mode-aware helpers -------------------------------------------------

  /**
   * Host selection arrived: EVERY host update is authoritative and retires the
   * optimistic local copy. This includes an EMPTY `[]` while subscriptions are
   * saved — that is the user having disabled every subscription, not the
   * legacy "still unwired" default. Silently expanding `[]` back to
   * default-all made every pill render green while chain start failed with
   * `请至少启用 1 个订阅`.
   */
  private onEnabledIdsChanged(): void {
    this.clearPoolOptimisticTimer();
    if (this.poolSelectionLocal) {
      this.poolSelectionLocal = false;
    }
    if (this.poolEnabledIds.length > 0) {
      this.poolEnabledIds = [];
    }
  }

  /**
   * Effective chained-pool selection: local optimistic taps win while the
   * host has not echoed a non-empty selection; otherwise the host is truth.
   * An EMPTY result is a real "nothing enabled" state here (the default-all
   * compatibility rule is applied by the pure helpers only for the host prop).
   */
  private effectivePoolEnabledIds(): Array<string> {
    if (this.poolSelectionLocal) {
      return this.poolEnabledIds;
    }
    return this.enabledSubscriptionIds;
  }

  /**
   * Section header — ONE line that reports BOTH modes at once:
   * `普通 1 选 · 链式 2/3 · 41 节点`.
   *
   * `普通` reports the real single-select state (`未选` when the host
   * has no active id yet) and `链式` reports the enabled-pool count plus the
   * merged node total, so neither mode's state is hidden by the other.
   */
  /** Host list authoritative unless truly unwired (zero saved subscriptions). */
  private useDefaultAllPool(): boolean {
    return !this.poolSelectionLocal && this.subscriptions.length === 0;
  }

  private headerSummaryText(): string {
    if (this.subscriptions.length === 0) {
      return EMPTY_SUBSCRIPTION_HEADER;
    }
    let standardSelected: number = 0;
    for (let i = 0; i < this.subscriptions.length; i++) {
      if (this.subscriptions[i].id === this.activeSubscriptionId) {
        standardSelected = 1;
        break;
      }
    }
    const resolvedEnabled: Array<string> = this.effectivePoolEnabledIds();
    // With saved subscriptions the host list is authoritative even when it is
    // empty (all disabled); default-all only applies to the truly unwired
    // zero-subscription case.
    const defaultAll: boolean = this.useDefaultAllPool();
    let enabledCount: number = 0;
    for (let i = 0; i < this.subscriptions.length; i++) {
      const id: string = this.subscriptions[i].id;
      if (isSubscriptionEnabledInPool(id, this.subscriptions, resolvedEnabled, defaultAll)) {
        enabledCount++;
      }
    }
    const enabledNodeCount: number = computePooledNodeCount(this.subscriptions,
      resolvedEnabled, defaultAll);
    const standardText: string = standardSelected > 0 ? '1 选' : '未选';
    return '普通 ' + standardText + ' · 链式 ' + enabledCount.toString() + '/'
      + this.subscriptions.length.toString() + ' · '
      + enabledNodeCount.toString() + ' 节点';
  }

  /** True when this subscription is a member of the chained transit pool. */
  private isPoolEnabled(id: string): boolean {
    // Saved subscriptions + an empty host list mean "all disabled", so the
    // legacy default-all expansion is only legal while nothing is saved.
    return isSubscriptionEnabledInPool(id, this.subscriptions,
      this.effectivePoolEnabledIds(), this.useDefaultAllPool());
  }

  /** True when this subscription is the live STANDARD single-hop exit. */
  private isStandardActive(id: string): boolean {
    if (this.optimisticActiveId.length > 0) {
      return id === this.optimisticActiveId;
    }
    return id === this.activeSubscriptionId;
  }

  /**
   * 普通 tap: paint the optimistic selection first (tap frame), then ask the
   * host to switch. The @Watch on `activeSubscriptionId` retires the
   * optimistic copy as soon as the host echo arrives; a 2 s timeout covers a
   * host that rejects/ignores the switch.
   */
  private activateStandard(record: SubscriptionRecord): void {
    if (this.isStandardActive(record.id)) {
      return;
    }
    this.setOptimisticActiveId(record.id);
    this.clearOptimisticTimer();
    if (!this.disposed) {
      const epoch: number = this.lifecycleEpoch;
      this.optimisticTimer = setTimeout(() => {
        if (this.disposed || epoch !== this.lifecycleEpoch) {
          return;
        }
        this.optimisticTimer = -1;
        if (this.optimisticActiveId.length > 0) {
          this.optimisticActiveId = '';
        }
      }, STANDARD_OPTIMISTIC_TIMEOUT_MS);
    }
    this.onActivateSubscription(record.id);
  }

  /** Toggle guard: programmatic snapshot echoes must never re-fire the host. */
  private onPoolToggle(record: SubscriptionRecord, isOn: boolean): void {
    if (isOn === this.isPoolEnabled(record.id)) {
      return;
    }
    // Materialize the CURRENT visual state first (authoritative host list,
    // where an empty selection really means nothing is enabled), then flip
    // just this one id.
    const next: Array<string> = [];
    for (let i = 0; i < this.subscriptions.length; i++) {
      const id: string = this.subscriptions[i].id;
      const enabledAfterTap: boolean = id === record.id ? isOn : this.isPoolEnabled(id);
      if (enabledAfterTap) {
        next.push(id);
      }
    }
    // Visual flip first (tap frame), host notification after.
    this.animateGuarded(PILL_ANIM_MS, (): void => {
      if (!this.stringArraysEqual(this.poolEnabledIds, next)) {
        this.poolEnabledIds = next;
      }
      if (!this.poolSelectionLocal) {
        this.poolSelectionLocal = true;
      }
    });
    this.armPoolOptimisticTimer();
    this.onToggleSubscriptionEnabled(record.id, isOn);
  }

  /**
   * The host echo normally retires the optimistic pool copy through
   * `onEnabledIdsChanged`. If it never arrives (BUSY / FAILED / ignored), fall
   * back to the host list after the same 2 s window used by 普通 selection.
   */
  private armPoolOptimisticTimer(): void {
    this.clearPoolOptimisticTimer();
    if (this.disposed) {
      return;
    }
    const epoch: number = this.lifecycleEpoch;
    this.poolOptimisticTimer = setTimeout(() => {
      if (this.disposed || epoch !== this.lifecycleEpoch) {
        return;
      }
      this.poolOptimisticTimer = -1;
      if (this.poolSelectionLocal) {
        this.poolSelectionLocal = false;
      }
      if (this.poolEnabledIds.length > 0) {
        this.poolEnabledIds = [];
      }
    }, POOL_OPTIMISTIC_TIMEOUT_MS);
  }

  /** AA-safe ink for the soft `更新` / `更新中` action (both themes). */
  private refreshInk(): string {
    return this.darkMode ? ACTION_INK_DARK : ProxyUiColors.primary(false);
  }

  /** AA-safe ink for the soft destructive `删除` action (both themes). */
  private dangerInk(): string {
    return ProxyUiColors.danger(this.darkMode);
  }

  /** Solid fill for an ACTIVE 普通 pill (white ink >= 4.5:1 in both themes). */
  private standardActiveFill(): string {
    return ProxyUiColors.chipSelected(this.darkMode);
  }

  /** Solid fill for an ENABLED 链式 pill (white ink >= 4.5:1 in both themes). */
  private chainActiveFill(): string {
    return CHAIN_ACTIVE_FILL;
  }

  /** Card identity key — every rendered state that changes the UI is in it. */
  private cardKey(record: SubscriptionRecord): string {
    return record.id + '_' + record.nodeCount.toString()
      + '_' + (this.isPoolEnabled(record.id) ? 'e' : 'd')
      + '_' + (this.isStandardActive(record.id) ? 'a' : 'i')
      + '_' + (record.id === this.refreshingId ? 'r' : 'i')
      + '_' + record.name;
  }

  // ---- shared card pieces -------------------------------------------------

  /** Compact refresh action (spinner variant while this row is refreshing). */
  @Builder
  refreshAction(record: SubscriptionRecord) {
    if (this.refreshingId === record.id) {
      Row() {
        LoadingProgress()
          .width(11)
          .height(11)
          .color(ProxyUiColors.primary(this.darkMode))
      }
      .layoutWeight(1)
      .height(BUTTON_COMPACT_HEIGHT)
      .padding(COMPACT_INSETS)
      .borderRadius(BUTTON_COMPACT_RADIUS)
      .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .clip(true)
      .transition(dropdownExpandTransition())
      .accessibilityText('正在更新订阅 ' + record.name)
    } else {
      Text('更新')
        .fontSize(BUTTON_COMPACT)
        .minFontSize(BADGE)
        .maxFontSize(BUTTON_COMPACT)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.refreshInk())
        .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
        .layoutWeight(1)
        .height(BUTTON_COMPACT_HEIGHT)
        .borderRadius(BUTTON_COMPACT_RADIUS)
        .padding(COMPACT_INSETS)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Center)
        .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
        .enabled(!this.submitting)
        .clip(true)
        .transition(dropdownExpandTransition())
        .accessibilityText('更新订阅 ' + record.name)
        .onClick(() => this.beginRefresh(record))
    }
  }

  /** Compact destructive action. */
  @Builder
  deleteAction(record: SubscriptionRecord) {
    Text('删除')
      .fontSize(BUTTON_COMPACT)
      .minFontSize(BADGE)
      .maxFontSize(BUTTON_COMPACT)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(this.dangerInk())
      .backgroundColor(ProxyUiColors.dangerSoft(this.darkMode))
      .layoutWeight(1)
      .height(BUTTON_COMPACT_HEIGHT)
      .borderRadius(BUTTON_COMPACT_RADIUS)
      .padding(COMPACT_INSETS)
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .textAlign(TextAlign.Center)
      .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
      .enabled(!this.submitting)
      .accessibilityText('删除订阅 ' + record.name)
      .onClick(() => this.confirmDelete(record))
  }

  /**
   * 普通 switch pill — solid brand blue while this subscription is the live
   * STANDARD exit, soft neutral chip otherwise. Tapping switches the exit.
   */
  @Builder
  standardPill(record: SubscriptionRecord) {
    Text('普通')
      .fontSize(BUTTON_COMPACT)
      .minFontSize(BADGE)
      .maxFontSize(BUTTON_COMPACT)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(this.isStandardActive(record.id)
        ? CHIP_ACTIVE_INK : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(this.isStandardActive(record.id)
        ? this.standardActiveFill() : ProxyUiColors.chipRest(this.darkMode))
      .border({
        width: this.isStandardActive(record.id) ? 0 : 0.5,
        color: ProxyUiColors.divider(this.darkMode)
      })
      .layoutWeight(1)
      .height(BUTTON_COMPACT_HEIGHT)
      .borderRadius(BUTTON_COMPACT_RADIUS)
      .padding(COMPACT_INSETS)
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .textAlign(TextAlign.Center)
      .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
      .enabled(!this.submitting)
      .accessibilityText('普通代理'
        + (this.isStandardActive(record.id) ? '已选中 ' : '切换至 ') + record.name)
      .onClick(() => {
        this.activateStandard(record);
      })
  }

  /**
   * 链式 switch pill — solid emerald while the subscription is enabled in the
   * chained front-transit pool, soft neutral chip otherwise. Tapping toggles
   * this subscription's pool membership (multi-select).
   */
  @Builder
  chainPill(record: SubscriptionRecord) {
    Text('链式')
      .fontSize(BUTTON_COMPACT)
      .minFontSize(BADGE)
      .maxFontSize(BUTTON_COMPACT)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(this.isPoolEnabled(record.id)
        ? CHIP_ACTIVE_INK : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(this.isPoolEnabled(record.id)
        ? this.chainActiveFill() : ProxyUiColors.chipRest(this.darkMode))
      .border({
        width: this.isPoolEnabled(record.id) ? 0 : 0.5,
        color: ProxyUiColors.divider(this.darkMode)
      })
      .layoutWeight(1)
      .height(BUTTON_COMPACT_HEIGHT)
      .borderRadius(BUTTON_COMPACT_RADIUS)
      .padding(COMPACT_INSETS)
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .textAlign(TextAlign.Center)
      .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
      .enabled(!this.submitting)
      .accessibilityText('链式前置池'
        + (this.isPoolEnabled(record.id) ? '已启用 ' : '未启用 ') + record.name)
      .onClick(() => this.onPoolToggle(record, !this.isPoolEnabled(record.id)))
  }

  /** The count stays visible while only a long subscription name truncates. */
  @Builder
  cardIdentity(record: SubscriptionRecord) {
    Row({ space: 4 }) {
      Text(record.name)
        .fontSize(TITLE_ROW)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.identityNameColor(record))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      Text(record.nodeCount.toString())
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(this.identityCaptionColor(record))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .layoutWeight(1)
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true)
    .accessibilityText(record.name + '，' + record.nodeCount.toString() + ' 节点'
      + (this.isStandardActive(record.id) ? '，普通代理使用中' : '')
      + (this.isPoolEnabled(record.id) ? '，已加入链式前置池' : ''))
  }

  /**
   * Name ink. A subscription that is in NEITHER mode (not the standard exit,
   * not in the chained pool) dims to the AA-safe secondary ink (never
   * opacity, which would drop below 4.5:1).
   */
  private identityNameColor(record: SubscriptionRecord): string {
    if (!this.isStandardActive(record.id) && !this.isPoolEnabled(record.id)) {
      return ProxyUiColors.textSecondary(this.darkMode);
    }
    return ProxyUiColors.text(this.darkMode);
  }

  /** Caption ink, dimmed one AA-safe step when neither mode uses the record. */
  private identityCaptionColor(record: SubscriptionRecord): string {
    if (!this.isStandardActive(record.id) && !this.isPoolEnabled(record.id)) {
      return ProxyUiColors.textTertiary(this.darkMode);
    }
    return ProxyUiColors.textSecondary(this.darkMode);
  }

  /** Keep all four hit targets in one band, including the refresh spinner. */
  @Builder
  subscriptionCard(record: SubscriptionRecord) {
    Row({ space: 6 }) {
      this.cardIdentity(record)
      Row({ space: 4 }) {
        this.standardPill(record)
        this.chainPill(record)
        this.refreshAction(record)
        this.deleteAction(record)
      }
      .width('65%')
      .constraintSize({ minWidth: 188, maxWidth: 220 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding({ left: SPACE_SM, right: 4, top: 6, bottom: 6 })
    .backgroundColor(ProxyUiColors.field(this.darkMode))
    .border({
      width: this.isStandardActive(record.id) ? 1 : CARD_BORDER,
      color: this.isStandardActive(record.id) ? ProxyUiColors.primary(this.darkMode)
        : ProxyUiColors.divider(this.darkMode)
    })
    .borderRadius(CONTROL_RADIUS)
    .alignItems(VerticalAlign.Center)
  }

  build() {
    Column() {
      // Header
      Row() {
        Text('管理订阅')
          .fontSize(TITLE_SHEET)
          .fontWeight(WEIGHT_BOLD)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .layoutWeight(1)
        Button('完成', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_COMPACT)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.primary(this.darkMode))
          .backgroundColor(Color.Transparent)
          .height(BUTTON_COMPACT_HEIGHT)
          .borderRadius(BUTTON_COMPACT_RADIUS)
          .padding(COMPACT_INSETS)
          .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .accessibilityText('关闭订阅管理')
          .onClick(() => this.onClose())
      }
      .width('100%')
      .padding({ left: 16, right: 12, top: 14, bottom: 6 })

      Scroll() {
        Column({ space: CARD_GAP }) {
          // Saved subscriptions — one left-aligned elevated card.
          Column({ space: CARD_GAP }) {
            Text(this.subscriptions.length > 0 ? this.headerSummaryText()
              : EMPTY_SUBSCRIPTION_HEADER)
              .fontSize(TITLE_SECTION)
              .fontWeight(WEIGHT_SEMI)
              .minFontSize(TITLE_ROW)
              .maxFontSize(TITLE_SECTION)
              .fontColor(ProxyUiColors.text(this.darkMode))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .accessibilityText(this.subscriptions.length > 0
                ? this.headerSummaryText() : EMPTY_SUBSCRIPTION_HEADER)

            if (this.subscriptions.length === 0) {
              Text('暂无订阅')
                .fontSize(BODY)
                .fontWeight(WEIGHT_REGULAR)
                .fontColor(ProxyUiColors.textTertiary(this.darkMode))
            } else {
              ForEach(this.subscriptions, (record: SubscriptionRecord) => {
                this.subscriptionCard(record)
              }, (record: SubscriptionRecord) => this.cardKey(record))
            }
          }
          .width('100%')
          .padding({ left: SPACE_SM, right: SPACE_SM, top: CARD_PADDING, bottom: CARD_PADDING })
          .backgroundColor(ProxyUiColors.card(this.darkMode))
          .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
          .borderRadius(CARD_RADIUS)
          .alignItems(HorizontalAlign.Start)

          // Add form — matching left-aligned elevated card.
          Column({ space: 8 }) {
            Text('添加订阅')
              .fontSize(TITLE_SECTION)
              .fontWeight(WEIGHT_SEMI)
              .fontColor(ProxyUiColors.text(this.darkMode))
              .maxLines(1)

            // Full-width neutral segmented source selector (never a floating
            // pair of chips): solid brand blue stays reserved for the CTA.
            SegmentedBar({
              options: SUBSCRIPTION_SOURCE_SEGMENTS,
              selectedValue: this.addSource,
              barHeight: SEGMENT_BAR_HEIGHT,
              segmentFontSize: BUTTON_COMPACT,
              onSelect: (value: string) => {
                const nextSource: AddSourceKind = value === AddSourceKind.PASTE
                  ? AddSourceKind.PASTE : AddSourceKind.URL;
                if (this.addSource !== nextSource) {
                  this.animateGuarded(DROPDOWN_ANIM_MS, (): void => {
                    this.addSource = nextSource;
                  });
                }
                this.setErrorText('');
              }
            })

            TextInput({ placeholder: '订阅名称', text: this.inputName })
              .fontSize(BODY)
              .fontWeight(WEIGHT_REGULAR)
              .backgroundColor(ProxyUiColors.field(this.darkMode))
              .fontColor(ProxyUiColors.text(this.darkMode))
              .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
              .borderRadius(CONTROL_RADIUS)
              .height(FIELD_HEIGHT)
              .padding({ left: SPACE_MD, right: SPACE_MD })
              .placeholderFont(FIELD_PLACEHOLDER)
              .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
              .accessibilityText('订阅名称输入框')
              .onChange((value: string) => {
                if (this.inputName !== value) {
                  this.inputName = value;
                }
              })

            if (this.addSource === AddSourceKind.URL) {
              TextInput({ placeholder: 'Clash 订阅链接 (https://…)', text: this.inputUrl })
                .fontSize(BODY)
                .fontWeight(WEIGHT_REGULAR)
                .backgroundColor(ProxyUiColors.field(this.darkMode))
                .fontColor(ProxyUiColors.text(this.darkMode))
                .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
                .borderRadius(CONTROL_RADIUS)
                .height(FIELD_HEIGHT)
                .padding({ left: SPACE_MD, right: SPACE_MD })
                .placeholderFont(FIELD_PLACEHOLDER)
                .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
                .accessibilityText('订阅链接输入框')
                .onChange((value: string) => {
                  if (this.inputUrl !== value) {
                    this.inputUrl = value;
                  }
                })
                .clip(true)
                .transition(dropdownExpandTransition())
            } else {
              TextArea({ placeholder: '粘贴 Clash YAML / Base64 / 节点 URI', text: this.inputPaste })
                .fontSize(BODY)
                .fontWeight(WEIGHT_REGULAR)
                .height(96)
                .backgroundColor(ProxyUiColors.field(this.darkMode))
                .fontColor(ProxyUiColors.text(this.darkMode))
                .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
                .borderRadius(CONTROL_RADIUS)
                .padding({ left: 12, right: 12, top: 8 })
                .placeholderFont(FIELD_PLACEHOLDER)
                .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
                .accessibilityText('订阅配置粘贴框')
                .onChange((value: string) => {
                  if (this.inputPaste !== value) {
                    this.inputPaste = value;
                  }
                })
                .clip(true)
                .transition(dropdownExpandTransition())
            }

            if (this.errorText.length > 0) {
              ErrorBanner({ message: this.errorText })
            }

            if (this.submitting) {
              Row({ space: 10 }) {
                LoadingProgress()
                  .width(18)
                  .height(18)
                  .color(ProxyUiColors.primary(this.darkMode))
                Text('正在添加…')
                  .fontSize(BODY)
                  .fontWeight(WEIGHT_REGULAR)
                  .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              }
              .width('100%')
              .justifyContent(FlexAlign.Center)
              .clip(true)
              .transition(dropdownExpandTransition())
            }

            PrimaryButton({
              label: this.submitting ? '添加中…' : '添加订阅',
              isEnabled: !this.submitting,
              onButtonClick: () => this.validateAndSubmit()
            })
          }
          .width('100%')
          .padding(CARD_PADDING)
          .backgroundColor(ProxyUiColors.card(this.darkMode))
          .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
          .borderRadius(CARD_RADIUS)
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding({ left: SPACE_LG, right: SPACE_LG, top: 4, bottom: 24 })
      }
      .align(Alignment.Top)
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      // Continuous scrolling keeps the 120 Hz pump alive; the booster's idle
      // timeout relaxes it as soon as the scroll stops. Coalesced so a 120 Hz
      // scroll callback re-arms at most once per rearm window instead of
      // cancelling + recreating the idle timeout on every frame.
      .onDidScroll(() => {
        this.scrollBooster.coalescedBoostFor(120);
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ProxyUiColors.bg(this.darkMode))
  }
}
