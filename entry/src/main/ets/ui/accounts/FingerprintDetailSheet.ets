/**
 * FingerprintDetailSheet.ets — HarmonyOS 7 mobile-US fingerprint editor.
 *
 * The sheet ALWAYS stays in Mobile Browser mode (isMobile === true) while
 * letting the user freely pick the language/locale (en-US / zh-CN / zh-TW)
 * and any supported timezone (7 US zones + Asia/Shanghai, Asia/Hong_Kong,
 * Asia/Taipei at UTC+8), alongside the other fingerprint parameters that are
 * ACTUALLY enforced at runtime:
 *
 *   web/MuseWebHost.ets
 *     - setCustomUserAgent(userAgent)
 *     - setUserAgentMetadata(userAgent, {brands, fullVersion, mobile, model,
 *       platformVersion})  ← Sec-CH-UA + UA-CH hints
 *     - Accept-Language request header (acceptLanguage)
 *   fingerprint/FingerprintScriptBuilder.ets (document-start JS injection)
 *     - navigator.userAgent / platform / vendor / languages / maxTouchPoints
 *     - hardwareConcurrency, deviceMemory, userAgentData + getHighEntropyValues
 *     - screen.width/height, devicePixelRatio
 *     - Date.getTimezoneOffset + Intl.DateTimeFormat (timezone + offset + DST)
 *     - WebGL vendor/renderer (gated by webglNoiseEnabled) + readPixels noise
 *     - Canvas 2D / Audio / ClientRects noise, WebRTC relay-only guard,
 *       window.chrome shim (hideWebViewArtifacts), seeded PRNG (seed)
 *
 * Audit note: `buildId` is stored but never reaches the UA or the injected
 * script, so it is NOT shown as an editable control — it is preserved
 * verbatim from the profile on save.
 *
 * Reactivity note: a @Builder receiving a changing by-value parameter inside
 * a static-key ForEach never re-renders on device. Every dynamic chip/toggle
 * here therefore reads `this.*` state directly and uses a selection-aware
 * ForEach key.
 */
import { curves } from '@kit.ArkUI';
import {
  MobileDevicePreset,
  MobileUsFingerprint,
  MuseAccountProfile,
  SecChBrandVersion,
  UsTimezoneId
} from '../../contracts/ProfileContracts';
import {
  FINGERPRINT_LOCALE_PRESETS,
  FingerprintLocaleInfo,
  getFingerprintLocaleInfo,
  getUsTimezoneInfo,
  getUsTimezoneOffsetMinutes,
  isFingerprintLocaleId
} from '../../fingerprint/UsPersonaPresets';
import {
  animateAt120Hz,
  DisplaySync120HzBooster
} from '../../core/performance/FrameRateHelper';
import { readableForegroundOn } from '../proxy/ProxyUiModels';
import {
  DropdownLabel,
  TOGGLE_VISUAL_HEIGHT,
  touchBandHeight,
  touchBandOffsetY
} from '../proxy/ProxyUiWidgets';
import {
  DROPDOWN_ANIM_MS,
  dropdownExpandTransition,
  Palette,
  getPalette,
  SPACE_XS,
  SPACE_SM,
  SPACE_MD,
  SPACE_LG,
  RADIUS_MD,
  RADIUS_PILL,
  CARD_RADIUS,
  CARD_BORDER,
  CARD_PADDING,
  CARD_GAP,
  CONTROL_RADIUS,
  FIELD_HEIGHT,
  FIELD_PLACEHOLDER,
  TITLE_SHEET,
  TITLE_SECTION,
  TITLE_ROW,
  BODY,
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
  WEIGHT_SEMI,
  WEIGHT_BOLD
} from '../theme/DesignTokens';

/** Result of validating a Mobile US fingerprint draft. */
export interface MobileDraftValidation {
  /** True when no blocking errors remain (warnings do not block). */
  isValid: boolean;
  /** Blocking problems that must be fixed before save. */
  errors: Array<string>;
  /** Non-blocking hints (e.g. suspicious custom User-Agent). */
  warnings: Array<string>;
  /** Draft copy with numbers clamped into legal ranges and US fields forced. */
  normalized: MobileUsFingerprint;
}

/** Clamp a numeric value into [minValue, maxValue]. */
export function clampNumberInRange(value: number, minValue: number, maxValue: number): number {
  let safeValue: number = value;
  if (!isFinite(safeValue)) {
    return minValue;
  }
  if (safeValue < minValue) {
    return minValue;
  }
  if (safeValue > maxValue) {
    return maxValue;
  }
  return safeValue;
}

const SCREEN_WIDTH_MIN: number = 320;
const SCREEN_WIDTH_MAX: number = 540;
const SCREEN_HEIGHT_MIN: number = 600;
const SCREEN_HEIGHT_MAX: number = 1200;
const DPR_MIN: number = 1.5;
const DPR_MAX: number = 4.5;
const CORES_MIN: number = 2;
const CORES_MAX: number = 16;
const MEMORY_MIN: number = 2;
const MEMORY_MAX: number = 16;
const TOUCH_MIN: number = 5;
const TOUCH_MAX: number = 10;

/**
 * Chrome full version must be dotted numeric (`131.0`, `131.0.6778`,
 * `131.0.6778.81`) — arbitrary text would leak into the UA and Sec-CH-UA
 * brands verbatim.
 */
const CHROME_FULL_VERSION_PATTERN: RegExp = new RegExp('^\\d+(\\.\\d+){1,3}$');

/** 120 Hz interpolation windows for chips and the advanced drawer. */
const CHIP_ANIM_MS: number = 140;

/** Hardware segmented-picker option sets (all real navigator values). */
const CORES_OPTIONS: Array<number> = [4, 6, 8, 12];
const MEMORY_OPTIONS: Array<number> = [4, 6, 8, 12];
const TOUCH_OPTIONS: Array<number> = [5, 10];

/** The closed set of timezones offered by the chip selector (US + China). */
const TIMEZONE_OPTIONS: Array<UsTimezoneId> = [
  'America/New_York',
  'America/Los_Angeles',
  'America/Chicago',
  'America/Denver',
  'America/Phoenix',
  'America/Anchorage',
  'Pacific/Honolulu',
  'Asia/Shanghai',
  'Asia/Hong_Kong',
  'Asia/Taipei'
];

/** Short Chinese city name for a timezone id ('纽约', '北京/上海', ...). */
function timezoneCityLabel(tz: UsTimezoneId): string {
  if (tz === 'America/New_York') {
    return '纽约';
  }
  if (tz === 'America/Los_Angeles') {
    return '洛杉矶';
  }
  if (tz === 'America/Chicago') {
    return '芝加哥';
  }
  if (tz === 'America/Denver') {
    return '丹佛';
  }
  if (tz === 'America/Phoenix') {
    return '凤凰城';
  }
  if (tz === 'America/Anchorage') {
    return '安克雷奇';
  }
  if (tz === 'Pacific/Honolulu') {
    return '檀香山';
  }
  if (tz === 'Asia/Shanghai') {
    return '北京/上海';
  }
  if (tz === 'Asia/Hong_Kong') {
    return '香港';
  }
  return '台北';
}

/**
 * UTC offset label for a getTimezoneOffset() minute value (positive = west
 * of UTC), e.g. 300 -> 'UTC-5', 600 -> 'UTC-10', -480 -> 'UTC+8'.
 */
function timezoneUtcLabel(tz: UsTimezoneId): string {
  const minutesWest: number = getUsTimezoneOffsetMinutes(tz);
  if (minutesWest < 0) {
    return 'UTC+' + Math.floor(-minutesWest / 60).toString();
  }
  return 'UTC-' + Math.floor(minutesWest / 60).toString();
}

/**
 * True when the draft persona reads as a Chinese one: a zh-CN / zh-TW locale
 * OR one of the three UTC+8 Chinese timezones. This drives the dynamic sheet
 * title + header badge so a Chinese profile is never mislabelled "美区".
 */
export function isChineseFingerprintPersona(locale: string, timezone: string): boolean {
  if (locale === 'zh-CN' || locale === 'zh-TW') {
    return true;
  }
  return timezone === 'Asia/Shanghai' || timezone === 'Asia/Hong_Kong'
    || timezone === 'Asia/Taipei';
}

/** Dynamic sheet title: Chinese persona → '移动指纹详情', else US label. */
export function fingerprintSheetTitle(locale: string, timezone: string): string {
  if (isChineseFingerprintPersona(locale, timezone)) {
    return '移动指纹详情';
  }
  return '美区移动指纹详情';
}

/** Dynamic header badge: Chinese persona drops the misleading '强制美区'. */
export function fingerprintSheetBadge(locale: string, timezone: string): string {
  if (isChineseFingerprintPersona(locale, timezone)) {
    return '移动端指纹 · 不可切桌面';
  }
  return '强制美区移动端 · 不可切桌面';
}

/**
 * Concise one-row chip label for a locale id. The full BCP-47 tag stays in
 * the chip's accessibility text; the visible label is short enough that all
 * three chips fit a single 360–420vp row without clipping 繁體中文.
 */
