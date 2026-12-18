/**
 * BlanklessLoadingPolicy.ets — API 26 ArkWeb blankless perceived-loading
 * policy with hard account / incognito privacy isolation (ChatGPT port).
 *
 * Purpose: on a REPEAT cold start of the SAME account, ArkWeb may paint the
 * historical first-screen snapshot for a few hundred milliseconds while the
 * live document loads. That is purely perceived loading — the policy never
 * claims network or interactive readiness. The snapshot is a persisted
 * screenshot of a signed-in account, so it is treated as a privacy artifact:
 * a frame captured for profile M1 must NEVER be selected for profile M2 and
 * must NEVER appear in incognito.
 *
 * Verified SDK contract (%DEVECO_HOME%\sdk\default\openharmony\ets\api\
 * @ohos.web.webview.d.ts, @since 20):
 *   - BlanklessInfo { errCode, similarity, loadingTime }
 *   - getBlanklessInfoWithKey(key): BlanklessInfo
 *       Must run AFTER the controller is bound to the Web component and
 *       BEFORE the page-load API is triggered (or in onLoadIntercept).
 *       Calling it starts snapshot detection / transition-frame
 *       generation, so it is required on early loads even when the
 *       historical similarity is still 0.
 *   - setBlanklessLoadingWithKey(key, is_start)
 *       Must run AFTER the page-load API is triggered, with the SAME key.
 *       Returns WebBlanklessErrorCode; low similarity may yield
 *       ERR_SIGNIFICANT_CHANGE (-5) and simply skip interpolation.
 *   - BlanklessInfo.similarity is LAGGING: the local load's similarity is
 *       reported on the NEXT load, hence loads 1-2 report 0 and we
 *       deliberately do not activate them.
 *   - static clearBlanklessLoadingCache(keys?)
 *       Omitting keys clears every page; clearing is global and safe at a
 *       transition boundary.
 *   - static setBlanklessLoadingCacheCapacity(capacityMb): number
 *       MB, clamped 0..100; 0 disables globally; default 30 MB.
 *   - key length must be 1..2048 chars.
 *
 * Privacy design:
 *   - Key = prefix + FNV-1a-32(profileId) + sessionEpoch + normalized
 *     origin+pathname + theme bit + FNV-1a-32(visualRevision).
 *   - Zero raw account names, raw queries/fragments, tokens or fingerprint
 *     secrets ever appear in a key; keys are bounded well below 2048 chars.
 *   - Routes are strictly https ChatGPT origins (chatgpt.com /
 *     *.chatgpt.com), ASCII path only; query, fragment, userinfo, port, dot
 *     segments, escapes and non-ChatGPT hosts are rejected with '' (fail
 *     closed).
 *   - sessionEpoch <= 0 (first-ever session) is ineligible, so no snapshot
 *     from a previous process/session can be reused on the first run.
 *   - Eligibility refuses incognito and a closed proxy gate BEFORE any SDK
 *     call, so no frame is requested, generated or painted pre-gate.
 *   - Every account switch / incognito entry / logout / session wipe /
 *     profile delete / theme / fingerprint revision transition bumps the
 *     generation (cancelling any in-flight enable) and performs a GLOBAL
 *     cache clear, so old pixels cannot survive the boundary.
 *
 * The policy core is pure and unit-testable (no timers, no I/O); the thin
 * wrappers at the bottom are try/catch-guarded so unsupported devices
 * (for example 2in1 / older engines returning 801) silently fall back to
 * normal loading with zero crashes.
 *
 * Integration (performed by Index.ets):
 *   const prepared: BlanklessPrepareResult = session.prepareBeforeLoad(
 *     input, (key: string): BlanklessInfoLike => queryBlanklessInfoSafe(controller, key));
 *   // ... trigger loadUrl(url) here ...
 *   if (prepared.prepared) {
 *     session.commitAfterLoad(prepared.generation,
 *       (key: string, isStart: boolean): number =>
 *         enableBlanklessLoadingSafe(controller, key, isStart));
 *   }
 *   // On profile switch / incognito / logout / wipe / theme:
 *   session.invalidateOnTransition('account_switch', clearAllBlanklessCacheSafe);
 */

import { SuppressWarnings, SuppressWarningsType } from '@kit.BasicServicesKit';
import { webview } from '@kit.ArkWeb';

/**
 * Numeric mirror of webview.WebBlanklessErrorCode. The enum and the Blankless
 * controller methods are flagged by the ArkTS analyzer as unavailable to
 * tablet/2in1, so this policy pins the exact numeric values locally: the
 * module stays warning-free, and unsupported devices still degrade through
 * the try/catch wrappers below. Values are SDK-stable:
 * SUCCESS=0, ERR_UNKNOWN=-1, ERR_INVALID_PARAM=-2,
 * ERR_CONTROLLER_NOT_INITED=-3, ERR_KEY_NOT_MATCH=-4,
 * ERR_SIGNIFICANT_CHANGE=-5.
 */
export const BLANKLESS_ERR_SUCCESS: number = 0;
export const BLANKLESS_ERR_UNKNOWN: number = -1;
export const BLANKLESS_ERR_INVALID_PARAM: number = -2;
export const BLANKLESS_ERR_CONTROLLER_NOT_INITED: number = -3;
export const BLANKLESS_ERR_KEY_NOT_MATCH: number = -4;
export const BLANKLESS_ERR_SIGNIFICANT_CHANGE: number = -5;

