/**
 * MemoryPressurePolicy.ets — deterministic HarmonyOS memory-pressure policy.
 *
 * Maps `AbilityConstant.MemoryLevel` into a structured trim plan for the
 * app's disposable caches. The policy is PURE (no I/O, no Kit calls, no
 * timers): the host feeds the level and a monotonic timestamp, and the
 * policy returns exactly what may be trimmed — or `null` while the cooldown
 * window suppresses a repeated trim.
 *
 * Hard invariants (never overridden by any level):
 *   - ACTIVE SESSION COOKIES ARE NEVER TOUCHED (`keepActiveSessionCookies`).
 *   - The LIVE `chatgpt.com` WEBVIEW IS NEVER DESTROYED (`keepLiveChatGptWebView`).
 *   - Only inactive/back-forward web caches may be purged; the foreground
 *     profile's cookies, storage and live renderer survive every level.
 *
 * Level mapping:
 *   MODERATE (0)             → UI caches
 *   LOW (1)                  → UI + fingerprint + web back/forward caches
 *   CRITICAL (2)             → everything, including inactive web caches and
 *                              ArkWeb's RAM-only cache (disk/cookies kept)
 *   UI_HIDDEN (3)            → UI caches (hidden UI cannot repaint anyway)
 *   BACKGROUND_MODERATE (4)  → UI + web back/forward caches
 *   BACKGROUND_LOW (5)       → everything except the live WebView
 *   BACKGROUND_CRITICAL (6)  → everything except the live WebView
 *
 * Cooldown: a repeated plan at the same or lower severity inside
 * `MEMORY_TRIM_COOLDOWN_MS` is suppressed, so a flapping memory-level
 * callback can never thrash the caches. A severity ESCALATION always
 * bypasses the cooldown — freeing more memory is urgent.
 *
 * RAM-cache flush guard (Iter 46C): even when the trim plan itself is
 * admitted (e.g. CRITICAL repeating after the 3 s cooldown while the user
 * scrolls a media-heavy chat), the destructive RAM-only ArkWeb cache flush
 * (`removeCache(false)`) is additionally rate-limited to one per
 * `RAM_CACHE_FLUSH_COOLDOWN_MS` (30 s) while the app is foreground. A
 * foreground pressure burst therefore keeps purging inactive caches and
 * trimming BFCache but never re-decodes the visible textures every few
 * seconds. Hidden / background plans (UI_HIDDEN, BACKGROUND_*) flush
 * immediately — nothing visible can jank — and a backwards wall clock can
 * never lock the flush out permanently.
 */

import { AbilityConstant } from '@kit.AbilityKit';

/** Default quiet window between two non-escalating trim passes. */
export const MEMORY_TRIM_COOLDOWN_MS: number = 3000;

/**
 * Default quiet window between two foreground RAM-only cache flushes
 * (`WebviewController.removeCache(false)`). Re-decoding the visible
 * image/JS textures is the expensive part of a pressure trim, so repeated
 * CRITICAL callbacks must never flush more than once per this window while
 * the user is actively scrolling.
 */
export const RAM_CACHE_FLUSH_COOLDOWN_MS: number = 30000;

/** Ordered trim severity; a higher value always bypasses the cooldown. */
export enum MemoryTrimSeverity {
  NONE = 0,
  LIGHT = 1,
  STANDARD = 2,
  AGGRESSIVE = 3,
  BACKGROUND_CRITICAL = 4
}

/**
 * Structured trim decision. The `trim*` / `purge*` / `clear*` flags are the
 * only destructive permissions granted; the two `keep*` flags are always
 * true and document the non-negotiable session invariants.
 */
export interface MemoryTrimPlan {
  /** Raw level that produced this plan. */
  readonly level: AbilityConstant.MemoryLevel;
  /** Stable lower-case name for logs / diagnostics. */
  readonly levelName: string;
  /** Escalation rank used by the cooldown gate. */
  readonly severity: MemoryTrimSeverity;
  /** Safe to drop decoded images / layout caches / off-screen UI caches. */
  readonly trimUiCaches: boolean;
  /** Safe to drop cached fingerprint render artifacts (never profiles). */
  readonly trimFingerprintCache: boolean;
  /** Safe to clear WebView back/forward history caches (never live page). */
  readonly trimWebBackForwardCache: boolean;
  /** Safe to purge INACTIVE profile web caches (never the live chatgpt.com one). */
  readonly purgeInactiveWebCaches: boolean;
  /**
   * Safe to clear ArkWeb's RAM-only cache (`removeCache(clearRom = false)`).
   * The persistent disk cache, cookies, localStorage and the live document
   * all survive; only the in-memory image/JS cache is dropped. Granted for
   * CRITICAL-class plans only (exactly the plans that already purge inactive
   * web caches) — MODERATE / LOW / UI_HIDDEN / BACKGROUND_MODERATE never
   * grant it. The stateful policy may additionally downgrade it to false
   * while the foreground RAM-flush cooldown is active; the cheaper purge
   * flags stay untouched.
   */
  readonly clearRamCache: boolean;
  /** ALWAYS true: the active session's cookies survive every pressure level. */
  readonly keepActiveSessionCookies: boolean;
  /** ALWAYS true: the live chatgpt.com WebView is never destroyed. */
  readonly keepLiveChatGptWebView: boolean;
  /** True when at least one trim flag is set. */
  readonly hasWork: boolean;
}