export function fingerprintLocaleChipLabel(localeId: string): string {
  if (localeId === 'en-US') {
    return 'English';
  }
  if (localeId === 'zh-CN') {
    return '简体中文';
  }
  if (localeId === 'zh-TW') {
    return '繁體中文';
  }
  return getFingerprintLocaleInfo(localeId).displayLabel;
}

/**
 * Validates a mobile fingerprint draft. Pure function: never mutates the
 * input. Enforces mobile invariants (isMobile true, supported locale,
 * supported timezone), range-checks screen/hardware numbers, and warns when
 * a custom User-Agent drops the Mobile marker or leaks ArkWeb/OpenHarmony
 * markers. `normalized` always carries clamped numbers, derived language
 * fields, and a timezone offset derived from the selected zone id.
 */
export function validateMobileFingerprintDraft(draft: MobileUsFingerprint): MobileDraftValidation {
  const errors: Array<string> = [];
  const warnings: Array<string> = [];

  // --- Hard mobile invariants ---
  if (draft.isMobile !== true) {
    errors.push('指纹必须保持移动端模式（isMobile = true）');
  }
  if (!isFingerprintLocaleId(draft.locale)) {
    errors.push('locale 必须为支持的语言（en-US / zh-CN / zh-TW）');
  }
  let timezoneSupported: boolean = false;
  for (const tz of TIMEZONE_OPTIONS) {
    if (draft.timezone === tz) {
      timezoneSupported = true;
      break;
    }
  }
  if (!timezoneSupported) {
    errors.push('时区必须为支持的时区（美区或中国 UTC+8）');
  }

  // --- Screen / hardware ranges ---
  if (draft.screenWidth < SCREEN_WIDTH_MIN || draft.screenWidth > SCREEN_WIDTH_MAX) {
    errors.push('屏幕宽度需在 ' + SCREEN_WIDTH_MIN.toString() + '-' + SCREEN_WIDTH_MAX.toString() + ' 之间');
  }
  if (draft.screenHeight < SCREEN_HEIGHT_MIN || draft.screenHeight > SCREEN_HEIGHT_MAX) {
    errors.push('屏幕高度需在 ' + SCREEN_HEIGHT_MIN.toString() + '-' + SCREEN_HEIGHT_MAX.toString() + ' 之间');
  }
  if (draft.devicePixelRatio < DPR_MIN || draft.devicePixelRatio > DPR_MAX) {
    errors.push('设备像素比需在 ' + DPR_MIN.toString() + '-' + DPR_MAX.toString() + ' 之间');
  }
  if (draft.hardwareConcurrency < CORES_MIN || draft.hardwareConcurrency > CORES_MAX) {
    errors.push('CPU 核心数需在 ' + CORES_MIN.toString() + '-' + CORES_MAX.toString() + ' 之间');
  }
  if (draft.deviceMemory < MEMORY_MIN || draft.deviceMemory > MEMORY_MAX) {
    errors.push('设备内存需在 ' + MEMORY_MIN.toString() + '-' + MEMORY_MAX.toString() + ' 之间');
  }
  if (draft.maxTouchPoints < TOUCH_MIN || draft.maxTouchPoints > TOUCH_MAX) {
    errors.push('最大触点数需在 ' + TOUCH_MIN.toString() + '-' + TOUCH_MAX.toString() + ' 之间');
  }
  if (draft.chromeMajor < 90 || draft.chromeMajor > 200) {
    errors.push('Chrome 主版本号异常');
  }
  if (draft.chromeFullVersion.trim() === '') {
    errors.push('Chrome 完整版本不能为空');
  } else if (!CHROME_FULL_VERSION_PATTERN.test(draft.chromeFullVersion.trim())) {
    errors.push('Chrome 完整版本需为点分数字（例如 131.0.6778.81）');
  }
  if (draft.seed < 0 || !isFinite(draft.seed)) {
    errors.push('噪声种子需为非负整数');
  }
  if (draft.deviceModel.trim() === '') {
    errors.push('机型名称不能为空');
  }

  // --- User-Agent sanity warnings (non-blocking) ---
  if (draft.userAgent.indexOf('Mobile') < 0) {
    warnings.push('自定义 UA 缺少 Mobile 标识，可能被网站判定为桌面浏览器');
  }
  if (draft.userAgent.indexOf('ArkWeb') >= 0 || draft.userAgent.indexOf('OpenHarmony') >= 0) {
    warnings.push('UA 包含 ArkWeb/OpenHarmony 特征，可能暴露鸿蒙运行环境');
  }
  if (draft.userAgent.trim() === '') {
    warnings.push('UA 为空，将回退为按机型自动同步');
  }

  // --- Normalized copy: clamped numbers + derived language fields ---
  const localeInfo: FingerprintLocaleInfo = getFingerprintLocaleInfo(draft.locale);
  const brandsCopy: Array<SecChBrandVersion> = [];
  for (const brand of draft.brands) {
    const brandCopy: SecChBrandVersion = {
      brand: brand.brand,
      majorVersion: brand.majorVersion,
      fullVersion: brand.fullVersion
    };
    brandsCopy.push(brandCopy);
  }
  const normalized: MobileUsFingerprint = {
    presetId: draft.presetId,
    deviceLabel: draft.deviceLabel.trim() === '' ? draft.deviceModel.trim() + ' (US)' : draft.deviceLabel,
    deviceModel: draft.deviceModel,
    androidVersion: draft.androidVersion,
    buildId: draft.buildId,
    chromeMajor: Math.round(clampNumberInRange(draft.chromeMajor, 90, 200)),
    chromeFullVersion: draft.chromeFullVersion,
    isMobile: true,
    userAgent: draft.userAgent,
    brands: brandsCopy,
    platform: draft.platform,
    platformVersion: draft.platformVersion,
    screenWidth: Math.round(clampNumberInRange(draft.screenWidth, SCREEN_WIDTH_MIN, SCREEN_WIDTH_MAX)),
    screenHeight: Math.round(clampNumberInRange(draft.screenHeight, SCREEN_HEIGHT_MIN, SCREEN_HEIGHT_MAX)),
    devicePixelRatio: clampNumberInRange(draft.devicePixelRatio, DPR_MIN, DPR_MAX),
    hardwareConcurrency: Math.round(clampNumberInRange(draft.hardwareConcurrency, CORES_MIN, CORES_MAX)),
    deviceMemory: Math.round(clampNumberInRange(draft.deviceMemory, MEMORY_MIN, MEMORY_MAX)),
    maxTouchPoints: Math.round(clampNumberInRange(draft.maxTouchPoints, TOUCH_MIN, TOUCH_MAX)),
    webglVendor: draft.webglVendor,
    webglRenderer: draft.webglRenderer,
    timezone: draft.timezone,
    // getTimezoneOffset() semantics: positive = west of UTC (NY = +300,
    // Beijing = -480). The injected script subtracts this from UTC, so it
    // MUST match the zone.
    timezoneOffsetMinutes: getUsTimezoneOffsetMinutes(draft.timezone),
    locale: localeInfo.id,
    languages: localeInfo.languages,
    acceptLanguage: localeInfo.acceptLanguage,
    seed: Math.round(clampNumberInRange(draft.seed, 0, 2147483647)),
    fingerprintHash: draft.fingerprintHash,
    canvasNoiseEnabled: draft.canvasNoiseEnabled,
    webglNoiseEnabled: draft.webglNoiseEnabled,
    audioNoiseEnabled: draft.audioNoiseEnabled,
    clientRectsNoiseEnabled: draft.clientRectsNoiseEnabled,
    webrtcProtectionEnabled: draft.webrtcProtectionEnabled,
    hideWebViewArtifacts: draft.hideWebViewArtifacts
  };

  const validation: MobileDraftValidation = {
    isValid: errors.length === 0,
    errors: errors,
    warnings: warnings,
    normalized: normalized
  };
  return validation;
}

/** Builds the mobile Chrome UA string for the given device fields. */
export function buildMobileUserAgent(androidVersion: string, deviceModel: string,
  chromeFullVersion: string): string {
  return 'Mozilla/5.0 (Linux; Android ' + androidVersion + '; ' + deviceModel + ') ' +
    'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/' + chromeFullVersion + ' Mobile Safari/537.36';
}

/** Live UA sanity warning text ('' when clean). */
export function uaWarningText(userAgent: string): string {
  if (userAgent.indexOf('ArkWeb') >= 0 || userAgent.indexOf('OpenHarmony') >= 0) {
    return 'UA 包含 ArkWeb/OpenHarmony 特征，可能暴露鸿蒙运行环境';
  }
  if (userAgent.indexOf('Mobile') < 0) {
    return 'UA 缺少 Mobile 标识，可能被判定为桌面浏览器';
  }
  return '';
}

@Component
export struct FingerprintDetailSheet {
  /**
   * The profile whose fingerprint is being edited. @Watch keeps the draft in
   * sync when the host re-targets the sheet at another account (M1 → M2).
   */
  @Prop @Watch('syncFromProfile') profile: MuseAccountProfile = placeholderSheetProfile();
  /** Built-in US mobile device presets for the quick switcher. */
  @Prop presets: Array<MobileDevicePreset> = [];
  /** Current color mode. */
  @Prop isDark: boolean = false;

