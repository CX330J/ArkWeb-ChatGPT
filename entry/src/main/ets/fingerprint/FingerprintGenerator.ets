/**
 * FingerprintGenerator.ets — Phase 1B pure generation / validation logic for
 * the Mobile-US-Chrome-only fingerprint system.
 *
 * Responsibilities:
 *  - Build genuine Chrome Mobile Android user agents (no `wv`, no `ArkWeb`).
 *  - Build realistic Chromium GREASE brand lists (Sec-CH-UA).
 *  - Compute deterministic FNV-1a hashes over all fingerprint dimensions.
 *  - Generate unique per-account fingerprints (distinct device presets,
 *    US timezones and seeds across accounts).
 *  - Normalize + validate user edits while STRICTLY enforcing
 *    `isMobile === true` (a phone must never emit a desktop UA).
 *  - Build verified API 24+ `webview.UserAgentMetadata` objects.
 */

import {
  MobileDevicePreset,
  MobileUsFingerprint,
  SecChBrandVersion,
  UsTimezoneId
} from '../contracts/ProfileContracts';
import { webview } from '@kit.ArkWeb';
import {
  PRIMARY_US_TIMEZONES,
  PROFILE_ACCENT_PALETTE,
  US_MOBILE_DEVICE_PRESETS,
  US_TIMEZONE_OFFSETS,
  FingerprintLocaleInfo,
  getFingerprintLocaleInfo,
  getUsDevicePresetById,
  getUsTimezoneOffsetMinutes
} from './UsPersonaPresets';

/**
 * GREASE brand strings rotated by chromeMajor % 3 (Chromium algorithm).
 * Real Chrome rotates among 'Not A;Brand', 'Not(A:Brand', 'Not?A:Brand'
 * style GREASE tokens; the three below match observed Chrome releases.
 */
const GREASE_BRANDS: Array<string> = [
  'Not A;Brand',
  'Not(A:Brand',
  'Not?A_Brand'
];

/** GREASE major versions paired with GREASE_BRANDS rotation slots. */
const GREASE_VERSIONS: Array<string> = ['8', '24', '99'];

/** Clamp helper. */
function clampInt(value: number, min: number, max: number): number {
  if (!isFinite(value)) {
    return min;
  }
  if (value < min) {
    return min;
  }
  if (value > max) {
    return max;
  }
  return Math.round(value);
}

/**
 * Builds a genuine Chrome Mobile Android user agent.
 * Example:
 * Mozilla/5.0 (Linux; Android 15; Pixel 9 Pro) AppleWebKit/537.36
 * (KHTML, like Gecko) Chrome/134.0.6998.135 Mobile Safari/537.36
 */
export function buildMobileChromeUserAgent(
  androidVersion: string,
  deviceModel: string,
  chromeFullVersion: string
): string {
  return 'Mozilla/5.0 (Linux; Android ' + androidVersion + '; ' + deviceModel
    + ') AppleWebKit/537.36 (KHTML, like Gecko) Chrome/' + chromeFullVersion
    + ' Mobile Safari/537.36';
}

/**
 * Builds the navigator.userAgentData brand list: the GREASE brand rotated
 * by chromeMajor % 3, then Chromium, then Google Chrome — mirroring real
 * Chrome-on-Android ordering.
 */
export function buildChromeBrands(
  chromeMajor: number,
  chromeFullVersion: string
): Array<SecChBrandVersion> {
  const majorStr: string = chromeMajor.toString();
  const brands: Array<SecChBrandVersion> = [];
  const rotate: number = ((chromeMajor % 3) + 3) % 3;
  const greaseBrand: string = GREASE_BRANDS[rotate];
  const greaseVersion: string = GREASE_VERSIONS[rotate];

  const grease: SecChBrandVersion = {
    brand: greaseBrand,
    majorVersion: greaseVersion,
    fullVersion: greaseVersion + '.0.0.0'
  };
  brands.push(grease);

  const chromium: SecChBrandVersion = {
    brand: 'Chromium',
    majorVersion: majorStr,
    fullVersion: chromeFullVersion
  };
  brands.push(chromium);

  const chrome: SecChBrandVersion = {
    brand: 'Google Chrome',
    majorVersion: majorStr,
    fullVersion: chromeFullVersion
  };
  brands.push(chrome);
  return brands;
}

/**
 * Deterministic FNV-1a 32-bit hash over all key fingerprint dimensions.
 * Returns 8-char uppercase hex, e.g. 'A83F19C2'.
 */
