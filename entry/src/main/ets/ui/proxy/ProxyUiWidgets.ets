/**
 * ProxyUiWidgets.ets — small shared building blocks for the proxy/advanced
 * tabs (Gemini-style clean, pragmatic cards; zero glow gimmicks).
 *
 * Every widget subscribes to the app-level dark flag through
 * `@StorageProp(PROXY_UI_DARK_KEY)` (seeded from `isProxyUiDark()`), so a
 * system theme flip re-renders every tab, sheet and chip immediately instead
 * of waiting for the next host snapshot.
 */

import { curves } from '@kit.ArkUI';
import { animateAt120Hz } from '../../core/performance/FrameRateHelper';
import {
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  isNeutralStatusColor,
  isProxyUiDark,
  readableForegroundOn
} from './ProxyUiModels';
import {
  dropdownAnimation,
  SPACE_MD,
  CARD_BORDER,
  CARD_PADDING,
  CONTROL_RADIUS,
  FIELD_HEIGHT,
  FIELD_PLACEHOLDER,
  SEGMENT_BAR_HEIGHT,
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

/** Decorative only. The parent keeps the label, full hit area and accessibility action. */
@Component
export struct DropdownChevron {
  @Prop isOpen: boolean = false;
  @Prop ink: string = '';

  build() {
    SymbolGlyph($r('sys.symbol.chevron_down'))
      .fontSize(BUTTON_COMPACT)
      .fontColor([this.ink])
      .rotate({ angle: this.isOpen ? 180 : 0 })
      .animation(dropdownAnimation())
      .hitTestBehavior(HitTestMode.None)
      .accessibilityLevel('no')
  }
}

@Component
export struct DropdownLabel {
  @Prop isOpen: boolean = false;
  @Prop closedLabel: string = '';
  @Prop openLabel: string = '收起';
  @Prop ink: string = '';

  build() {
    Row({ space: 4 }) {
      Text(this.isOpen ? this.openLabel : this.closedLabel)
        .fontSize(BUTTON_COMPACT)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.ink)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      DropdownChevron({ isOpen: this.isOpen, ink: this.ink })
    }
    .height(BUTTON_COMPACT_HEIGHT)
    .borderRadius(BUTTON_COMPACT_RADIUS)
    .padding(COMPACT_INSETS)
    .alignItems(VerticalAlign.Center)
  }
}

/** Minimum touch target per HarmonyOS UX guidance. */
export const MIN_TOUCH_VP: number = 44;

/**
 * Minimum effective touch band for compact widgets (vp). A compact chip or a
 * 28vp segment keeps its compact VISUAL height, while `responseRegion`
 * expands its hit area to this band (>= 36vp) so a 120 Hz tap never misses.
 */
export const MIN_TOUCH_BAND_VP: number = 36;

/** Visual height of the Toggle switch thumb track (vp). */
export const TOGGLE_VISUAL_HEIGHT: number = 20;

/** Fallback window after which an unconfirmed segment tap reverts (ms). */
const SEGMENT_OPTIMISTIC_FALLBACK_MS: number = 500;

/** 120 Hz interpolation window for the segment selection settle (ms). */
const SEGMENT_ANIM_MS: number = 140;

/** Track inset around the thumb/labels (vp); also the visual segment gap. */
const SEGMENT_TRACK_PADDING_VP: number = 3;

/** Never render a segmented track shorter than this (touch ergonomics). */
const MIN_SEGMENT_BAR_HEIGHT_VP: number = 34;

/**
 * Exact geometry of the single sliding active thumb inside a segmented track.
 *
 * `valid` is false while the track has not reported a measurable inner width
 * (`trackInnerWidthVp <= 0`) or the option count is empty; callers then fall
 * back to percentage strings for the frame-0 render.
 */
export class SegmentThumbGeometry {
  readonly widthVp: number;
  readonly offsetVp: number;
  readonly valid: boolean;

  constructor(widthVp: number, offsetVp: number, valid: boolean) {
    this.widthVp = widthVp;
    this.offsetVp = offsetVp;
    this.valid = valid;
  }
}

/**
 * Pure thumb geometry: the active segment is exactly `1 / count` of the
 * track and starts at `activeIndex / count`. Out-of-range indices clamp, so
 * the thumb can never slide past either edge.
 *
 * Edge invariants pinned by unit tests:
 *   widthVp * count === trackInnerWidthVp
 *   offsetVp(last) + widthVp === trackInnerWidthVp
 */