/**
 * Persistent blankless cache budget in MB. 24 MB stays below the SDK's
 * 30 MB default (~30 pages) and far below the 100 MB hard ceiling, bounding
 * both disk use and snapshot memory on a phone-class device.
 */
export const BLANKLESS_CACHE_CAPACITY_MB: number = 24;

/** Hard SDK ceiling for setBlanklessLoadingCacheCapacity. */
export const BLANKLESS_CACHE_CAPACITY_MAX_MB: number = 100;

/**
 * Minimum historical first-screen similarity accepted for interpolation.
 * Lower values mean the scene changed too much for a transition frame to
 * be truthful; the SDK itself may still return ERR_SIGNIFICANT_CHANGE.
 */
export const BLANKLESS_MIN_SIMILARITY: number = 0.35;

/**
 * Upper bound for our opaque key. The SDK accepts up to 2048 chars;
 * 256 keeps keys bounded, log-safe and cheap to compare.
 */
export const BLANKLESS_MAX_KEY_LENGTH: number = 256;

/** Name-spaced key prefix: ChatGPT keys can never collide with foreign cargo. */
export const BLANKLESS_KEY_PREFIX: string = 'chatgpt_bl_v1:';

/**
 * Longest normalized route (origin + path) we will key on. Longer paths are
 * rejected instead of being silently truncated, which could alias two pages.
 */
export const BLANKLESS_MAX_ROUTE_LENGTH: number = 512;

/** SDK maximum key length in characters. */
export const BLANKLESS_SDK_MAX_KEY_LENGTH: number = 2048;

/** Stable reason codes for eligibility results. */
export const BLANKLESS_REASON_ALLOWED: string = 'allowed';
/** Feature flag off — the whole perceived-loading experiment is opt-in. */
export const BLANKLESS_REASON_DISABLED: string = 'disabled';
/** Incognito is never allowed to show or generate a snapshot. */
export const BLANKLESS_REASON_INCOGNITO: string = 'incognito';
/** Never touch Blankless before the verified proxy/fast gate is ready. */
export const BLANKLESS_REASON_GATE_CLOSED: string = 'gate_closed';
/** Profile/epoch/route/theme/visual combination did not produce a key. */
export const BLANKLESS_REASON_INELIGIBLE_KEY: string = 'ineligible_key';
/** A newer navigation or transition happened — the pending key is stale. */
export const BLANKLESS_REASON_STALE_GENERATION: string = 'stale_generation';
/** Nothing was prepared for this generation (ineligible or already used). */
export const BLANKLESS_REASON_NOT_PREPARED: string = 'not_prepared';
/**
 * `get` succeeded but similarity was too low: the paired `set(key, false)`
 * still ran (Huawei's documented get+set contract completes snapshot
 * detection/capture) while interpolation stayed off.
 */
export const BLANKLESS_REASON_SIMILARITY_GATED: string = 'similarity_gated';
/** `set(key, true)` returned SUCCESS and the transition frame is enabled. */
export const BLANKLESS_REASON_ACTIVATED: string = 'activated';
/** `set(key, true)` was called but the engine rejected interpolation. */
export const BLANKLESS_REASON_ACTIVATION_REJECTED: string = 'activation_rejected';

/** Plain numeric copy of webview.BlanklessInfo (no native object retained). */
export interface BlanklessInfoLike {
  /** webview.WebBlanklessErrorCode value (0 = SUCCESS). */
  errCode: number;
  /** Historical first-screen similarity 0..1; lagging by one load. */
  similarity: number;
  /** Historical first-screen load time in ms (> 0 when meaningful). */
  loadingTime: number;
}

/** Everything the policy needs to decide one navigation's eligibility. */
export interface BlanklessEligibilityInput {
  /** Explicit opt-in; false disables Blankless entirely for this load. */
  enabledByFeatureFlag: boolean;
  /** Incognito must NEVER display/generate snapshots. */
  isIncognito: boolean;
  /** Must be true only after the verified proxy / fast gate opened. */
  proxyGateReady: boolean;
  /** Stable profile id — hashed, never stored raw in a key. */
  profileId: string;
  /** Monotonic account-session epoch; <= 0 means first-ever session. */
  sessionEpoch: number;
  /** Raw target URL; normalized to https ChatGPT origin + pathname only. */
  targetUrl: string;
  /** Theme bit: dark and light frames are not interchangeable. */
  isDark: boolean;
  /** Fingerprint/locale visual revision — hashed into the key. */
  visualRevision: string;
}

/** Pure eligibility decision consumed by the session controller. */
export interface BlanklessEligibilityResult {
  allowed: boolean;
  /** Opaque bounded key when allowed; '' otherwise. */
  key: string;
  /** One of the BLANKLESS_REASON_* values. */
  reason: string;
}

/** Result of the pre-load `get` phase. */
export interface BlanklessPrepareResult {
  /** True when the load is eligible and the key is recorded as pending. */
  prepared: boolean;
  /** Navigation generation to pass back to commitAfterLoad. */
  generation: number;
  /** Opaque key used for `get`; '' when not prepared. */
  key: string;
  /** Eligibility reason ('allowed' when prepared). */
  reason: string;
  /** True only when the historical info passed the similarity gate. */
  activateOnCommit: boolean;
  /** Sanitized copy of the info returned by `get` (numbers only). */
  info: BlanklessInfoLike;
}

