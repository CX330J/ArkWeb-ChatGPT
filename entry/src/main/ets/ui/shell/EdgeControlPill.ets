/**
 * EdgeControlPill.ets — minimal ringed right-edge status capsule (Phase 5).
 *
 * Ultra-compact Gemini-style pill docked to the right screen edge:
 * 1. Collapsed: a 34x38 handle containing ONLY a 26vp circular account
 *    badge ("G1") wrapped in a 2.5vp status ring. The ring color encodes
 *    the proxy runtime state + routing mode (see pillRingColor).
 * 2. 1st tap expands the capsule into a one-line summary row, revealing the
 *    ringed badge, a concise account name ("GPT 1" / "GPT 2" / "无痕"), the
 *    live route summary and a chevron. The row MIRRORS per dock side so the
 *    badge always sits on the inward tip (where the collapsed circle lives):
 *      right → [badge] [name / mode] [❯] | screen wall
 *      left  → screen wall | [❮] [name / mode] [badge]
 *    It auto-collapses after 3500ms if untouched.
 *
 *    The capsule is ONE persistent Row in both states: the badge is mounted
 *    once and the detail slot is a clipped container whose width/opacity
 *    animate 0 <-> content-fitted width, so no subtree is created or
 *    destroyed mid-animation (the old `if (expanded)` swap let ArkUI fade a
 *    brand-new Row in, which read as a white flash on a left-docked pill).
 * 3. 2nd tap (while expanded) cancels the timer, collapses the capsule and
 *    opens the Control Hub.
 * 4. Vertical drag repositions the pill; the position is committed on drag
 *    end via onPositionCommitted so it persists across cold starts.
 *
 * The ring replaces the old separate status dot: smaller, sleeker and less
 * intrusive while still communicating proxy health at a glance.
 */
import { curves } from '@kit.ArkUI';
import {
  PILL_FADE_KEY, PillFadeOptions, pillFadeOptions, readPillFade, pillOpacityFor
} from '../../core/storage/PillFadeSettings';
import {
  DisplaySync120HzBooster,
  FRAME_BOOST_FLING_MS,
  FRAME_BOOST_REARM_COALESCE_MS,
  FRAME_RATE_120HZ
} from '../../core/performance/FrameRateHelper';
import { ProxyMode, ProxyRuntimeState } from '../../contracts/ProxyContracts';
import { readableForegroundOn } from '../proxy/ProxyUiModels';
import {
  Palette,
  getPalette,
  BUTTON_COMPACT,
  BADGE,
  WEIGHT_MEDIUM,
  proxyStateLabel
} from '../theme/DesignTokens';

/** Height of the pill used for drag clamping (expanded height, vp). */
const PILL_HEIGHT_VP: number = 42;
/** Width of the docked collapsed pill (vp). */
const PILL_WIDTH_VP: number = 34;
/** Collapsed pill height (vp). */
const PILL_COLLAPSED_HEIGHT_VP: number = 38;
/** Expanded pill height (vp). */
const PILL_EXPANDED_HEIGHT_VP: number = 42;
/** Maximum characters shown for a user-renamed pill label. */
const PILL_NAME_MAX_CHARS: number = 10;
/** Account badge diameter (vp). */
const BADGE_SIZE_VP: number = 26;
/*
 * Iteration 30A: the expanded detail slot is CONTENT-FITTED instead of the
 * old hardcoded 84vp. The previous fixed width reserved ~30vp of dead space
 * for a short label like "GPT 1", which read as a hollow gap between the
 * name and the badge on a left-docked pill and as a blank tail past the
 * chevron on a right-docked pill. The slot now hugs the actual glyphs.
 */
/** Wall chevron glyph width (vp). */
const PILL_CHEVRON_W_VP: number = 8;
/** Gap between the wall chevron and the name/mode column (vp). */
const PILL_CHEVRON_GAP_VP: number = 4;
/** Minimum text column width (vp) — keeps a one-char label legible. */
const PILL_TEXT_COL_MIN_VP: number = 34;
/** Maximum text column width (vp) — long custom names stay bounded. */
const PILL_TEXT_COL_MAX_VP: number = 72;
/** Safety slack added to the measured label width (vp). */
const PILL_LABEL_SLACK_VP: number = 4;
/** Glyph advance for CJK / full-width characters at 12fp (vp). */
const PILL_CJK_ADVANCE_VP: number = 12.5;
/** Glyph advance for CJK / full-width characters at 11fp (vp). */
const PILL_CJK_ADVANCE_SMALL_VP: number = 11.5;
/** Glyph advance for narrow ASCII (space, '.', '·', '-', i, l, 1, I) (vp). */
const PILL_NARROW_ADVANCE_VP: number = 4.5;
/** Glyph advance for the remaining ASCII / digits at 12fp (vp). */
const PILL_ASCII_ADVANCE_VP: number = 7.5;
/** Mode subtitle row: state dot + gap before the subtitle text (vp). */
const PILL_SUBTITLE_DOT_VP: number = 5;
const PILL_SUBTITLE_DOT_GAP_VP: number = 4;
/** Breathing gap between the badge and the detail slot (vp). */
const PILL_DETAIL_GAP_VP: number = 6;
/** Collapsed horizontal padding: keeps the 34vp handle perfectly centred. */
const PILL_COLLAPSED_PADDING_VP: number = (PILL_WIDTH_VP - BADGE_SIZE_VP) / 2;
/** Expanded padding on the wall side (vp). */
const PILL_EXPANDED_WALL_PADDING_VP: number = 8;
/** Expanded padding on the badge (inward) side (vp). */
const PILL_EXPANDED_INNER_PADDING_VP: number = 6;
/** Status ring stroke width around the badge (vp). */
const BADGE_RING_WIDTH_VP: number = 2.5;
/**
 * App-update notification dot (vp). It is drawn INSIDE the 26vp badge's
 * bounding box, so the compact collapsed handle stays exactly 34x38vp.
 */
const UPDATE_DOT_SIZE_VP: number = 8;
/** Surface-colored ring separating the dot from the accent badge (vp). */
const UPDATE_DOT_RING_VP: number = 1.5;
/** Minimum clearance above (below top inset) and below the pill (vp). */
const EDGE_MARGIN_VP: number = 56;
/** Auto-collapse delay after the 1st tap (ms). */
const AUTO_COLLAPSE_MS: number = 3500;
/** Expand / collapse animation duration (ms). */
const PILL_ANIM_MS: number = 180;
/**
 * Drag recognition threshold (vp). The capsule tracks raw touch coordinates
 * instead of waiting for a competing PanGesture, so this only distinguishes a
 * tap from a drag and never delays the native click path.
 */