export function computeSegmentThumbGeometry(activeIndex: number, count: number,
  trackInnerWidthVp: number): SegmentThumbGeometry {
  if (count <= 0 || !isFinite(trackInnerWidthVp) || trackInnerWidthVp <= 0) {
    const invalid: SegmentThumbGeometry = new SegmentThumbGeometry(0, 0, false);
    return invalid;
  }
  let index: number = isFinite(activeIndex) ? Math.round(activeIndex) : 0;
  if (index < 0) {
    index = 0;
  }
  if (index > count - 1) {
    index = count - 1;
  }
  const widthVp: number = trackInnerWidthVp / count;
  const geometry: SegmentThumbGeometry =
    new SegmentThumbGeometry(widthVp, index * widthVp, true);
  return geometry;
}

/**
 * Effective touch-band height for a visual height — never below 36vp, so a
 * compact chip/segment keeps its dense look without a sub-36vp hit area.
 */
export function touchBandHeight(visualHeight: number): number {
  return visualHeight < MIN_TOUCH_BAND_VP ? MIN_TOUCH_BAND_VP : visualHeight;
}

/**
 * Negative Y offset that CENTERS the >= 36vp touch band on a compact visual
 * (30vp -> -3, 28vp -> -4, 32vp -> -2). Returns 0 when the visual already
 * clears the minimum band, so tall controls keep their natural region.
 */
export function touchBandOffsetY(visualHeight: number): number {
  if (visualHeight >= MIN_TOUCH_BAND_VP) {
    return 0;
  }
  return (visualHeight - MIN_TOUCH_BAND_VP) / 2;
}

/**
 * Calm slate surface behind the `已停止` status pill: a soft light tint in
 * light mode and an elevated dark surface in dark mode — never a dark grey
 * fill that would make the neutral ink unreadable.
 */
const STOPPED_SOFT_LIGHT: string = '#F1F5F9';
const STOPPED_SOFT_DARK: string = '#222731';

/** Debounce before a typed numeric field is committed to the host (ms). */
const NUMBER_FIELD_COMMIT_DEBOUNCE_MS: number = 600;

// ---------------------------------------------------------------------------
// Chip
// ---------------------------------------------------------------------------

@Component
export struct FilterChip {
  @Prop label: string = '';
  @Prop selected: boolean = false;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onChipClick: () => void = () => {};

  build() {
    Text(this.label)
      .fontSize(BUTTON_COMPACT)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(this.selected ? ProxyUiColors.chipSelectedText(this.darkMode)
        : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(this.selected ? ProxyUiColors.chipSelected(this.darkMode)
        : ProxyUiColors.chipRest(this.darkMode))
      .margin({ right: 6, bottom: 6 })
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .textAlign(TextAlign.Center)
      .height(BUTTON_COMPACT_HEIGHT)
      .borderRadius(BUTTON_COMPACT_RADIUS)
      .padding(COMPACT_INSETS)
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
      .responseRegion({
        x: 0,
        y: touchBandOffsetY(BUTTON_COMPACT_HEIGHT),
        width: '100%',
        height: touchBandHeight(BUTTON_COMPACT_HEIGHT)
      })
      .accessibilityText(this.label + (this.selected ? '，已选中' : '，未选中'))
      .onClick(() => this.onChipClick())
  }
}

// ---------------------------------------------------------------------------
// Single-row segmented bar (recessed track, equal-width segments)
// ---------------------------------------------------------------------------

/** One immutable segment definition (value + display label). */
export class SegmentOption {
  readonly value: string;
  readonly label: string;

  constructor(value: string, label: string) {
    this.value = value;
    this.label = label;
  }
}

/**
 * Crisp single-row segmented control. Renders N equal-width segments inside a
 * recessed track so labels never wrap or orphan onto a second row.
 *
 * HarmonyOS 7 neutral segmented style: the active segment is an ELEVATED CARD
 * surface (white with a soft shadow in light mode, `#2B3240` with a `#3E4758`
 * hairline outline inside the recessed `#11141A` dark track) with primary ink
 * — solid brand blue is reserved for
 * primary CTAs, so a segmented bar never competes with `保存配置` /
 * `筛选` for attention.
 *
 * `barHeight` is the total track height (floored at 34vp); each label cell
 * and the sliding thumb are `barHeight - 6` (3vp track inset).
 */
@Component
export struct SegmentedBar {
  @Prop options: Array<SegmentOption> = [];
  @Prop @Watch('onSelectedPropChanged') selectedValue: string = '';
  @Prop barHeight: number = SEGMENT_BAR_HEIGHT;
  /** Segment label tier; callers pass a canonical token (default 12fp). */
  @Prop segmentFontSize: number = BUTTON_COMPACT;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onSelect: (value: string) => void = (value: string): void => {
  };