export function computeFingerprintHash(fp: MobileUsFingerprint): string {
  let hash: number = 0x811C9DC5;
  const parts: Array<string> = [
    fp.userAgent,
    fp.webglVendor,
    fp.webglRenderer,
    fp.screenWidth.toString(),
    fp.screenHeight.toString(),
    fp.devicePixelRatio.toString(),
    fp.hardwareConcurrency.toString(),
    fp.deviceMemory.toString(),
    fp.timezone,
    fp.locale,
    fp.seed.toString()
  ];
  for (let i = 0; i < parts.length; i++) {
    const s: string = parts[i];
    for (let j = 0; j < s.length; j++) {
      hash = hash ^ (s.charCodeAt(j) & 0xFF);
      // FNV-1a 32-bit multiply, kept within uint32 using Math.imul.
      hash = Math.imul(hash, 0x01000193) >>> 0;
    }
    // Dimension separator so 'ab'+'c' != 'a'+'bc'.
    hash = hash ^ 0x1F;
    hash = Math.imul(hash, 0x01000193) >>> 0;
  }
  const hex: string = (hash >>> 0).toString(16).toUpperCase();
  let padded: string = hex;
  while (padded.length < 8) {
    padded = '0' + padded;
  }
  return padded;
}

/** Derives a stable numeric base from a device model string. */
function seedFromModelSuffix(model: string): number {
  let acc: number = 0;
  for (let i = 0; i < model.length; i++) {
    acc = (Math.imul(acc, 31) + model.charCodeAt(i)) >>> 0;
  }
  return acc >>> 0;
}

/**
 * Generates a fresh mobile-US fingerprint for a new account:
 *  - picks a device preset NOT yet used by `existing` when possible, so
 *    Account 1, 2, 3... always get distinct models/Chrome versions/GPUs;
 *  - picks a primary US timezone NOT yet used by `existing` (rotating
 *    New_York → Los_Angeles → Chicago → Denver → Phoenix);
 *  - generates a unique non-zero 31-bit seed distinct from all existing;
 *  - enforces isMobile=true and derives language fields from the default
 *    `en-US` locale preset (auto-generated profiles stay 100% en-US).
 */