const PILL_DRAG_THRESHOLD_VP: number = 4;
/** Idle 120Hz window armed on touch-down and coalesced during a drag (ms). */
const PILL_TOUCH_BOOST_MS: number = 600;

/** Docked sides. */
export const PILL_SIDE_LEFT: string = 'left';
export const PILL_SIDE_RIGHT: string = 'right';
/** Vertical ratio band: never under the status bar / home indicator. */
export const PILL_Y_RATIO_MIN: number = 0.10;
export const PILL_Y_RATIO_MAX: number = 0.84;
export const PILL_Y_RATIO_DEFAULT: number = 0.24;
/** Docked capsule corner radius (vp). */
const PILL_DOCK_RADIUS_VP: number = 20;

/**
 * Returns the slot digits when the badge is exactly "M" + digits
 * ("G1" → "1", "G12" → "12"); returns '' for any other badge.
 */
function badgeSlotDigits(badge: string): string {
  const trimmed: string = badge.trim();
  if (trimmed.length < 2 || trimmed.charAt(0) !== 'G') {
    return '';
  }
  const digits: string = trimmed.substring(1);
  for (let i = 0; i < digits.length; i++) {
    const code: number = digits.charCodeAt(i);
    if (code < 48 || code > 57) {
      return '';
    }
  }
  return digits;
}

/** Trims a custom pill label to PILL_NAME_MAX_CHARS without dangling separators. */
function truncatePillName(name: string): string {
  if (name.length <= PILL_NAME_MAX_CHARS) {
    return name;
  }
  let cut: string = name.substring(0, PILL_NAME_MAX_CHARS).trim();
  while (cut.length > 0) {
    const last: string = cut.charAt(cut.length - 1);
    if (last === '·' || last === '-' || last === ' ') {
      cut = cut.substring(0, cut.length - 1).trim();
    } else {
      break;
    }
  }
  return cut.length > 0 ? cut : name.substring(0, PILL_NAME_MAX_CHARS);
}

/**
 * Short, effortless label for the expanded pill:
 * - incognito profiles              → "无痕"
 * - default GPT slots (G1/G2 ...)  → "GPT 1" / "GPT 2"
 * - user renames                    → trimmed to ~10 chars
 */
export function formatShortPillName(badge: string, fullName: string): string {
  const trimmedName: string = fullName.trim();
  if (trimmedName.startsWith('无痕') || badge.trim() === '无') {
    return '无痕';
  }
  const digits: string = badgeSlotDigits(badge);
  if (digits.length > 0 && trimmedName.startsWith('GPT')) {
    return 'GPT ' + digits;
  }
  if (trimmedName.length === 0) {
    return badge.trim();
  }
  return truncatePillName(trimmedName);
}

/**
 * Expanded-capsule account label. The incognito session is EPHEMERAL and
 * named `Incognito · US` internally, so the explicit `isIncognito` flag is
 * the only reliable source for the localized `无痕` label (defect D5).
 */
export function formatPillLabel(badge: string, fullName: string, isIncognito: boolean): string {
  if (isIncognito) {
    return '无痕';
  }
  return formatShortPillName(badge, fullName);
}

/** Short mode subtitle: `链式` / `普通` / `直连` — never a latency value. */
export function pillModeSubtitle(mode: ProxyMode): string {
  if (mode === ProxyMode.CHAINED) {
    return '链式';
  }
  if (mode === ProxyMode.STANDARD) {
    return '普通';
  }
  return '直连';
}

/** Per-character advance estimate (vp); CJK/full-width glyphs are wider. */
function pillCharAdvanceVp(code: number, cjkAdvanceVp: number): number {
  if (code >= 0x2E80) {
    return cjkAdvanceVp;
  }
  // Narrow ASCII: space, '.', '·', '-', 'i', 'l', '1', 'I'.
  if (code === 32 || code === 46 || code === 183 || code === 45 ||
    code === 105 || code === 108 || code === 49 || code === 73) {
    return PILL_NARROW_ADVANCE_VP;
  }
  return PILL_ASCII_ADVANCE_VP;
}

/** Estimated rendered width (vp) of one single-line run of text. */
function measurePillLineWidthVp(text: string, cjkAdvanceVp: number): number {
  let width: number = 0;
  for (let i = 0; i < text.length; i++) {
    width += pillCharAdvanceVp(text.charCodeAt(i), cjkAdvanceVp);
  }
  return width;
}

/**
 * Content-fitted width of the name/mode text column (vp).
 *
 * The column must fit BOTH the 12fp name line and the
 * 11fp subtitle row (`dot + gap + mode`); the wider of the two
 * wins, clamped to a legible minimum and a bounded maximum so a long custom
 * rename can never bloat the capsule. This is what removes the old hardcoded 84vp slot: "GPT 1" +
 * "链式" only needs ~43vp, so the capsule hugs its label instead of leaving
 * a hollow blank band.
 */
export function estimatePillTextWidthVp(label: string, modeSubtitle: string): number {
  const labelWidth: number = measurePillLineWidthVp(label, PILL_CJK_ADVANCE_VP) +
    PILL_LABEL_SLACK_VP;
  const subtitleWidth: number = PILL_SUBTITLE_DOT_VP + PILL_SUBTITLE_DOT_GAP_VP +
    measurePillLineWidthVp(modeSubtitle, PILL_CJK_ADVANCE_SMALL_VP);
  const raw: number = Math.ceil(Math.max(labelWidth, subtitleWidth));
  return Math.min(PILL_TEXT_COL_MAX_VP, Math.max(PILL_TEXT_COL_MIN_VP, raw));
}

/** Detail slot content width (wall chevron + gap + text column), vp. */
export function computePillDetailContentVp(label: string, modeSubtitle: string): number {
  return PILL_CHEVRON_W_VP + PILL_CHEVRON_GAP_VP + estimatePillTextWidthVp(label, modeSubtitle);
}

/**
 * Full expanded capsule width for the current label + mode (vp):
 * badge + detail content + badge gap + wall/inner paddings. Mirrored dock
 * sides produce the identical width (the layout only flips order).
 */
export function computeExpandedPillWidthVp(label: string, modeSubtitle: string): number {
  return BADGE_SIZE_VP + computePillDetailContentVp(label, modeSubtitle) +
    PILL_DETAIL_GAP_VP + PILL_EXPANDED_WALL_PADDING_VP + PILL_EXPANDED_INNER_PADDING_VP;
}