  /**
   * Local optimistic selection. A tap flips this synchronously on touch-up so
   * the highlight pill jumps in the same frame, without waiting for the host
   * to round-trip a new @Prop value (which used to visibly lag the finger).
   */
  @State private optimisticValue: string = '';

  /**
   * Measured inner width (vp) of the track, reported by `onAreaChange`.
   * Drives the EXACT vp thumb width/offset; 0 until the first measure, when
   * the thumb falls back to percentage strings for the frame-0 render.
   */
  @State private segmentTrackInnerWidthVp: number = 0;

  /**
   * Fallback timer: if the host rejects (or never echoes) the tap, the
   * optimistic highlight must not stay stuck on the wrong segment.
   */
  private fallbackTimer: number = -1;
  private lifecycleEpoch: number = 0;
  private disposed: boolean = false;

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
    this.clearFallbackTimer();
  }

  private clearFallbackTimer(): void {
    if (this.fallbackTimer !== -1) {
      clearTimeout(this.fallbackTimer);
      this.fallbackTimer = -1;
    }
  }

  /** Host prop arrived → adopt it as the new truth. */
  private onSelectedPropChanged(): void {
    this.clearFallbackTimer();
    this.optimisticValue = this.selectedValue;
  }

  /** Rendered selection: optimistic while pending, host value otherwise. */
  private effectiveSelected(): string {
    return this.optimisticValue.length > 0 ? this.optimisticValue : this.selectedValue;
  }

  private selectOption(value: string): void {
    if (this.disposed || this.effectiveSelected() === value) {
      return;
    }
    // The highlight pill flips on the tap frame (animateTo runs `update`
    // synchronously) and settles on the locked 120 Hz pipeline.
    this.clearFallbackTimer();
    const epoch: number = this.lifecycleEpoch;
    animateAt120Hz(this.getUIContext(), SEGMENT_ANIM_MS,
      curves.responsiveSpringMotion(0.3, 0.9), (): void => {
        if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
        this.optimisticValue = value;
      });
    this.onSelect(value);
    if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
    // The host is expected to echo selectedValue; if it does not, revert to
    // the last accepted value after a short grace period.
    this.fallbackTimer = setTimeout(() => {
      if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
      this.fallbackTimer = -1;
      animateAt120Hz(this.getUIContext(), SEGMENT_ANIM_MS,
        curves.responsiveSpringMotion(0.3, 0.9), (): void => {
          if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
          this.optimisticValue = '';
        });
    }, SEGMENT_OPTIMISTIC_FALLBACK_MS);
  }

  /** Segment visual height: the track height minus the 3vp top/bottom inset. */
  private segmentHeight(): number {
    return this.effectiveBarHeight() - 2 * SEGMENT_TRACK_PADDING_VP;
  }

  /** Effective track height: never below the crisp 34vp ergonomic floor. */
  private effectiveBarHeight(): number {
    return this.barHeight < MIN_SEGMENT_BAR_HEIGHT_VP
      ? MIN_SEGMENT_BAR_HEIGHT_VP : this.barHeight;
  }

  private trackColor(): string {
    return ProxyUiColors.segmentedTrack(this.darkMode);
  }

  private activeBackground(): string {
    return ProxyUiColors.segmentedActiveSurface(this.darkMode);
  }

  private activeTextColor(): string {
    return ProxyUiColors.text(this.darkMode);
  }

  /** Soft elevated-thumb shadow for the active pill in light mode only. */
  private segmentShadow(): ShadowOptions {
    if (this.darkMode) {
      return { radius: 0, color: '#00000000' };
    }
    return { radius: 4, color: '#14000000', offsetX: 0, offsetY: 1 };
  }

  /** Index of the rendered selection; -1 when no option matches. */
  private activeIndex(): number {
    const selected: string = this.effectiveSelected();
    for (let i = 0; i < this.options.length; i++) {
      if (this.options[i].value === selected) {
        return i;
      }
    }
    return -1;
  }

  /** Exact measured geometry, or the invalid fallback before first measure. */
  private thumbGeometry(): SegmentThumbGeometry {
    const index: number = this.activeIndex();
    return computeSegmentThumbGeometry(index < 0 ? 0 : index, this.options.length,
      this.segmentTrackInnerWidthVp);
  }

  /** Thumb width: exact vp once measured, otherwise `100 / count` percent. */
  private thumbWidth(): Length {
    const geometry: SegmentThumbGeometry = this.thumbGeometry();
    if (geometry.valid) {
      return geometry.widthVp;
    }
    if (this.options.length <= 0) {
      return '0%';
    }
    return (100 / this.options.length).toFixed(4) + '%';
  }