/** Result of the post-load `set` phase. */
export interface BlanklessCommitResult {
  /** True when this generation owned a pending key (consumed here). */
  committed: boolean;
  /** True when `set(key, true)` returned SUCCESS. */
  activated: boolean;
  /** Key consumed by this commit; '' for stale/not-prepared calls. */
  key: string;
  /**
   * WebBlanklessErrorCode from the paired activator call (ERR_UNKNOWN on
   * throw, and also when the `get` phase failed so no `set` was issued).
   */
  errorCode: number;
  /** One of the BLANKLESS_REASON_* values. */
  reason: string;
}

/** Result of a transition invalidation (account/incognito/logout/wipe). */
export interface BlanklessTransitionResult {
  /** New monotonic generation after the bump. */
  generation: number;
  /** True when the global cache clear completed without throwing. */
  cleared: boolean;
  /** Caller-supplied transition reason, for tests/logging. */
  reason: string;
}

/** Pre-load info provider, normally wrapping queryBlanklessInfoSafe. */
export type BlanklessInfoProvider = (key: string) => BlanklessInfoLike;

/**
 * Post-load activator, normally wrapping enableBlanklessLoadingSafe.
 *
 * `isStart === true` activates interpolation for a similar historical frame.
 * `isStart === false` is the REQUIRED companion call after every successful
 * `get`: Huawei's documented get+set contract needs the pair even when the
 * lagging similarity is below threshold, otherwise ArkWeb discards the
 * snapshot-detection state and the persistence cache stays empty forever.
 */
export type BlanklessActivator = (key: string, isStart: boolean) => number;

/** Global cache clearer, normally clearAllBlanklessCacheSafe. */
export type BlanklessCacheClearer = () => void;

/** FNV-1a 32-bit offset basis. */
const FNV_OFFSET_BASIS_32: number = 0x811C9DC5;
/** FNV-1a 32-bit prime. */
const FNV_PRIME_32: number = 0x01000193;
/** Canonical ChatGPT host (subdomains are allowed). */
const CHATGPT_HOST: string = 'chatgpt.com';
/** Only https routes are keyed. */
const CHATGPT_HTTPS_PREFIX: string = 'https://';

/**
 * Deterministic FNV-1a 32-bit hash rendered as exactly 8 lower-case hex
 * chars. Used only for opaque key material (profile id / visual revision /
 * over-long route) — never for security, but collisions would mix accounts,
 * so the input is always a stable, high-entropy app-generated id.
 */
export function fnv1a32Hex(input: string): string {
  const text: string = typeof input === 'string' ? input : '';
  let hash: number = FNV_OFFSET_BASIS_32;
  for (let i = 0; i < text.length; i++) {
    hash = hash ^ (text.charCodeAt(i) & 0xFF);
    hash = Math.imul(hash, FNV_PRIME_32) >>> 0;
  }
  let hex: string = (hash >>> 0).toString(16);
  while (hex.length < 8) {
    hex = '0' + hex;
  }
  return hex;
}

/**
 * Strict DNS host syntax: 1..253 chars total, dot-separated labels of 1..63
 * lower-case ASCII letters/digits/hyphens, with no empty label and no
 * leading/trailing hyphen. Rejects double dots, leading/trailing dots and
 * underscore/whitespace smuggling before any chatgpt.com suffix check.
 */
function isValidDnsHostName(host: string): boolean {
  if (typeof host !== 'string' || host.length === 0 || host.length > 253) {
    return false;
  }
  let labelStart: number = 0;
  for (let i = 0; i <= host.length; i++) {
    if (i === host.length || host.charCodeAt(i) === 0x2E) {
      const labelLength: number = i - labelStart;
      if (labelLength < 1 || labelLength > 63) {
        return false;
      }
      if (host.charCodeAt(labelStart) === 0x2D || host.charCodeAt(i - 1) === 0x2D) {
        return false;
      }
      labelStart = i + 1;
    } else {
      const code: number = host.charCodeAt(i);
      const isDigit: boolean = code >= 0x30 && code <= 0x39;
      const isLower: boolean = code >= 0x61 && code <= 0x7A;
      const isHyphen: boolean = code === 0x2D;
      if (!isDigit && !isLower && !isHyphen) {
        return false;
      }
    }
  }
  return true;
}

/** True for chatgpt.com and any subdomain, and nothing else. */
function isChatGptHostName(host: string): boolean {
  if (typeof host !== 'string' || !isValidDnsHostName(host)) {
    return false;
  }
  if (host === CHATGPT_HOST) {
    return true;
  }
  const suffix: string = '.' + CHATGPT_HOST;
  if (host.length <= suffix.length) {
    return false;
  }
  return host.endsWith(suffix);
}

/**
 * Strict ASCII path allow-list: '/', A-Z, a-z, 0-9, '.', '_', '~', '-'.
 * Everything else (escapes, spaces, backslashes, '@', ':', non-ASCII) is
 * rejected so a path can never smuggle a query/token through encoding.
 * Dot segments are rejected as well. The path must start with '/'.
 */