/** Builds a fully-populated plan; the two keep-invariants are hardcoded. */
function buildPlan(level: AbilityConstant.MemoryLevel, levelName: string,
  severity: MemoryTrimSeverity, trimUiCaches: boolean, trimFingerprintCache: boolean,
  trimWebBackForwardCache: boolean, purgeInactiveWebCaches: boolean): MemoryTrimPlan {
  const plan: MemoryTrimPlan = {
    level: level,
    levelName: levelName,
    severity: severity,
    trimUiCaches: trimUiCaches,
    trimFingerprintCache: trimFingerprintCache,
    trimWebBackForwardCache: trimWebBackForwardCache,
    purgeInactiveWebCaches: purgeInactiveWebCaches,
    // RAM-only engine cache flush is granted exactly for CRITICAL-class
    // plans (the same plans allowed to purge inactive web caches).
    clearRamCache: purgeInactiveWebCaches,
    keepActiveSessionCookies: true,
    keepLiveChatGptWebView: true,
    hasWork: trimUiCaches || trimFingerprintCache || trimWebBackForwardCache
      || purgeInactiveWebCaches
  };
  return plan;
}

/**
 * Maps one memory level to its trim plan. Unknown enum values fall back to
 * the conservative MODERATE plan (UI caches only) — never to a destructive
 * one.
 */
export function planForMemoryLevel(level: AbilityConstant.MemoryLevel): MemoryTrimPlan {
  if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL) {
    return buildPlan(level, 'critical', MemoryTrimSeverity.AGGRESSIVE,
      true, true, true, true);
  }
  if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL) {
    return buildPlan(level, 'background-critical', MemoryTrimSeverity.BACKGROUND_CRITICAL,
      true, true, true, true);
  }
  if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW) {
    return buildPlan(level, 'low', MemoryTrimSeverity.STANDARD,
      true, true, true, false);
  }
  if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW) {
    return buildPlan(level, 'background-low', MemoryTrimSeverity.AGGRESSIVE,
      true, true, true, true);
  }
  if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_MODERATE) {
    return buildPlan(level, 'background-moderate', MemoryTrimSeverity.STANDARD,
      true, false, true, false);
  }
  if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_UI_HIDDEN) {
    return buildPlan(level, 'ui-hidden', MemoryTrimSeverity.LIGHT,
      true, false, false, false);
  }
  // MEMORY_LEVEL_MODERATE and any future/unknown value: lightest safe plan.
  return buildPlan(level, 'moderate', MemoryTrimSeverity.LIGHT,
    true, false, false, false);
}

/**
 * Cooldown gate. Deterministic: same inputs → same decision.
 *
 *   - no work to do                    → false
 *   - first-ever trim                  → true
 *   - severity escalation              → true (bypasses cooldown)
 *   - same/lower severity after window → true
 *   - same/lower severity inside window→ false (suppressed)
 *
 * A backwards clock (`nowMs < lastAppliedAtMs`) is treated as "inside the
 * window" and suppressed rather than risking a trim storm.
 */
export function shouldApplyMemoryTrim(lastAppliedAtMs: number,
  lastSeverity: MemoryTrimSeverity, nextPlan: MemoryTrimPlan, nowMs: number,
  cooldownMs: number): boolean {
  if (!nextPlan.hasWork) {
    return false;
  }
  if (lastAppliedAtMs < 0) {
    return true;
  }
  if (nextPlan.severity > lastSeverity) {
    return true;
  }
  const safeCooldown: number = cooldownMs > 0 ? cooldownMs : 0;
  return nowMs - lastAppliedAtMs >= safeCooldown;
}

/**
 * True for the hidden / background trim classes. Their work happens while
 * nothing is visible, so a RAM-cache flush can never cause scroll jank and
 * must never be delayed by the foreground flush cooldown.
 */
export function isBackgroundClassTrim(plan: MemoryTrimPlan): boolean {
  return plan.level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_UI_HIDDEN
    || plan.level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_MODERATE
    || plan.level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW
    || plan.level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL;
}

/**
 * Pure RAM-cache-flush gate — the second, slower cooldown that protects the
 * live renderer from re-decoding visible textures during a foreground
 * pressure burst.
 *
 *   - plan does not request the flush        → false
 *   - hidden / background plan               → true  (nothing visible janks)
 *   - first-ever flush                       → true
 *   - wall clock moved backwards             → true  (re-stamp from the new
 *     clock; a clock jump can never lock the flush out permanently)
 *   - last flush inside `cooldownMs`         → false (suppressed)
 *   - last flush at/after the window         → true
 *
 * Suppression NEVER blocks the cheaper `purgeInactiveWebCaches` /
 * `trimWebBackForwardCache` work: only the destructive RAM-only flush is
 * deferred.
 */
