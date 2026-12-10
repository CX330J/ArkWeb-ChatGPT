/**
 * DesignTokens.ets — HarmonyOS 7 Immersive Light-Sensing (沉浸光感) tokens.
 *
 * Shared palette, radii, spacing and motion for the floating edge capsule,
 * proxy control sheet, OAuth sheet and download dialog. Every value is a plain
 * string or number so all surfaces stay visually consistent in light and dark
 * mode and no feature file has to hard-code a colour.
 *
 * Motion follows the HarmonyOS 7 guidance: interactive state changes use the
 * responsive spring `curves.responsiveSpringMotion(0.32, 0.88)`, exposed here
 * through springMotion() so every animateTo call shares one rhythm.
 */

import { curves, UIContext } from '@kit.ArkUI';

/** Complete light/dark palette for the immersive light-sensing surfaces. */
export interface ThemePalette {
  /** Full-screen canvas behind the control sheet. */
  canvasBg: string;
  /** Opaque elevated surface (segmented active pill, badges). */
  elevatedBg: string;
  /** Translucent glass card fill. */
  glassCardBg: string;
  /** 1px hairline around glass cards. */
  glassBorder: string;
  /** Search / input / neutral chip fill. */
  inputBg: string;
  /** Primary text. */
  textPrimary: string;
  /** Secondary text. */
  textSecondary: string;
  /** Muted captions and idle glyphs. */
  textMuted: string;
  /** Emerald accent (running / success). */
  accent: string;
  /** Translucent emerald for selected fills. */
  accentSoft: string;
  /** Amber warning (starting / stopping / medium latency). */
  warning: string;
  /** Coral danger (error / timeout / high latency). */
  danger: string;
  /** Neutral idle tone. */
  idle: string;
}

/** OLED-black dark palette. */
const DARK_PALETTE: ThemePalette = {
  canvasBg: '#000000',
  elevatedBg: '#111418',
  glassCardBg: '#D91A1F24',
  glassBorder: '#1FFFFFFF',
  inputBg: '#1C2229',
  textPrimary: '#F4F6F8',
  textSecondary: '#94A3B8',
  textMuted: '#64748B',
  accent: '#10B981',
  accentSoft: '#2410B981',
  warning: '#F59E0B',
  danger: '#F43F5E',
  idle: '#64748B'
};

/** Crisp light palette. */
const LIGHT_PALETTE: ThemePalette = {
  canvasBg: '#F4F6F9',
  elevatedBg: '#FFFFFF',
  glassCardBg: '#E6FFFFFF',
  glassBorder: '#140F172A',
  inputBg: '#EAEFF5',
  textPrimary: '#0F172A',
  textSecondary: '#475569',
  textMuted: '#94A3B8',
  accent: '#059669',
  accentSoft: '#1A059669',
  warning: '#D97706',
  danger: '#E11D48',
  idle: '#64748B'
};

/** Returns the complete palette for the requested colour mode. */
export function getThemePalette(isDark: boolean): ThemePalette {
  if (isDark) {
    return DARK_PALETTE;
  }
  return LIGHT_PALETTE;
}

/** Corner radii (vp). */
export const RADIUS_CARD: number = 20;
export const RADIUS_BUTTON: number = 14;
export const RADIUS_INPUT: number = 12;
export const RADIUS_CHIP: number = 10;
export const RADIUS_PILL: number = 999;

/** Spacing scale (vp). */
export const SPACE_XS: number = 4;
export const SPACE_SM: number = 8;
export const SPACE_MD: number = 12;
export const SPACE_LG: number = 16;
export const SPACE_XL: number = 20;

/** Official HarmonyOS 7 responsive spring for interactive state changes. */
export function springMotion(): curves.ICurve {
  return curves.responsiveSpringMotion(0.32, 0.88);
}

/** Runs a state change with the shared responsive spring. */
export function animateSpring(uiContext: UIContext, action: () => void): void {
  uiContext.animateTo({ curve: springMotion() }, action);
}

/**
 * Colour-coded latency tone:
 *   < 150ms emerald, < 350ms amber, >= 350ms coral, timeout coral,
 *   unknown muted.
 */
export function latencyTone(delay: number | undefined, palette: ThemePalette): string {
  if (delay === undefined) {
    return palette.textMuted;
  }
  if (delay < 0) {
    return palette.danger;
  }
  if (delay < 150) {
    return palette.accent;
  }
  if (delay < 350) {
    return palette.warning;
  }
  return palette.danger;
}

/** Soft translucent background matching latencyTone(). */
export function latencySoftTone(delay: number | undefined, isDark: boolean): string {
  if (delay === undefined) {
    return isDark ? '#1C2229' : '#EAEFF5';
  }
  if (delay < 0) {
    return isDark ? '#2EF43F5E' : '#1AE11D48';
  }
  if (delay < 150) {
    return isDark ? '#2410B981' : '#1A059669';
  }
  if (delay < 350) {
    return isDark ? '#26F59E0B' : '#1AD97706';
  }
  return isDark ? '#2EF43F5E' : '#1AE11D48';
}