  /**
   * Frame-0 anchor (parent-relative percent) until the track is measured.
   * After the first measure the thumb sits at 0 and the exact vp offset rides
   * on `translate`; both describe the same position, so the handoff is
   * visually seamless.
   */
  private thumbPosition(): Position {
    if (this.thumbGeometry().valid) {
      const measured: Position = { x: 0, y: 0 };
      return measured;
    }
    const index: number = this.activeIndex();
    const count: number = this.options.length;
    let percent: string = '0%';
    if (count > 0 && index > 0) {
      percent = (index * 100 / count).toFixed(2) + '%';
    }
    const fallback: Position = { x: percent, y: 0 };
    return fallback;
  }

  /** Exact vp glide distance; 0 (invisible) while the percent fallback runs. */
  private thumbTranslateX(): number {
    const geometry: SegmentThumbGeometry = this.thumbGeometry();
    return geometry.valid ? geometry.offsetVp : 0;
  }

  build() {
    Stack({ alignContent: Alignment.Start }) {
      // Padding-free content box: the 3vp inset lives on the outer track, so
      // `position`/`onAreaChange` here are exact and the thumb never drifts.
      Stack({ alignContent: Alignment.Start }) {
        // Layer 1: the ONE elevated sliding thumb. Only its translate
        // animates, so two pressed/shadowed blocks can never coexist.
        Row()
          .width(this.thumbWidth())
          .height(this.segmentHeight())
          .borderRadius(BUTTON_COMPACT_RADIUS)
          .backgroundColor(this.activeBackground())
          .border({
            width: this.darkMode ? CARD_BORDER : 0,
            radius: BUTTON_COMPACT_RADIUS,
            color: ProxyUiColors.segmentedActiveBorder(this.darkMode)
          })
          .shadow(this.segmentShadow())
          .position(this.thumbPosition())
          .translate({ x: this.thumbTranslateX(), y: 0 })
          .hitTestBehavior(HitTestMode.None)

        // Layer 2: clean transparent label cells — no per-cell background,
        // shadow, clickEffect or responseRegion bleed.
        Row() {
          ForEach(this.options, (option: SegmentOption) => {
            Text(option.label)
              .fontSize(this.segmentFontSize)
              .fontWeight(this.effectiveSelected() === option.value ? WEIGHT_SEMI : WEIGHT_MEDIUM)
              .fontColor(this.effectiveSelected() === option.value ? this.activeTextColor()
                : ProxyUiColors.textSecondary(this.darkMode))
              .height(this.segmentHeight())
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .textAlign(TextAlign.Center)
              .accessibilityText(option.label
                + (this.effectiveSelected() === option.value ? '，已选中' : '，未选中'))
              .onClick(() => this.selectOption(option.value))
          }, (option: SegmentOption) => option.value
            + (this.effectiveSelected() === option.value ? '_on' : '_off'))
        }
        .width('100%')
        .height('100%')
      }
      .width('100%')
      .height('100%')
      .onAreaChange((_oldValue: Area, newValue: Area) => {
        const rawWidth: Length = newValue.width;
        if (typeof rawWidth !== 'number' || !isFinite(rawWidth)) {
          return;
        }
        if (rawWidth > 0 && Math.abs(rawWidth - this.segmentTrackInnerWidthVp) > 0.5) {
          this.segmentTrackInnerWidthVp = rawWidth;
        }
      })
    }
    .width('100%')
    .height(this.effectiveBarHeight())
    .padding(SEGMENT_TRACK_PADDING_VP)
    .borderRadius(CONTROL_RADIUS)
    .backgroundColor(this.trackColor())
  }
}

// ---------------------------------------------------------------------------
// Status pill (dot + text)
// ---------------------------------------------------------------------------

/**
 * Semantic tone of a status dot color: `success` / `warn` / `danger` /
 * `primary` (the fallback for any unknown accent).
 *
 * Non-solid pills need the tone to pick the matching SOFT surface + AA ink;
 * painting the raw `dotColor` at 10% alpha as the surface (the old behavior)
 * produced the unreadable dark-red-on-dark-grey `异常` pill in light mode.
 */
export function statusPillTone(dotColor: string): string {
  const c: string = dotColor.trim().toUpperCase();
  if (c === '#B91C1C' || c === '#DC2626' || c === '#EF4444' || c === '#F87171'
    || c === '#991B1B' || c === '#7F1D1D') {
    return 'danger';
  }
  if (c === '#92400E' || c === '#B45309' || c === '#D97706' || c === '#F59E0B'
    || c === '#FBBF24' || c === '#A16207') {
    return 'warn';
  }
  if (c === '#166534' || c === '#15803D' || c === '#16A34A' || c === '#22C55E'
    || c === '#4ADE80' || c === '#14532D') {
    return 'success';
  }
  return 'primary';
}