export function generateUniqueMobileFingerprint(
  existing: Array<MobileUsFingerprint>,
  preferredPresetId?: string,
  preferredTimezone?: UsTimezoneId
): MobileUsFingerprint {
  // --- preset selection: avoid already-used presets when possible ---
  let preset: MobileDevicePreset | null = null;
  if (preferredPresetId !== undefined && preferredPresetId !== '') {
    const preferred: MobileDevicePreset | null = getUsDevicePresetById(preferredPresetId);
    if (preferred !== null) {
      preset = preferred;
    }
  }
  if (preset === null) {
    for (let i = 0; i < US_MOBILE_DEVICE_PRESETS.length; i++) {
      const candidate: MobileDevicePreset = US_MOBILE_DEVICE_PRESETS[i];
      let used: boolean = false;
      for (let j = 0; j < existing.length; j++) {
        if (existing[j].presetId === candidate.id) {
          used = true;
          break;
        }
      }
      if (!used) {
        preset = candidate;
        break;
      }
    }
  }
  if (preset === null) {
    // All presets used: rotate by existing count (still distinct fields via seed).
    preset = US_MOBILE_DEVICE_PRESETS[existing.length % US_MOBILE_DEVICE_PRESETS.length];
  }
  const chosen: MobileDevicePreset = preset;

  // --- timezone selection: avoid already-used primary zones when possible ---
  let timezone: UsTimezoneId;
  if (preferredTimezone !== undefined) {
    timezone = preferredTimezone;
  } else {
    let zone: UsTimezoneId = PRIMARY_US_TIMEZONES[0];
    let foundFree: boolean = false;
    for (let i = 0; i < PRIMARY_US_TIMEZONES.length; i++) {
      const candidate: UsTimezoneId = PRIMARY_US_TIMEZONES[i];
      let used: boolean = false;
      for (let j = 0; j < existing.length; j++) {
        if (existing[j].timezone === candidate) {
          used = true;
          break;
        }
      }
      if (!used) {
        zone = candidate;
        foundFree = true;
        break;
      }
    }
    if (!foundFree) {
      // Every primary zone is already used: rotate deterministically by the
      // existing profile count. NEVER rotate unconditionally — after a
      // profile deletion that freed New_York, rotating by count would hand
      // out an already-used zone (P2-APP-14).
      zone = PRIMARY_US_TIMEZONES[existing.length % PRIMARY_US_TIMEZONES.length];
    }
    timezone = zone;
  }

  // --- unique non-zero 32-bit seed ---
  const base: number = seedFromModelSuffix(chosen.deviceModel) ^ Date.now();
  let seed: number = (base >>> 0) & 0x7FFFFFFF;
  if (seed === 0) {
    seed = 0x6D2B79F5;
  }
  for (let guard = 0; guard < 64; guard++) {
    let dup: boolean = false;
    for (let j = 0; j < existing.length; j++) {
      if (existing[j].seed === seed) {
        dup = true;
        break;
      }
    }
    if (!dup) {
      break;
    }
    seed = ((Math.imul(seed, 48271) + 11) >>> 0) & 0x7FFFFFFF;
    if (seed === 0) {
      seed = 1;
    }
  }

  // Auto-generated profiles keep the default en-US identity; users may later
  // switch locale/timezone freely in the fingerprint editor.
  const defaultLocale: FingerprintLocaleInfo = getFingerprintLocaleInfo('en-US');
  const fp: MobileUsFingerprint = {
    presetId: chosen.id,
    deviceLabel: chosen.displayName,
    deviceModel: chosen.deviceModel,
    androidVersion: chosen.androidVersion,
    buildId: chosen.buildId,
    chromeMajor: chosen.chromeMajor,
    chromeFullVersion: chosen.chromeFullVersion,
    isMobile: true,
    userAgent: buildMobileChromeUserAgent(
      chosen.androidVersion, chosen.deviceModel, chosen.chromeFullVersion),
    brands: buildChromeBrands(chosen.chromeMajor, chosen.chromeFullVersion),
    platform: 'Android',
    platformVersion: chosen.androidVersion + '.0.0',
    screenWidth: chosen.screenWidth,
    screenHeight: chosen.screenHeight,
    devicePixelRatio: chosen.devicePixelRatio,
    hardwareConcurrency: chosen.hardwareConcurrency,
    deviceMemory: chosen.deviceMemory,
    maxTouchPoints: chosen.maxTouchPoints,
    webglVendor: chosen.webglVendor,
    webglRenderer: chosen.webglRenderer,
    timezone: timezone,
    timezoneOffsetMinutes: getUsTimezoneOffsetMinutes(timezone),
    locale: defaultLocale.id,
    languages: defaultLocale.languages,
    acceptLanguage: defaultLocale.acceptLanguage,
    seed: seed,
    fingerprintHash: '',
    canvasNoiseEnabled: true,
    webglNoiseEnabled: true,
    audioNoiseEnabled: true,
    clientRectsNoiseEnabled: false,
    webrtcProtectionEnabled: true,
    hideWebViewArtifacts: true
  };
  fp.fingerprintHash = computeFingerprintHash(fp);
  return fp;
}

/**
 * Slot-index based accent color for a new account badge.
 */
export function accentColorForSlot(slotIndex: number): string {
  const palette: Array<string> = PROFILE_ACCENT_PALETTE;
  const len: number = palette.length;
  let idx: number = slotIndex % len;
  if (idx < 0) {
    idx = idx + len;
  }
  return palette[idx];
}

/** Runtime-safe string read for legacy/partial fingerprint JSON. */
function safeString(value: string | undefined | null, fallback: string): string {
  return (typeof value === 'string' && value.length > 0) ? value : fallback;
}

/** Runtime-safe boolean read (legacy builds omitted protection toggles). */
function safeBool(value: boolean | undefined | null, fallback: boolean): boolean {
  return typeof value === 'boolean' ? value : fallback;
}

/** Runtime-safe finite-number read. */
function safeNumber(value: number | undefined | null, fallback: number): number {
  return (typeof value === 'number' && isFinite(value)) ? value : fallback;
}

/**
 * Backfills a persisted fingerprint that may predate the current schema.
 *
 * `index.json` written by an older build can miss any field (the six
 * protection toggles, timezone offset, device strings, …). `normalizeAndValidateFingerprint`
 * assumes a complete object, so a partial legacy entry would otherwise throw
 * during `AppCoordinator.init` (P1-APP-8) or silently disable the WebRTC /
 * canvas shields. Every missing field is restored to a safe default here;
 * protection toggles default to ON and `isMobile` is forced true by the
 * normalizer afterwards.
 */
