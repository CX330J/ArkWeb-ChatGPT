/**
 * DesignTokens.ets — shared pragmatic design tokens (Phase 2C Gemini UI).
 *
 * Clean HarmonyOS system-inspired light/dark palette plus spacing, radius and
 * typography scales. No flashy effects: high contrast, crisp readability,
 * generous touch targets. Pure helpers only (no UI state) so unit tests and
 * sibling workers can import them without pulling in components.
 */
import { curves } from '@kit.ArkUI';
import { FRAME_RATE_120HZ } from '../../core/performance/FrameRateHelper';
import { ProxyRuntimeState } from '../../contracts/ProxyContracts';

/** Complete light/dark palette for all Muse shell surfaces. */
export interface Palette {
  bgPage: string;
  bgCard: string;
  bgElevated: string;
  border: string;
  textPrimary: string;
  textSecondary: string;
  /** 11–12sp caption/hint text — guaranteed >= 4.5:1 WCAG AA contrast. */
  textTertiary: string;
  textMuted: string;
  accent: string;
  /**
   * Accent fill for WHITE text/icons. `accent` is tuned for accent-on-surface
   * (links, borders, glyphs) and is too light behind white ink in dark mode;
   * `accentSolid` is the AA-safe solid-button/chip fill (>= 4.5:1 vs #FFFFFF).
   */
  accentSolid: string;
  success: string;
  warning: string;
  danger: string;
  pillBg: string;
}

const LIGHT_PALETTE: Palette = {
  bgPage: '#F4F5F7',
  bgCard: '#FFFFFF',
  bgElevated: '#EEF0F4',
  border: '#E2E6EC',
  textPrimary: '#111827',
  textSecondary: '#4B5563',
  // #9CA3AF on white is only ~2.5:1; #5B6472 reaches ~6:1 so every 11sp
  // caption stays readable in sunlight and at 1.2x font scale.
  textTertiary: '#5B6472',
  // Placeholder text is real text (not a disabled state): needs AA on white.
  // #8B95A5 measured 3.03:1; #5B6472 reaches 5.98:1 on white / 5.48 on page.
  textMuted: '#5B6472',
  accent: '#0A59F7',
  accentSolid: '#0A59F7',
  // Status glyphs sit on white cards: #16A34A was 3.30:1. #166534 = 7.13:1.
  success: '#166534',
  // #D97706 was 3.19:1 on white; #92400E = 7.09:1.
  warning: '#92400E',
  // #DC2626 on dangerSoft / chipRest measured ~4.2:1; #B91C1C clears AA.
  danger: '#B91C1C',
  pillBg: '#FAFFFFFF'
};

const DARK_PALETTE: Palette = {
  bgPage: '#111317',
  bgCard: '#1B1E24',
  bgElevated: '#252932',
  border: '#2E3440',
  textPrimary: '#F3F4F6',
  textSecondary: '#B0B8C5',
  // #6B7280 on the dark page is ~4.1:1; #9CA3AF reaches ~7.3:1.
  textTertiary: '#9CA3AF',
  // #7C8594 was 4.48:1 on the dark card; #9CA3AF = 6.58:1.
  textMuted: '#9CA3AF',
  accent: '#3B82F6',
  // White ink on #3B82F6 is only 3.68:1; #2563EB clears AA for solid fills.
  accentSolid: '#2563EB',
  success: '#22C55E',
  warning: '#F59E0B',
  // #EF4444 on the dark card measured 4.44:1; #F87171 = 6.04:1.
  danger: '#F87171',
  pillBg: '#F01F232B'
};

/** Returns the complete palette for the requested color mode. */
export function getPalette(isDark: boolean): Palette {
  if (isDark) {
    return DARK_PALETTE;
  }
  return LIGHT_PALETTE;
}

/** Spacing scale (vp). */
export const SPACE_XS: number = 4;
export const SPACE_SM: number = 8;
export const SPACE_MD: number = 12;
export const SPACE_LG: number = 16;

/** Corner radius scale (vp). */
export const RADIUS_SM: number = 8;
export const RADIUS_MD: number = 12;
export const RADIUS_LG: number = 16;
export const RADIUS_PILL: number = 999;

/** Shared timing for drawer layout, content and the disclosure arrow. */
export const DROPDOWN_ANIM_MS: number = 180;
export const DROPDOWN_SLIDE_Y_VP: number = -8;

