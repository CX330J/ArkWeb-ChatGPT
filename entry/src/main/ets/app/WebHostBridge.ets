/**
 * WebHostBridge.ets — Stage 2 bridge for the web-host helper subset that
 * AppCoordinator consumes.
 *
 * The full implementations live in the reference web layer
 * (`web/BlanklessLoadingPolicy.ets`, `web/WebLifecycle.ets`,
 * `web/WebEnhancementScripts.ets`). That directory is owned by the parallel
 * web-host workstream in this stage, so the exact contracts the coordinator
 * calls are reproduced here 1:1 (same SDK calls, same guards, same defaults)
 * with ChatGPT origins. Stage 3 may repoint AppCoordinator's imports at the
 * real web/* modules without changing any coordinator logic.
 */

import { webview } from '@kit.ArkWeb';
import { MemoryTrimPlan } from '../core/performance/MemoryPressurePolicy';

// ---------------------------------------------------------------------------
// Blankless loading (subset of web/BlanklessLoadingPolicy.ets)
// ---------------------------------------------------------------------------

/** Engine-global Blankless cache budget for this process (MB). */
export const BLANKLESS_CACHE_CAPACITY_MB: number = 24;
/** SDK upper bound for setBlanklessLoadingCacheCapacity. */
const BLANKLESS_CACHE_CAPACITY_MAX_MB: number = 100;

/** Pure capacity resolver: integer MB clamped to 0..100, -1 = do not call. */
export function resolveBlanklessCacheCapacity(capacityMb: number): number {
  if (!Number.isFinite(capacityMb)) {
    return -1;
  }
  let capacity: number = Math.round(capacityMb);
  if (capacity < 0) {
    capacity = 0;
  }
  if (capacity > BLANKLESS_CACHE_CAPACITY_MAX_MB) {
    capacity = BLANKLESS_CACHE_CAPACITY_MAX_MB;
  }
  return capacity;
}

/**
 * Guarded wrapper for static setBlanklessLoadingCacheCapacity.
 * Returns the effective MB value, or -1 when unsupported / throwing.
 */
export function configureBlanklessCacheCapacitySafe(
  capacityMb: number = BLANKLESS_CACHE_CAPACITY_MB): number {
  const resolved: number = resolveBlanklessCacheCapacity(capacityMb);
  if (resolved < 0) {
    return -1;
  }
  try {
    const effective: number = webview.WebviewController.setBlanklessLoadingCacheCapacity(resolved);
    return Number.isFinite(effective) ? effective : -1;
  } catch (err) {
    return -1;
  }
}

/** Guarded wrapper for the engine-global Blankless cache clear. */
export function clearAllBlanklessCacheSafe(): boolean {
  try {
    webview.WebviewController.clearBlanklessLoadingCache();
    return true;
  } catch (err) {
    return false;
  }
}

// ---------------------------------------------------------------------------
// ChatGPT origin predicate (mirror of the reference isMuseOrigin)
// ---------------------------------------------------------------------------

/** ChatGPT/OpenAI web hosts treated as first-party pages. */
const CHATGPT_ORIGIN_HOSTS: Array<string> = ['chatgpt.com', 'openai.com'];

/** True when every character is an ASCII digit (port validation). */
function isDigitsOnly(value: string): boolean {
  if (value.length === 0) {
    return false;
  }
  for (let i = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    if (code < 48 || code > 57) {
      return false;
    }
  }
  return true;
}

/**
 * True only for `https://chatgpt.com`, `https://openai.com` and their HTTPS
 * subdomains (`auth.openai.com`, `*.chatgpt.com`). Mirrors the reference
 * `isMuseOrigin` parsing exactly, with the ChatGPT origin set.
 */
export function isChatGptOrigin(rawUrl: string): boolean {
  const trimmed: string = rawUrl.trim().toLowerCase();
  const schemePrefix: string = 'https://';
  if (!trimmed.startsWith(schemePrefix)) {
    return false;
  }
  let authority: string = trimmed.substring(schemePrefix.length);
  const slash: number = authority.indexOf('/');
  if (slash >= 0) {
    authority = authority.substring(0, slash);
  }
  const query: number = authority.indexOf('?');
  if (query >= 0) {
    authority = authority.substring(0, query);
  }
  const hash: number = authority.indexOf('#');
  if (hash >= 0) {
    authority = authority.substring(0, hash);
  }
  if (authority.length === 0 || authority.indexOf('@') >= 0) {
    return false;
  }
  const portColon: number = authority.lastIndexOf(':');
  if (portColon >= 0) {
    const port: string = authority.substring(portColon + 1);
    if (!isDigitsOnly(port)) {
      return false;
    }
    authority = authority.substring(0, portColon);
  }
  for (let i = 0; i < CHATGPT_ORIGIN_HOSTS.length; i++) {
    const host: string = CHATGPT_ORIGIN_HOSTS[i];
    if (authority === host || authority.endsWith('.' + host)) {
      return true;
    }
  }
  return false;
}

// ---------------------------------------------------------------------------
// Back/forward cache + memory trim (subset of web/WebLifecycle.ets)
// ---------------------------------------------------------------------------