function isSafeChatGptPath(path: string): boolean {
  if (path.length === 0 || path.charAt(0) !== '/') {
    return false;
  }
  let segmentStart: number = 1;
  for (let i = 0; i < path.length; i++) {
    const code: number = path.charCodeAt(i);
    const isSlash: boolean = code === 0x2F;
    const isDigit: boolean = code >= 0x30 && code <= 0x39;
    const isUpper: boolean = code >= 0x41 && code <= 0x5A;
    const isLower: boolean = code >= 0x61 && code <= 0x7A;
    const isExtra: boolean = code === 0x2E || code === 0x5F || code === 0x7E || code === 0x2D;
    if (!isSlash && !isDigit && !isUpper && !isLower && !isExtra) {
      return false;
    }
    if (isSlash) {
      const segment: string = path.substring(segmentStart, i);
      if (segment === '.' || segment === '..') {
        return false;
      }
      segmentStart = i + 1;
    }
  }
  const lastSegment: string = path.substring(segmentStart);
  if (lastSegment === '.' || lastSegment === '..') {
    return false;
  }
  return true;
}

/** Collapses repeated slashes and drops the trailing slash (root stays '/'). */
function compactChatGptPath(path: string): string {
  let compacted: string = '';
  let previousSlash: boolean = false;
  for (let i = 0; i < path.length; i++) {
    const ch: string = path.charAt(i);
    if (ch === '/') {
      if (!previousSlash) {
        compacted = compacted + '/';
      }
      previousSlash = true;
    } else {
      compacted = compacted + ch;
      previousSlash = false;
    }
  }
  while (compacted.length > 1 && compacted.charAt(compacted.length - 1) === '/') {
    compacted = compacted.substring(0, compacted.length - 1);
  }
  return compacted;
}

/**
 * Normalizes a URL to `https://<chatgpt-host><path>` — origin + pathname
 * ONLY. Query, fragment, userinfo, port, non-https schemes, non-ChatGPT
 * hosts, unsafe path characters and dot segments all return '' (fail
 * closed). Idempotent: normalize(normalize(x)) === normalize(x).
 */
export function normalizeChatGptRoute(rawUrl: string): string {
  if (typeof rawUrl !== 'string') {
    return '';
  }
  const raw: string = rawUrl.trim();
  if (raw.length === 0) {
    return '';
  }
  const schemeSeparator: number = raw.indexOf('://');
  if (schemeSeparator <= 0) {
    return '';
  }
  const scheme: string = raw.substring(0, schemeSeparator).toLowerCase();
  if (scheme !== 'https') {
    return '';
  }
  const remainder: string = raw.substring(schemeSeparator + 3);
  if (remainder.length === 0) {
    return '';
  }
  let authorityEnd: number = remainder.length;
  for (let i = 0; i < remainder.length; i++) {
    const ch: string = remainder.charAt(i);
    if (ch === '/' || ch === '?' || ch === '#') {
      authorityEnd = i;
      break;
    }
  }
  const authority: string = remainder.substring(0, authorityEnd);
  if (authority.length === 0) {
    return '';
  }
  // Reject userinfo, ports, escapes and backslashes in the authority.
  if (authority.indexOf('@') >= 0 || authority.indexOf(':') >= 0 ||
    authority.indexOf('%') >= 0 || authority.indexOf('\\') >= 0) {
    return '';
  }
  const host: string = authority.toLowerCase();
  if (!isChatGptHostName(host)) {
    return '';
  }
  const afterAuthority: string = remainder.substring(authorityEnd);
  let pathEnd: number = afterAuthority.length;
  for (let j = 0; j < afterAuthority.length; j++) {
    const ch: string = afterAuthority.charAt(j);
    if (ch === '?' || ch === '#') {
      pathEnd = j;
      break;
    }
  }
  const rawPath: string = afterAuthority.substring(0, pathEnd);
  if (rawPath.length === 0) {
    const rootRoute: string = CHATGPT_HTTPS_PREFIX + host + '/';
    return rootRoute.length <= BLANKLESS_MAX_ROUTE_LENGTH ? rootRoute : '';
  }
  if (!isSafeChatGptPath(rawPath)) {
    return '';
  }
  const compacted: string = compactChatGptPath(rawPath);
  if (compacted.length === 0) {
    return '';
  }
  const route: string = CHATGPT_HTTPS_PREFIX + host + compacted;
  if (route.length > BLANKLESS_MAX_ROUTE_LENGTH) {
    return '';
  }
  return route;
}

/**
 * Builds the opaque bounded cache key.
 *
 * Format: `chatgpt_bl_v1:<fnv(profile)>:<epoch>:<normalized-route>:<d|l>:<fnv(visual)>`
 *
 * Returns '' when the profile id is blank, the session epoch is not a
 * positive integer (first-ever session is ineligible), or the route is not
 * a valid ChatGPT https origin+path. If the plain key would exceed
 * BLANKLESS_MAX_KEY_LENGTH (very long path), the route is replaced by its
 * FNV hash (`:r<hash>`) so the key stays bounded without truncation aliases.
 */