export function shouldFlushRamCache(lastRamFlushAtMs: number, plan: MemoryTrimPlan,
  nowMs: number, cooldownMs: number): boolean {
  if (!plan.clearRamCache) {
    return false;
  }
  if (isBackgroundClassTrim(plan)) {
    return true;
  }
  if (lastRamFlushAtMs < 0) {
    return true;
  }
  if (nowMs < lastRamFlushAtMs) {
    // The stored stamp is in the future relative to the new clock: it is
    // meaningless. Admit one flush and let the stateful layer re-stamp from
    // `nowMs`, so a backwards clock jump can never freeze the flush forever.
    return true;
  }
  const safeCooldown: number = cooldownMs > 0 ? cooldownMs : 0;
  return nowMs - lastRamFlushAtMs >= safeCooldown;
}

/**
 * Copies a plan with the destructive RAM-only flush revoked. Every other
 * permission (including `purgeInactiveWebCaches` and
 * `trimWebBackForwardCache`) is preserved, so a suppressed flush never
 * blocks the cheaper pressure work.
 */
export function withoutRamCacheFlush(plan: MemoryTrimPlan): MemoryTrimPlan {
  const downgraded: MemoryTrimPlan = {
    level: plan.level,
    levelName: plan.levelName,
    severity: plan.severity,
    trimUiCaches: plan.trimUiCaches,
    trimFingerprintCache: plan.trimFingerprintCache,
    trimWebBackForwardCache: plan.trimWebBackForwardCache,
    purgeInactiveWebCaches: plan.purgeInactiveWebCaches,
    clearRamCache: false,
    keepActiveSessionCookies: plan.keepActiveSessionCookies,
    keepLiveChatGptWebView: plan.keepLiveChatGptWebView,
    hasWork: plan.hasWork
  };
  return downgraded;
}

/**
 * Stateful cooldown wrapper around the pure policy. The host calls
 * `evaluate(level, nowMs)` from `onMemoryLevel`; a `null` result means the
 * callback was suppressed (nothing to trim, or still cooling down).
 *
 * The class performs no I/O and no trimming itself — it only decides.
 */
export class MemoryPressurePolicy {
  private readonly cooldownMs: number;
  private readonly ramCacheFlushCooldownMs: number;
  private lastAppliedAtMs: number = -1;
  private lastSeverity: MemoryTrimSeverity = MemoryTrimSeverity.NONE;
  /** Only the level name is retained — never the whole applied plan object. */
  private lastLevelName: string = '';
  private lastRamFlushAtMs: number = -1;

  constructor(cooldownMs: number = MEMORY_TRIM_COOLDOWN_MS,
    ramCacheFlushCooldownMs: number = RAM_CACHE_FLUSH_COOLDOWN_MS) {
    this.cooldownMs = cooldownMs > 0 ? cooldownMs : 0;
    this.ramCacheFlushCooldownMs =
      ramCacheFlushCooldownMs > 0 ? ramCacheFlushCooldownMs : 0;
  }

  /**
   * Returns the plan to apply, or null when suppressed by the trim cooldown.
   *
   * A plan admitted by the trim cooldown may still be downgraded: while the
   * foreground RAM-flush cooldown is active, `clearRamCache` is revoked but
   * every other permission (inactive-cache purge, BFCache trim, UI trim) is
   * kept, so the anti-thrash guard never blocks the cheap work.
   */
  evaluate(level: AbilityConstant.MemoryLevel, nowMs: number): MemoryTrimPlan | null {
    const plan: MemoryTrimPlan = planForMemoryLevel(level);
    if (!shouldApplyMemoryTrim(this.lastAppliedAtMs, this.lastSeverity, plan,
      nowMs, this.cooldownMs)) {
      return null;
    }
    this.lastAppliedAtMs = nowMs;
    this.lastSeverity = plan.severity;
    let applied: MemoryTrimPlan = plan;
    if (plan.clearRamCache) {
      if (shouldFlushRamCache(this.lastRamFlushAtMs, plan, nowMs,
        this.ramCacheFlushCooldownMs)) {
        this.lastRamFlushAtMs = nowMs;
      } else {
        applied = withoutRamCacheFlush(plan);
      }
    }
    this.lastLevelName = applied.levelName;
    return applied;
  }

  /**
   * Clears every cooldown history (trim + RAM flush), e.g. after an explicit
   * foreground/background swap.
   */
  reset(): void {
    this.lastAppliedAtMs = -1;
    this.lastSeverity = MemoryTrimSeverity.NONE;
    this.lastLevelName = '';
    this.lastRamFlushAtMs = -1;
  }

  getCooldownMs(): number {
    return this.cooldownMs;
  }

  /** Foreground RAM-only cache-flush quiet window (ms). */
  getRamCacheFlushCooldownMs(): number {
    return this.ramCacheFlushCooldownMs;
  }

  getLastAppliedAtMs(): number {
    return this.lastAppliedAtMs;
  }

  /** Timestamp of the last admitted RAM-only flush (-1 = never). */
  getLastRamFlushAtMs(): number {
    return this.lastRamFlushAtMs;
  }

  /** Name of the last applied plan ('' before the first apply). */
  getLastLevelName(): string {
    return this.lastLevelName;
  }
}