/** Default pages kept alive in the back/forward cache (d.ts max is 50). */
export const BF_CACHE_DEFAULT_SIZE: number = 6;
/** Default back/forward cache lifetime in seconds. */
export const BF_CACHE_DEFAULT_TTL_SEC: number = 600;
/** BackForwardCacheOptions.size valid range (d.ts: default 1, max 50). */
const BF_CACHE_MIN_SIZE: number = 1;
const BF_CACHE_MAX_SIZE: number = 50;
/** Conservative TTL bounds: 1 second .. 7 days. */
const BF_CACHE_MIN_TTL_SEC: number = 1;
const BF_CACHE_MAX_TTL_SEC: number = 604800;
/** High-pressure BFCache sizing: at most one page for 30 seconds. */
const BF_CACHE_PRESSURE_SIZE: number = 1;
const BF_CACHE_PRESSURE_TTL_SEC: number = 30;

/** Sanitized BackForwardCacheOptions payload (pure, unit-testable). */
interface BfCacheSettings {
  size: number;
  timeToLive: number;
}

/** Clamp a requested page count into the engine-supported range. */
function clampBfCacheSize(size: number): number {
  if (!Number.isFinite(size)) {
    return BF_CACHE_DEFAULT_SIZE;
  }
  const floored: number = Math.floor(size);
  if (floored < BF_CACHE_MIN_SIZE) {
    return BF_CACHE_MIN_SIZE;
  }
  if (floored > BF_CACHE_MAX_SIZE) {
    return BF_CACHE_MAX_SIZE;
  }
  return floored;
}

/** Clamp a requested cache lifetime into a safe range. */
function clampBfCacheTtlSec(ttlSec: number): number {
  if (!Number.isFinite(ttlSec)) {
    return BF_CACHE_DEFAULT_TTL_SEC;
  }
  const floored: number = Math.floor(ttlSec);
  if (floored < BF_CACHE_MIN_TTL_SEC) {
    return BF_CACHE_MIN_TTL_SEC;
  }
  if (floored > BF_CACHE_MAX_TTL_SEC) {
    return BF_CACHE_MAX_TTL_SEC;
  }
  return floored;
}

/** Resolve a requested size/TTL pair into engine-safe values. */
function resolveBfCacheSettings(size: number, ttlSec: number): BfCacheSettings {
  const settings: BfCacheSettings = {
    size: clampBfCacheSize(size),
    timeToLive: clampBfCacheTtlSec(ttlSec)
  };
  return settings;
}

/**
 * Apply back/forward cache options to the controller safely. Missing
 * back-forward cache support (older engine) throws BusinessError; the helper
 * swallows it — smoothness tuning must never break page load.
 */
export function configureControllerPerformance(
  controller: webview.WebviewController,
  bfCacheSize: number = BF_CACHE_DEFAULT_SIZE,
  bfCacheTtlSec: number = BF_CACHE_DEFAULT_TTL_SEC
): void {
  try {
    const settings: BfCacheSettings = resolveBfCacheSettings(bfCacheSize, bfCacheTtlSec);
    const options: webview.BackForwardCacheOptions = new webview.BackForwardCacheOptions();
    options.size = settings.size;
    options.timeToLive = settings.timeToLive;
    controller.setBackForwardCacheOptions(options);
  } catch (err) {
    // BackForwardCache unavailable or parameters rejected — non-fatal.
  }
}

/**
 * Pure mapping from an evaluated memory trim plan to ArkWeb's PressureLevel:
 *   purgeInactiveWebCaches       → CRITICAL
 *   trimWebBackForwardCache only → MODERATE
 *   no web work                  → null, so no engine call is made at all.
 */
function resolveWebPressureLevel(plan: MemoryTrimPlan): webview.PressureLevel | null {
  if (plan.purgeInactiveWebCaches) {
    return webview.PressureLevel.MEMORY_PRESSURE_LEVEL_CRITICAL;
  }
  if (plan.trimWebBackForwardCache) {
    return webview.PressureLevel.MEMORY_PRESSURE_LEVEL_MODERATE;
  }
  return null;
}

/** RAM-only cache flush argument: cookies / localStorage stay intact. */
const WEB_RAM_CACHE_CLEAR_ROM: boolean = false;

/**
 * Apply one evaluated memory trim plan to ArkWeb. Every call is individually
 * guarded: a trim must never crash the app.
 */
export function applyWebMemoryTrim(plan: MemoryTrimPlan,
  controller: webview.WebviewController | null): void {
  const pressure: webview.PressureLevel | null = resolveWebPressureLevel(plan);
  if (pressure !== null) {
    try {
      webview.WebviewController.trimMemoryByPressureLevel(pressure);
    } catch (err) {
      // Engine without the API or not initialized — non-fatal.
    }
  }
  if (plan.trimWebBackForwardCache && controller !== null) {
    configureControllerPerformance(controller, BF_CACHE_PRESSURE_SIZE, BF_CACHE_PRESSURE_TTL_SEC);
  }
  if (plan.clearRamCache && controller !== null) {
    try {
      controller.removeCache(WEB_RAM_CACHE_CLEAR_ROM);
    } catch (err) {
      // Controller not attached to a Web component (17100001) — non-fatal.
    }
  }
}

// ---------------------------------------------------------------------------
// Default enhancement scripts (subset of web/WebEnhancementScripts.ets)
// ---------------------------------------------------------------------------

/**
 * Stage 2: the full default enhancement bundle (theme report, hover fix,
 * scroll perf, web-notification bridge, icon boost) ships with the web-host
 * workstream. Until then the coordinator's document-start list carries the
 * fingerprint scripts only; Stage 3 swaps this import for the real
 * `web/WebEnhancementScripts.buildDefaultEnhancementScripts`.
 */
export function buildDefaultEnhancementScripts(): Array<ScriptItem> {
  const scripts: Array<ScriptItem> = [];
  return scripts;
}