export function buildBlanklessKey(profileId: string, sessionEpoch: number,
  normalizedRoute: string, isDark: boolean, visualRevision: string): string {
  if (typeof profileId !== 'string' || typeof normalizedRoute !== 'string'
    || typeof visualRevision !== 'string') {
    return '';
  }
  const profile: string = profileId.trim();
  if (profile.length === 0) {
    return '';
  }
  if (!Number.isFinite(sessionEpoch) || !Number.isSafeInteger(sessionEpoch) || sessionEpoch <= 0) {
    return '';
  }
  const route: string = normalizeChatGptRoute(normalizedRoute);
  if (route.length === 0) {
    return '';
  }
  const profileHash: string = fnv1a32Hex(profile);
  const visualHash: string = fnv1a32Hex(visualRevision);
  const themePart: string = isDark ? 'd' : 'l';
  const plainKey: string = BLANKLESS_KEY_PREFIX + profileHash + ':' +
    sessionEpoch.toString() + ':' + route + ':' + themePart + ':' + visualHash;
  if (plainKey.length <= BLANKLESS_MAX_KEY_LENGTH) {
    return plainKey;
  }
  const compactKey: string = BLANKLESS_KEY_PREFIX + profileHash + ':' +
    sessionEpoch.toString() + ':r' + fnv1a32Hex(route) + ':' + themePart + ':' + visualHash;
  if (compactKey.length <= BLANKLESS_MAX_KEY_LENGTH) {
    return compactKey;
  }
  return '';
}

/**
 * Decides whether one navigation may participate in Blankless at all.
 * Order matters and is pinned by tests: disabled → incognito → gate closed
 * → key eligibility. Incognito and a closed gate are checked before any
 * key work so no snapshot request can ever be issued in those states.
 */
export function evaluateBlanklessEligibility(
  input: BlanklessEligibilityInput): BlanklessEligibilityResult {
  if (input === null || typeof input !== 'object') {
    const malformed: BlanklessEligibilityResult = {
      allowed: false, key: '', reason: BLANKLESS_REASON_INELIGIBLE_KEY
    };
    return malformed;
  }
  if (input.enabledByFeatureFlag !== true) {
    const disabled: BlanklessEligibilityResult = {
      allowed: false, key: '', reason: BLANKLESS_REASON_DISABLED
    };
    return disabled;
  }
  if (input.isIncognito === true) {
    const incognito: BlanklessEligibilityResult = {
      allowed: false, key: '', reason: BLANKLESS_REASON_INCOGNITO
    };
    return incognito;
  }
  if (input.proxyGateReady !== true) {
    const gateClosed: BlanklessEligibilityResult = {
      allowed: false, key: '', reason: BLANKLESS_REASON_GATE_CLOSED
    };
    return gateClosed;
  }
  const key: string = buildBlanklessKey(input.profileId, input.sessionEpoch,
    input.targetUrl, input.isDark, input.visualRevision);
  if (key.length === 0) {
    const ineligible: BlanklessEligibilityResult = {
      allowed: false, key: '', reason: BLANKLESS_REASON_INELIGIBLE_KEY
    };
    return ineligible;
  }
  const allowed: BlanklessEligibilityResult = {
    allowed: true, key: key, reason: BLANKLESS_REASON_ALLOWED
  };
  return allowed;
}

/**
 * Similarity gate over the `get` result. Interpolation is enabled ONLY when
 * the engine reported SUCCESS and the lagging historical similarity is a
 * finite number at or above BLANKLESS_MIN_SIMILARITY. On early loads the
 * similarity is 0, so even though `get` must still run (it starts snapshot
 * detection for future loads), `set(key, true)` is deliberately skipped.
 */
export function shouldActivateBlanklessFromInfo(info: BlanklessInfoLike): boolean {
  if (info === null || typeof info !== 'object') {
    return false;
  }
  if (!Number.isFinite(info.errCode) || info.errCode !== BLANKLESS_ERR_SUCCESS) {
    return false;
  }
  if (!Number.isFinite(info.similarity)) {
    return false;
  }
  return info.similarity >= BLANKLESS_MIN_SIMILARITY && info.similarity <= 1;
}

/**
 * Sanitizes a native/provider BlanklessInfo value into a plain numeric copy.
 * Null, undefined, non-object and non-finite/out-of-range fields degrade to
 * the neutral non-SUCCESS value instead of leaking NaN/Infinity/overflow into
 * the session controller.
 */
export function sanitizeBlanklessInfo(info: BlanklessInfoLike | null): BlanklessInfoLike {
  if (info === null || typeof info !== 'object') {
    return emptyBlanklessInfo();
  }
  const rawErrCode: number = info.errCode;
  const errCode: number = Number.isFinite(rawErrCode) && Number.isInteger(rawErrCode)
    ? rawErrCode : BLANKLESS_ERR_UNKNOWN;
  const rawSimilarity: number = info.similarity;
  const similarity: number = Number.isFinite(rawSimilarity)
    && rawSimilarity >= 0 && rawSimilarity <= 1 ? rawSimilarity : 0;
  const rawLoadingTime: number = info.loadingTime;
  const roundedLoading: number = Number.isFinite(rawLoadingTime) && rawLoadingTime >= 0
    ? Math.round(rawLoadingTime) : 0;
  const loadingTime: number = Number.isSafeInteger(roundedLoading) ? roundedLoading : 0;
  const copy: BlanklessInfoLike = {
    errCode: errCode,
    similarity: similarity,
    loadingTime: loadingTime
  };
  return copy;
}

/** Neutral info value: never SUCCESS, so it can never activate anything. */
export function emptyBlanklessInfo(): BlanklessInfoLike {
  const info: BlanklessInfoLike = {
    errCode: BLANKLESS_ERR_UNKNOWN,
    similarity: 0,
    loadingTime: 0
  };
  return info;
}