/** Clamp a persisted / dragged vertical ratio into the safe band. */
export function clampPillYRatio(value: number): number {
  if (!Number.isFinite(value)) {
    return PILL_Y_RATIO_DEFAULT;
  }
  if (value < PILL_Y_RATIO_MIN) {
    return PILL_Y_RATIO_MIN;
  }
  if (value > PILL_Y_RATIO_MAX) {
    return PILL_Y_RATIO_MAX;
  }
  return value;
}

/**
 * Snap the capsule to the nearest horizontal edge from its live CENTER.
 * `centerX < screenWidth / 2` docks LEFT, otherwise RIGHT.
 */
export function snapPillSide(centerX: number, screenWidthVp: number): string {
  if (!Number.isFinite(centerX) || !Number.isFinite(screenWidthVp) || screenWidthVp <= 0) {
    return PILL_SIDE_RIGHT;
  }
  return centerX < screenWidthVp / 2 ? PILL_SIDE_LEFT : PILL_SIDE_RIGHT;
}

/**
 * Clamps a candidate pill top position to the visible screen area.
 * Strictly bounds the result to
 * [topInsetVp + 56, max(topInsetVp + 56, screenHeightVp - bottomInsetVp - pillHeightVp - 56)]
 * so the pill can never be dragged below the screen bottom or above the
 * status bar area (fixes the ProxyFab bottom-escape defect).
 */
export function clampFabTop(candidateTop: number, topInsetVp: number, bottomInsetVp: number,
  screenHeightVp: number, pillHeightVp: number): number {
  const minTop: number = topInsetVp + EDGE_MARGIN_VP;
  const rawMaxTop: number = screenHeightVp - bottomInsetVp - pillHeightVp - EDGE_MARGIN_VP;
  const maxTop: number = Math.max(minTop, rawMaxTop);
  let clamped: number = candidateTop;
  if (!isFinite(clamped)) {
    clamped = minTop;
  }
  if (clamped < minTop) {
    return minTop;
  }
  if (clamped > maxTop) {
    return maxTop;
  }
  return clamped;
}

/**
 * Clearance kept between the pill bottom and the open keyboard top (vp).
 *
 * Iteration 24E: the `chatgpt.com` web page renders a ~56vp bottom tab bar that
 * sits directly above the soft keyboard, so the old 12vp lift parked the pill
 * right on top of the left-most Chat tab icon. 68vp cleared the tab bar but
 * still rested on the far-left lip of the `+ Message` composer above it.
 *
 * Iteration 26D: the composer pill is ~64vp tall and sits directly above the
 * tab bar, so the clearance is 132vp = 56vp tab bar + 64vp composer + 12vp of
 * visual breathing room. The capsule now glides fully clear of the keyboard,
 * the tab bar AND the composer, touching neither.
 */
const IME_KEYBOARD_CLEARANCE_VP: number = 132;
/**
 * Minimum drop below the top inset even when an extreme IME covers nearly
 * the whole screen: the pill must never ride up under the status bar.
 */
const IME_TOP_INSET_CLEARANCE_VP: number = 24;

/** Non-negative finite sanitizer for the IME / inset inputs. */
function nonNegative(value: number): number {
  if (!Number.isFinite(value) || value <= 0) {
    return 0;
  }
  return value;
}

/** Screen height with the app's 800vp fallback for an unmeasured window. */
function safeScreenHeightVp(screenHeightVp: number): number {
  if (!Number.isFinite(screenHeightVp) || screenHeightVp <= 0) {
    return 800;
  }
  return screenHeightVp;
}

/** Pill height with the drag-clamp fallback for an invalid sample. */
function safePillHeightVp(pillHeightVp: number): number {
  const height: number = nonNegative(pillHeightVp);
  return height > 0 ? height : PILL_HEIGHT_VP;
}

/**
 * Visible viewport height (vp) once the soft keyboard is subtracted.
 *
 * A closed (0 / negative / non-finite) IME returns the full screen height; a
 * keyboard taller than the screen (mid-transition sample) floors at 0.
 */
export function effectiveEdgePillViewportHeightVp(screenHeightVp: number, imeHeightVp: number): number {
  const screen: number = safeScreenHeightVp(screenHeightVp);
  const ime: number = nonNegative(imeHeightVp);
  return Math.max(0, screen - ime);
}

/**
 * Lifts an already-clamped docked top above the open soft keyboard (vp).
 *
 * With the IME closed the docked top passes through untouched, so the pill
 * glides back to the exact user-docked position. With the IME open the
 * rendered top is capped at `visibleBottom - pillHeightVp`, keeping the
 * capsule at least 132vp clear of the keyboard border — above the ~56vp
 * lifted web bottom tab bar, the ~64vp `+ Message` composer and 12vp of
 * breathing room (never half-cut, never occluding a tab icon or resting on
 * the composer lip) — while the `topInsetVp + 24` floor keeps it under the
 * status bar even when the keyboard covers nearly the whole screen.
 */
function liftTopAboveIme(dockedTopVp: number, screenHeightVp: number, imeHeightVp: number,
  topInsetVp: number, pillHeightVp: number): number {
  const ime: number = nonNegative(imeHeightVp);
  if (ime <= 0) {
    return dockedTopVp;
  }
  const screen: number = safeScreenHeightVp(screenHeightVp);
  const topInset: number = nonNegative(topInsetVp);
  const pillHeight: number = safePillHeightVp(pillHeightVp);
  const viewportHeight: number = effectiveEdgePillViewportHeightVp(screen, ime);
  const visibleBottom: number = Math.max(topInset + pillHeight + IME_TOP_INSET_CLEARANCE_VP,
    viewportHeight - IME_KEYBOARD_CLEARANCE_VP);
  const maxTop: number = visibleBottom - pillHeight;
  if (!Number.isFinite(dockedTopVp)) {
    return maxTop;
  }
  return Math.min(dockedTopVp, maxTop);
}

/**
 * IME-aware pill top (vp) for a persisted vertical ratio.
 *
 * Closed IME (`imeHeightVp <= 0`): returns the EXACT normal drag clamp
 * (clampFabTop) for `yRatio`, so nothing about the docked position changes.
 * Open IME: caps the rendered top so the pill sits fully above the keyboard,
 * the ~56vp lifted web bottom tab bar AND the ~64vp `+ Message` composer
 * (>= 132vp clearance) without ever mutating the ratio itself — closing the
 * keyboard restores the original user-docked y.
 */
export function clampEdgePillTopForIme(screenHeightVp: number, imeHeightVp: number,
  topInsetVp: number, bottomInsetVp: number, yRatio: number, pillHeightVp: number): number {
  const screen: number = safeScreenHeightVp(screenHeightVp);
  const topInset: number = nonNegative(topInsetVp);
  const bottomInset: number = nonNegative(bottomInsetVp);
  const pillHeight: number = safePillHeightVp(pillHeightVp);
  const dockedTop: number = clampFabTop(clampPillYRatio(yRatio) * screen,
    topInset, bottomInset, screen, pillHeight);
  return liftTopAboveIme(dockedTop, screen, imeHeightVp, topInset, pillHeight);
}