export function dropdownAnimation(): AnimateParam {
  const options: AnimateParam = {
    duration: DROPDOWN_ANIM_MS,
    curve: curves.responsiveSpringMotion(0.3, 0.9),
    expectedFrameRateRange: FRAME_RATE_120HZ
  };
  return options;
}

export function dropdownExpandTransition(): TransitionEffect {
  return TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: DROPDOWN_SLIDE_Y_VP }))
    .animation(dropdownAnimation());
}

/** Unified HarmonyOS 7 card radius (vp) shared by all three tabs. */
export const CARD_RADIUS: number = 14;
/** Hairline card border width (vp) — crisp in both light and dark mode. */
export const CARD_BORDER: number = 0.5;

export const CARD_PADDING: number = 12;
export const CARD_GAP: number = 10;
export const CONTROL_RADIUS: number = 10;
export const FIELD_HEIGHT: number = 40;
export const SEGMENT_BAR_HEIGHT: number = 38;

/** Capsule typography (fp). Keep button roles independent of prose and headings. */
export const TITLE_SHEET: number = 18;
export const TITLE_SECTION: number = 15;
export const TITLE_ROW: number = 14;
export const BODY: number = 13;
export const BUTTON_PRIMARY: number = 14;
export const BUTTON_COMPACT: number = 12;
export const CAPTION: number = 12;
export const BADGE: number = 11;
export const SEGMENT_LABEL: number = 13;
export const FONT_ICON: number = 16;

/** Visual button metrics (vp). Hit regions can extend beyond compact controls. */
export const BUTTON_PRIMARY_HEIGHT: number = 40;
export const BUTTON_PRIMARY_RADIUS: number = 11;
export const BUTTON_PRIMARY_PADDING: number = 14;
export const BUTTON_COMPACT_HEIGHT: number = 32;
export const BUTTON_COMPACT_RADIUS: number = 9;
export const BUTTON_COMPACT_PADDING: number = 8;
export const PRIMARY_INSETS: Padding = { left: BUTTON_PRIMARY_PADDING, right: BUTTON_PRIMARY_PADDING };
export const COMPACT_INSETS: Padding = { left: BUTTON_COMPACT_PADDING, right: BUTTON_COMPACT_PADDING };

/** The six canonical sizes, smallest → largest. */
export const TYPOGRAPHY_SCALE: Array<number> = [
  BADGE, CAPTION, BODY, TITLE_ROW, TITLE_SECTION, TITLE_SHEET
];

/** True when `size` is one of the six canonical font sizes. */
export function isCanonicalFontSize(size: number): boolean {
  return TYPOGRAPHY_SCALE.indexOf(size) >= 0;
}

/**
 * Tier index of a font size (0 = badge … 5 = sheet); -1 when the size is
 * not part of the canonical scale (i.e. an ad-hoc value that should be fixed).
 */
export function fontTierIndex(size: number): number {
  return TYPOGRAPHY_SCALE.indexOf(size);
}

/** Font weight helpers. */
export const WEIGHT_REGULAR: number = 400;
export const WEIGHT_MEDIUM: number = 500;
export const WEIGHT_SEMI: number = 600;
export const WEIGHT_BOLD: number = 700;

/** Keep the placeholder and typed text at the same size and weight. */
export const FIELD_PLACEHOLDER: Font = { size: BODY, weight: WEIGHT_REGULAR };

/** Semantic color for a proxy runtime state, adapted to color mode. */
export function proxyStateColor(state: ProxyRuntimeState, isDark: boolean): string {
  const palette: Palette = getPalette(isDark);
  if (state === ProxyRuntimeState.RUNNING) {
    return palette.success;
  }
  if (state === ProxyRuntimeState.STARTING || state === ProxyRuntimeState.STOPPING) {
    return palette.warning;
  }
  if (state === ProxyRuntimeState.ERROR) {
    return palette.danger;
  }
  return palette.textMuted;
}

/** Compact Chinese label for a proxy runtime state. */
export function proxyStateLabel(state: ProxyRuntimeState): string {
  if (state === ProxyRuntimeState.RUNNING) {
    return '运行中';
  }
  if (state === ProxyRuntimeState.STARTING) {
    return '启动中';
  }
  if (state === ProxyRuntimeState.STOPPING) {
    return '停止中';
  }
  if (state === ProxyRuntimeState.ERROR) {
    return '异常';
  }
  return '未开启';
}
