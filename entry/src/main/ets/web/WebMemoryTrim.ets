/**
 * WebMemoryTrim.ets — memory-pressure → ArkWeb trim bridge.
 *
 * Ported from ArkWeb-Muse `web/WebLifecycle.ets` (trim bridge) so the
 * already-present `core/performance/MemoryPressurePolicy` finally drives the
 * live `<Web>`:
 *
 *   EntryAbility.onMemoryLevel
 *     → MemoryPressurePolicy.evaluate(level, now)      (pure, cooldowns)
 *     → WebMemoryTrimSink.apply(plan)                  (static sink)
 *     → trimMemoryByPressureLevel / BFCache / RAM cache
 *
 * Hard invariants (inherited from the policy):
 *   - the live chatgpt.com WebView is never destroyed;
 *   - cookies, localStorage and the persistent disk cache are never cleared
 *     (`removeCache(false)` is RAM-only);
 *   - the static engine trim is a no-op when the engine is absent.
 *
 * The static sink exists because `UIAbility.onMemoryLevel` has no reference
 * to the page's `WebviewController`; the page attaches/detaches it around
 * `onControllerAttached` / `aboutToDisappear`.
 */

import { webview } from '@kit.ArkWeb';
import { MemoryTrimPlan } from '../core/performance/MemoryPressurePolicy';

/** High-pressure BFCache sizing: at most one page for 30 seconds. */
export const BF_CACHE_PRESSURE_SIZE: number = 1;
export const BF_CACHE_PRESSURE_TTL_SEC: number = 30;

/**
 * `removeCache(clearRom)` argument used by the pressure trim: RAM ONLY.
 * `false` clears the engine's in-memory cache while leaving the persistent
 * disk (ROM) cache, cookies and localStorage 100% untouched — never flip
 * this to `true` on a memory-pressure path.
 */
export const WEB_RAM_CACHE_CLEAR_ROM: boolean = false;

/**
 * How long a pressure-tightened BFCache stays at 1 page / 30 s before the
 * page's normal configuration (3 pages / 600 s) is restored.
 */
export const WEB_MEMORY_RESTORE_DELAY_MS: number = 30000;

/**
 * Pure mapping from an evaluated memory trim plan to ArkWeb's PressureLevel:
 *   purgeInactiveWebCaches       → CRITICAL (free all possible engine memory)
 *   trimWebBackForwardCache only → MODERATE (cheap buffers only)
 *   no web work                  → null, so no engine call is made at all.
 */
export function resolveWebPressureLevel(plan: MemoryTrimPlan): webview.PressureLevel | null {
  if (plan.purgeInactiveWebCaches) {
    return webview.PressureLevel.MEMORY_PRESSURE_LEVEL_CRITICAL;
  }
  if (plan.trimWebBackForwardCache) {
    return webview.PressureLevel.MEMORY_PRESSURE_LEVEL_MODERATE;
  }
  return null;
}

/**
 * Apply one evaluated memory trim plan to ArkWeb.
 *
 * - `trimMemoryByPressureLevel` is a STATIC engine-wide call: it trims the
 *   engine's inactive caches only — never the live document, never cookies.
 * - When `trimWebBackForwardCache` is set, the live controller's BFCache is
 *   additionally tightened to one page / 30 s (the sink restores the normal
 *   configuration afterwards).
 * - When `clearRamCache` is granted, the live controller's RAM-only cache is
 *   flushed via `removeCache(false)`: heavy image/JS cache spikes are
 *   reclaimed immediately while the persistent disk cache, cookies and login
 *   state survive. MODERATE / LOW plans never reach this branch.
 * - Every call is individually guarded: a trim must never crash the app.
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
    try {
      const options: webview.BackForwardCacheOptions = new webview.BackForwardCacheOptions();
      options.size = BF_CACHE_PRESSURE_SIZE;
      options.timeToLive = BF_CACHE_PRESSURE_TTL_SEC;
      controller.setBackForwardCacheOptions(options);
    } catch (err) {
      // BackForwardCache unavailable or controller not attached — non-fatal.
    }
  }
  if (plan.clearRamCache && controller !== null) {
    try {
      // RAM only: disk cache, cookies and localStorage stay intact.
      controller.removeCache(WEB_RAM_CACHE_CLEAR_ROM);
    } catch (err) {
      // Controller not attached to a Web component (17100001) — non-fatal.
    }
  }
}

/**
 * Static bridge between `UIAbility.onMemoryLevel` and the live page
 * controller. The page owns attach/detach; the ability only forwards plans.
 *
 * The restore callback is supplied by the page (it knows the normal BFCache
 * configuration). A pressure-tightened BFCache is restored once after
 * `WEB_MEMORY_RESTORE_DELAY_MS`; repeated pressure reports coalesce into a
 * single pending restore timer.
 */
export class WebMemoryTrimSink {
  private static liveController: webview.WebviewController | null = null;
  private static restoreBfCache: (() => void) | null = null;
  private static restoreTimerId: number = -1;

  /** Register the live page controller and its BFCache restore callback. */
  static attach(controller: webview.WebviewController, restoreBfCache: () => void): void {
    WebMemoryTrimSink.liveController = controller;
    WebMemoryTrimSink.restoreBfCache = restoreBfCache;
  }

  /** Unregister on page teardown; never leaves a dangling controller. */
  static detach(controller: webview.WebviewController): void {
    if (WebMemoryTrimSink.liveController === controller) {
      WebMemoryTrimSink.liveController = null;
      WebMemoryTrimSink.restoreBfCache = null;
    }
    WebMemoryTrimSink.clearRestoreTimer();
  }

  /** True while a page controller is registered (diagnostics/tests). */
  static hasController(): boolean {
    return WebMemoryTrimSink.liveController !== null;
  }

  /** Apply an evaluated trim plan to the registered live controller. */
  static apply(plan: MemoryTrimPlan): void {
    const controller: webview.WebviewController | null = WebMemoryTrimSink.liveController;
    if (plan.trimWebBackForwardCache && controller !== null &&
      WebMemoryTrimSink.restoreBfCache !== null) {
      WebMemoryTrimSink.armRestoreTimer();
    }
    applyWebMemoryTrim(plan, controller);
  }

  private static armRestoreTimer(): void {
    WebMemoryTrimSink.clearRestoreTimer();
    WebMemoryTrimSink.restoreTimerId = setTimeout((): void => {
      WebMemoryTrimSink.restoreTimerId = -1;
      const restore: (() => void) | null = WebMemoryTrimSink.restoreBfCache;
      if (restore !== null) {
        try {
          restore();
        } catch (err) {
          // Page torn down between arm and fire — non-fatal.
        }
      }
    }, WEB_MEMORY_RESTORE_DELAY_MS);
  }

  private static clearRestoreTimer(): void {
    if (WebMemoryTrimSink.restoreTimerId >= 0) {
      clearTimeout(WebMemoryTrimSink.restoreTimerId);
      WebMemoryTrimSink.restoreTimerId = -1;
    }
  }
}