export function backfillMobileUsFingerprint(raw: MobileUsFingerprint): MobileUsFingerprint {
  const androidVersion: string = safeString(raw.androidVersion, '15');
  const model: string = safeString(raw.deviceModel, 'Pixel 9 Pro');
  const chromeFull: string = safeString(raw.chromeFullVersion, '134.0.6998.135');
  const chromeMajor: number = safeNumber(raw.chromeMajor, 134);
  const timezone: UsTimezoneId = (raw.timezone !== undefined && raw.timezone !== null)
    ? raw.timezone : 'America/New_York';
  const localeInfo: FingerprintLocaleInfo =
    getFingerprintLocaleInfo(safeString(raw.locale, 'en-US'));
  const out: MobileUsFingerprint = {
    presetId: safeString(raw.presetId, 'custom'),
    deviceLabel: safeString(raw.deviceLabel, model),
    deviceModel: model,
    androidVersion: androidVersion,
    buildId: safeString(raw.buildId, ''),
    chromeMajor: chromeMajor,
    chromeFullVersion: chromeFull,
    isMobile: true,
    userAgent: safeString(raw.userAgent, ''),
    brands: buildChromeBrands(chromeMajor, chromeFull),
    platform: 'Android',
    platformVersion: safeString(raw.platformVersion, androidVersion + '.0.0'),
    screenWidth: safeNumber(raw.screenWidth, 1080),
    screenHeight: safeNumber(raw.screenHeight, 2400),
    devicePixelRatio: safeNumber(raw.devicePixelRatio, 2.625),
    hardwareConcurrency: safeNumber(raw.hardwareConcurrency, 8),
    deviceMemory: safeNumber(raw.deviceMemory, 8),
    maxTouchPoints: safeNumber(raw.maxTouchPoints, 5),
    webglVendor: safeString(raw.webglVendor, 'Google Inc. (ARM)'),
    webglRenderer: safeString(raw.webglRenderer, 'ANGLE (ARM, Mali-G715, OpenGL ES 3.2)'),
    timezone: timezone,
    // Reconcile the persisted offset with the zone id so even a legacy entry
    // that never stored an offset gets the correct (possibly negative) value.
    timezoneOffsetMinutes: getUsTimezoneOffsetMinutes(timezone),
    locale: localeInfo.id,
    languages: localeInfo.languages,
    acceptLanguage: localeInfo.acceptLanguage,
    seed: safeNumber(raw.seed, 0x6D2B79F5),
    fingerprintHash: safeString(raw.fingerprintHash, ''),
    canvasNoiseEnabled: safeBool(raw.canvasNoiseEnabled, true),
    webglNoiseEnabled: safeBool(raw.webglNoiseEnabled, true),
    audioNoiseEnabled: safeBool(raw.audioNoiseEnabled, true),
    clientRectsNoiseEnabled: safeBool(raw.clientRectsNoiseEnabled, true),
    webrtcProtectionEnabled: safeBool(raw.webrtcProtectionEnabled, true),
    hideWebViewArtifacts: safeBool(raw.hideWebViewArtifacts, true)
  };
  return out;
}

/**
 * Normalizes + validates a user-edited fingerprint. ALWAYS forces
 * `isMobile = true` (a phone never emits a desktop UA), clamps numeric
 * ranges, syncs the timezone offset, optionally rebuilds the UA + brand
 * list from the edited device fields, and recomputes `fingerprintHash`.
 */