@Component
export struct StatusPill {
  @Prop text: string = '';
  @Prop dotColor: string = '#9CA3AF';
  @Prop solid: boolean = false;
  /** Force the calm neutral treatment (idle / stopped / untested). */
  @Prop neutral: boolean = false;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  private isNeutral(): boolean {
    return this.neutral || isNeutralStatusColor(this.dotColor);
  }

  private neutralSurfaceColor(): string {
    // Delay pills sit on a slightly cooler neutral than idle state pills.
    if (this.text === '未测速') {
      return ProxyUiColors.neutralSurfaceAlt(this.darkMode);
    }
    // Stopped / transitional states keep their semantic hue in the SURFACE
    // (calm slate / amber) while the ink stays neutral: `已停止` used to be a
    // nearly invisible neutral-on-neutral pill.
    if (this.text === '启动中' || this.text === '停止中') {
      return ProxyUiColors.warnSoft(this.darkMode);
    }
    if (this.text === '已停止') {
      return this.darkMode ? STOPPED_SOFT_DARK : STOPPED_SOFT_LIGHT;
    }
    return ProxyUiColors.neutralSurface(this.darkMode);
  }

  /**
   * Solid pills paint the dot color as their fill; the dot and label must
   * flip to a readable ink (near-black on bright dark-mode green / amber,
   * white on darker fills) so contrast stays >= 4.5:1 in both themes.
   */
  private solidForeground(): string {
    return readableForegroundOn(this.dotColor);
  }

  /**
   * Semantic ink for a NON-solid pill (dot + label).
   *
   * The old `dotColor` ink over `dotColor + '1A'` (10% alpha) collapsed to
   * dark-red-on-dark-grey in light mode: the 10% alpha tint over the card
   * surface is nearly the surface color, so a deepened light-mode red
   * (`#B91C1C`) landed on a mid-grey and became unreadable. Non-solid pills
   * now use the AA-safe semantic inks from the shared palette, which are
   * pinned >= 4.5:1 against the soft fills returned by `softBackground()`.
   */
  private softForeground(): string {
    const tone: string = statusPillTone(this.dotColor);
    if (tone === 'danger') {
      return ProxyUiColors.danger(this.darkMode);
    }
    if (tone === 'warn') {
      return ProxyUiColors.warn(this.darkMode);
    }
    if (tone === 'success') {
      return ProxyUiColors.success(this.darkMode);
    }
    return ProxyUiColors.primary(this.darkMode);
  }

  /** Neutral dot: amber while transitional, slate otherwise. */
  private neutralDotColor(): string {
    if (this.text === '启动中' || this.text === '停止中') {
      return ProxyUiColors.warn(this.darkMode);
    }
    return ProxyUiColors.neutralDot(this.darkMode);
  }

  /** Neutral ink: amber while transitional, otherwise the AA-safe slate. */
  private neutralTextColor(): string {
    if (this.text === '启动中' || this.text === '停止中') {
      return ProxyUiColors.warn(this.darkMode);
    }
    return ProxyUiColors.neutralText(this.darkMode);
  }

  /** Light tinted soft fill (light) / elevated soft fill (dark) — never grey. */
  private softBackground(): string {
    const tone: string = statusPillTone(this.dotColor);
    if (tone === 'danger') {
      return ProxyUiColors.dangerSoft(this.darkMode);
    }
    if (tone === 'warn') {
      return ProxyUiColors.warnSoft(this.darkMode);
    }
    if (tone === 'success') {
      return ProxyUiColors.successSoft(this.darkMode);
    }
    return ProxyUiColors.primarySoft(this.darkMode);
  }

  build() {
    Row({ space: 6 }) {
      Circle()
        .width(8)
        .height(8)
        .fill(this.isNeutral() ? this.neutralDotColor()
          : (this.solid ? this.solidForeground() : this.softForeground()))
      Text(this.text)
        .fontSize(BADGE)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.isNeutral() ? this.neutralTextColor()
          : (this.solid ? this.solidForeground() : this.softForeground()))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .padding({ left: 9, right: 9, top: 3, bottom: 3 })
    .borderRadius(8)
    .backgroundColor(this.isNeutral() ? this.neutralSurfaceColor()
      : (this.solid ? this.dotColor : this.softBackground()))
    .alignItems(VerticalAlign.Center)
    .accessibilityText(this.text)
  }
}

// ---------------------------------------------------------------------------
// Toggle row: label + hint on the left, switch on the right
// ---------------------------------------------------------------------------

