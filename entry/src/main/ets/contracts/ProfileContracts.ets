/**
 * ProfileContracts.ets — Phase 0 locked shared contracts (profiles & isolation).
 *
 * CRITICAL USER REQUIREMENT — MOBILE US BROWSER ONLY:
 * Every Muse account profile is strictly a Mobile US Browser fingerprint.
 * `MobileUsFingerprint.isMobile` is always `true`; different accounts get
 * different US-mobile device presets (models, Chrome versions, GPUs, screen
 * specs, US timezones, noise seeds). Every field is directly editable in the
 * Fingerprint Detail UI (Phase 2); the repository layer must preserve every
 * field verbatim on save.
 */

/**
 * Supported timezone identifiers (IANA). Closed set on purpose: the seven US
 * zones remain the auto-rotation default, and the three Chinese zones
 * (UTC+8) are user-selectable so a Chinese-language profile never mixes a
 * `zh-CN` locale with a US wall clock.
 */
export type UsTimezoneId =
  'America/New_York'
  | 'America/Chicago'
  | 'America/Denver'
  | 'America/Los_Angeles'
  | 'America/Phoenix'
  | 'America/Anchorage'
  | 'Pacific/Honolulu'
  | 'Asia/Shanghai'
  | 'Asia/Hong_Kong'
  | 'Asia/Taipei';

/** User-selectable browser language tags (closed set, matches the UI chips). */
export type FingerprintLocaleId = 'en-US' | 'zh-CN' | 'zh-TW';

/** One entry of the navigator.userAgentData.brands hint list. */
export interface SecChBrandVersion {
  brand: string;
  majorVersion: string;
  fullVersion: string;
}

/**
 * A built-in US mobile device preset (hardware + browser baseline).
 * Presets are immutable reference data; profiles copy fields out of them.
 */
export interface MobileDevicePreset {
  id: string;
  displayName: string;
  brand: string;
  deviceModel: string;
  androidVersion: string;
  buildId: string;
  chromeMajor: number;
  chromeFullVersion: string;
  screenWidth: number;
  screenHeight: number;
  devicePixelRatio: number;
  hardwareConcurrency: number;
  deviceMemory: number;
  maxTouchPoints: number;
  webglVendor: string;
  webglRenderer: string;
}

/**
 * Complete per-account mobile-US fingerprint. Every field is user-editable
 * in the Fingerprint Detail UI. `isMobile` is always true (enforced by the
 * repository: it refuses to persist a profile with isMobile === false).
 */
export interface MobileUsFingerprint {
  presetId: string;
  deviceLabel: string;
  deviceModel: string;
  androidVersion: string;
  buildId: string;
  chromeMajor: number;
  chromeFullVersion: string;
  isMobile: boolean;
  userAgent: string;
  brands: Array<SecChBrandVersion>;
  platform: string;
  platformVersion: string;
  screenWidth: number;
  screenHeight: number;
  devicePixelRatio: number;
  hardwareConcurrency: number;
  deviceMemory: number;
  maxTouchPoints: number;
  webglVendor: string;
  webglRenderer: string;
  timezone: UsTimezoneId;
  timezoneOffsetMinutes: number;
  locale: string;
  languages: Array<string>;
  acceptLanguage: string;
  seed: number;
  fingerprintHash: string;
  canvasNoiseEnabled: boolean;
  webglNoiseEnabled: boolean;
  audioNoiseEnabled: boolean;
  clientRectsNoiseEnabled: boolean;
  webrtcProtectionEnabled: boolean;
  hideWebViewArtifacts: boolean;
}

/** One cookie captured from / restored into the ArkWeb cookie jar. */
export interface CookieRecord {
  name: string;
  value: string;
  domain: string;
  path: string;
  expiresDate: string;
  isSessionCookie: boolean;
  isHttpOnly: boolean;
  isSecure: boolean;
  samesitePolicy: number;
}