/**
 * Spinner-deferral contract for an ACTIVATED Blankless transition frame.
 *
 * `setBlanklessLoadingWithKey(key, true)` returning SUCCESS means ArkWeb
 * already verified `errCode === SUCCESS && similarity >= 0.35` and is
 * painting the historical first-screen frame inside the `<Web>` surface. Any
 * opaque ArkUI loading overlay would sit ABOVE that surface, so it must be
 * dropped at load-dispatch time or the user keeps staring at a spinner while
 * a perfectly good frame is already visible underneath.
 *
 * Returns true ONLY when ALL THREE hold:
 *   - the Blankless enable actually activated (`activated === true`);
 *   - the session is NOT incognito (a snapshot must never be shown there);
 *   - the fail-closed proxy gate is open (no pre-gate rendering).
 *
 * Every other case keeps the normal loading fallback untouched.
 */
export function shouldDeferSpinnerForActivatedBlankless(blanklessActivated: boolean,
  isIncognito: boolean, proxyGateReady: boolean): boolean {
  return blanklessActivated && !isIncognito && proxyGateReady;
}

/**
 * Generation-guarded lifecycle around the documented two-phase SDK contract:
 * `get` before load, `set` after load.
 *
 * - Every prepare and every transition bumps `generation`. `commitAfterLoad`
 *   only consumes a pending key recorded for exactly that generation, so a
 *   profile switch / incognito entry / gate close during an in-flight load
 *   cancels the stale enable instead of activating another account's frame.
 * - `prepareBeforeLoad` always runs `get` for an eligible navigation, even
 *   when similarity is 0 (loads 1-2), because the SDK starts snapshot
 *   detection on that call and future loads need the history.
 * - `commitAfterLoad` ALWAYS completes the paired `set` when `get` succeeded:
 *   `set(key, true)` for a similar frame, `set(key, false)` for a low-
 *   similarity one (the documented capture path). A failed `get` skips the
 *   setter entirely (fail-safe); the setter is never reached for stale
 *   generations or ineligible navigations.
 * - `invalidateOnTransition` clears the GLOBAL engine cache (omitted keys)
 *   at every boundary, which is the only safe option because historical
 *   keys may predate our tracking.
 */
export class BlanklessSessionController {
  private generation: number = 0;
  private pendingKey: string = '';
  private pendingGeneration: number = 0;
  private pendingActivate: boolean = false;
  /**
   * True when the pre-load `get` reported SUCCESS. Only that case owes ArkWeb
   * the paired post-load `set` (true for a similar frame, false otherwise).
   */
  private pendingInfoSucceeded: boolean = false;
  private activeKey: string = '';
  private activeGeneration: number = 0;

  /**
   * Monotonic safe-integer generation bump. A corrupted/overflowed value is
   * normalized to 1 instead of leaking NaN/Infinity/unsafe precision into
   * stale-generation comparisons.
   */
  private bumpGeneration(): number {
    if (!Number.isSafeInteger(this.generation) || this.generation < 0
      || this.generation >= Number.MAX_SAFE_INTEGER) {
      this.generation = 1;
    } else {
      this.generation = this.generation + 1;
    }
    return this.generation;
  }

  /** Current navigation/transition generation (monotonic, starts at 0). */
  getGeneration(): number {
    return this.generation;
  }

  /** Opaque pending key; '' when no eligible load is awaiting commit. */
  getPendingKey(): string {
    return this.pendingKey;
  }

  /** Opaque key whose transition frame was successfully enabled; '' if none. */
  getActiveKey(): string {
    return this.activeKey;
  }

  /** Generation that activated `activeKey` (0 when none). */
  getActiveGeneration(): number {
    return this.activeGeneration;
  }

  /**
   * Pre-load phase. Bumps the generation unconditionally (invalidating any
   * older in-flight navigation), then:
   *   1. rejects ineligible navigations WITHOUT calling the SDK;
   *   2. calls infoProvider(key) — the documented `get` before loadUrl;
   *   3. records the pending key/generation and whether commit may enable.
   */
  prepareBeforeLoad(input: BlanklessEligibilityInput,
    infoProvider: BlanklessInfoProvider): BlanklessPrepareResult {
    this.bumpGeneration();
    this.pendingKey = '';
    this.pendingGeneration = 0;
    this.pendingActivate = false;
    this.pendingInfoSucceeded = false;
    this.activeKey = '';
    this.activeGeneration = 0;
    const decision: BlanklessEligibilityResult = evaluateBlanklessEligibility(input);
    if (!decision.allowed) {
      const blocked: BlanklessPrepareResult = {
        prepared: false,
        generation: this.generation,
        key: '',
        reason: decision.reason,
        activateOnCommit: false,
        info: emptyBlanklessInfo()
      };
      return blocked;
    }
    let info: BlanklessInfoLike = emptyBlanklessInfo();
    try {
      // A provider that throws, returns null/undefined or leaks malformed
      // numeric fields degrades to the neutral non-SUCCESS info value.
      info = sanitizeBlanklessInfo(infoProvider(decision.key));
    } catch (err) {
      // Unbound controller / unsupported engine: keep snapshots disabled.
      info = emptyBlanklessInfo();
    }
    const activate: boolean = shouldActivateBlanklessFromInfo(info);
    this.pendingKey = decision.key;
    this.pendingGeneration = this.generation;
    this.pendingActivate = activate;
    // Huawei's contract: a SUCCESSFUL `get` must be followed by the paired
    // `set` (true or false). A failed get is not part of the pair.
    this.pendingInfoSucceeded = info.errCode === BLANKLESS_ERR_SUCCESS;
    const prepared: BlanklessPrepareResult = {
      prepared: true,
      generation: this.generation,
      key: decision.key,
      reason: decision.reason,
      activateOnCommit: activate,
      info: info
    };
    return prepared;
  }