/**
 * Compact one-line route summary for the pill accessibility text.
 * An unmeasured / non-positive delay never renders `0ms` / `-1ms`; it reads
 * `链式 · 已连接` / `代理 · 已连接` instead.
 */
export function pillRouteSummary(state: ProxyRuntimeState, mode: ProxyMode, activeDelayMs: number,
  verifiedExitReady: boolean = true, networkTransitionPending: boolean = false): string {
  if (state === ProxyRuntimeState.ERROR) {
    return '异常';
  }
  if (state === ProxyRuntimeState.STARTING || state === ProxyRuntimeState.STOPPING) {
    return proxyStateLabel(state) + '...';
  }
  if (state !== ProxyRuntimeState.RUNNING) {
    return '直连';
  }
  if (mode === ProxyMode.DIRECT) {
    return '直连';
  }
  const prefix: string = mode === ProxyMode.CHAINED ? '链式' : '代理';
  if (networkTransitionPending) {
    return prefix + ' · 切网中';
  }
  if (!verifiedExitReady) {
    return prefix + ' · 验证中';
  }
  const hasDelay: boolean = activeDelayMs > 0;
  return hasDelay ? prefix + ' · ' + Math.round(activeDelayMs).toString() + 'ms' : prefix + ' · 已连接';
}

/**
 * Status ring color for the account badge:
 * - ERROR                         → red     (异常)
 * - STARTING / unverified RUNNING → amber   (启动/切网/验证中)
 * - RUNNING + CHAINED (verified)  → cyan    (链式两跳代理)
 * - RUNNING + STANDARD (verified) → green   (普通代理已连接)
 * - RUNNING + DIRECT / IDLE       → clear   (direct)
 */
export function pillRingColor(state: ProxyRuntimeState, mode: ProxyMode,
  verifiedExitReady: boolean = true, networkTransitionPending: boolean = false): string {
  if (state === ProxyRuntimeState.ERROR) {
    return '#EF4444';
  }
  if (networkTransitionPending || state === ProxyRuntimeState.STARTING || state === ProxyRuntimeState.STOPPING) {
    return '#F59E0B';
  }
  if (state === ProxyRuntimeState.RUNNING) {
    if (mode !== ProxyMode.DIRECT && !verifiedExitReady) {
      return '#F59E0B';
    }
    if (mode === ProxyMode.CHAINED) {
      return '#38BDF8';
    }
    if (mode === ProxyMode.STANDARD) {
      return '#22C55E';
    }
  }
  return '#00000000';
}

@Component
export struct EdgeControlPill {
  /** 2-char account badge (e.g. "G1"). */
  @Prop activeProfileBadge: string = 'G1';
  /** Active account display name. */
  @Prop activeProfileName: string = '账号';
  /** Accent tint of the active account. */
  @Prop activeProfileAccent: string = '#0A59F7';
  /** Live proxy runtime state. */
  @Prop proxyState: ProxyRuntimeState = ProxyRuntimeState.IDLE;
  /** Current proxy operation, provided by the native coordinator. */
  @Prop operationText: string = '';
  /** Live proxy routing mode. */
  @Prop proxyMode: ProxyMode = ProxyMode.DIRECT;
  /** True only after a non-direct route has passed exit verification. */
  @Prop verifiedExitReady: boolean = true;
  /** True while a network switch handoff barrier is active. */
  @Prop networkTransitionPending: boolean = false;
  /** True for the ephemeral incognito session (localized `无痕` label). */
  @Prop isIncognito: boolean = false;
  /**
   * True when an app update is available: a crisp 8vp dot is overlaid on the
   * badge's outward corner. Defaults false so every existing host compiles and
   * renders unchanged; Stage 2 wires the live update state.
   */
  @Prop hasAppUpdate: boolean = false;
  /** Current color mode. */
  @Prop isDark: boolean = false;
  /** Top safe-area inset (vp). Fold/unfold changes re-clamp the pill. */
  @Prop @Watch('reclampForBounds') topInsetVp: number = 0;
  /** Bottom safe-area inset (vp). Fold/unfold changes re-clamp the pill. */
  @Prop @Watch('reclampForBounds') bottomInsetVp: number = 0;
  /** Full screen height (vp). Rotation / resize re-clamps the pill. */
  @Prop @Watch('reclampForBounds') screenHeightVp: number = 0;
  /** Full screen width (vp) — the horizontal snap midpoint. */
  @Prop @Watch('reclampForBounds') screenWidthVp: number = 400;
  /**
   * Soft keyboard (IME) height in vp; 0 while closed. Opening / closing the
   * keyboard glides the rendered pill above it (and back) at 120Hz without
   * ever touching the docked top or the persisted yRatio.
   */
  /** Localize IME updates so the root Web host never rebuilds. */
  @StorageProp('ime.heightPx') @Watch('onImeHeightChanged') imeHeightPx: number = 0;
  /** Persisted dock side from the last cold start (`left` | `right`). */
  @Prop @Watch('onInitialPositionChanged') initialSide: string = PILL_SIDE_RIGHT;
  /** Persisted vertical ratio from the last cold start (0.10..0.84). */
  @Prop @Watch('onInitialPositionChanged') initialYRatio: number = PILL_Y_RATIO_DEFAULT;

  /** Called with the settled dock side + vertical ratio after a drag ends. */
  onPositionCommitted: (side: string, yRatio: number) => void =
    (side: string, yRatio: number) => {
    };
  /** Called on the 2nd tap (expanded pill). */
  onOpenHub: () => void = () => {
  };

  @State private fabTopVp: number = 120;
  /**
   * Rendered pill top (vp): equal to `fabTopVp` normally, and lifted above
   * the open soft keyboard while `imeHeightVp > 0`. Purely derived — the
   * docked top and the persisted yRatio are never rewritten by the IME.
   */
  @State private displayTopVp: number = 120;
  /** Live visible top used during a drag; avoids rebuilding docked state per frame. */
  @State private dragTopVp: number = 120;
  /** Docked side (`left` | `right`). */
  @State private dockSide: string = PILL_SIDE_RIGHT;
  /** Live horizontal drag offset from the docked edge (vp). */
  @State private dragDxVp: number = 0;
  @State @Watch('syncPillFade') private dragging: boolean = false;
  /**
   * Docked handle width used by the horizontal center / edge-snap math (vp).
   * The capsule's own width animates between the handle and the summary row,
   * so a live measure would poison the drag distance — the handle width is
   * the stable reference in both states.
   */
  @State private pillWidthVp: number = PILL_WIDTH_VP;
  /** False = 34vp ringed-badge handle, true = content-hugging summary pill. */
  @State @Watch('syncPillFade') private expanded: boolean = false;