/** One localStorage / sessionStorage entry. */
export interface StorageEntry {
  key: string;
  value: string;
}

/** Origin-scoped storage dump for one profile vault. */
export interface StorageSnapshot {
  origin: string;
  localStorage: Array<StorageEntry>;
  sessionStorage: Array<StorageEntry>;
  capturedAt: number;
}

/** The full per-account session payload persisted in the vault. */
export interface ProfileVaultPayload {
  profileId: string;
  cookies: Array<CookieRecord>;
  storage: StorageSnapshot;
  lastUrl: string;
  savedAt: number;
}

/** UI-facing account profile card (metadata + fingerprint reference). */
export interface MuseAccountProfile {
  id: string;
  name: string;
  badgeText: string;
  accentColor: string;
  createdAt: number;
  lastUsedAt: number;
  cookieCount: number;
  lastUrl: string;
  fingerprint: MobileUsFingerprint;
  isIncognito: boolean;
}

/** Immutable audit snapshot describing current isolation posture. */
export interface IsolationAuditState {
  cookieIsolated: boolean;
  storageIsolated: boolean;
  usMobileFingerprintActive: boolean;
  webrtcUdpBlocked: boolean;
  serviceWorkerDisabled: boolean;
  activeProfileId: string;
  activeFingerprintHash: string;
}

/** Stages of a profile switch pipeline (ordered; FAILED is terminal). */
export enum SwitchProgressStage {
  IDLE = 'idle',
  CAPTURING = 'capturing',
  WIPING = 'wiping',
  RESTORING = 'restoring',
  REMOUNTING = 'remounting',
  DONE = 'done',
  FAILED = 'failed'
}

/** Progress event emitted while switching accounts. */
export interface ProfileSwitchProgress {
  stage: SwitchProgressStage;
  message: string;
  targetProfileId: string;
}

/**
 * Persistence + lifecycle API for Muse account profiles.
 * Implementations persist profiles under `filesDir` (passed to init()).
 */
export interface IProfileRepository {
  init(filesDir: string): Promise<void>;
  listProfiles(): Array<MuseAccountProfile>;
  getActiveProfile(): MuseAccountProfile;
  getProfileById(id: string): MuseAccountProfile | null;
  createProfile(name?: string, presetId?: string, timezone?: UsTimezoneId): Promise<MuseAccountProfile>;
  updateProfileMeta(id: string, name: string, accentColor: string): Promise<MuseAccountProfile | null>;
  updateProfileFingerprint(id: string, fp: MobileUsFingerprint): Promise<MuseAccountProfile | null>;
  regenerateFingerprint(id: string, presetId?: string): Promise<MuseAccountProfile | null>;
  deleteProfile(id: string): Promise<boolean>;
  setActiveProfileId(id: string): Promise<void>;
  saveVault(profileId: string, payload: ProfileVaultPayload): Promise<void>;
  loadVault(profileId: string): Promise<ProfileVaultPayload | null>;
  clearVault(profileId: string): Promise<void>;
}

/**
 * Session isolation engine: capture -> wipe -> restore -> remount pipeline
 * over the single ArkWeb profile, driven by WebContracts.WebNavCommand flows.
 * `runJs` executes JavaScript inside the active <Web> component and returns
 * its string result; `clearCacheFn` wipes the web view's HTTP cache. It may
 * return `false` to signal that the cache wipe failed, which makes
 * `sanitizeWebSandbox` fail closed (abort the account switch).
 */
export interface ISessionIsolator {
  captureActiveProfile(profileId: string, activeUrl: string, runJs: (script: string) => Promise<string>): Promise<ProfileVaultPayload>;
  sanitizeWebSandbox(clearCacheFn: () => void | boolean): Promise<boolean>;
  restoreProfileSession(profileId: string): Promise<ProfileVaultPayload | null>;
  buildStorageRestoreScript(snapshot: StorageSnapshot): string;
}