  /**
   * Post-load phase, called after the page-load API was triggered.
   *
   * Completes Huawei's mandatory `get` + `set` pair whenever the `get`
   * succeeded: `set(key, true)` for a frame at/above BLANKLESS_MIN_SIMILARITY,
   * `set(key, false)` otherwise (snapshot detection/capture must still be
   * committed or ArkWeb clears the last snapshot info and the cache stays
   * empty). A stale generation (profile switch, incognito entry, gate close,
   * newer load) is rejected silently, and a failed `get` skips the setter
   * entirely — the activator is NEVER called in either case.
   */
  commitAfterLoad(expectedGeneration: number,
    activator: BlanklessActivator): BlanklessCommitResult {
    if (!Number.isSafeInteger(expectedGeneration) || expectedGeneration < 0
      || expectedGeneration !== this.generation) {
      const stale: BlanklessCommitResult = {
        committed: false,
        activated: false,
        key: '',
        errorCode: BLANKLESS_ERR_UNKNOWN,
        reason: BLANKLESS_REASON_STALE_GENERATION
      };
      return stale;
    }
    if (this.pendingKey.length === 0) {
      const notPrepared: BlanklessCommitResult = {
        committed: false,
        activated: false,
        key: '',
        errorCode: BLANKLESS_ERR_UNKNOWN,
        reason: BLANKLESS_REASON_NOT_PREPARED
      };
      return notPrepared;
    }
    if (this.pendingGeneration !== expectedGeneration) {
      // Defensive invariant: the pending key must belong to this generation.
      const stalePending: BlanklessCommitResult = {
        committed: false,
        activated: false,
        key: '',
        errorCode: BLANKLESS_ERR_UNKNOWN,
        reason: BLANKLESS_REASON_STALE_GENERATION
      };
      return stalePending;
    }
    const key: string = this.pendingKey;
    const shouldActivate: boolean = this.pendingActivate;
    const infoSucceeded: boolean = this.pendingInfoSucceeded;
    this.pendingKey = '';
    this.pendingGeneration = 0;
    this.pendingActivate = false;
    this.pendingInfoSucceeded = false;
    if (!infoSucceeded) {
      // The pre-load `get` never reported SUCCESS (unbound controller /
      // unsupported engine). There is no snapshot-detection state to
      // complete, so the paired setter is skipped entirely (fail-safe).
      const infoFailed: BlanklessCommitResult = {
        committed: true,
        activated: false,
        key: key,
        errorCode: BLANKLESS_ERR_UNKNOWN,
        reason: BLANKLESS_REASON_SIMILARITY_GATED
      };
      return infoFailed;
    }
    let errorCode: number = BLANKLESS_ERR_UNKNOWN;
    try {
      // Paired call: true activates interpolation, false completes the
      // documented get+set capture contract for a low-similarity frame.
      errorCode = activator(key, shouldActivate);
    } catch (err) {
      errorCode = BLANKLESS_ERR_UNKNOWN;
    }
    if (!shouldActivate) {
      // `set(key, false)` was issued; interpolation stays OFF (`activated`
      // is false, so the normal loading fallback is never deferred).
      const gated: BlanklessCommitResult = {
        committed: true,
        activated: false,
        key: key,
        errorCode: errorCode,
        reason: BLANKLESS_REASON_SIMILARITY_GATED
      };
      return gated;
    }
    if (errorCode === BLANKLESS_ERR_SUCCESS) {
      this.activeKey = key;
      this.activeGeneration = expectedGeneration;
      const activated: BlanklessCommitResult = {
        committed: true,
        activated: true,
        key: key,
        errorCode: errorCode,
        reason: BLANKLESS_REASON_ACTIVATED
      };
      return activated;
    }
    const rejected: BlanklessCommitResult = {
      committed: true,
      activated: false,
      key: key,
      errorCode: errorCode,
      reason: BLANKLESS_REASON_ACTIVATION_REJECTED
    };
    return rejected;
  }

  /**
   * Transition boundary: account switch, incognito entry, logout, session
   * wipe, profile delete, theme or fingerprint/visual revision change.
   * Bumps the generation (cancelling any in-flight enable) and always runs
   * the injected GLOBAL cache clear, so old-account / old-visual pixels can
   * never be selected after the boundary. A clear failure is reported but
   * does not stop the invalidation.
   */
  invalidateOnTransition(reason: string,
    clearer: BlanklessCacheClearer): BlanklessTransitionResult {
    this.bumpGeneration();
    this.pendingKey = '';
    this.pendingGeneration = 0;
    this.pendingActivate = false;
    this.pendingInfoSucceeded = false;
    this.activeKey = '';
    this.activeGeneration = 0;
    let cleared: boolean = false;
    try {
      clearer();
      cleared = true;
    } catch (err) {
      cleared = false;
    }
    const result: BlanklessTransitionResult = {
      generation: this.generation,
      cleared: cleared,
      reason: typeof reason === 'string' ? reason : ''
    };
    return result;
  }
}