/**
 * Toggle row: label/hint column + right-aligned switch.
 *
 * Interaction hardening (dead-click fixes):
 *   - The switch renders from a LOCAL mirror (`localOn`) that flips on the tap
 *     frame, so the visual never waits for the host echo.
 *   - The old `if (on === this.isOn) return;` guard compared the native event
 *     against the LAGGING @Prop, which silently swallowed a rapid second tap
 *     (tap ON, then tap OFF before the host echoed: `false === false` →
 *     dropped). The mirror comparison only suppresses true programmatic
 *     echoes.
 *   - The whole label block is tappable as well, so a long label is a large
 *     target instead of only the compact 20vp switch.
 */
@Component
export struct ToggleRow {
  @Prop label: string = '';
  @Prop hint: string = '';
  @Prop @Watch('onIsOnPropChanged') isOn: boolean = false;
  @Prop @Watch('onPendingChanged') pending: boolean = false;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onToggle: (on: boolean) => void = () => {};

  /** Frame-0 mirror of the switch; host prop changes adopt into it. */
  @State private localOn: boolean = false;

  aboutToAppear(): void {
    this.localOn = this.isOn;
  }

  /** Host echo / rejection arrived → adopt it as the new truth. */
  private onPendingChanged(): void {
    // A failed durable write leaves isOn unchanged, so its watcher alone
    // cannot roll back the immediate visual feedback.
    if (!this.pending) { this.localOn = this.isOn; }
  }

  private onIsOnPropChanged(): void {
    this.localOn = this.isOn;
  }

  /**
   * Single apply path for both the label tap and the native switch. A
   * programmatic `isOn` echo lands here with `on === localOn` and is ignored;
   * a real user flip always differs from the mirror.
   */
  private applyToggle(on: boolean): void {
    if (this.pending || on === this.localOn) {
      return;
    }
    this.localOn = on;
    this.onToggle(on);
  }