export function normalizeAndValidateFingerprint(
  input: MobileUsFingerprint,
  rebuildUaFromFields: boolean
): MobileUsFingerprint {
  // CRITICAL: isMobile is strictly true — refuse desktop overrides.
  const isMobile: boolean = true;

  let timezone: UsTimezoneId = input.timezone;
  let knownZone: boolean = false;
  for (let i = 0; i < US_TIMEZONE_OFFSETS.length; i++) {
    if (US_TIMEZONE_OFFSETS[i].id === timezone) {
      knownZone = true;
      break;
    }
  }
  if (!knownZone) {
    timezone = 'America/New_York';
  }
  // Any supported locale survives normalization; a missing/unknown tag
  // falls back to en-US. languages + acceptLanguage are always re-derived so
  // the three never disagree (a zh-CN profile never emits en-US headers).
  const localeInfo: FingerprintLocaleInfo =
    getFingerprintLocaleInfo(safeString(input.locale, 'en-US'));

  let model: string = input.deviceModel.trim();
  if (model.length === 0) {
    model = 'Pixel 9 Pro';
  }
  let androidVersion: string = input.androidVersion.trim();
  if (androidVersion.length === 0) {
    androidVersion = '15';
  }
  let chromeFull: string = input.chromeFullVersion.trim();
  if (chromeFull.length === 0) {
    chromeFull = '134.0.6998.135';
  }
  let chromeMajor: number = clampInt(input.chromeMajor, 90, 999);
  if (input.chromeMajor <= 0 || chromeFull.length > 0) {
    // Derive major from full version when possible so they never disagree.
    const dot: number = chromeFull.indexOf('.');
    const head: string = dot > 0 ? chromeFull.substring(0, dot) : chromeFull;
    const parsed: number = parseInt(head, 10);
    if (isFinite(parsed) && parsed > 0) {
      chromeMajor = parsed;
    }
  }

  let ua: string = input.userAgent;
  const needRebuild: boolean = rebuildUaFromFields
    || input.userAgent.length === 0
    || input.userAgent.indexOf('Android') < 0
    || input.userAgent.indexOf('Mobile Safari') < 0
    || input.userAgent.indexOf('wv') >= 0;
  if (needRebuild) {
    ua = buildMobileChromeUserAgent(androidVersion, model, chromeFull);
  }

  const out: MobileUsFingerprint = {
    presetId: input.presetId.length > 0 ? input.presetId : 'custom',
    deviceLabel: input.deviceLabel.trim().length > 0 ? input.deviceLabel.trim() : model,
    deviceModel: model,
    androidVersion: androidVersion,
    buildId: input.buildId.trim(),
    chromeMajor: chromeMajor,
    chromeFullVersion: chromeFull,
    isMobile: isMobile,
    userAgent: ua,
    brands: buildChromeBrands(chromeMajor, chromeFull),
    platform: 'Android',
    platformVersion: input.platformVersion.trim().length > 0
      ? input.platformVersion.trim()
      : androidVersion + '.0.0',
    screenWidth: clampInt(input.screenWidth, 200, 4096),
    screenHeight: clampInt(input.screenHeight, 200, 4096),
    devicePixelRatio: Math.min(5.0, Math.max(1.0, input.devicePixelRatio)),
    hardwareConcurrency: clampInt(input.hardwareConcurrency, 2, 16),
    deviceMemory: clampInt(input.deviceMemory, 2, 16),
    maxTouchPoints: Math.max(5, clampInt(input.maxTouchPoints, 5, 10)),
    webglVendor: input.webglVendor.trim(),
    webglRenderer: input.webglRenderer.trim(),
    timezone: timezone,
    timezoneOffsetMinutes: getUsTimezoneOffsetMinutes(timezone),
    locale: localeInfo.id,
    languages: localeInfo.languages,
    acceptLanguage: localeInfo.acceptLanguage,
    seed: input.seed !== 0 ? (input.seed >>> 0) & 0x7FFFFFFF : 0x6D2B79F5,
    fingerprintHash: '',
    canvasNoiseEnabled: input.canvasNoiseEnabled,
    webglNoiseEnabled: input.webglNoiseEnabled,
    audioNoiseEnabled: input.audioNoiseEnabled,
    clientRectsNoiseEnabled: input.clientRectsNoiseEnabled,
    webrtcProtectionEnabled: input.webrtcProtectionEnabled,
    hideWebViewArtifacts: input.hideWebViewArtifacts
  };
  out.fingerprintHash = computeFingerprintHash(out);
  return out;
}

/**
 * Builds the verified API 24+ `webview.UserAgentMetadata` describing this
 * profile's UA client hints (sec-ch-ua*). Platform is always Android;
 * architecture/bitness are empty (Chrome mobile omits them).
 */
export function buildArkWebUserAgentMetadata(fp: MobileUsFingerprint): webview.UserAgentMetadata {
  const meta: webview.UserAgentMetadata = new webview.UserAgentMetadata();
  const brandList: Array<webview.UserAgentBrandVersion> = [];
  for (let i = 0; i < fp.brands.length; i++) {
    const b: SecChBrandVersion = fp.brands[i];
    const brand: webview.UserAgentBrandVersion = new webview.UserAgentBrandVersion();
    brand.setBrand(b.brand);
    brand.setMajorVersion(b.majorVersion);
    brand.setFullVersion(b.fullVersion);
    brandList.push(brand);
  }
  meta.setBrandVersionList(brandList);
  meta.setFullVersion(fp.chromeFullVersion);
  meta.setMobile(fp.isMobile);
  meta.setModel(fp.deviceModel);
  meta.setPlatform('Android');
  meta.setPlatformVersion(fp.platformVersion);
  meta.setArchitecture('');
  meta.setBitness('');
  const formFactors: Array<webview.UserAgentFormFactor> = [webview.UserAgentFormFactor.MOBILE];
  meta.setFormFactors(formFactors);
  meta.setWow64(false);
  return meta;
}