  private dragStartTopVp: number = 120;
  private dragStartSide: string = PILL_SIDE_RIGHT;
  private dragTouchId: number = -1;
  private touchStartX: number = 0;
  private touchStartY: number = 0;
  private suppressNextClick: boolean = false;
  private autoCollapseTimer: number = -1;
  @StorageProp(PILL_FADE_KEY) @Watch('onPillFadeChanged') private fadeRaw: string = '';
  @State private pillOpacity: number = 1;
  private fadeOptions: PillFadeOptions = pillFadeOptions();
  private touching: boolean = false;
  private fadeTimer: number = -1;
  private fadeRevision: number = 0;
  private imeBooster: DisplaySync120HzBooster | null = null;
  private imeWasVisible: boolean = false;
  private disposed: boolean = true;
  private lifecycleEpoch: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
    this.imeWasVisible = this.imeHeightVp() > 0;
    this.restorePersistedPosition();
    this.touching = false;
    this.dragTouchId = -1;
    this.suppressNextClick = false;
    this.onPillFadeChanged();
  }

  aboutToDisappear(): void {
    this.cancelPillFade();
    this.disposed = true;
    this.lifecycleEpoch++;
    this.imeWasVisible = false;
    this.clearAutoCollapse();
    this.imeBooster?.dispose();
    this.imeBooster = null;
  }

  /** Restore the persisted dock side + vertical ratio (cold launch). */
  private restorePersistedPosition(): void {
    this.dockSide = this.initialSide === PILL_SIDE_LEFT ? PILL_SIDE_LEFT : PILL_SIDE_RIGHT;
    this.dragDxVp = 0;
    this.fabTopVp = this.clampTop(this.ratioToTop(this.initialYRatio));
    this.displayTopVp = this.renderedTop(this.fabTopVp);
    this.dragTopVp = this.displayTopVp;
  }

  /** Absolute pill top (vp) for a vertical ratio. */
  private ratioToTop(yRatio: number): number {
    const height: number = this.screenHeightVp > 0 ? this.screenHeightVp : 800;
    return clampPillYRatio(yRatio) * height;
  }

  /** Clamp a pill top inside the visible safe area. */
  private clampTop(top: number): number {
    return clampFabTop(top, this.topInsetVp, this.bottomInsetVp,
      this.screenHeightVp, PILL_HEIGHT_VP);
  }

  /** Rendered top: the docked top lifted above the open soft keyboard. */
  private renderedTop(dockedTop: number): number {
    return liftTopAboveIme(dockedTop, this.screenHeightVp, this.imeHeightVp(),
      this.topInsetVp, PILL_HEIGHT_VP);
  }

  private imeHeightVp(): number {
    if (!Number.isFinite(this.imeHeightPx) || this.imeHeightPx <= 0) {
      return 0;
    }
    try {
      return this.getUIContext().px2vp(this.imeHeightPx);
    } catch (err) {
      return this.imeHeightPx / 3;
    }
  }

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  /**
   * Re-clamps the pill into the visible safe area whenever the window bounds
   * change (fold/unfold, rotation, inset updates) so it never drifts
   * off-screen between cold starts.
   */
  private reclampForBounds(): void {
    this.fabTopVp = this.clampTop(this.fabTopVp);
    this.displayTopVp = this.renderedTop(this.fabTopVp);
    if (this.dragging) {
      this.dragTopVp = this.clampDragTop(this.dragTopVp);
    }
    this.dragDxVp = 0;
  }

  /**
   * Soft keyboard opened or closed: glide the rendered pill above the
   * keyboard (or back to the user-docked yRatio) at 120Hz. The docked top
   * and the persisted yRatio are never touched here.
   */
  private onImeHeightChanged(): void {
    if (this.disposed) {
      return;
    }
    const epoch: number = this.lifecycleEpoch;
    const visible: boolean = this.imeHeightVp() > 0;
    if (visible !== this.imeWasVisible) {
      this.imeWasVisible = visible;
      if (this.imeBooster === null) {
        try {
          this.imeBooster = new DisplaySync120HzBooster();
        } catch (err) {
          this.imeBooster = null;
        }
      }
      this.imeBooster?.boostFor(450);
    }
    this.getUIContext().animateTo({
      duration: PILL_ANIM_MS,
      curve: Curve.EaseOut,
      expectedFrameRateRange: FRAME_RATE_120HZ
    }, () => {
      if (this.disposed || epoch !== this.lifecycleEpoch) {
        return;
      }
      const nextDisplayTop: number = this.renderedTop(this.fabTopVp);
      if (nextDisplayTop !== this.displayTopVp) {
        this.displayTopVp = nextDisplayTop;
      }
    });
  }

  /**
   * Persisted side/ratio arrived asynchronously after mount (settings load):
   * restore it immediately instead of waiting for the next drag.
   */
  private onInitialPositionChanged(): void {
    this.restorePersistedPosition();
  }

  /** Absolute position: right-docked uses 100% + right anchor, left uses 0. */
  private dockPosition(): Position {
    const x: Length = this.dockSide === PILL_SIDE_RIGHT ? '100%' : 0;
    // Keep the drag frame on one state-backed top; commit it to docked state
    // only once at release so the end frame cannot jump vertically.
    const y: number = this.dragging ? this.dragTopVp : this.displayTopVp;
    const position: Position = { x: x, y: y };
    return position;
  }

  /** Mirror the anchor so the capsule always hugs its docked edge. */
  private dockAnchor(): Position {
    const x: Length = this.dockSide === PILL_SIDE_RIGHT ? '100%' : 0;
    const anchor: Position = { x: x, y: 0 };
    return anchor;
  }

  /** Animated capsule width: the compact handle grows into the detail row. */
  private capsuleWidthVp(): number {
    if (!this.expanded) {
      return PILL_WIDTH_VP;
    }
    return computeExpandedPillWidthVp(this.currentPillLabel(), this.currentModeSubtitle());
  }

  /** Current expanded-capsule account label (content-fitted width source). */
  private currentPillLabel(): string {
    return formatPillLabel(this.activeProfileBadge, this.activeProfileName, this.isIncognito);
  }

  /** Current mode subtitle (content-fitted width source). */
  private currentModeSubtitle(): string {
    return this.operationText.length > 0 ? this.operationText : pillModeSubtitle(this.proxyMode);
  }

  /** Content-fitted detail slot content width for the live label + mode (vp). */
  private detailContentVp(): number {
    return computePillDetailContentVp(this.currentPillLabel(), this.currentModeSubtitle());
  }

  /** Animated horizontal padding; mirrors per dock side. */
  private capsulePadding(): Padding {
    if (this.dockSide === PILL_SIDE_LEFT) {
      const left: Padding = {
        left: this.expanded ? PILL_EXPANDED_WALL_PADDING_VP : PILL_COLLAPSED_PADDING_VP,
        right: this.expanded ? PILL_EXPANDED_INNER_PADDING_VP : PILL_COLLAPSED_PADDING_VP
      };
      return left;
    }
    const right: Padding = {
      left: this.expanded ? PILL_EXPANDED_INNER_PADDING_VP : PILL_COLLAPSED_PADDING_VP,
      right: this.expanded ? PILL_EXPANDED_WALL_PADDING_VP : PILL_COLLAPSED_PADDING_VP
    };
    return right;
  }

  /** Side-aware capsule corners: flat edge against the screen border. */
  private capsuleRadius(): BorderRadiuses {
    if (this.dragging) {
      const r: number = this.expanded ? PILL_EXPANDED_HEIGHT_VP / 2 : PILL_WIDTH_VP / 2;
      return { topLeft: r, topRight: r, bottomLeft: r, bottomRight: r };
    }
    const radius: number = PILL_DOCK_RADIUS_VP;
    if (this.dockSide === PILL_SIDE_LEFT) {
      const left: BorderRadiuses = {
        topLeft: 0,
        bottomLeft: 0,
        topRight: radius,
        bottomRight: radius
      };
      return left;
    }
    const right: BorderRadiuses = {
      topLeft: radius,
      bottomLeft: radius,
      topRight: 0,
      bottomRight: 0
    };
    return right;
  }

  private pillSurfaceColor(): string {
    // Clean solid high-opacity surface in both themes (no blur, no glow).
    if (this.isDark) {
      return this.palette().bgElevated;
    }
    return this.palette().bgCard;
  }

  private cancelPillFade(): void {
    this.fadeRevision++;
    if (this.fadeTimer !== -1) {
      clearTimeout(this.fadeTimer);
      this.fadeTimer = -1;
    }
  }

  private onPillFadeChanged(): void {
    if (this.disposed) { return; }
    this.fadeOptions = readPillFade(this.fadeRaw);
    this.syncPillFade();
  }

  private touchPointForEvent(event: TouchEvent): TouchObject | null {
    const points: TouchObject[] = event.changedTouches.length > 0
      ? event.changedTouches : event.touches;
    if (points.length === 0) {
      return null;
    }
    if (this.dragTouchId < 0) {
      return points[0];
    }
    for (let index = 0; index < points.length; index++) {
      if (points[index].id === this.dragTouchId) {
        return points[index];
      }
    }
    return null;
  }

  private clampDragTop(candidateTop: number): number {
    return this.renderedTop(this.clampTop(candidateTop));
  }

  private horizontalDragOffset(deltaX: number): number {
    const travel: number = Math.max(0, this.screenWidthVp - this.capsuleWidthVp());
    return this.dragStartSide === PILL_SIDE_LEFT
      ? Math.max(0, Math.min(travel, deltaX))
      : Math.min(0, Math.max(-travel, deltaX));
  }

  private armPillTouchBoost(durationMs: number, coalesced: boolean): void {
    if (this.disposed) {
      return;
    }
    if (this.imeBooster === null) {
      try {
        this.imeBooster = new DisplaySync120HzBooster();
      } catch (err) {
        this.imeBooster = null;
        return;
      }
    }
    if (coalesced) {
      this.imeBooster.coalescedBoostFor(durationMs, FRAME_BOOST_REARM_COALESCE_MS);
      return;
    }
    this.imeBooster.boostFor(durationMs);
  }

  private finishDrag(): void {
    if (!this.dragging) {
      return;
    }
    const epoch: number = this.lifecycleEpoch;
    const width: number = this.pillWidthVp > 0 ? this.pillWidthVp : PILL_WIDTH_VP;
    const baseCenterX: number = this.dragStartSide === PILL_SIDE_LEFT
      ? width / 2 : this.screenWidthVp - width / 2;
    const nextSide: string = snapPillSide(baseCenterX + this.dragDxVp, this.screenWidthVp);
    const nextTop: number = this.dragTopVp;
    const height: number = this.screenHeightVp > 0 ? this.screenHeightVp : 800;
    const yRatio: number = clampPillYRatio(nextTop / height);
    this.getUIContext().animateTo({
      curve: curves.responsiveSpringMotion(),
      expectedFrameRateRange: FRAME_RATE_120HZ
    }, () => {
      if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
      this.dockSide = nextSide;
      this.dragTopVp = nextTop;
      this.fabTopVp = nextTop;
      this.displayTopVp = nextTop;
      this.dragDxVp = 0;
      this.dragging = false;
    });
    if (this.expanded) { this.scheduleAutoCollapse(); }
    this.onPositionCommitted(nextSide, yRatio);
    this.dragTouchId = -1;
  }

  private cancelDrag(): void {
    if (!this.dragging) {
      return;
    }
    this.dragTopVp = this.clampDragTop(this.dragStartTopVp);
    this.fabTopVp = this.clampTop(this.dragStartTopVp);
    this.displayTopVp = this.dragTopVp;
    this.dragDxVp = 0;
    this.dragging = false;
    this.dragTouchId = -1;
    if (this.expanded) { this.scheduleAutoCollapse(); }
  }

  private onPillTouch(event: TouchEvent): void {
    if (this.disposed) { return; }
    const point: TouchObject | null = this.touchPointForEvent(event);
    if (event.type === TouchType.Down) {
      if (point === null) { return; }
      this.suppressNextClick = false;
      this.dragTouchId = point.id;
      this.touchStartX = point.windowX;
      this.touchStartY = point.windowY;
      this.dragStartTopVp = this.displayTopVp;
      this.dragStartSide = this.dockSide;
      this.dragTopVp = this.displayTopVp;
      this.pillWidthVp = PILL_WIDTH_VP;
      this.dragDxVp = 0;
      this.touching = true;
      this.syncPillFade();
      this.armPillTouchBoost(PILL_TOUCH_BOOST_MS, false);
      return;
    }
    if (event.type === TouchType.Move) {
      if (point === null || this.dragTouchId < 0) { return; }
      this.armPillTouchBoost(PILL_TOUCH_BOOST_MS, true);
      const deltaX: number = point.windowX - this.touchStartX;
      const deltaY: number = point.windowY - this.touchStartY;
      if (!this.dragging && Math.max(Math.abs(deltaX), Math.abs(deltaY)) < PILL_DRAG_THRESHOLD_VP) {
        return;
      }
      if (!this.dragging) {
        this.clearAutoCollapse();
        this.suppressNextClick = true;
        this.dragging = true;
      }
      this.dragTopVp = this.clampDragTop(this.dragStartTopVp + deltaY);
      this.dragDxVp = this.horizontalDragOffset(deltaX);
      return;
    }
    if (point !== null && event.type === TouchType.Up && this.dragging) {
      const deltaY: number = point.windowY - this.touchStartY;
      const deltaX: number = point.windowX - this.touchStartX;
      this.dragTopVp = this.clampDragTop(this.dragStartTopVp + deltaY);
      this.dragDxVp = this.horizontalDragOffset(deltaX);
    }
    const wasDragging: boolean = this.dragging;
    this.touching = false;
    if (event.type === TouchType.Cancel) {
      this.cancelDrag();
      this.suppressNextClick = wasDragging;
    } else if (wasDragging) {
      this.finishDrag();
      this.suppressNextClick = true;
    } else {
      this.dragTouchId = -1;
    }
    this.syncPillFade();
    this.armPillTouchBoost(FRAME_BOOST_FLING_MS, false);
  }

  private syncPillFade(): void {
    this.cancelPillFade();
    if (this.disposed) { return; }
    const active: boolean = this.touching || this.dragging || this.expanded;
    const fade: PillFadeOptions = this.fadeOptions;
    const next: number = pillOpacityFor(fade, active, false);
    if (next !== this.pillOpacity) { this.pillOpacity = next; }
    if (active || !fade.enabled || fade.idle === fade.docked) { return; }
    const epoch: number = this.lifecycleEpoch;
    const revision: number = this.fadeRevision;
    this.fadeTimer = setTimeout((): void => {
      if (this.disposed || epoch !== this.lifecycleEpoch || revision !== this.fadeRevision) { return; }
      this.fadeTimer = -1;
      if (this.touching || this.dragging || this.expanded) { return; }
      const idle: number = pillOpacityFor(fade, false, true);
      this.getUIContext().animateTo({
        duration: PILL_ANIM_MS, curve: Curve.EaseOut, expectedFrameRateRange: FRAME_RATE_120HZ
      }, (): void => {
        if (this.disposed || epoch !== this.lifecycleEpoch || revision !== this.fadeRevision) { return; }
        if (this.pillOpacity !== idle) { this.pillOpacity = idle; }
      });
    }, fade.seconds * 1000);
  }

  private clearAutoCollapse(): void {
    if (this.autoCollapseTimer !== -1) {
      clearTimeout(this.autoCollapseTimer);
      this.autoCollapseTimer = -1;
    }
  }

  /** Starts the 3500ms auto-collapse window after the 1st tap. */
  private scheduleAutoCollapse(): void {
    if (this.disposed) { return; }
    this.clearAutoCollapse();
    const epoch: number = this.lifecycleEpoch;
    this.autoCollapseTimer = setTimeout(() => {
      if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
      this.autoCollapseTimer = -1;
      this.getUIContext().animateTo({
        duration: PILL_ANIM_MS,
        curve: curves.responsiveSpringMotion(0.28, 0.90),
        expectedFrameRateRange: FRAME_RATE_120HZ
      }, () => {
        if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
        this.expanded = false;
      });
    }, AUTO_COLLAPSE_MS);
  }

  /**
   * 1st tap: expand + arm auto-collapse.
   * 2nd tap: cancel timer, collapse, open the Control Hub.
   *
   * The 2nd tap fires `onOpenHub()` FIRST (synchronously, on touch-up) and only
   * then starts the collapse animation, so the hub sheet begins presenting on
   * the very next frame instead of waiting for the pill animation to finish.
   */
  private handleTap(): void {
    if (this.disposed) { return; }
    const epoch: number = this.lifecycleEpoch;
    if (this.expanded) {
      this.clearAutoCollapse();
      this.onOpenHub();
      if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
      this.getUIContext().animateTo({
        duration: PILL_ANIM_MS,
        curve: curves.responsiveSpringMotion(0.28, 0.90),
        expectedFrameRateRange: FRAME_RATE_120HZ
      }, () => {
        if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
        this.expanded = false;
      });
      return;
    }
    this.getUIContext().animateTo({
      duration: PILL_ANIM_MS,
      curve: curves.responsiveSpringMotion(0.28, 0.90),
      expectedFrameRateRange: FRAME_RATE_120HZ
    }, () => {
      if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
      this.expanded = true;
    });
    this.scheduleAutoCollapse();
  }

  /**
   * The only visual element: a 26vp accent badge with bold white initials,
   * wrapped in a 2.5vp ring whose color encodes the proxy state. When an app
   * update is available a crisp 8vp notification dot is overlaid on the
   * badge's outward corner — it rides on top of the existing circle, so the
   * compact 34vp handle geometry is completely untouched.
   */
  @Builder
  private badgeCircle() {
    Stack({ alignContent: Alignment.Center }) {
      Text(this.activeProfileBadge)
        .fontSize(BADGE)
        .fontWeight(WEIGHT_MEDIUM)
        // Ink follows the badge fill so ANY accent stays AA.
        .fontColor(readableForegroundOn(this.activeProfileAccent))
        .maxLines(1)
      if (this.hasAppUpdate) {
        // Tiny update indicator: solid accent dot with a hairline surface ring
        // so it separates cleanly from the accent badge underneath it.
        Circle()
          .width(UPDATE_DOT_SIZE_VP)
          .height(UPDATE_DOT_SIZE_VP)
          .fill(this.updateDotColor())
          .stroke(this.pillSurfaceColor())
          .strokeWidth(UPDATE_DOT_RING_VP)
          .offset(this.updateDotOffset())
          .accessibilityText('有新版本可用')
      }
    }
    .width(BADGE_SIZE_VP)
    .height(BADGE_SIZE_VP)
    .borderRadius(BADGE_SIZE_VP / 2)
    .backgroundColor(this.activeProfileAccent)
    .border({
      width: BADGE_RING_WIDTH_VP,
      color: pillRingColor(this.proxyState, this.proxyMode,
        this.verifiedExitReady, this.networkTransitionPending)
    })
    .accessibilityText('当前账号徽标 ' + this.activeProfileBadge +
      '，代理状态 ' + proxyStateLabel(this.proxyState))
  }

  /** Update dot fill: the palette danger red — a calm, high-contrast cue. */
  private updateDotColor(): string {
    return this.palette().danger;
  }

  /**
   * Offset that parks the update dot on the badge's OUTWARD top corner
   * (mirrors per dock side). `offset` does not participate in layout, so the
   * 26vp badge and the 34x38vp collapsed handle keep their exact geometry.
   */
  private updateDotOffset(): Position {
    // Keeps the whole 8vp dot (+1.5vp ring) inside the 26vp badge bounding
    // box: half-badge 13vp minus the dot diameter 8vp = 5vp of shift.
    const outward: number = BADGE_SIZE_VP / 2 - UPDATE_DOT_SIZE_VP;
    const position: Position = {
      x: this.dockSide === PILL_SIDE_LEFT ? -outward : outward,
      y: -outward
    };
    return position;
  }

  /** Wall-side chevron: hugs the docked edge on both sides. */
  @Builder
  private wallChevron() {
    Text(this.dockSide === PILL_SIDE_LEFT ? '❮' : '❯')
      .fontSize(BUTTON_COMPACT)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(this.palette().textMuted)
      .maxLines(1)
  }

  /**
   * Account name + mode column. Alignment mirrors per dock side: the
   * right-docked pill reads from the inward badge toward the wall (Start),
   * the left-docked pill reads toward the inward badge (End).
   */
  @Builder
  private pillTextColumn() {
    Column() {
      Text(formatPillLabel(this.activeProfileBadge, this.activeProfileName,
        this.isIncognito))
        .fontSize(BUTTON_COMPACT)
        .fontWeight(WEIGHT_MEDIUM)
        .lineHeight(16)
        .fontColor(this.palette().textPrimary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .textAlign(this.dockSide === PILL_SIDE_LEFT ? TextAlign.End : TextAlign.Start)
      Row({ space: PILL_SUBTITLE_DOT_GAP_VP }) {
        // Subtle state dot: amber starting, red error, slate idle.
        Circle()
          .width(PILL_SUBTITLE_DOT_VP)
          .height(PILL_SUBTITLE_DOT_VP)
          .fill(pillRingColor(this.proxyState, this.proxyMode,
            this.verifiedExitReady, this.networkTransitionPending))
        Text(this.currentModeSubtitle())
          .fontSize(BADGE)
          .fontWeight(WEIGHT_MEDIUM)
          .lineHeight(14)
          .fontColor(this.palette().textSecondary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(VerticalAlign.Center)
    }
    .width(estimatePillTextWidthVp(this.currentPillLabel(), this.currentModeSubtitle()))
    .alignItems(this.dockSide === PILL_SIDE_LEFT
      ? HorizontalAlign.End : HorizontalAlign.Start)
  }

  /**
   * Persistent, clipped detail slot: wall chevron + name/mode column.
   *
   * The slot ALWAYS exists (mounted from the first frame) and only its width /
   * opacity animate, so expanding and collapsing never tear down a subtree.
   * Its inner content keeps a FIXED width, so the text does not reflow while
   * the slot is being revealed (that reflow was the visible "pop").
   */
  @Builder
  private pillDetailSlot() {
    Row() {
      Row({ space: PILL_CHEVRON_GAP_VP }) {
        if (this.dockSide === PILL_SIDE_LEFT) {
          this.wallChevron()
          this.pillTextColumn()
        } else {
          this.pillTextColumn()
          this.wallChevron()
        }
      }
      .width(this.detailContentVp())
      .alignItems(VerticalAlign.Center)
      // Hug the badge: no hollow gap between the label and the inward badge.
      .justifyContent(this.dockSide === PILL_SIDE_LEFT ? FlexAlign.End : FlexAlign.Start)
    }
    .width(this.expanded ? this.detailContentVp() + PILL_DETAIL_GAP_VP : 0)
    // Match the collapsed capsule's inner box so the invisible slot can never
    // overflow (and stretch) the compact handle.
    .height(this.expanded ? PILL_EXPANDED_HEIGHT_VP : PILL_COLLAPSED_HEIGHT_VP)
    .padding(this.detailGapPadding())
    .opacity(this.expanded ? 1 : 0)
    .clip(true)
    .alignItems(VerticalAlign.Center)
  }

  /**
   * The 8vp breathing gap sits between the detail slot and the badge, so it
   * lives on the badge side of the slot and collapses to 0 when collapsed.
   */
  private detailGapPadding(): Padding {
    const gap: number = this.expanded ? PILL_DETAIL_GAP_VP : 0;
    if (this.dockSide === PILL_SIDE_LEFT) {
      const left: Padding = { right: gap };
      return left;
    }
    const right: Padding = { left: gap };
    return right;
  }

  build() {
    // ONE persistent capsule Row for BOTH states. The ringed badge is mounted
    // exactly once and simply glides as the detail slot reveals beside it, so
    // no subtree is created/destroyed during the expand/collapse animation
    // (the old `if (expanded) Row else Column` swapped subtrees and ArkUI
    // faded the new Row in — the left-docked white flash).
    //   right → [badge] [detail ❯] | wall
    //   left  → wall | [detail ❮] [badge]
    Row() {
      if (this.dockSide === PILL_SIDE_LEFT) {
        this.pillDetailSlot()
        this.badgeCircle()
      } else {
        this.badgeCircle()
        this.pillDetailSlot()
      }
    }
    .width(this.capsuleWidthVp())
    .height(this.expanded ? PILL_EXPANDED_HEIGHT_VP : PILL_COLLAPSED_HEIGHT_VP)
    .padding(this.capsulePadding())
    .alignItems(VerticalAlign.Center)
    .borderRadius(this.capsuleRadius())
    .backgroundColor(this.expanded ? this.pillSurfaceColor() : Color.Transparent)
    .position(this.dockPosition())
    .markAnchor(this.dockAnchor())
    .translate({ x: this.dragDxVp, y: 0 })
    .opacity(this.pillOpacity)
    .onTouch((event: TouchEvent) => { this.onPillTouch(event); })
    // 1st tap expands; 2nd tap opens the Control Hub. A drag's native click
    // is consumed so the manual touch path never competes with this fast tap.
    .onClick(() => {
      if (this.suppressNextClick) {
        this.suppressNextClick = false;
        return;
      }
      this.handleTap();
    })
    .accessibilityText(this.expanded
      ? '控制悬浮条已展开，当前 ' +
        formatPillLabel(this.activeProfileBadge, this.activeProfileName, this.isIncognito) +
        '，' + this.currentModeSubtitle() + '，再次点击打开控制中枢'
      : '控制悬浮条，当前 ' +
        formatPillLabel(this.activeProfileBadge, this.activeProfileName, this.isIncognito) +
        '，' + this.currentModeSubtitle() + '，点击展开')
  }
}
