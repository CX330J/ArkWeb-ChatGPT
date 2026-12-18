/**
 * NetworkAutomationCard.ets — Wi-Fi SSID & cellular network automation card
 * for Tab 2.
 *
 * Collapsed: one horizontal row — `网络切换` title, a live pill
 * (`Wi-Fi → 链式` / `蜂窝 → 链式` / `已关闭`), the guarded master toggle and a
 * `规则 ▾` chevron. No second header row, no wasted vertical margin.
 * Expanded: base transport rules (cellular / Wi-Fi / offline), each
 * with a compact single-row 4-option segmented bar (保持 / 直连 / 标准 / 链式);
 * Wi-Fi rules with one-tap "+ 添加当前 Wi-Fi" (exact match → 关闭代理), a
 * compact custom-rule form and a 1-line rule list; bottom manual-override
 * switch + run-once button.
 *
 * Deliberately subtitle-free: crisp titles and live status values only.
 */

import { curves } from '@kit.ArkUI';
import {
  PROXY_UI_DARK_KEY,
  UiNetworkAutomationState,
  UiNetworkEnv,
  UiNetworkAutoAction,
  UiSsidMatchMode,
  UiWifiSsidRule,
  ProxyUiColors,
  isProxyUiDark,
  resolveNetworkAction,
  readableForegroundOn
} from './ProxyUiModels';
import {
  DropdownLabel,
  DropdownChevron,
  SegmentedBar,
  SegmentOption,
  ToggleRow,
  PrimaryButton,
  TOGGLE_VISUAL_HEIGHT,
  touchBandHeight,
  touchBandOffsetY
} from './ProxyUiWidgets';
import {
  DROPDOWN_ANIM_MS,
  dropdownExpandTransition,
  SPACE_XS,
  SPACE_SM,
  SPACE_MD,
  CARD_RADIUS,
  CARD_BORDER,
  CARD_PADDING,
  CONTROL_RADIUS,
  FIELD_HEIGHT,
  FIELD_PLACEHOLDER,
  SEGMENT_BAR_HEIGHT,
  TITLE_SECTION,
  TITLE_ROW,
  BODY,
  BUTTON_PRIMARY,
  BUTTON_COMPACT,
  CAPTION,
  BADGE,
  FONT_ICON,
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

/** The four automation actions as compact single-row segments. */
const ACTION_SEGMENTS: Array<SegmentOption> = [
  new SegmentOption('keep', '保持'),
  new SegmentOption('disable_proxy', '直连'),
  new SegmentOption('enable_standard', '标准'),
  new SegmentOption('enable_chained', '链式')
];

/** The four SSID match modes as compact single-row segments. */
const MATCH_SEGMENTS: Array<SegmentOption> = [
  new SegmentOption('exact', '精确'),
  new SegmentOption('prefix', '前缀'),
  new SegmentOption('contains', '包含'),
  new SegmentOption('wildcard', '通配符')
];

/** Crisp, everyday action labels for chips and badges. */
function autoActionLabel(action: UiNetworkAutoAction): string {
  if (action === 'disable_proxy') {
    return '关闭代理';
  }
  if (action === 'enable_standard') {
    return '标准代理';
  }
  if (action === 'enable_chained') {
    return '链式代理';
  }
  return '保持';
}

/** Maps a segment value back to the typed action union. */
function toAutoAction(value: string): UiNetworkAutoAction {
  if (value === 'disable_proxy') {
    return 'disable_proxy';
  }
  if (value === 'enable_standard') {
    return 'enable_standard';
  }
  if (value === 'enable_chained') {
    return 'enable_chained';
  }
  return 'keep';
}

/** Maps a segment value back to the typed SSID match mode union. */
function toMatchMode(value: string): UiSsidMatchMode {
  if (value === 'prefix') {
    return 'prefix';
  }
  if (value === 'contains') {
    return 'contains';
  }
  if (value === 'wildcard') {
    return 'wildcard';
  }
  return 'exact';
}

@Component
export struct NetworkAutomationCard {
  // ---- data ---------------------------------------------------------------
  @Prop state: UiNetworkAutomationState = defaultAutomationState();
  @Prop currentEnv: UiNetworkEnv = defaultNetworkEnv();
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  // ---- callbacks (host wires these to the automation engine) --------------
  onMasterToggle: (enabled: boolean) => void = () => {};
  onBaseActionChange: (transport: string, action: UiNetworkAutoAction) => void = () => {};
  onSaveSsidRule: (rule: UiWifiSsidRule) => void = () => {};
  onDeleteSsidRule: (ruleId: string) => void = () => {};
  onToggleSsidRule: (ruleId: string, enabled: boolean) => void = () => {};
  onManualOverrideToggle: (enabled: boolean) => void = () => {};
  onRunOnceNow: () => void = () => {};

  // ---- local state --------------------------------------------------------
  @State expanded: boolean = false;
  @State private rulesExpanded: boolean = false;
  @State formVisible: boolean = false;
  @State editingRuleId: string = '';
  @State formPattern: string = '';
  @State formMatchMode: UiSsidMatchMode = 'exact';
  @State formAction: UiNetworkAutoAction = 'disable_proxy';
  @State formNote: string = '';
  @State formError: string = '';

  /** True after unmount — stale timers/animations must not mutate state. */
  private disposed: boolean = false;
  /** Monotonic lifecycle epoch guarding animation/disclosure continuations. */
  private lifecycleEpoch: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
    this.setExpanded(false);
    this.setFormVisible(false);
    this.setEditingRuleId('');
    this.setFormPattern('');
    this.setFormMatchMode('exact');
    this.setFormAction('disable_proxy');
    this.setFormNote('');
    this.setFormError('');
  }

  /** Equality-guarded rendered state writes (no redundant repaint churn). */
  private setExpanded(value: boolean): void {
    if (this.expanded !== value) {
      this.expanded = value;
    }
  }

  private setRulesExpanded(value: boolean): void {
    if (this.rulesExpanded !== value) { this.rulesExpanded = value; }
  }

  private setFormVisible(value: boolean): void {
    if (this.formVisible !== value) {
      this.formVisible = value;
    }
  }

  private setEditingRuleId(value: string): void {
    if (this.editingRuleId !== value) {
      this.editingRuleId = value;
    }
  }

  private setFormPattern(value: string): void {
    if (this.formPattern !== value) {
      this.formPattern = value;
    }
  }

  private setFormMatchMode(value: UiSsidMatchMode): void {
    if (this.formMatchMode !== value) {
      this.formMatchMode = value;
    }
  }

  private setFormAction(value: UiNetworkAutoAction): void {
    if (this.formAction !== value) {
      this.formAction = value;
    }
  }

  private setFormNote(value: string): void {
    if (this.formNote !== value) {
      this.formNote = value;
    }
  }

  private setFormError(value: string): void {
    if (this.formError !== value) {
      this.formError = value;
    }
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

  /**
   * Action chip ink. Every value clears AA (>= 4.5:1) on the resting chip
   * surface in BOTH modes — the shared `primary`/`warn`/`danger` tokens are
   * tuned for solid fills and were only 3.96 / 4.40 / 4.23:1 on `chipRest`.
   */
  private actionColorFor(action: UiNetworkAutoAction, dark: boolean): string {
    if (action === 'disable_proxy') {
      return ProxyUiColors.chipRestText(dark);
    }
    if (action === 'enable_standard') {
      return dark ? '#93C5FD' : '#0A59F7';
    }
    if (action === 'enable_chained') {
      return ProxyUiColors.warn(dark);
    }
    return ProxyUiColors.textTertiary(dark);
  }

  /** AA-safe success ink for the live pill (light `success` is 4.49:1). */
  private pillInkColor(): string {
    return ProxyUiColors.success(this.darkMode);
  }

  private isOnWifi(): boolean {
    return this.currentEnv.transport === 'wifi' && this.currentEnv.ssid.length > 0;
  }

  /** Short transport word for the one-row collapsed pill. */
  private compactTransportLabel(): string {
    if (this.currentEnv.transport === 'wifi') {
      return 'Wi-Fi';
    }
    if (this.currentEnv.transport === 'cellular') {
      return '蜂窝';
    }
    if (this.currentEnv.transport === 'ethernet') {
      return '以太网';
    }
    if (this.currentEnv.transport === 'offline') {
      return '离线';
    }
    return '网络';
  }

  /** Short action word for the one-row collapsed pill. */
  private compactActionLabel(action: UiNetworkAutoAction): string {
    if (action === 'disable_proxy') {
      return '直连';
    }
    if (action === 'enable_standard') {
      return '标准';
    }
    if (action === 'enable_chained') {
      return '链式';
    }
    return '保持';
  }

  /**
   * Collapsed summary, e.g. `Wi-Fi → 链式`, `蜂窝 → 链式` or `已关闭`.
   * Automation OFF wins over every env/action detail: nothing will switch.
   */
  private compactPillText(): string {
    if (!this.state.enabled) {
      return '已关闭';
    }
    const action: UiNetworkAutoAction = resolveNetworkAction(this.state, this.currentEnv);
    return this.compactTransportLabel() + ' → ' + this.compactActionLabel(action);
  }

  private beginAddRule(): void {
    if (this.disposed) {
      return;
    }
    this.setEditingRuleId('');
    this.setFormPattern(this.currentEnv.transport === 'wifi' ? this.currentEnv.ssid : '');
    this.setFormMatchMode('exact');
    this.setFormAction('disable_proxy');
    this.setFormNote('');
    this.setFormError('');
    this.animateGuarded(DROPDOWN_ANIM_MS, (): void => {
      this.setFormVisible(true);
      this.setExpanded(true);
    });
  }

  private beginEditRule(rule: UiWifiSsidRule): void {
    if (this.disposed || rule === undefined || rule === null) {
      return;
    }
    this.setEditingRuleId(rule.id);
    this.setFormPattern(rule.pattern);
    this.setFormMatchMode(rule.matchMode);
    this.setFormAction(rule.action);
    this.setFormNote(rule.note);
    this.setFormError('');
    this.animateGuarded(DROPDOWN_ANIM_MS, (): void => {
      this.setFormVisible(true);
      this.setExpanded(true);
    });
  }

  /**
   * One-tap "add current Wi-Fi": exact-match the live SSID and route it to
   * 关闭代理. Reuses an existing exact rule id so repeated taps are idempotent.
   */
  private addCurrentWifiRule(): void {
    if (this.disposed) {
      return;
    }
    const ssid: string = this.currentEnv.ssid.trim();
    if (ssid.length === 0) {
      this.beginAddRule();
      return;
    }
    let existing: UiWifiSsidRule | null = null;
    const rules: Array<UiWifiSsidRule> = Array.isArray(this.state.ssidRules)
      ? this.state.ssidRules : [];
    for (let i = 0; i < rules.length; i++) {
      const rule: UiWifiSsidRule = rules[i];
      if (rule !== null && rule !== undefined
        && rule.pattern === ssid && rule.matchMode === 'exact') {
        existing = rule;
        break;
      }
    }
    const saved: UiWifiSsidRule = {
      id: existing !== null ? existing.id : genRuleId(),
      pattern: ssid,
      matchMode: 'exact',
      action: 'disable_proxy',
      enabled: true,
      note: existing !== null ? existing.note : ''
    };
    this.onSaveSsidRule(saved);
  }

  private closeForm(): void {
    if (this.disposed) {
      return;
    }
    this.animateGuarded(DROPDOWN_ANIM_MS, (): void => {
      this.setFormVisible(false);
      this.setEditingRuleId('');
      this.setFormPattern('');
      this.setFormNote('');
      this.setFormError('');
    });
  }

  private saveForm(): void {
    if (this.disposed) {
      return;
    }
    const pattern: string = this.formPattern.trim();
    if (pattern.length === 0) {
      this.setFormError('规则不能为空');
      return;
    }
    // Editing an existing rule must preserve its enabled state — saving a
    // disabled rule used to silently re-enable it.
    let enabled: boolean = true;
    if (this.editingRuleId.length > 0) {
      const rules: Array<UiWifiSsidRule> = Array.isArray(this.state.ssidRules)
        ? this.state.ssidRules : [];
      for (let i = 0; i < rules.length; i++) {
        const existing: UiWifiSsidRule = rules[i];
        if (existing !== null && existing !== undefined && existing.id === this.editingRuleId) {
          enabled = existing.enabled;
          break;
        }
      }
    }
    const rule: UiWifiSsidRule = {
      id: this.editingRuleId.length > 0 ? this.editingRuleId : genRuleId(),
      pattern: pattern,
      matchMode: this.formMatchMode,
      action: this.formAction,
      enabled: enabled,
      note: this.formNote.trim()
    };
    this.onSaveSsidRule(rule);
    this.closeForm();
  }

  /** Confirms before deleting an SSID rule (pattern shown in the dialog). */
  private confirmDeleteRule(rule: UiWifiSsidRule): void {
    if (this.disposed || rule === undefined || rule === null) {
      return;
    }
    const epoch: number = this.lifecycleEpoch;
    const params: AlertDialogParamWithButtons = {
      title: '删除 Wi-Fi 规则',
      message: '确定删除规则「' + rule.pattern + '」？',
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
          // A dialog can outlive the card; stale continuations must not fire
          // a host delete after teardown or a lifecycle recycle.
          if (!this.disposed && epoch === this.lifecycleEpoch) {
            this.onDeleteSsidRule(rule.id);
          }
        }
      }
    };
    try {
      this.getUIContext().showAlertDialog(params);
    } catch (err) {
      // UIContext torn down while presenting — the action is dropped.
    }
  }

  @Builder
  ssidRuleRow(rule: UiWifiSsidRule) {
    Row({ space: 6 }) {
      Text(rule.pattern)
        .fontSize(TITLE_ROW)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(rule.enabled ? ProxyUiColors.text(this.darkMode)
          : ProxyUiColors.textTertiary(this.darkMode))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
        .accessibilityText('编辑规则 ' + rule.pattern)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
        .responseRegion({
          x: 0,
          y: touchBandOffsetY(20),
          width: '100%',
          height: touchBandHeight(20)
        })
        .onClick(() => this.beginEditRule(rule))

      Text(this.compactActionLabel(rule.action))
        .fontSize(BADGE)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.actionColorFor(rule.action, this.darkMode))
        .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
        .borderRadius(8)
        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
        .maxLines(1)
        .accessibilityText('规则动作 ' + autoActionLabel(rule.action))

      Toggle({ type: ToggleType.Switch, isOn: rule.enabled })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .responseRegion({
          x: 0,
          y: touchBandOffsetY(TOGGLE_VISUAL_HEIGHT),
          width: '100%',
          height: touchBandHeight(TOGGLE_VISUAL_HEIGHT)
        })
        .accessibilityText('启用规则 ' + rule.pattern + (rule.enabled ? '，当前开启' : '，当前关闭'))
        .onChange((on: boolean) => {
          // Programmatic echo guard — a state refresh must not re-fire the
          // host toggle (which used to double-apply the automation rule).
          if (on === rule.enabled || this.disposed) {
            return;
          }
          this.onToggleSsidRule(rule.id, on);
        })

      Text('✕')
        .fontSize(FONT_ICON)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.danger(this.darkMode))
        .width(BUTTON_COMPACT_HEIGHT)
        .height(BUTTON_COMPACT_HEIGHT)
        .textAlign(TextAlign.Center)
        .responseRegion({ x: -6, y: -4, width: 44, height: 40 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .accessibilityText('删除规则 ' + rule.pattern)
        .onClick(() => this.confirmDeleteRule(rule))
    }
    .width('100%')
    .height(FIELD_HEIGHT)
    .padding({ left: SPACE_MD, right: SPACE_XS })
    .borderRadius(CONTROL_RADIUS)
    .backgroundColor(ProxyUiColors.field(this.darkMode))
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  ruleForm() {
    Column({ space: 8 }) {
      Text(this.editingRuleId.length > 0 ? '编辑 Wi-Fi 规则' : '新建 Wi-Fi 规则')
        .fontSize(TITLE_SECTION)
        .fontWeight(WEIGHT_SEMI)
        .fontColor(ProxyUiColors.text(this.darkMode))

      TextInput({ placeholder: 'Wi-Fi 名称或通配符', text: this.formPattern })
        .fontSize(BODY)
        .fontWeight(WEIGHT_REGULAR)
        .backgroundColor(ProxyUiColors.bg(this.darkMode))
        .fontColor(ProxyUiColors.text(this.darkMode))
        .borderRadius(CONTROL_RADIUS)
        .height(FIELD_HEIGHT)
        .padding({ left: SPACE_MD, right: SPACE_MD })
        .placeholderFont(FIELD_PLACEHOLDER)
        .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
        .accessibilityText('Wi-Fi 名称或通配符')
        .onChange((value: string) => {
          this.setFormPattern(value);
        })

      Text('匹配方式')
        .fontSize(TITLE_ROW)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.textSecondary(this.darkMode))
      SegmentedBar({
        options: MATCH_SEGMENTS,
        selectedValue: this.formMatchMode,
        barHeight: SEGMENT_BAR_HEIGHT,
        segmentFontSize: BUTTON_COMPACT,
        onSelect: (value: string) => {
          this.setFormMatchMode(toMatchMode(value));
        }
      })

      Text('命中后执行')
        .fontSize(TITLE_ROW)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.textSecondary(this.darkMode))
      SegmentedBar({
        options: ACTION_SEGMENTS,
        selectedValue: this.formAction,
        barHeight: SEGMENT_BAR_HEIGHT,
        segmentFontSize: BUTTON_COMPACT,
        onSelect: (value: string) => {
          this.setFormAction(toAutoAction(value));
        }
      })

      TextInput({ placeholder: '备注（可选）', text: this.formNote })
        .fontSize(BODY)
        .fontWeight(WEIGHT_REGULAR)
        .backgroundColor(ProxyUiColors.bg(this.darkMode))
        .fontColor(ProxyUiColors.text(this.darkMode))
        .borderRadius(CONTROL_RADIUS)
        .height(FIELD_HEIGHT)
        .padding({ left: SPACE_MD, right: SPACE_MD })
        .placeholderFont(FIELD_PLACEHOLDER)
        .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
        .accessibilityText('规则备注')
        .onChange((value: string) => {
          this.setFormNote(value);
        })

      if (this.formError.length > 0) {
        Text(this.formError)
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.danger(this.darkMode))
      }

      Row({ space: 8 }) {
        Button('取消', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .layoutWeight(1)
          .accessibilityText('取消编辑 Wi-Fi 规则')
          .onClick(() => this.closeForm())
        Button(this.editingRuleId.length > 0 ? '保存修改' : '保存规则', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(readableForegroundOn(ProxyUiColors.chipSelected(this.darkMode)))
          .backgroundColor(ProxyUiColors.chipSelected(this.darkMode))
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .layoutWeight(2)
          .accessibilityText(this.editingRuleId.length > 0 ? '保存修改的 Wi-Fi 规则' : '保存新 Wi-Fi 规则')
          .onClick(() => this.saveForm())
      }
      .width('100%')
    }
    .width('100%')
    .padding(CARD_PADDING)
    .borderRadius(CONTROL_RADIUS)
    .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
    .clip(true)
    .transition(dropdownExpandTransition())
  }

  build() {
    Column() {
      // ---- Collapsed header: ONE sleek horizontal row ----------------------
      // title · live pill · master toggle · 规则 ▾ / 收起 ▴
      Row({ space: 8 }) {
        Text('网络切换')
          .fontSize(TITLE_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .maxLines(1)

        // Let long SSIDs yield space to the switch and rules action.
        Row() {
          Text(this.compactPillText())
            .fontSize(BADGE)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(this.state.enabled
              ? (this.state.suppressedByManualOverride ? ProxyUiColors.warn(this.darkMode)
                : (this.currentEnv.online ? this.pillInkColor()
                  : ProxyUiColors.textSecondary(this.darkMode)))
              : ProxyUiColors.textTertiary(this.darkMode))
            .backgroundColor(this.state.enabled
              ? (this.state.suppressedByManualOverride ? ProxyUiColors.warnSoft(this.darkMode)
                : (this.currentEnv.online ? ProxyUiColors.successSoft(this.darkMode)
                  : ProxyUiColors.chipRest(this.darkMode)))
              : ProxyUiColors.chipRest(this.darkMode))
            .borderRadius(8)
            .padding({ left: 7, right: 7, top: 2, bottom: 2 })
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .accessibilityText('网络切换状态 ' + this.compactPillText()
              + (this.state.suppressedByManualOverride ? '，已手动覆盖' : ''))
        }
        .layoutWeight(1)

        Toggle({ type: ToggleType.Switch, isOn: this.state.enabled })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .responseRegion({
            x: 0,
            y: touchBandOffsetY(TOGGLE_VISUAL_HEIGHT),
            width: '100%',
            height: touchBandHeight(TOGGLE_VISUAL_HEIGHT)
          })
          .accessibilityText('网络自动切换总开关' + (this.state.enabled ? '，当前开启' : '，当前关闭'))
          .onChange((on: boolean) => {
            // Ignore programmatic echoes from the host snapshot.
            if (on === this.state.enabled || this.disposed) {
              return;
            }
            this.onMasterToggle(on);
          })

        Row() {
          DropdownLabel({ isOpen: this.expanded, closedLabel: '规则',
            ink: ProxyUiColors.primary(this.darkMode) })
        }
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          // The chevron visual is compact; its tap band reaches 36vp.
          .responseRegion({
            x: 0,
            y: touchBandOffsetY(BUTTON_COMPACT_HEIGHT),
            width: '100%',
            height: touchBandHeight(BUTTON_COMPACT_HEIGHT)
          })
          .onClick(() => {
            if (this.disposed) {
              return;
            }
            const next: boolean = !this.expanded;
            this.animateGuarded(DROPDOWN_ANIM_MS, (): void => {
              this.setExpanded(next);
            });
          })
          .accessibilityText(this.expanded ? '收起网络自动切换设置' : '展开网络自动切换规则')
      }
      .width('100%')
      .constraintSize({ minHeight: BUTTON_COMPACT_HEIGHT })
      .alignItems(VerticalAlign.Center)

      // Manual override visibility: the rule below would normally apply the
      // Wi-Fi → Direct action, but a manual enable/disable/mode change is
      // intentionally honoured until the user runs automation once.
      if (this.state.enabled && this.state.respectManualOverrideUntilNetworkChanges
        && this.state.suppressedByManualOverride) {
        Text('已手动覆盖 · 点「立即执行一次」恢复规则')
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.warn(this.darkMode))
          .backgroundColor(ProxyUiColors.warnSoft(this.darkMode))
          .borderRadius(8)
          .padding({ left: 8, right: 8, top: 5, bottom: 5 })
          .width('100%')
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 6 })
          .accessibilityText('已手动覆盖，点立即执行一次恢复规则')
      }

      if (this.expanded) {
        Column({ space: 8 }) {
          // Last engine decision — one calm caption line, hidden when empty.
          // While suppressed, the dedicated override banner above already
          // explains the pause; repeating the decision line adds noise.
          if (this.state.lastDecisionText.length > 0 && !this.state.suppressedByManualOverride) {
            Text(this.state.lastDecisionText)
              .fontSize(CAPTION)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(ProxyUiColors.textTertiary(this.darkMode))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .accessibilityText('上次自动切换结果 ' + this.state.lastDecisionText)
          }

          Divider()
            .color(ProxyUiColors.divider(this.darkMode))
            .strokeWidth(CARD_BORDER)

          // ---- Base transport rules (inline for direct state reactivity) ----
          Row({ space: 8 }) {
            Text('蜂窝网络')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .width(70)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Column() {
              SegmentedBar({
                options: ACTION_SEGMENTS,
                selectedValue: this.state.cellularAction,
                barHeight: SEGMENT_BAR_HEIGHT,
                segmentFontSize: BUTTON_COMPACT,
                onSelect: (value: string) => {
                  if (!this.disposed) {
                    this.onBaseActionChange('cellular', toAutoAction(value));
                  }
                }
              })
            }
            .layoutWeight(1)
          }
          .width('100%')
          .padding({ top: 3, bottom: 3 })
          .alignItems(VerticalAlign.Center)

          Divider()
            .color(ProxyUiColors.divider(this.darkMode))
            .strokeWidth(CARD_BORDER)

          Row({ space: 8 }) {
            Text('Wi-Fi')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .width(70)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Column() {
              SegmentedBar({
                options: ACTION_SEGMENTS,
                selectedValue: this.state.defaultWifiAction,
                barHeight: SEGMENT_BAR_HEIGHT,
                segmentFontSize: BUTTON_COMPACT,
                onSelect: (value: string) => {
                  if (!this.disposed) {
                    this.onBaseActionChange('wifi', toAutoAction(value));
                  }
                }
              })
            }
            .layoutWeight(1)
          }
          .width('100%')
          .padding({ top: 3, bottom: 3 })
          .alignItems(VerticalAlign.Center)

          Divider()
            .color(ProxyUiColors.divider(this.darkMode))
            .strokeWidth(CARD_BORDER)

          Row({ space: 8 }) {
            Text('以太网')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .width(70)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Column() {
              SegmentedBar({
                options: ACTION_SEGMENTS,
                selectedValue: this.state.ethernetAction,
                barHeight: SEGMENT_BAR_HEIGHT,
                segmentFontSize: BUTTON_COMPACT,
                onSelect: (value: string) => {
                  if (!this.disposed) {
                    this.onBaseActionChange('ethernet', toAutoAction(value));
                  }
                }
              })
            }
            .layoutWeight(1)
          }
          .width('100%')
          .padding({ top: 3, bottom: 3 })
          .alignItems(VerticalAlign.Center)

          Divider()
            .color(ProxyUiColors.divider(this.darkMode))
            .strokeWidth(CARD_BORDER)

          Row({ space: 8 }) {
            Text('离线')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .width(70)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Column() {
              SegmentedBar({
                options: ACTION_SEGMENTS,
                selectedValue: this.state.offlineAction,
                barHeight: SEGMENT_BAR_HEIGHT,
                segmentFontSize: BUTTON_COMPACT,
                onSelect: (value: string) => {
                  if (!this.disposed) {
                    this.onBaseActionChange('offline', toAutoAction(value));
                  }
                }
              })
            }
            .layoutWeight(1)
          }
          .width('100%')
          .padding({ top: 3, bottom: 3 })
          .alignItems(VerticalAlign.Center)

          Divider()
            .color(ProxyUiColors.divider(this.darkMode))
            .strokeWidth(CARD_BORDER)

          // ---- Wi-Fi rules -------------------------------------------------
          Row({ space: SPACE_SM }) {
            Text('Wi-Fi 规则')
              .fontSize(TITLE_SECTION)
              .fontWeight(WEIGHT_SEMI)
              .fontColor(ProxyUiColors.text(this.darkMode))
              .layoutWeight(1)
            Text(this.state.ssidRules.length.toString() + ' 条')
              .fontSize(CAPTION)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
            DropdownChevron({ isOpen: this.rulesExpanded, ink: ProxyUiColors.primary(this.darkMode) })
          }
          .width('100%')
          .constraintSize({ minHeight: BUTTON_COMPACT_HEIGHT })
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
          .accessibilityText('Wi-Fi 规则，' + this.state.ssidRules.length + ' 条，' + (this.rulesExpanded ? '收起' : '展开'))
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
          .onClick(() => {
            this.animateGuarded(DROPDOWN_ANIM_MS, (): void => {
              this.setRulesExpanded(!this.rulesExpanded);
            });
          })

          if (this.rulesExpanded) {
            Column({ space: SPACE_SM }) {
              Row({ space: SPACE_SM }) {
                if (this.isOnWifi()) {
                  Button('当前 Wi-Fi 直连', { type: ButtonType.Normal })
                    .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                    .fontSize(BUTTON_PRIMARY)
                    .fontWeight(WEIGHT_MEDIUM)
                    .fontColor(ProxyUiColors.primary(this.darkMode))
                    .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
                    .layoutWeight(1)
                    .height(BUTTON_PRIMARY_HEIGHT)
                    .borderRadius(BUTTON_PRIMARY_RADIUS)
                    .padding(PRIMARY_INSETS)
                    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                    .accessibilityText('添加当前 Wi-Fi 为直连规则')
                    .onClick(() => this.addCurrentWifiRule())
                }
                Button({ type: ButtonType.Normal }) {
                  Row({ space: SPACE_XS }) {
                    Text(this.formVisible ? '收起编辑' : (this.isOnWifi() ? '自定义规则' : '新建 Wi-Fi 规则'))
                      .fontSize(BUTTON_PRIMARY)
                      .fontWeight(WEIGHT_MEDIUM)
                      .fontColor(ProxyUiColors.primary(this.darkMode))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    DropdownChevron({ isOpen: this.formVisible, ink: ProxyUiColors.primary(this.darkMode) })
                  }
                  .justifyContent(FlexAlign.Center)
                  .alignItems(VerticalAlign.Center)
                }
                .layoutWeight(1)
                .height(BUTTON_PRIMARY_HEIGHT)
                .borderRadius(BUTTON_PRIMARY_RADIUS)
                .padding(PRIMARY_INSETS)
                .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                .accessibilityText(this.formVisible ? '收起规则编辑' : (this.isOnWifi() ? '自定义 Wi-Fi 规则' : '新建 Wi-Fi 规则'))
                .onClick(() => {
                  if (this.formVisible) { this.closeForm(); } else { this.beginAddRule(); }
                })
              }
              .width('100%')
              if (this.formVisible) {
                this.ruleForm()
              }
              ForEach(this.state.ssidRules, (rule: UiWifiSsidRule) => {
                this.ssidRuleRow(rule)
              }, (rule: UiWifiSsidRule) => rule.id + '_' + rule.pattern + '_'
                + rule.matchMode + '_' + rule.action + '_' + (rule.enabled ? '1' : '0'))
            }
            .width('100%')
            .clip(true)
            .transition(dropdownExpandTransition())
          }

          Divider()
            .color(ProxyUiColors.divider(this.darkMode))
            .strokeWidth(CARD_BORDER)

          // ---- Bottom controls ---------------------------------------------
          ToggleRow({
            label: '手动操作优先',
            hint: '',
            isOn: this.state.respectManualOverrideUntilNetworkChanges,
            onToggle: (on: boolean) => {
              if (!this.disposed) {
                this.onManualOverrideToggle(on);
              }
            }
          })

          PrimaryButton({
            label: '立即执行一次',
            onButtonClick: () => {
              if (!this.disposed) {
                this.onRunOnceNow();
              }
            }
          })
        }
        .width('100%')
        .padding({ top: 8 })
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

/** Default state factory keeps the @Prop initializer type-clean. */
export function defaultAutomationState(): UiNetworkAutomationState {
  const state: UiNetworkAutomationState = {
    enabled: false,
    respectManualOverrideUntilNetworkChanges: true,
    cellularAction: 'enable_standard',
    defaultWifiAction: 'keep',
    ethernetAction: 'keep',
    offlineAction: 'disable_proxy',
    ssidRules: [],
    lastDecisionText: '',
    suppressedByManualOverride: false
  };
  return state;
}

/** Default env factory. */
export function defaultNetworkEnv(): UiNetworkEnv {
  const env: UiNetworkEnv = {
    transport: 'unknown',
    ssid: '',
    networkKey: '',
    online: false
  };
  return env;
}

/** Rule id generator (time + counter, no UUID dependency). */
let ruleSeq: number = 0;
export function genRuleId(): string {
  ruleSeq++;
  return 'ssid-rule-' + Date.now().toString() + '-' + ruleSeq.toString();
}