  build() {
    Row() {
      Column() {
        Text(this.label)
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.text(this.darkMode))
        if (this.hint.length > 0) {
          Text(this.hint)
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(ProxyUiColors.textTertiary(this.darkMode))
            .margin({ top: 2 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      // The label is the bigger target; it flips the same mirror as the
      // switch, so no tap can fall into a dead zone.
      .onClick(() => this.applyToggle(!this.localOn))
      .accessibilityText(this.label + (this.localOn ? '，当前开启' : '，当前关闭'))

      Toggle({ type: ToggleType.Switch, isOn: this.localOn })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        // The switch track is compact; the tap band reaches 36vp.
        .responseRegion({
          x: 0,
          y: touchBandOffsetY(TOGGLE_VISUAL_HEIGHT),
          width: '100%',
          height: touchBandHeight(TOGGLE_VISUAL_HEIGHT)
        })
        .accessibilityText(this.label + (this.localOn ? '，当前开启' : '，当前关闭'))
        .onChange((on: boolean) => {
          // Programmatic prop echoes must never re-fire the host callback.
          this.applyToggle(on);
        })
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
    .constraintSize({ minHeight: 40 })
    .enabled(!this.pending)
    // Label block and switch share one optical center line.
    .alignItems(VerticalAlign.Center)
  }
}

// ---------------------------------------------------------------------------
// Numeric field row (TextInput.Number with a caption)
// ---------------------------------------------------------------------------

/**
 * Numeric input that owns a local draft string.
 *
 * The host's clamped value is echoed back through `fieldValue`, but the field
 * only adopts it while unfocused — so typing `''`, `'1'`, `'12'` never gets
 * rewritten mid-keystroke, and the host is only notified on submit, blur or
 * a short debounce instead of on every key. The host remains the source of
 * truth: an invalid/empty draft snaps back to `fieldValue` on commit.
 */
@Component
export struct NumberFieldRow {
  @Prop label: string = '';
  @Prop hint: string = '';
  @Prop @Watch('onFieldValueChanged') fieldValue: string = '';
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onFieldChange: (value: string) => void = () => {};
  /** Optional focus transition hook (lets hosts pause external re-sync). */
  onEditingChange: (editing: boolean) => void = () => {};

  @State private draftText: string = '';

  private editing: boolean = false;
  private commitTimer: number = -1;
  /**
   * True between the blur commit and its zero-ms re-adopt pass. The pass
   * snaps the TextInput back to the host value even when that value did NOT
   * change (host clamped `100 → 80`, or rejected `abc`), which would leave
   * the stale draft on screen because @Watch never fires for an identical
   * `fieldValue`.
   */
  private pendingBlurSync: boolean = false;
  private blurSyncTimerId: number = -1;
  private disposed: boolean = false;
  private lifecycleEpoch: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
    this.editing = false;
    this.pendingBlurSync = false;
    this.draftText = this.fieldValue;
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
    this.clearCommitTimer();
    this.clearBlurSyncTimer();
  }

  /** External value changed → adopt it only when the user is not typing. */
  private onFieldValueChanged(): void {
    if (!this.editing) {
      this.draftText = this.fieldValue;
    }
  }

  private clearCommitTimer(): void {
    if (this.commitTimer !== -1) {
      clearTimeout(this.commitTimer);
      this.commitTimer = -1;
    }
  }

  private clearBlurSyncTimer(): void {
    if (this.blurSyncTimerId !== -1) {
      clearTimeout(this.blurSyncTimerId);
      this.blurSyncTimerId = -1;
    }
  }

  /**
   * Post-blur re-adopt pass. Runs after `commitDraft()` (and after the host's
   * synchronous echo), re-reading `fieldValue` so a clamped/rejected draft
   * always snaps back cleanly. Skips while the user has already refocused.
   */
  private scheduleBlurSync(): void {
    this.clearBlurSyncTimer();
    const epoch: number = this.lifecycleEpoch;
    this.blurSyncTimerId = setTimeout(() => {
      if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
      this.blurSyncTimerId = -1;
      if (!this.pendingBlurSync) {
        return;
      }
      this.pendingBlurSync = false;
      if (!this.editing) {
        this.draftText = this.fieldValue;
      }
    }, 0);
  }

  /** Commits the current draft (empty input snaps back to the host value). */
  private commitDraft(): void {
    this.clearCommitTimer();
    if (this.disposed) {
      return;
    }
    const trimmed: string = this.draftText.trim();
    if (trimmed.length === 0) {
      this.draftText = this.fieldValue;
      return;
    }
    this.onFieldChange(trimmed);
  }

  private scheduleCommit(): void {
    this.clearCommitTimer();
    const epoch: number = this.lifecycleEpoch;
    this.commitTimer = setTimeout(() => {
      if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
      this.commitTimer = -1;
      this.commitDraft();
    }, NUMBER_FIELD_COMMIT_DEBOUNCE_MS);
  }

  build() {
    Row() {
      Column() {
        Text(this.label)
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.text(this.darkMode))
        if (this.hint.length > 0) {
          Text(this.hint)
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(ProxyUiColors.textTertiary(this.darkMode))
            .margin({ top: 2 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      TextInput({ text: this.draftText, placeholder: '0' })
        .type(InputType.Number)
        .width(88)
        .fontSize(BODY)
        .fontWeight(WEIGHT_REGULAR)
        .textAlign(TextAlign.Center)
        .backgroundColor(ProxyUiColors.field(this.darkMode))
        .fontColor(ProxyUiColors.text(this.darkMode))
        .borderRadius(CONTROL_RADIUS)
        .height(FIELD_HEIGHT)
        .padding({ left: SPACE_MD, right: SPACE_MD })
        .placeholderFont(FIELD_PLACEHOLDER)
        .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
        .accessibilityText(this.label + '数值输入框')
        .onChange((value: string) => {
          // Empty input is a legal transient draft; commit is deferred.
          this.draftText = value;
          this.scheduleCommit();
        })
        .onSubmit(() => {
          this.commitDraft();
        })
        .onEditChange((isEditing: boolean) => {
          const wasEditing: boolean = this.editing;
          this.editing = isEditing;
          if (wasEditing && !isEditing) {
            // Snapshot the pending blur so the zero-ms pass can snap the
            // visible draft back to the host value even without a @Prop echo.
            this.pendingBlurSync = true;
            this.commitDraft();
            this.scheduleBlurSync();
          }
          this.onEditingChange(isEditing);
        })
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
    .constraintSize({ minHeight: 40 })
    // Label block and numeric input share one optical center line.
    .alignItems(VerticalAlign.Center)
  }
}

// ---------------------------------------------------------------------------
// Weight slider row with live normalized percentage
// ---------------------------------------------------------------------------

/**
 * Slider row that keeps a local thumb value while the finger is down and
 * only publishes the settled value on release / click. Re-emitting the host
 * value on every `Moving` frame used to fight the gesture and jitter the
 * thumb; the host draft still updates once per drag.
 */
@Component
export struct WeightSliderRow {
  @Prop label: string = '';
  @Prop @Watch('onWeightValueChanged') weightValue: number = 0;
  @Prop normalizedPct: number = 0;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onWeightChange: (value: number) => void = () => {};

  @State private dragValue: number = 0;

  private dragging: boolean = false;

  aboutToAppear(): void {
    this.dragValue = this.weightValue;
  }

  /** Host value changed → adopt unless the user is actively dragging. */
  private onWeightValueChanged(): void {
    if (!this.dragging) {
      this.dragValue = this.weightValue;
    }
  }

  build() {
    Column() {
      Row() {
        Text(this.label)
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .layoutWeight(1)
        Text(this.dragValue.toString() + ' → ' + this.normalizedPct.toString() + '%')
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.primary(this.darkMode))
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Slider({
        value: this.dragValue,
        min: 0,
        max: 100,
        step: 1,
        style: SliderStyle.OutSet
      })
        .width('100%')
        .trackColor(ProxyUiColors.field(this.darkMode))
        .selectedColor(ProxyUiColors.primary(this.darkMode))
        .blockColor(ProxyUiColors.primary(this.darkMode))
        .constraintSize({ minHeight: MIN_TOUCH_VP })
        .accessibilityText(this.label + '权重滑块，当前 ' + this.dragValue.toString())
        .onChange((value: number, mode: SliderChangeMode) => {
          const rounded: number = Math.round(value);
          if (mode === SliderChangeMode.Moving) {
            // Track the finger locally; the host is not spammed per frame.
            this.dragging = true;
            this.dragValue = rounded;
            return;
          }
          if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
            this.dragging = false;
            this.dragValue = rounded;
            this.onWeightChange(rounded);
          }
        })
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
  }
}

// ---------------------------------------------------------------------------
// Buttons
// ---------------------------------------------------------------------------

@Component
export struct PrimaryButton {
  @Prop label: string = '';
  @Prop isEnabled: boolean = true;
  /** Optional destructive styling (e.g. 停止筛选). */
  @Prop danger: boolean = false;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onButtonClick: () => void = () => {};

  private resolvedBackgroundColor(): string {
    if (!this.isEnabled) {
      return ProxyUiColors.divider(this.darkMode);
    }
    return this.danger ? ProxyUiColors.danger(this.darkMode)
      : ProxyUiColors.chipSelected(this.darkMode);
  }

  private resolvedForegroundColor(): string {
    if (!this.isEnabled) {
      // Readable muted ink — never white-on-light-gray.
      return ProxyUiColors.textSecondary(this.darkMode);
    }
    if (this.danger) {
      return readableForegroundOn(ProxyUiColors.danger(this.darkMode));
    }
    return '#FFFFFF';
  }

  build() {
    Button(this.label, { type: ButtonType.Normal })
      .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
      .fontSize(BUTTON_PRIMARY)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(this.resolvedForegroundColor())
      .backgroundColor(this.resolvedBackgroundColor())
      .width('100%')
      .height(BUTTON_PRIMARY_HEIGHT)
      .borderRadius(BUTTON_PRIMARY_RADIUS)
      .padding(PRIMARY_INSETS)
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
      .responseRegion({
        x: 0,
        y: touchBandOffsetY(BUTTON_PRIMARY_HEIGHT),
        width: '100%',
        height: touchBandHeight(BUTTON_PRIMARY_HEIGHT)
      })
      .enabled(this.isEnabled)
      .accessibilityText(this.label + (this.isEnabled ? '' : '，不可用'))
      .onClick(() => this.onButtonClick())
  }
}

@Component
export struct GhostButton {
  @Prop label: string = '';
  @Prop isEnabled: boolean = true;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onButtonClick: () => void = () => {};

  build() {
    Button(this.label, { type: ButtonType.Normal })
      .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
      .fontSize(BUTTON_COMPACT)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(ProxyUiColors.primary(this.darkMode))
      .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
      .constraintSize({ minWidth: 44 })
      .height(BUTTON_COMPACT_HEIGHT)
      .borderRadius(BUTTON_COMPACT_RADIUS)
      .padding(COMPACT_INSETS)
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
      // Visual height stays compact; the hit target reaches 44vp.
      .responseRegion({ x: 0, y: -6, width: '100%', height: 44 })
      .enabled(this.isEnabled)
      .accessibilityText(this.label + (this.isEnabled ? '' : '，不可用'))
      .onClick(() => this.onButtonClick())
  }
}

// ---------------------------------------------------------------------------
// Error banner
// ---------------------------------------------------------------------------

@Component
export struct ErrorBanner {
  @Prop message: string = '';
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  build() {
    Row({ space: 8 }) {
      Text('!')
        .fontSize(FONT_ICON)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.danger(this.darkMode))
        .width(20)
        .height(20)
        .borderRadius(CONTROL_RADIUS)
        .backgroundColor(ProxyUiColors.dangerSoft(this.darkMode))
        .textAlign(TextAlign.Center)
      Text(this.message)
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(ProxyUiColors.danger(this.darkMode))
        .layoutWeight(1)
        .maxLines(3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .padding(CARD_PADDING)
    .borderRadius(CONTROL_RADIUS)
    .backgroundColor(ProxyUiColors.dangerSoft(this.darkMode))
    .alignItems(VerticalAlign.Center)
  }
}