/**
 * Pure capacity resolver for setBlanklessLoadingCacheCapacity: rounds to an
 * integer MB and clamps to 0..100. Non-finite input returns -1, meaning
 * "do not call the SDK" (never silently enable a cache budget).
 */
export function resolveBlanklessCacheCapacity(capacityMb: number): number {
  if (!Number.isFinite(capacityMb)) {
    return -1;
  }
  let capacity: number = Math.round(capacityMb);
  if (!Number.isFinite(capacity)) {
    return -1;
  }
  if (capacity <= 0) {
    capacity = 0;
  }
  if (capacity > BLANKLESS_CACHE_CAPACITY_MAX_MB) {
    capacity = BLANKLESS_CACHE_CAPACITY_MAX_MB;
  }
  return capacity;
}

/**
 * Thin guarded wrapper for static setBlanklessLoadingCacheCapacity.
 * Returns the effective MB value, or -1 when the input was non-finite or
 * the call is unsupported (801) / throws. Never crashes the caller.
 */
@SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
export function configureBlanklessCacheCapacitySafe(
  capacityMb: number = BLANKLESS_CACHE_CAPACITY_MB): number {
  const resolved: number = resolveBlanklessCacheCapacity(capacityMb);
  if (resolved < 0) {
    return -1;
  }
  try {
    const effective: number = webview.WebviewController.setBlanklessLoadingCacheCapacity(resolved);
    // Defensive: unsupported/stub engines may return a non-number, a
    // negative value or a value beyond the SDK ceiling; report -1 instead of
    // leaking an unusable value into the caller.
    if (!Number.isFinite(effective) || !Number.isSafeInteger(effective)) {
      return -1;
    }
    if (effective < 0 || effective > BLANKLESS_CACHE_CAPACITY_MAX_MB) {
      return -1;
    }
    return effective;
  } catch (err) {
    return -1;
  }
}

/**
 * Thin guarded wrapper for getBlanklessInfoWithKey (`get` before load).
 * Returns a numeric-only copy; on null controller, invalid key or any
 * engine error it returns a non-SUCCESS fallback so activation is refused.
 */
@SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
export function queryBlanklessInfoSafe(controller: webview.WebviewController | null,
  key: string): BlanklessInfoLike {
  if (controller === null || typeof controller !== 'object') {
    return emptyBlanklessInfo();
  }
  if (typeof key !== 'string' || key.length === 0 || key.length > BLANKLESS_SDK_MAX_KEY_LENGTH) {
    return emptyBlanklessInfo();
  }
  try {
    const info: webview.BlanklessInfo = controller.getBlanklessInfoWithKey(key);
    const copy: BlanklessInfoLike = {
      errCode: info.errCode,
      similarity: info.similarity,
      loadingTime: info.loadingTime
    };
    return sanitizeBlanklessInfo(copy);
  } catch (err) {
    return emptyBlanklessInfo();
  }
}

/**
 * Thin guarded wrapper for setBlanklessLoadingWithKey (`set` AFTER load).
 * Mirrors SDK validation: ERR_CONTROLLER_NOT_INITED (-3) for a null
 * controller, ERR_INVALID_PARAM (-2) for an empty/over-long key, and
 * ERR_UNKNOWN (-1) when the engine call throws. Never crashes the caller.
 */
@SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
export function enableBlanklessLoadingSafe(controller: webview.WebviewController | null,
  key: string, isStart: boolean = true): number {
  if (controller === null || typeof controller !== 'object') {
    return BLANKLESS_ERR_CONTROLLER_NOT_INITED;
  }
  if (typeof key !== 'string' || key.length === 0 || key.length > BLANKLESS_SDK_MAX_KEY_LENGTH) {
    return BLANKLESS_ERR_INVALID_PARAM;
  }
  try {
    const code: number = controller.setBlanklessLoadingWithKey(key, isStart);
    // Defensive: a stub/unsupported engine must map to ERR_UNKNOWN rather
    // than a non-numeric value that could never equal SUCCESS anyway.
    return Number.isFinite(code) && Number.isInteger(code) ? code : BLANKLESS_ERR_UNKNOWN;
  } catch (err) {
    return BLANKLESS_ERR_UNKNOWN;
  }
}

/**
 * Thin guarded wrapper for static clearBlanklessLoadingCache with no keys:
 * clears EVERY cached page. This is the only safe transition clear because
 * historical keys may predate our tracking. Returns false if unsupported or
 * the call throws; never crashes the caller.
 */
@SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
export function clearAllBlanklessCacheSafe(): boolean {
  try {
    webview.WebviewController.clearBlanklessLoadingCache();
    return true;
  } catch (err) {
    return false;
  }
}

let navigationCapacityAttempted: boolean = false;
let navigationCapacityReady: boolean = false;

/** Process-global capacity is attempted once, only at a stable-shell load.
 * A phone-only/801 failure remains disabled for this process. */
export function prepareBlanklessNavigationCapacity(): boolean {
  if (!navigationCapacityAttempted) {
    navigationCapacityAttempted = true;
    navigationCapacityReady = configureBlanklessCacheCapacitySafe() >= 0;
  }
  return navigationCapacityReady;
}

export function isStableBlanklessLanding(target: string): boolean {
  return /^https:\/\/(www\.)?chatgpt\.com\/?$/i.test(target);
}