  /** Called with the validated + normalized fingerprint on save. */
  onSave: (updated: MobileUsFingerprint) => void = (updated: MobileUsFingerprint): void => {
  };
  /** Called for a fully random new US fingerprint. */
  onRandomize: () => void = (): void => {
  };
  /** Called to open the fingerprint self-test page. */
  onOpenSelfTest: () => void = (): void => {
  };
  /**
   * Retained for host compatibility. The sheet no longer draws its own close
   * button — the host's native bindSheet `showClose` ✕ + swipe-down dismiss
   * are the single close affordance, so the summary card has no duplicate `×`.
   */
  onCancel: () => void = (): void => {
  };

  // --- Draft fields (initialized from the profile) ---
  @State private draftPresetId: string = '';
  /** Persisted only (no runtime/render effect) — plain field, not @State. */
  private draftDeviceLabel: string = '';
  @State private draftDeviceModel: string = '';
  @State private draftAndroidVersion: string = '';
  /** Preserved verbatim on save; not exposed (no runtime effect). */
  private draftBuildId: string = '';
  @State private draftChromeMajor: number = 131;
  @State private draftChromeFullVersion: string = '';
  @State private draftUserAgent: string = '';
  /** Persisted only (no runtime/render effect) — plain field, not @State. */
  private draftPlatformVersion: string = '';
  @State private draftScreenWidthText: string = '';
  @State private draftScreenHeightText: string = '';
  @State private draftDprText: string = '';
  @State private draftHardwareConcurrency: number = 8;
  @State private draftDeviceMemory: number = 8;
  @State private draftMaxTouchPoints: number = 5;
  @State private draftWebglVendor: string = '';
  @State private draftWebglRenderer: string = '';
  @State private draftTimezone: UsTimezoneId = 'America/New_York';
  @State private draftLocale: string = 'en-US';
  @State private draftSeedText: string = '';
  @State private draftCanvasNoise: boolean = true;
  @State private draftWebglNoise: boolean = true;
  @State private draftAudioNoise: boolean = true;
  @State private draftClientRectsNoise: boolean = true;
  @State private draftWebrtcProtection: boolean = true;
  @State private draftHideWebView: boolean = true;
  @State private autoSyncUa: boolean = true;
  /** Advanced drawer (collapsed by default to keep the sheet calm). */
  @State private advancedExpanded: boolean = false;

  @State private saveErrors: Array<string> = [];

  /** Profile id whose fingerprint is currently loaded into the draft. */
  private syncedProfileId: string = '';

  /**
   * Holds the vsync pump at 120 Hz while the sheet scrolls; the idle timeout
   * relaxes it as soon as the finger lifts (same pattern as AccountTabView).
   */
  private scrollBooster: DisplaySync120HzBooster = new DisplaySync120HzBooster();

