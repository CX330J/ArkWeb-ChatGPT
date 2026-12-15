/**
 * RenderAnrPolicy.ets — renderer ANR (not-responding) policy.
 *
 * Ported from ArkWeb-Muse `web/WebLifecycle.ets` (device-proven on
 * Pura 80 / API 26). ChatGPT previously had `onRenderExited` counters but no
 * `onRenderProcessNotResponding` handling at all: a wedged renderer kept the
 * page frozen until the user killed the app.
 *
 * Flow: the engine reports an unresponsive renderer → the host arms one
 * grace timer → if `onRenderProcessResponding` arrives first the episode is
 * cancelled; otherwise the host terminates the renderer once (the existing
 * `onRenderExited` backoff then reloads). Recoveries are bounded by a
 * cooldown and a sliding-window cap, so a page that reliably hangs cannot
 * thrash the app with terminate/reload cycles.
 *
 * No timers live in this class: the host owns `setTimeout` and calls
 * `onGraceElapsed`, which keeps every branch unit-testable.
 */

/**
 * Grace period granted to a renderer that reported "not responding" before
 * the host terminates it. The engine fires `onRenderProcessNotResponding`
 * when an input event or a navigation commit already timed out, so a short
 * additional wait lets transient jank recover on its own.
 */
// Long ChatGPT turns can block the renderer for several seconds while
// Markdown/KaTeX or an upload is laid out. Only a genuinely wedged renderer
// should be recovered automatically.
export const ANR_GRACE_PERIOD_MS: number = 15000;
/** Minimum gap between two renderer recoveries (anti-thrash). */
export const ANR_RECOVERY_COOLDOWN_MS: number = 30000;
/** Sliding window for the recovery cap. */
export const ANR_RECOVERY_WINDOW_MS: number = 300000;
/** Maximum renderer recoveries inside one sliding window. */
export const ANR_MAX_RECOVERIES_PER_WINDOW: number = 3;

/**
 * Pure policy for `onRenderProcessNotResponding` /
 * `onRenderProcessResponding` (web.d.ts, @since 12).
 */
export class RenderAnrPolicy {
  private awaitingResponse: boolean = false;
  private graceDeadlineMs: number = -1;
  private recoveries: Array<number> = [];
  private lastReason: number = -1;

  /**
   * Feed `onRenderProcessNotResponding`. Returns true when the host should
   * arm the one-shot grace timer. The engine may fire this callback
   * repeatedly while the renderer stays stuck; only the first report of an
   * episode arms a timer.
   */
  onNotResponding(reason: number, nowMs: number = Date.now()): boolean {
    this.lastReason = reason;
    if (this.awaitingResponse) {
      return false;
    }
    this.awaitingResponse = true;
    this.graceDeadlineMs = nowMs + ANR_GRACE_PERIOD_MS;
    return true;
  }

  /**
   * Feed `onRenderProcessResponding`. Returns true when this cancelled a
   * pending episode (the renderer recovered on its own before the grace
   * timer fired).
   */
  onResponding(_nowMs: number = Date.now()): boolean {
    const cancelled: boolean = this.awaitingResponse;
    this.awaitingResponse = false;
    this.graceDeadlineMs = -1;
    return cancelled;
  }

  /**
   * Grace timer fired. True → the host should terminate the stuck renderer
   * now. False → the renderer responded first, the timer fired early for a
   * newer episode, or the cooldown/window cap currently forbids recovery.
   */
  onGraceElapsed(nowMs: number = Date.now()): boolean {
    if (!this.awaitingResponse) {
      return false;
    }
    if (nowMs < this.graceDeadlineMs) {
      return false;
    }
    this.awaitingResponse = false;
    this.graceDeadlineMs = -1;
    return this.canRecoverNow(nowMs);
  }

  /** Record a recovery the host actually performed (terminate succeeded). */
  onRecoveryPerformed(nowMs: number = Date.now()): void {
    this.pruneRecoveryWindow(nowMs);
    this.recoveries.push(nowMs);
  }

  /** True when the cooldown and the sliding-window cap both allow recovery. */
  canRecoverNow(nowMs: number): boolean {
    this.pruneRecoveryWindow(nowMs);
    if (this.recoveries.length >= ANR_MAX_RECOVERIES_PER_WINDOW) {
      return false;
    }
    if (this.recoveries.length > 0) {
      const last: number = this.recoveries[this.recoveries.length - 1];
      if (nowMs >= last && (nowMs - last) < ANR_RECOVERY_COOLDOWN_MS) {
        return false;
      }
    }
    return true;
  }

  /** Whether an ANR episode is waiting for its grace timer / response. */
  isAwaitingResponse(): boolean {
    return this.awaitingResponse;
  }

  /** Recovery timestamps still inside the sliding window (test hook). */
  getRecoveryCount(): number {
    return this.recoveries.length;
  }

  /** Last `RenderProcessNotRespondingReason` value reported (test hook). */
  getLastReason(): number {
    return this.lastReason;
  }

  /** Drop recoveries that fell out of the sliding window. */
  private pruneRecoveryWindow(nowMs: number): void {
    const kept: Array<number> = [];
    for (let i = 0; i < this.recoveries.length; i++) {
      const at: number = this.recoveries[i];
      // Future timestamps (clock moved backwards) stay: the cap still
      // bounds them, and dropping them would allow an unbounded storm.
      if (nowMs < at || (nowMs - at) < ANR_RECOVERY_WINDOW_MS) {
        kept.push(at);
      }
    }
    this.recoveries = kept;
  }
}