  /** True after unmount — stale animations must not mutate state. */
  private disposed: boolean = false;
  /** Monotonic lifecycle epoch guarding animation continuations. */
  private lifecycleEpoch: number = 0;

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
    // A reused/re-appeared instance gets a fresh pump after teardown.
    if (this.scrollBooster.isDisposed()) {
      this.scrollBooster = new DisplaySync120HzBooster();
    }
    this.loadDraftFromProfile();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
    this.scrollBooster.dispose();
  }

  /** Equality-guarded rendered @State writes. */
  private setDraftPresetId(value: string): void {
    if (this.draftPresetId !== value) {
      this.draftPresetId = value;
    }
  }

  private setDraftDeviceModel(value: string): void {
    if (this.draftDeviceModel !== value) {
      this.draftDeviceModel = value;
    }
  }

  private setDraftAndroidVersion(value: string): void {
    if (this.draftAndroidVersion !== value) {
      this.draftAndroidVersion = value;
    }
  }

  private setDraftChromeMajor(value: number): void {
    if (this.draftChromeMajor !== value) {
      this.draftChromeMajor = value;
    }
  }

  private setDraftChromeFullVersion(value: string): void {
    if (this.draftChromeFullVersion !== value) {
      this.draftChromeFullVersion = value;
    }
  }

  private setDraftUserAgent(value: string): void {
    if (this.draftUserAgent !== value) {
      this.draftUserAgent = value;
    }
  }

  private setDraftScreenWidthText(value: string): void {
    if (this.draftScreenWidthText !== value) {
      this.draftScreenWidthText = value;
    }
  }

  private setDraftScreenHeightText(value: string): void {
    if (this.draftScreenHeightText !== value) {
      this.draftScreenHeightText = value;
    }
  }

  private setDraftDprText(value: string): void {
    if (this.draftDprText !== value) {
      this.draftDprText = value;
    }
  }

  private setDraftHardwareConcurrency(value: number): void {
    if (this.draftHardwareConcurrency !== value) {
      this.draftHardwareConcurrency = value;
    }
  }

  private setDraftDeviceMemory(value: number): void {
    if (this.draftDeviceMemory !== value) {
      this.draftDeviceMemory = value;
    }
  }

  private setDraftMaxTouchPoints(value: number): void {
    if (this.draftMaxTouchPoints !== value) {
      this.draftMaxTouchPoints = value;
    }
  }

  private setDraftWebglVendor(value: string): void {
    if (this.draftWebglVendor !== value) {
      this.draftWebglVendor = value;
    }
  }

  private setDraftWebglRenderer(value: string): void {
    if (this.draftWebglRenderer !== value) {
      this.draftWebglRenderer = value;
    }
  }

  private setDraftTimezone(value: UsTimezoneId): void {
    if (this.draftTimezone !== value) {
      this.draftTimezone = value;
    }
  }

  private setDraftLocale(value: string): void {
    if (this.draftLocale !== value) {
      this.draftLocale = value;
    }
  }

  private setDraftSeedText(value: string): void {
    if (this.draftSeedText !== value) {
      this.draftSeedText = value;
    }
  }

  private setDraftCanvasNoise(value: boolean): void {
    if (this.draftCanvasNoise !== value) {
      this.draftCanvasNoise = value;
    }
  }

  private setDraftWebglNoise(value: boolean): void {
    if (this.draftWebglNoise !== value) {
      this.draftWebglNoise = value;
    }
  }

  private setDraftAudioNoise(value: boolean): void {
    if (this.draftAudioNoise !== value) {
      this.draftAudioNoise = value;
    }
  }

  private setDraftClientRectsNoise(value: boolean): void {
    if (this.draftClientRectsNoise !== value) {
      this.draftClientRectsNoise = value;
    }
  }

  private setDraftWebrtcProtection(value: boolean): void {
    if (this.draftWebrtcProtection !== value) {
      this.draftWebrtcProtection = value;
    }
  }

  private setDraftHideWebView(value: boolean): void {
    if (this.draftHideWebView !== value) {
      this.draftHideWebView = value;
    }
  }

  private setAutoSyncUa(value: boolean): void {
    if (this.autoSyncUa !== value) {
      this.autoSyncUa = value;
    }
  }

  private setAdvancedExpanded(value: boolean): void {
    if (this.advancedExpanded !== value) {
      this.advancedExpanded = value;
    }
  }

  private setSaveErrors(errors: Array<string>): void {
    if (this.saveErrors.length === errors.length) {
      let same: boolean = true;
      for (let i = 0; i < errors.length; i++) {
        if (this.saveErrors[i] !== errors[i]) {
          same = false;
          break;
        }
      }
      if (same) {
        return;
      }
    }
    this.saveErrors = errors.slice();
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
   * @Watch target: reloads the draft when the host re-targets the sheet at
   * another account (M1 → M2). Guarded by id so ordinary snapshot re-renders
   * of the same profile never clobber in-progress edits.
   */
  syncFromProfile(): void {
    if (this.profile.id === this.syncedProfileId) {
      return;
    }
    this.loadDraftFromProfile();
  }

  /** Loads every draft field from the bound profile. */
  private loadDraftFromProfile(): void {
    const fp: MobileUsFingerprint = this.profile.fingerprint;
    this.setDraftPresetId(fp.presetId);
    this.draftDeviceLabel = fp.deviceLabel;
    this.setDraftDeviceModel(fp.deviceModel);
    this.setDraftAndroidVersion(fp.androidVersion);
    this.draftBuildId = fp.buildId;
    this.setDraftChromeMajor(fp.chromeMajor);
    this.setDraftChromeFullVersion(fp.chromeFullVersion);
    this.setDraftUserAgent(fp.userAgent);
    this.draftPlatformVersion = fp.platformVersion;
    this.setDraftScreenWidthText(fp.screenWidth.toString());
    this.setDraftScreenHeightText(fp.screenHeight.toString());
    this.setDraftDprText(fp.devicePixelRatio.toString());
    this.setDraftHardwareConcurrency(fp.hardwareConcurrency);
    this.setDraftDeviceMemory(fp.deviceMemory);
    this.setDraftMaxTouchPoints(fp.maxTouchPoints);
    this.setDraftWebglVendor(fp.webglVendor);
    this.setDraftWebglRenderer(fp.webglRenderer);
    this.setDraftTimezone(fp.timezone);
    // Legacy/unknown tags fall back to en-US so the chip row always has a
    // selected option.
    this.setDraftLocale(isFingerprintLocaleId(fp.locale) ? fp.locale : 'en-US');
    this.setDraftSeedText(fp.seed.toString());
    this.setDraftCanvasNoise(fp.canvasNoiseEnabled);
    this.setDraftWebglNoise(fp.webglNoiseEnabled);
    this.setDraftAudioNoise(fp.audioNoiseEnabled);
    this.setDraftClientRectsNoise(fp.clientRectsNoiseEnabled);
    this.setDraftWebrtcProtection(fp.webrtcProtectionEnabled);
    this.setDraftHideWebView(fp.hideWebViewArtifacts);
    // A stored UA identical to the device-derived one means auto-sync was on.
    const derivedUa: string = buildMobileUserAgent(fp.androidVersion, fp.deviceModel,
      fp.chromeFullVersion);
    this.setAutoSyncUa(fp.userAgent.trim() === '' || fp.userAgent === derivedUa);
    this.setSaveErrors([]);
    this.syncedProfileId = this.profile.id;
  }

  private currentUaWarning(): string {
    return uaWarningText(this.draftUserAgent);
  }

  /** UA that the auto-sync mode will persist for the current device fields. */
  private autoUaPreview(): string {
    return buildMobileUserAgent(this.draftAndroidVersion, this.draftDeviceModel,
      this.draftChromeFullVersion);
  }

  private applyPreset(preset: MobileDevicePreset): void {
    this.setDraftPresetId(preset.id);
    this.draftDeviceLabel = preset.displayName + ' (US)';
    this.setDraftDeviceModel(preset.deviceModel);
    this.setDraftAndroidVersion(preset.androidVersion);
    this.draftBuildId = preset.buildId;
    this.setDraftChromeMajor(preset.chromeMajor);
    this.setDraftChromeFullVersion(preset.chromeFullVersion);
    this.draftPlatformVersion = preset.androidVersion + '.0.0';
    this.setDraftScreenWidthText(preset.screenWidth.toString());
    this.setDraftScreenHeightText(preset.screenHeight.toString());
    this.setDraftDprText(preset.devicePixelRatio.toString());
    this.setDraftHardwareConcurrency(preset.hardwareConcurrency);
    this.setDraftDeviceMemory(preset.deviceMemory);
    this.setDraftMaxTouchPoints(preset.maxTouchPoints);
    this.setDraftWebglVendor(preset.webglVendor);
    this.setDraftWebglRenderer(preset.webglRenderer);
    if (this.autoSyncUa) {
      this.setDraftUserAgent(buildMobileUserAgent(preset.androidVersion, preset.deviceModel,
        preset.chromeFullVersion));
    }
  }

  private syncUaFromDeviceFields(): void {
    if (this.autoSyncUa) {
      this.setDraftUserAgent(this.autoUaPreview());
    }
  }

  private parsePositiveInt(text: string, fallback: number): number {
    const parsed: number = Math.round(Number(text));
    if (!isFinite(parsed) || parsed < 0) {
      return fallback;
    }
    return parsed;
  }

  private parsePositiveFloat(text: string, fallback: number): number {
    const parsed: number = Number(text);
    if (!isFinite(parsed) || parsed < 0) {
      return fallback;
    }
    return parsed;
  }

  /** Mirrors chromeMajor from the typed full version so hints never drift. */
  private syncChromeMajorFromFullVersion(fullVersion: string): void {
    const majorParsed: number = Math.round(Number(fullVersion.split('.')[0]));
    if (isFinite(majorParsed) && majorParsed > 0) {
      this.setDraftChromeMajor(majorParsed);
    }
  }

  private buildDraft(): MobileUsFingerprint {
    const localeInfo: FingerprintLocaleInfo = getFingerprintLocaleInfo(this.draftLocale);
    const brands: Array<SecChBrandVersion> = [];
    const chromeBrand: SecChBrandVersion = {
      brand: 'Google Chrome',
      majorVersion: this.draftChromeMajor.toString(),
      fullVersion: this.draftChromeFullVersion
    };
    brands.push(chromeBrand);
    const chromiumBrand: SecChBrandVersion = {
      brand: 'Chromium',
      majorVersion: this.draftChromeMajor.toString(),
      fullVersion: this.draftChromeFullVersion
    };
    brands.push(chromiumBrand);

    const draft: MobileUsFingerprint = {
      presetId: this.draftPresetId,
      deviceLabel: this.draftDeviceLabel,
      deviceModel: this.draftDeviceModel,
      androidVersion: this.draftAndroidVersion,
      buildId: this.draftBuildId,
      chromeMajor: this.draftChromeMajor,
      chromeFullVersion: this.draftChromeFullVersion,
      isMobile: true,
      userAgent: this.autoSyncUa ? this.autoUaPreview() : this.draftUserAgent,
      brands: brands,
      platform: 'Android',
      platformVersion: this.draftPlatformVersion,
      screenWidth: this.parsePositiveInt(this.draftScreenWidthText, SCREEN_WIDTH_MIN),
      screenHeight: this.parsePositiveInt(this.draftScreenHeightText, SCREEN_HEIGHT_MIN),
      devicePixelRatio: this.parsePositiveFloat(this.draftDprText, DPR_MIN),
      hardwareConcurrency: this.draftHardwareConcurrency,
      deviceMemory: this.draftDeviceMemory,
      maxTouchPoints: this.draftMaxTouchPoints,
      webglVendor: this.draftWebglVendor,
      webglRenderer: this.draftWebglRenderer,
      timezone: this.draftTimezone,
      // Derived from the zone id so Date.getTimezoneOffset() always matches
      // Intl.DateTimeFormat().resolvedOptions().timeZone.
      timezoneOffsetMinutes: getUsTimezoneOffsetMinutes(this.draftTimezone),
      locale: localeInfo.id,
      languages: localeInfo.languages,
      acceptLanguage: localeInfo.acceptLanguage,
      seed: this.parsePositiveInt(this.draftSeedText, 1),
      fingerprintHash: this.profile.fingerprint.fingerprintHash,
      canvasNoiseEnabled: this.draftCanvasNoise,
      webglNoiseEnabled: this.draftWebglNoise,
      audioNoiseEnabled: this.draftAudioNoise,
      clientRectsNoiseEnabled: this.draftClientRectsNoise,
      webrtcProtectionEnabled: this.draftWebrtcProtection,
      hideWebViewArtifacts: this.draftHideWebView
    };
    return draft;
  }

  private trySave(): void {
    const draft: MobileUsFingerprint = this.buildDraft();
    const validation: MobileDraftValidation = validateMobileFingerprintDraft(draft);
    this.setSaveErrors(validation.errors);
    if (!validation.isValid) {
      return;
    }
    this.onSave(validation.normalized);
  }

  private randomizeSeed(): void {
    const nextSeed: number = Math.floor(Math.random() * 2147483000) + 1;
    this.setDraftSeedText(nextSeed.toString());
  }

  /**
   * 随机换机 discards the whole draft — confirm first so a stray tap can
   * never silently replace a carefully tuned fingerprint.
   */
  private confirmRandomize(): void {
    const params: AlertDialogParamWithButtons = {
      title: '随机换机',
      message: '将随机生成一套全新的美区设备指纹，当前未保存的修改会丢失。',
      autoCancel: true,
      primaryButton: {
        value: '取消',
        action: (): void => {
        }
      },
      secondaryButton: {
        value: '随机换机',
        fontColor: this.palette().accentSolid,
        action: (): void => {
          this.onRandomize();
        }
      }
    };
    this.getUIContext().showAlertDialog(params);
  }

  /** Live one-line model summary for the header card. */
  private summaryLine(): string {
    const model: string = this.draftDeviceModel.trim() === ''
      ? '未命名机型' : this.draftDeviceModel.trim();
    return model + ' · Android ' + this.draftAndroidVersion + ' · Chrome ' +
      this.draftChromeMajor.toString() + ' · ' + this.draftLocale + ' · ' +
      timezoneCityLabel(this.draftTimezone);
  }

  private hashPreview(): string {
    const hash: string = this.profile.fingerprint.fingerprintHash;
    if (hash.length >= 8) {
      return hash.slice(0, 8);
    }
    return hash.length > 0 ? hash : '--------';
  }

  // ---------- Builders (dynamic values always read this.* directly) ----------

  @Builder
  private cardHeader(titleText: string, hintText: string) {
    Row() {
      Text(titleText)
        .fontSize(TITLE_SECTION)
        .fontWeight(WEIGHT_SEMI)
        .fontColor(this.palette().textPrimary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      if (hintText !== '') {
        Text(hintText)
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.palette().textTertiary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ left: SPACE_SM })
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private fieldLabel(labelText: string) {
    Text(labelText)
      .fontSize(TITLE_ROW)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(this.palette().textSecondary)
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .margin({ bottom: SPACE_XS })
  }

  @Builder
  private summaryCard() {
    Column() {
      // The host's native bindSheet header renders the persona-aware title
      // via fingerprintSheetTitle(...) (Index.ets), so no duplicate title
      // line is drawn here.
      Row() {
        Text(this.profile.badgeText)
          .fontSize(BADGE)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(readableForegroundOn(this.profile.accentColor))
          .textAlign(TextAlign.Center)
          .width(32)
          .height(32)
          .borderRadius(16)
          .backgroundColor(this.profile.accentColor)
          .accessibilityText('账号徽标 ' + this.profile.badgeText)

        Column() {
          Text(this.profile.name)
            .fontSize(TITLE_SHEET)
            .fontWeight(WEIGHT_BOLD)
            .fontColor(this.palette().textPrimary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.summaryLine())
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(this.palette().textSecondary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 1 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        .margin({ left: SPACE_MD })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Row() {
        Text('FP #' + this.hashPreview())
          .fontSize(BADGE)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textSecondary)
        Text(fingerprintSheetBadge(this.draftLocale, this.draftTimezone))
          .fontSize(BADGE)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textTertiary)
          .margin({ left: SPACE_SM })
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 5, bottom: 5 })
      .borderRadius(RADIUS_PILL)
      .backgroundColor(this.palette().bgElevated)
      .margin({ top: CARD_GAP })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(CARD_PADDING)
    .backgroundColor(this.palette().bgCard)
    .border({ width: CARD_BORDER, color: this.palette().border })
    .borderRadius(CARD_RADIUS)
  }

  @Builder
  private presetCard() {
    Column() {
      this.cardHeader('机型预设', '点按填充，仍可继续微调')
      Scroll() {
        Row({ space: SPACE_SM }) {
          ForEach(this.presets, (preset: MobileDevicePreset) => {
            Row() {
              Text(preset.displayName)
                .fontSize(BUTTON_COMPACT)
                .fontWeight(WEIGHT_MEDIUM)
                // Ink follows the selected fill so the chip stays AA.
                .fontColor(this.draftPresetId === preset.id
                  ? readableForegroundOn(this.palette().accentSolid) : this.palette().textSecondary)
                .maxLines(1)
            }
            .height(BUTTON_COMPACT_HEIGHT)
            .padding(COMPACT_INSETS)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .backgroundColor(this.draftPresetId === preset.id
              ? this.palette().accentSolid : this.palette().bgElevated)
            .border({
              width: CARD_BORDER,
              radius: BUTTON_COMPACT_RADIUS,
              color: this.draftPresetId === preset.id
                ? this.palette().accent : this.palette().border
            })
            // Touch-down feedback precedes the multi-field preset apply.
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            // Dense 32vp chip keeps its look; the tap band reaches 36vp.
            .responseRegion({
              x: 0,
              y: touchBandOffsetY(BUTTON_COMPACT_HEIGHT),
              width: '100%',
              height: touchBandHeight(BUTTON_COMPACT_HEIGHT)
            })
            .onClick((): void => {
              this.animateGuarded(CHIP_ANIM_MS, (): void => {
                this.applyPreset(preset);
              });
            })
            .accessibilityText('机型预设 ' + preset.displayName)
          }, (preset: MobileDevicePreset) => {
            return preset.id + (this.draftPresetId === preset.id ? '_1' : '_0');
          })
        }
        .padding({ top: 1, bottom: 1 })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
      .margin({ top: CARD_GAP })
      .align(Alignment.Start)
    }
    .width('100%')
    .padding(CARD_PADDING)
    .backgroundColor(this.palette().bgCard)
    .border({ width: CARD_BORDER, color: this.palette().border })
    .borderRadius(CARD_RADIUS)
  }

  @Builder
  private identityCard() {
    Column() {
      this.cardHeader('核心身份与时区', '')

      // --- 机型名称 + Android 版本: compact two-column row ---
      Row({ space: SPACE_SM }) {
        Column() {
          this.fieldLabel('机型名称')
          TextInput({ text: this.draftDeviceModel, placeholder: '例如 Pixel 9 Pro' })
            .fontSize(BODY)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(this.palette().textPrimary)
            .placeholderFont(FIELD_PLACEHOLDER)
            .placeholderColor(this.palette().textMuted)
            .backgroundColor(this.palette().bgElevated)
            .border({ width: CARD_BORDER, color: this.palette().border })
            .borderRadius(CONTROL_RADIUS)
            .height(FIELD_HEIGHT)
            .padding({ left: SPACE_MD, right: SPACE_MD })
            .onChange((value: string): void => {
              // Manual edit → the draft no longer matches the preset chip.
              this.setDraftPresetId('');
              this.setDraftDeviceModel(value);
              this.draftDeviceLabel = value.trim() === '' ? '' : value.trim() + ' (US)';
              this.syncUaFromDeviceFields();
            })
            .accessibilityText('机型名称 deviceModel')
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Column() {
          this.fieldLabel('Android 版本')
          TextInput({ text: this.draftAndroidVersion, placeholder: '例如 15' })
            .fontSize(BODY)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(this.palette().textPrimary)
            .placeholderFont(FIELD_PLACEHOLDER)
            .placeholderColor(this.palette().textMuted)
            .backgroundColor(this.palette().bgElevated)
            .border({ width: CARD_BORDER, color: this.palette().border })
            .borderRadius(CONTROL_RADIUS)
            .height(FIELD_HEIGHT)
            .padding({ left: SPACE_MD, right: SPACE_MD })
            .onChange((value: string): void => {
              this.setDraftPresetId('');
              this.setDraftAndroidVersion(value);
              this.draftPlatformVersion = value + '.0.0';
              this.syncUaFromDeviceFields();
            })
            .accessibilityText('Android 版本')
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')
      .margin({ top: CARD_GAP })
      .alignItems(VerticalAlign.Bottom)

      // --- Timezone: horizontal scrollable chip strip (never overflows) ---
      Column() {
        this.fieldLabel('时区')
        Scroll() {
          Row({ space: 6 }) {
            ForEach(TIMEZONE_OPTIONS, (tz: UsTimezoneId) => {
              Row() {
                Text(timezoneCityLabel(tz) + ' · ' + timezoneUtcLabel(tz))
                  .fontSize(BUTTON_COMPACT)
                  .fontWeight(WEIGHT_MEDIUM)
                  // Ink follows the selected fill so the chip stays AA.
                  .fontColor(this.draftTimezone === tz
                    ? readableForegroundOn(this.palette().accentSolid) : this.palette().textSecondary)
                  .maxLines(1)
              }
              .height(BUTTON_COMPACT_HEIGHT)
              .padding(COMPACT_INSETS)
              .borderRadius(BUTTON_COMPACT_RADIUS)
              .backgroundColor(this.draftTimezone === tz
                ? this.palette().accentSolid : this.palette().bgElevated)
              .border({
                width: CARD_BORDER,
                radius: BUTTON_COMPACT_RADIUS,
                color: this.draftTimezone === tz ? this.palette().accent : this.palette().border
              })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              // Dense 32vp chip keeps its look; the tap band reaches 36vp.
              .responseRegion({
                x: 0,
                y: touchBandOffsetY(BUTTON_COMPACT_HEIGHT),
                width: '100%',
                height: touchBandHeight(BUTTON_COMPACT_HEIGHT)
              })
              .onClick((): void => {
                this.animateGuarded(CHIP_ANIM_MS, (): void => {
                  this.setDraftTimezone(tz);
                });
              })
              .accessibilityText('时区 ' + timezoneCityLabel(tz))
            }, (tz: UsTimezoneId) => {
              return tz + (this.draftTimezone === tz ? '_1' : '_0');
            })
          }
          .padding({ top: 1, bottom: 1 })
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')
        .align(Alignment.Start)
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      .margin({ top: CARD_GAP })

      // --- Runtime proof: standard offset + Intl zone stay in lockstep ---
      Text('标准偏移 ' + getUsTimezoneInfo(this.draftTimezone).standardOffsetMinutes.toString() +
        ' 分钟（' + (getUsTimezoneInfo(this.draftTimezone).observesDst ? '夏令时自动切换' : '无夏令时') +
        '）· Intl = ' + this.draftTimezone)
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(this.palette().textTertiary)
        .maxLines(2)
        .width('100%')
        .margin({ top: SPACE_SM })

      // --- Language / Locale: free selection (drives navigator.language,
      // navigator.languages, Intl defaults and Accept-Language) ---
      // The three chips use concise labels + compact horizontal padding so
      // all three fit ONE row at 360–420vp; the full BCP-47 tag stays in the
      // accessibility text. Scroll is retained as a safety net for very small
      // screens / large font scale.
      Column() {
        this.fieldLabel('语言 / Locale')
        Scroll() {
          Row({ space: 6 }) {
            ForEach(FINGERPRINT_LOCALE_PRESETS, (localeInfo: FingerprintLocaleInfo) => {
              Row() {
                Text(fingerprintLocaleChipLabel(localeInfo.id))
                  .fontSize(BUTTON_COMPACT)
                  .fontWeight(WEIGHT_MEDIUM)
                  // Ink follows the selected fill so the chip stays AA.
                  .fontColor(this.draftLocale === localeInfo.id
                    ? readableForegroundOn(this.palette().accentSolid) : this.palette().textSecondary)
                  .maxLines(1)
              }
              .height(BUTTON_COMPACT_HEIGHT)
              .padding(COMPACT_INSETS)
              .borderRadius(BUTTON_COMPACT_RADIUS)
              .backgroundColor(this.draftLocale === localeInfo.id
                ? this.palette().accentSolid : this.palette().bgElevated)
              .border({
                width: CARD_BORDER,
                radius: BUTTON_COMPACT_RADIUS,
                color: this.draftLocale === localeInfo.id
                  ? this.palette().accent : this.palette().border
              })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              // Dense 32vp chip keeps its look; the tap band reaches 36vp.
              .responseRegion({
                x: 0,
                y: touchBandOffsetY(BUTTON_COMPACT_HEIGHT),
                width: '100%',
                height: touchBandHeight(BUTTON_COMPACT_HEIGHT)
              })
              .onClick((): void => {
                this.animateGuarded(CHIP_ANIM_MS, (): void => {
                  this.setDraftLocale(localeInfo.id);
                });
              })
              .accessibilityText('语言 ' + localeInfo.displayLabel)
            }, (localeInfo: FingerprintLocaleInfo) => {
              return localeInfo.id + (this.draftLocale === localeInfo.id ? '_1' : '_0');
            })
          }
          .padding({ top: 1, bottom: 1 })
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')
        .align(Alignment.Start)

        Text('navigator.language = ' + getFingerprintLocaleInfo(this.draftLocale).id +
          ' · Accept-Language = ' + getFingerprintLocaleInfo(this.draftLocale).acceptLanguage)
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.palette().textTertiary)
          .maxLines(2)
          .width('100%')
          .margin({ top: SPACE_SM })
      }
      .alignItems(HorizontalAlign.Start)
      .width('100%')
      .margin({ top: CARD_GAP })
    }
    .width('100%')
    .padding(CARD_PADDING)
    .backgroundColor(this.palette().bgCard)
    .border({ width: CARD_BORDER, color: this.palette().border })
    .borderRadius(CARD_RADIUS)
  }

  @Builder
  private hardwareCard() {
    Column() {
      this.cardHeader('硬件与防追踪', '仅保留脚本真实生效项')

      // --- CPU 核心 ---
      Row() {
        Text('CPU 核心')
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textSecondary)
          .maxLines(1)
          .width(84)
        Row({ space: 6 }) {
          ForEach(CORES_OPTIONS, (option: number) => {
            Row() {
              Text(option.toString())
                .fontSize(BUTTON_COMPACT)
                .fontWeight(WEIGHT_MEDIUM)
                .fontColor(this.draftHardwareConcurrency === option
                  ? '#FFFFFF' : this.palette().textSecondary)
            }
            .justifyContent(FlexAlign.Center)
            .layoutWeight(1)
            .height(BUTTON_COMPACT_HEIGHT)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .backgroundColor(this.draftHardwareConcurrency === option
              ? this.palette().accentSolid : this.palette().bgElevated)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .responseRegion({
              x: 0,
              y: touchBandOffsetY(BUTTON_COMPACT_HEIGHT),
              width: '100%',
              height: touchBandHeight(BUTTON_COMPACT_HEIGHT)
            })
            .onClick((): void => {
              this.animateGuarded(CHIP_ANIM_MS, (): void => {
                this.setDraftHardwareConcurrency(option);
              });
            })
            .accessibilityText('CPU 核心 ' + option.toString())
          }, (option: number) => {
            return option.toString() + (this.draftHardwareConcurrency === option ? '_1' : '_0');
          })
        }
        .layoutWeight(1)
      }
      .width('100%')
      .margin({ top: CARD_GAP })
      .alignItems(VerticalAlign.Center)

      // --- 设备内存 ---
      Row() {
        Text('设备内存')
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textSecondary)
          .maxLines(1)
          .width(84)
        Row({ space: 6 }) {
          ForEach(MEMORY_OPTIONS, (option: number) => {
            Row() {
              Text(option.toString() + 'G')
                .fontSize(BUTTON_COMPACT)
                .fontWeight(WEIGHT_MEDIUM)
                .fontColor(this.draftDeviceMemory === option
                  ? '#FFFFFF' : this.palette().textSecondary)
            }
            .justifyContent(FlexAlign.Center)
            .layoutWeight(1)
            .height(BUTTON_COMPACT_HEIGHT)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .backgroundColor(this.draftDeviceMemory === option
              ? this.palette().accentSolid : this.palette().bgElevated)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .responseRegion({
              x: 0,
              y: touchBandOffsetY(BUTTON_COMPACT_HEIGHT),
              width: '100%',
              height: touchBandHeight(BUTTON_COMPACT_HEIGHT)
            })
            .onClick((): void => {
              this.animateGuarded(CHIP_ANIM_MS, (): void => {
                this.setDraftDeviceMemory(option);
              });
            })
            .accessibilityText('设备内存 ' + option.toString() + ' GB')
          }, (option: number) => {
            return option.toString() + (this.draftDeviceMemory === option ? '_1' : '_0');
          })
        }
        .layoutWeight(1)
      }
      .width('100%')
      .margin({ top: SPACE_SM })
      .alignItems(VerticalAlign.Center)

      // --- 触控点数 ---
      Row() {
        Text('触控点数')
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textSecondary)
          .maxLines(1)
          .width(84)
        Row({ space: 6 }) {
          ForEach(TOUCH_OPTIONS, (option: number) => {
            Row() {
              Text(option.toString())
                .fontSize(BUTTON_COMPACT)
                .fontWeight(WEIGHT_MEDIUM)
                .fontColor(this.draftMaxTouchPoints === option
                  ? '#FFFFFF' : this.palette().textSecondary)
            }
            .justifyContent(FlexAlign.Center)
            .layoutWeight(1)
            .height(BUTTON_COMPACT_HEIGHT)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .backgroundColor(this.draftMaxTouchPoints === option
              ? this.palette().accentSolid : this.palette().bgElevated)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
            .responseRegion({
              x: 0,
              y: touchBandOffsetY(BUTTON_COMPACT_HEIGHT),
              width: '100%',
              height: touchBandHeight(BUTTON_COMPACT_HEIGHT)
            })
            .onClick((): void => {
              this.animateGuarded(CHIP_ANIM_MS, (): void => {
                this.setDraftMaxTouchPoints(option);
              });
            })
            .accessibilityText('最大触点数 ' + option.toString())
          }, (option: number) => {
            return option.toString() + (this.draftMaxTouchPoints === option ? '_1' : '_0');
          })
        }
        .layoutWeight(1)
      }
      .width('100%')
      .margin({ top: SPACE_SM })
      .alignItems(VerticalAlign.Center)

      Divider()
        .color(this.palette().border)
        .strokeWidth(CARD_BORDER)
        .margin({ top: CARD_GAP, bottom: SPACE_XS })

      // --- Real JS-enforced protection switches ---
      Row() {
        Text('Canvas 噪声')
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.draftCanvasNoise })
          .selectedColor(this.palette().accent)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          // Compact switch visual; the tap band reaches 36vp.
          .responseRegion({
            x: 0,
            y: touchBandOffsetY(TOGGLE_VISUAL_HEIGHT),
            width: '100%',
            height: touchBandHeight(TOGGLE_VISUAL_HEIGHT)
          })
          .onChange((value: boolean): void => {
            this.setDraftCanvasNoise(value);
          })
          .accessibilityText('Canvas 2D 噪声')
      }
      .width('100%')
      .height(36)
      .alignItems(VerticalAlign.Center)

      Divider().color(this.palette().border).strokeWidth(CARD_BORDER)

      Row() {
        Text('WebGL 噪声')
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.draftWebglNoise })
          .selectedColor(this.palette().accent)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          // Compact switch visual; the tap band reaches 36vp.
          .responseRegion({
            x: 0,
            y: touchBandOffsetY(TOGGLE_VISUAL_HEIGHT),
            width: '100%',
            height: touchBandHeight(TOGGLE_VISUAL_HEIGHT)
          })
          .onChange((value: boolean): void => {
            this.setDraftWebglNoise(value);
          })
          .accessibilityText('WebGL 噪声')
      }
      .width('100%')
      .height(36)
      .alignItems(VerticalAlign.Center)

      Divider().color(this.palette().border).strokeWidth(CARD_BORDER)

      Row() {
        Text('Audio 噪声')
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.draftAudioNoise })
          .selectedColor(this.palette().accent)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          // Compact switch visual; the tap band reaches 36vp.
          .responseRegion({
            x: 0,
            y: touchBandOffsetY(TOGGLE_VISUAL_HEIGHT),
            width: '100%',
            height: touchBandHeight(TOGGLE_VISUAL_HEIGHT)
          })
          .onChange((value: boolean): void => {
            this.setDraftAudioNoise(value);
          })
          .accessibilityText('AudioContext 噪声')
      }
      .width('100%')
      .height(36)
      .alignItems(VerticalAlign.Center)

      Divider().color(this.palette().border).strokeWidth(CARD_BORDER)

      Row() {
        Text('ClientRects 噪声')
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.draftClientRectsNoise })
          .selectedColor(this.palette().accent)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          // Compact switch visual; the tap band reaches 36vp.
          .responseRegion({
            x: 0,
            y: touchBandOffsetY(TOGGLE_VISUAL_HEIGHT),
            width: '100%',
            height: touchBandHeight(TOGGLE_VISUAL_HEIGHT)
          })
          .onChange((value: boolean): void => {
            this.setDraftClientRectsNoise(value);
          })
          .accessibilityText('ClientRects 噪声')
      }
      .width('100%')
      .height(36)
      .alignItems(VerticalAlign.Center)

      Divider().color(this.palette().border).strokeWidth(CARD_BORDER)

      Row() {
        Text('WebRTC 防泄漏')
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.draftWebrtcProtection })
          .selectedColor(this.palette().accent)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          // Compact switch visual; the tap band reaches 36vp.
          .responseRegion({
            x: 0,
            y: touchBandOffsetY(TOGGLE_VISUAL_HEIGHT),
            width: '100%',
            height: touchBandHeight(TOGGLE_VISUAL_HEIGHT)
          })
          .onChange((value: boolean): void => {
            this.setDraftWebrtcProtection(value);
          })
          .accessibilityText('WebRTC 防真实 IP 泄漏')
      }
      .width('100%')
      .height(36)
      .alignItems(VerticalAlign.Center)

      Divider().color(this.palette().border).strokeWidth(CARD_BORDER)

      Row() {
        Text('隐藏 WebView 特征')
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.draftHideWebView })
          .selectedColor(this.palette().accent)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          // Compact switch visual; the tap band reaches 36vp.
          .responseRegion({
            x: 0,
            y: touchBandOffsetY(TOGGLE_VISUAL_HEIGHT),
            width: '100%',
            height: touchBandHeight(TOGGLE_VISUAL_HEIGHT)
          })
          .onChange((value: boolean): void => {
            this.setDraftHideWebView(value);
          })
          .accessibilityText('隐藏 WebView 特征')
      }
      .width('100%')
      .height(36)
      .alignItems(VerticalAlign.Center)

      Text('以上开关均由 document-start 脚本注入生效；WebGL 噪声同时控制 GPU 厂商/渲染器伪装。')
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(this.palette().textTertiary)
        .width('100%')
        .margin({ top: SPACE_SM })
    }
    .width('100%')
    .padding(CARD_PADDING)
    .backgroundColor(this.palette().bgCard)
    .border({ width: CARD_BORDER, color: this.palette().border })
    .borderRadius(CARD_RADIUS)
  }

  @Builder
  private advancedCard() {
    Column() {
      Row() {
        Text('高级参数')
          .fontSize(TITLE_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
        DropdownLabel({ isOpen: this.advancedExpanded, closedLabel: '展开',
          ink: this.palette().textSecondary })
      }
      .width('100%')
      .height(36)
      .alignItems(VerticalAlign.Center)
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
      .onClick((): void => {
        this.animateGuarded(DROPDOWN_ANIM_MS, (): void => {
          this.setAdvancedExpanded(!this.advancedExpanded);
        });
      })
      .accessibilityText(this.advancedExpanded ? '收起高级参数' : '展开高级参数')

      if (this.advancedExpanded) {
        Column() {
          Divider().color(this.palette().border).strokeWidth(CARD_BORDER)

          // --- Screen resolution + DPR ---
          Column() {
            this.fieldLabel('屏幕分辨率 (px) 与 DPR')
            Row({ space: SPACE_SM }) {
              Column() {
                TextInput({ text: this.draftScreenWidthText, placeholder: '宽 412' })
                  .fontSize(BODY)
                  .fontWeight(WEIGHT_REGULAR)
                  .fontColor(this.palette().textPrimary)
                  .placeholderFont(FIELD_PLACEHOLDER)
                  .placeholderColor(this.palette().textMuted)
                  .backgroundColor(this.palette().bgElevated)
                  .border({ width: CARD_BORDER, color: this.palette().border })
                  .borderRadius(CONTROL_RADIUS)
                  .type(InputType.Number)
                  .height(FIELD_HEIGHT)
                  .padding({ left: SPACE_MD, right: SPACE_MD })
                  .onChange((value: string): void => {
                    this.setDraftScreenWidthText(value);
                  })
                  .accessibilityText('屏幕宽度')
              }
              .layoutWeight(1)

              Column() {
                TextInput({ text: this.draftScreenHeightText, placeholder: '高 915' })
                  .fontSize(BODY)
                  .fontWeight(WEIGHT_REGULAR)
                  .fontColor(this.palette().textPrimary)
                  .placeholderFont(FIELD_PLACEHOLDER)
                  .placeholderColor(this.palette().textMuted)
                  .backgroundColor(this.palette().bgElevated)
                  .border({ width: CARD_BORDER, color: this.palette().border })
                  .borderRadius(CONTROL_RADIUS)
                  .type(InputType.Number)
                  .height(FIELD_HEIGHT)
                  .padding({ left: SPACE_MD, right: SPACE_MD })
                  .onChange((value: string): void => {
                    this.setDraftScreenHeightText(value);
                  })
                  .accessibilityText('屏幕高度')
              }
              .layoutWeight(1)

              Column() {
                TextInput({ text: this.draftDprText, placeholder: 'DPR 2.625' })
                  .fontSize(BODY)
                  .fontWeight(WEIGHT_REGULAR)
                  .fontColor(this.palette().textPrimary)
                  .placeholderFont(FIELD_PLACEHOLDER)
                  .placeholderColor(this.palette().textMuted)
                  .backgroundColor(this.palette().bgElevated)
                  .border({ width: CARD_BORDER, color: this.palette().border })
                  .borderRadius(CONTROL_RADIUS)
                  .type(InputType.NUMBER_DECIMAL)
                  .height(FIELD_HEIGHT)
                  .padding({ left: SPACE_MD, right: SPACE_MD })
                  .onChange((value: string): void => {
                    this.setDraftDprText(value);
                  })
                  .accessibilityText('设备像素比')
              }
              .layoutWeight(1)
            }
            .width('100%')
            .alignItems(VerticalAlign.Bottom)
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .margin({ top: CARD_GAP })

          // --- Chrome version (drives UA + Sec-CH-UA brands) ---
          Column() {
            this.fieldLabel('Chrome 完整版本')
            TextInput({ text: this.draftChromeFullVersion, placeholder: '例如 131.0.6778.81' })
              .fontSize(BODY)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(this.palette().textPrimary)
              .placeholderFont(FIELD_PLACEHOLDER)
              .placeholderColor(this.palette().textMuted)
              .backgroundColor(this.palette().bgElevated)
              .border({ width: CARD_BORDER, color: this.palette().border })
              .borderRadius(CONTROL_RADIUS)
              .height(FIELD_HEIGHT)
              .padding({ left: SPACE_MD, right: SPACE_MD })
              .onChange((value: string): void => {
                this.setDraftPresetId('');
                this.setDraftChromeFullVersion(value);
                this.syncChromeMajorFromFullVersion(value);
                this.syncUaFromDeviceFields();
              })
              .accessibilityText('Chrome 完整版本')
            Text('主版本 ' + this.draftChromeMajor.toString() + ' · Sec-CH-UA 品牌已同步')
              .fontSize(CAPTION)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(this.palette().textTertiary)
              .margin({ top: SPACE_XS })
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .margin({ top: CARD_GAP })

          // --- WebGL vendor / renderer ---
          Column() {
            this.fieldLabel('WebGL Vendor')
            TextInput({ text: this.draftWebglVendor, placeholder: '例如 Qualcomm' })
              .fontSize(BODY)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(this.palette().textPrimary)
              .placeholderFont(FIELD_PLACEHOLDER)
              .placeholderColor(this.palette().textMuted)
              .backgroundColor(this.palette().bgElevated)
              .border({ width: CARD_BORDER, color: this.palette().border })
              .borderRadius(CONTROL_RADIUS)
              .height(FIELD_HEIGHT)
              .padding({ left: SPACE_MD, right: SPACE_MD })
              .onChange((value: string): void => {
                this.setDraftWebglVendor(value);
              })
              .accessibilityText('WebGL Vendor')
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .margin({ top: CARD_GAP })

          Column() {
            this.fieldLabel('WebGL Renderer')
            TextInput({ text: this.draftWebglRenderer, placeholder: '例如 Adreno (TM) 740' })
              .fontSize(BODY)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(this.palette().textPrimary)
              .placeholderFont(FIELD_PLACEHOLDER)
              .placeholderColor(this.palette().textMuted)
              .backgroundColor(this.palette().bgElevated)
              .border({ width: CARD_BORDER, color: this.palette().border })
              .borderRadius(CONTROL_RADIUS)
              .height(FIELD_HEIGHT)
              .padding({ left: SPACE_MD, right: SPACE_MD })
              .onChange((value: string): void => {
                this.setDraftWebglRenderer(value);
              })
              .accessibilityText('WebGL Renderer')
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .margin({ top: CARD_GAP })

          // --- User-Agent: auto-sync switch + custom editor ---
          Row() {
            Text('自动同步 UA')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(this.palette().textPrimary)
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.autoSyncUa })
              .selectedColor(this.palette().accent)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
              // Compact switch visual; the tap band reaches 36vp.
              .responseRegion({
                x: 0,
                y: touchBandOffsetY(TOGGLE_VISUAL_HEIGHT),
                width: '100%',
                height: touchBandHeight(TOGGLE_VISUAL_HEIGHT)
              })
              .onChange((value: boolean): void => {
                this.animateGuarded(DROPDOWN_ANIM_MS, (): void => {
                  this.setAutoSyncUa(value);
                  if (value) {
                    this.setDraftUserAgent(this.autoUaPreview());
                  }
                });
              })
              .accessibilityText('自动按机型同步 UA')
          }
          .width('100%')
          .height(36)
          .margin({ top: CARD_GAP })
          .alignItems(VerticalAlign.Center)

          if (this.autoSyncUa) {
            Text(this.autoUaPreview())
              .fontSize(CAPTION)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(this.palette().textTertiary)
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .padding(SPACE_SM)
              .borderRadius(CONTROL_RADIUS)
              .backgroundColor(this.palette().bgElevated)
              .clip(true)
              .transition(dropdownExpandTransition())
          } else {
            Column() {
              this.fieldLabel('自定义 User-Agent')
              TextArea({ text: this.draftUserAgent, placeholder: '输入完整移动端 User-Agent' })
                .fontSize(BODY)
                .fontWeight(WEIGHT_REGULAR)
                .fontColor(this.palette().textPrimary)
                .placeholderFont(FIELD_PLACEHOLDER)
                .placeholderColor(this.palette().textMuted)
                .backgroundColor(this.palette().bgElevated)
                .border({ width: CARD_BORDER, color: this.palette().border })
                .borderRadius(CONTROL_RADIUS)
                .height(88)
                .onChange((value: string): void => {
                  this.setDraftUserAgent(value);
                })
                .accessibilityText('自定义 User-Agent')
                .clip(true)
                .transition(dropdownExpandTransition())
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')

            if (this.currentUaWarning() !== '') {
              Row() {
                Text('⚠')
                  .fontSize(CAPTION)
                  .fontWeight(WEIGHT_REGULAR)
                  .fontColor(this.palette().warning)
                Text(this.currentUaWarning())
                  .fontSize(CAPTION)
                  .fontWeight(WEIGHT_REGULAR)
                  .fontColor(this.palette().warning)
                  .layoutWeight(1)
                  .margin({ left: SPACE_SM })
              }
              .width('100%')
              .padding(SPACE_SM)
              .borderRadius(CONTROL_RADIUS)
              .backgroundColor(this.palette().bgElevated)
              .margin({ top: SPACE_SM })
            }
          }

          // --- Noise seed ---
          Column() {
            this.fieldLabel('噪声种子 seed')
            Row() {
              TextInput({ text: this.draftSeedText, placeholder: '例如 123456789' })
                .fontSize(BODY)
                .fontWeight(WEIGHT_REGULAR)
                .fontColor(this.palette().textPrimary)
                .placeholderFont(FIELD_PLACEHOLDER)
                .placeholderColor(this.palette().textMuted)
                .backgroundColor(this.palette().bgElevated)
                .border({ width: CARD_BORDER, color: this.palette().border })
                .borderRadius(CONTROL_RADIUS)
                .type(InputType.Number)
                .layoutWeight(1)
                .height(FIELD_HEIGHT)
                .padding({ left: SPACE_MD, right: SPACE_MD })
                .onChange((value: string): void => {
                  this.setDraftSeedText(value);
                })
                .accessibilityText('噪声种子')
              Button('换种子', { type: ButtonType.Normal })
                .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                .fontSize(BUTTON_COMPACT)
                .fontWeight(WEIGHT_MEDIUM)
                .fontColor(this.palette().textPrimary)
                .backgroundColor(this.palette().bgElevated)
                .height(BUTTON_COMPACT_HEIGHT)
                .borderRadius(BUTTON_COMPACT_RADIUS)
                .padding(COMPACT_INSETS)
                .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                .margin({ left: SPACE_SM })
                .onClick((): void => {
                  this.randomizeSeed();
                })
                .accessibilityText('随机生成噪声种子')
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .margin({ top: CARD_GAP })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .clip(true)
        .transition(dropdownExpandTransition())
      }
    }
    .width('100%')
    .padding(CARD_PADDING)
    .backgroundColor(this.palette().bgCard)
    .border({ width: CARD_BORDER, color: this.palette().border })
    .borderRadius(CARD_RADIUS)
  }

  @Builder
  private errorBanner() {
    Column() {
      Text('无法保存，请修正以下问题')
        .fontSize(TITLE_ROW)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.palette().danger)
        .width('100%')
      ForEach(this.saveErrors, (errorText: string, index: number) => {
        Row() {
          Text('·')
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(this.palette().danger)
          Text(errorText)
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(this.palette().danger)
            .layoutWeight(1)
            .margin({ left: SPACE_XS })
        }
        .width('100%')
        .margin({ top: 2 })
      }, (errorText: string, index: number) => {
        return index.toString() + '_' + errorText;
      })
    }
    .width('100%')
    .padding({ left: SPACE_MD, right: SPACE_MD, top: SPACE_SM, bottom: SPACE_SM })
    .borderRadius(RADIUS_MD)
    .backgroundColor(this.isDark ? '#26EF4444' : '#14DC2626')
    .border({ width: CARD_BORDER, color: this.palette().danger })
    .margin({ bottom: SPACE_SM })
  }

  @Builder
  private actionBar() {
    Column() {
      if (this.saveErrors.length > 0) {
        this.errorBanner()
      }

      Row({ space: SPACE_SM }) {
        Button('随机换机', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .backgroundColor(this.palette().bgElevated)
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .layoutWeight(1)
          .onClick((): void => {
            this.confirmRandomize();
          })
          .accessibilityText('随机生成全新美区指纹')

        Button('指纹自检', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .backgroundColor(this.palette().bgElevated)
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .layoutWeight(1)
          .onClick((): void => {
            this.onOpenSelfTest();
          })
          .accessibilityText('打开指纹自检')

        Button('保存', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor('#FFFFFF')
          .backgroundColor(this.palette().accentSolid)
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .layoutWeight(1)
          .onClick((): void => {
            this.trySave();
          })
          .accessibilityText('保存并应用指纹')
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: SPACE_LG, right: SPACE_LG, top: SPACE_SM, bottom: SPACE_LG })
    .backgroundColor(this.palette().bgCard)
    .border({ width: { top: CARD_BORDER }, color: this.palette().border })
  }

  build() {
    Column() {
      Scroll() {
        Column({ space: CARD_GAP }) {
          this.summaryCard()
          this.presetCard()
          this.identityCard()
          this.hardwareCard()
          this.advancedCard()
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({ left: SPACE_LG, right: SPACE_LG, top: SPACE_SM, bottom: SPACE_LG })
      }
      .scrollable(ScrollDirection.Vertical)
      .scrollBar(BarState.Off)
      // 120 Hz pump while the sheet scrolls (coalesced; idle-relaxed).
      .onDidScroll(() => {
        this.scrollBooster.coalescedBoostFor(120);
      })
      .width('100%')
      .layoutWeight(1)
      .align(Alignment.TopStart)

      this.actionBar()
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.palette().bgPage)
  }
}

/** Fallback profile used only when the host supplies none. */
function placeholderSheetProfile(): MuseAccountProfile {
  const brands: Array<SecChBrandVersion> = [];
  const fp: MobileUsFingerprint = {
    presetId: 'placeholder',
    deviceLabel: 'GPT Device (US)',
    deviceModel: 'Pixel 8',
    androidVersion: '14',
    buildId: 'UD1A.230803.024',
    chromeMajor: 131,
    chromeFullVersion: '131.0.6778.81',
    isMobile: true,
    userAgent: 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) ' +
      'Chrome/131.0.0.0 Mobile Safari/537.36',
    brands: brands,
    platform: 'Android',
    platformVersion: '14.0.0',
    screenWidth: 412,
    screenHeight: 915,
    devicePixelRatio: 2.625,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Qualcomm',
    webglRenderer: 'Adreno (TM) 740',
    timezone: 'America/New_York',
    timezoneOffsetMinutes: 300,
    locale: 'en-US',
    languages: ['en-US', 'en'],
    acceptLanguage: 'en-US,en;q=0.9',
    seed: 123456789,
    fingerprintHash: '00000000',
    canvasNoiseEnabled: true,
    webglNoiseEnabled: true,
    audioNoiseEnabled: true,
    clientRectsNoiseEnabled: true,
    webrtcProtectionEnabled: true,
    hideWebViewArtifacts: true
  };
  const profile: MuseAccountProfile = {
    id: 'placeholder',
    name: 'GPT 账号',
    badgeText: 'G1',
    accentColor: '#0A59F7',
    createdAt: 0,
    lastUsedAt: 0,
    cookieCount: 0,
    lastUrl: '',
    fingerprint: fp,
    isIncognito: false
  };
  return profile;
}
