/**
 * FrameRateHelper.ets — SDK-26 verified 120 Hz frame-rate primitives.
 *
 * Two building blocks, both deliberately small:
 *   1. `FRAME_RATE_120HZ` + `animateAt120Hz()` — every explicit ArkUI
 *      animation requests the locked `{ expected: 120, min: 60, max: 120 }`
 *      range, so sheets / drawers / tab switches render on the 120 Hz vsync
 *      pipeline on 120 Hz panels and degrade cleanly on 60 Hz panels.
 *   2. `DisplaySync120HzBooster` — a lifecycle-safe `displaySync` burst
 *      controller for continuous scroll / drag gestures. `boostFor(ms)`
 *      starts a 120 Hz frame pump and re-arms its idle timeout on every
 *      gesture tick; when the gesture stops the pump tears itself down and
 *      the compositor immediately relaxes to its idle frame rate.
 *
 * Iteration 16C additions (zero-IPC 120 Hz touch window):
 *   - The web host no longer listens to `onScroll` (per-frame ArkWeb→ArkTS
 *     IPC) and derives the whole 120 Hz window from `onTouch` samples.
 *   - `shouldRearmFrameBoost(touchKind, lastArmMs, nowMs)` is the pure,
 *     ArkUI-free admission predicate: Down/Up/Cancel always arm (drag start
 *     and inertial fling), Move samples inside
 *     `FRAME_BOOST_REARM_COALESCE_MS` are coalesced, so a fast drag re-arms
 *     a handful of times instead of once per frame.
 *   - `coalescedBoostFor(ms, minRearmGapMs?)` is the booster-level variant
 *     for callers that do not track their own arm timestamp; it forwards at
 *     most one `boostFor` per gap and reports whether the request passed.
 *
 * Iteration 46C additions (monotonic 120 Hz deadline):
 *   - `boostFor()` no longer shortens an active window. The idle deadline is
 *     extend-only (`resolveBoostDeadlineMs`): a 600 ms touch sample arriving
 *     right after a 1600 ms fling release keeps the ORIGINAL deadline, so
 *     the compositor can never drop to 60 Hz mid-fling. A fresh window only
 *     starts once the previous deadline has actually expired.
 *   - Clock / timer / pump seams (`FrameBoostTimerHost`, `DisplaySyncPump`)
 *     make the whole deadline + teardown lifecycle deterministically
 *     unit-testable, including zero leaked timers across repeated
 *     start / stop / dispose cycles.
 *
 * SDK verification (HarmonyOS 6 / API 26):
 *   - `ExpectedFrameRateRange { min, max, expected }` — global, since 11.
 *   - `AnimateParam.expectedFrameRateRange` — global, since 11.
 *   - `displaySync.create() / setExpectedFrameRateRange() / on('frame') /
 *     off('frame') / start() / stop()` — @ohos.graphics.displaySync, since 11.
 *
 * Everything except the booster's frame pump is pure and unit-testable.
 */

import { displaySync } from '@kit.ArkGraphics2D';
import { UIContext } from '@kit.ArkUI';
import { HIGH_REFRESH_REQUESTS_KEY } from '../constants/StorageKeys';
import { APP_FOREGROUND_KEY } from '../notifications/NotificationModels';

export type HighRefreshRequests = 'adaptive' | 'system-default';

/** Adaptive is a compositor hint, never a forced panel mode or idle pump. */
export function highRefreshRequests(): HighRefreshRequests {
  try {
    return AppStorage.get<string>(HIGH_REFRESH_REQUESTS_KEY) === 'system-default' ? 'system-default' : 'adaptive';
  } catch (_) { return 'adaptive'; }
}

function canRequestHighRefresh(): boolean {
  try {
    return highRefreshRequests() === 'adaptive' && AppStorage.get<boolean>(APP_FOREGROUND_KEY) !== false;
  } catch (_) { return true; }
}

/** Direct animation consumers share the A/B flag as well. SDK expected=0
 * delegates to the app/compositor frame rate without holding a boost. */
class AdaptiveFrameRateRange implements ExpectedFrameRateRange {
  get expected(): number { return canRequestHighRefresh() ? 120 : 0; }
  get min(): number { return canRequestHighRefresh() ? 60 : 0; }
  get max(): number { return canRequestHighRefresh() ? 120 : 0; }
}

export const FRAME_RATE_120HZ: ExpectedFrameRateRange = new AdaptiveFrameRateRange();

/** Lower bound for `animateAt120Hz` durations (0 = apply immediately). */
export const MIN_ANIMATION_DURATION_MS: number = 0;

/** Upper bound so a hostile duration can never pin the animator forever. */
export const MAX_ANIMATION_DURATION_MS: number = 60000;

/** Shortest display-sync burst — one 120 Hz frame period. */
export const MIN_BOOST_DURATION_MS: number = 16;

/** Longest display-sync burst before the idle timeout force-relaxes. */
export const MAX_BOOST_DURATION_MS: number = 60000;

/**
 * Numeric touch-kind codes mirroring ArkUI's `TouchType` order
 * (`enums.d.ts`: Down = 0, Up = 1, Move = 2, Cancel = 3).
 *
 * The hot `<Web>.onTouch` path passes `event.type` straight into the pure
 * predicates below, which keeps the coalescing policy 100 % unit-testable in
 * plain Hypium without any ArkUI component context.
 */
export const TOUCH_KIND_DOWN: number = 0;
export const TOUCH_KIND_UP: number = 1;
export const TOUCH_KIND_MOVE: number = 2;
export const TOUCH_KIND_CANCEL: number = 3;

/**
 * Fast-drag coalescing window (ms): Move samples arriving inside this gap
 * reuse the previous boost arm instead of cancelling + recreating the idle
 * timer, cutting `clearTimeout`/`setTimeout` churn by >95 % during a drag
 * while the 600 ms idle window keeps the panel at 120 Hz throughout.
 */
export const FRAME_BOOST_REARM_COALESCE_MS: number = 250;

/**
 * Inertial-fling budget (ms) armed on touch Up / Cancel: after the finger
 * lifts, the compositor keeps decelerating the fling for well over a second,
 * so the pump must outlive the plain drag idle window.
 */
export const FRAME_BOOST_FLING_MS: number = 1600;

/**
 * Scroll-surface idle window (ms). Short enough that a scroll stream which
 * stops without firing `onScrollStop` relaxes quickly to the idle rate.
 */
export const FRAME_BOOST_SCROLL_MS: number = 120;

/**
 * Coalesce gap for scroll-driven boosters (ms). Must stay BELOW
 * `FRAME_BOOST_SCROLL_MS` so a continuous scroll re-arms the deadline before
 * the idle timer expires; otherwise the pump would stop and restart
 * mid-scroll (the default 250 ms touch gap is longer than a 120 ms window).
 */
export const FRAME_BOOST_SCROLL_COALESCE_MS: number = 100;

/** Clamps a finite duration into [minValue, maxValue]; NaN/Infinity → min. */
function clampDurationMs(value: number, minValue: number, maxValue: number): number {
  if (!isFinite(value)) {
    return minValue;
  }
  if (value < minValue) {
    return minValue;
  }
  if (value > maxValue) {
    return maxValue;
  }
  return value;
}

/** Rounds and clamps an animation duration to [0, 60000] ms. */
export function sanitizeAnimationDurationMs(durationMs: number): number {
  return Math.round(clampDurationMs(durationMs, MIN_ANIMATION_DURATION_MS,
    MAX_ANIMATION_DURATION_MS));
}

/**
 * True while a scroll surface may arm or keep the 120 Hz pump: the app must
 * be foregrounded and the surface must still have a visible area. Callers
 * stop the booster when this turns false so 120 Hz is never held while the
 * tab/sheet is hidden or the app is backgrounded.
 */
export function shouldAllowScrollBoost(appForeground: boolean,
  visibleRatio: number): boolean {
  return appForeground && isFinite(visibleRatio) && visibleRatio > 0;
}

/** Rounds and clamps a display-sync burst to [16, 60000] ms. */
export function sanitizeBoostDurationMs(durationMs: number): number {
  return Math.round(clampDurationMs(durationMs, MIN_BOOST_DURATION_MS,
    MAX_BOOST_DURATION_MS));
}

/**
 * Monotonic 120 Hz idle deadline (Iter 46C).
 *
 * The deadline is EXTEND-ONLY while the previous window is still alive:
 * `max(previousDeadlineMs, nowMs + sanitizedDurationMs)`. A short 600 ms
 * touch sample arriving immediately after a 1600 ms fling release therefore
 * never shortens the fling window, so the panel cannot drop from 120 Hz to
 * 60 Hz mid-deceleration. Once the previous deadline has expired (or no
 * window exists) a fresh `now + duration` window starts.
 *
 * A backwards wall clock (`nowMs` before the stored deadline) also keeps the
 * stored deadline: the window stays at 120 Hz until its own idle timeout
 * fires instead of being collapsed by the clock jump.
 */
export function resolveBoostDeadlineMs(previousDeadlineMs: number, nowMs: number,
  durationMs: number): number {
  const requestedDeadlineMs: number = nowMs + sanitizeBoostDurationMs(durationMs);
  if (previousDeadlineMs > nowMs) {
    return Math.max(previousDeadlineMs, requestedDeadlineMs);
  }
  return requestedDeadlineMs;
}

/**
 * Milliseconds left until `deadlineMs`, clamped to one legal boost window
 * `[MIN_BOOST_DURATION_MS, MAX_BOOST_DURATION_MS]`. The upper clamp bounds a
 * backwards-clock jump so a stale deadline can never pin 120 Hz for longer
 * than one maximum burst.
 */
export function boostRemainingMs(deadlineMs: number, nowMs: number): number {
  return sanitizeBoostDurationMs(deadlineMs - nowMs);
}

/** True when a frame-rate range is finite, ordered and internally consistent. */
export function isValidFrameRateRange(range: ExpectedFrameRateRange): boolean {
  if (!isFinite(range.min) || !isFinite(range.max) || !isFinite(range.expected)) {
    return false;
  }
  if (range.min < 0 || range.max < range.min) {
    return false;
  }
  return range.expected >= range.min && range.expected <= range.max;
}

/** True for the touch kinds that end a gesture and start the inertial fling. */
export function isFrameBoostReleaseTouch(touchKind: number): boolean {
  return touchKind === TOUCH_KIND_UP || touchKind === TOUCH_KIND_CANCEL;
}

/**
 * Pure admission predicate for re-arming the 120 Hz pump from `onTouch`.
 *
 * - `Down`, `Up`, `Cancel` always arm immediately: Down starts the drag on
 *   the very first frame, Up/Cancel fund the inertial fling deceleration.
 * - `Move` arms only when at least `FRAME_BOOST_REARM_COALESCE_MS` elapsed
 *   since the last arm, so a 120 Hz stream of move samples does not
 *   cancel + recreate the booster's idle timeout on every frame.
 * - `lastArmMs <= 0` means "no arm on record yet": arm immediately.
 * - A wall clock that moved backwards re-arms instead of freezing the boost
 *   forever (the next sample re-establishes the window).
 * - Unknown / hover kinds never start the pump.
 */
export function shouldRearmFrameBoost(touchKind: number, lastArmMs: number,
  nowMs: number): boolean {
  if (touchKind === TOUCH_KIND_DOWN || isFrameBoostReleaseTouch(touchKind)) {
    return true;
  }
  if (touchKind !== TOUCH_KIND_MOVE) {
    return false;
  }
  if (lastArmMs <= 0) {
    return true;
  }
  const elapsedMs: number = nowMs - lastArmMs;
  if (elapsedMs < 0) {
    return true;
  }
  return elapsedMs >= FRAME_BOOST_REARM_COALESCE_MS;
}

/**
 * Runs one state mutation inside a 120 Hz `animateTo`.
 *
 * The `update` callback is invoked synchronously by `animateTo`, so the
 * visual state changes on the SAME tap frame (zero tap delay); the 120 Hz
 * range only tells the render pipeline how fast to interpolate it.
 *
 * Safe fallback: if `animateTo` rejects the parameters (or the UIContext is
 * already detached), `update` still runs exactly once so the UI can never be
 * left in a stale state.
 */
export function animateAt120Hz(uiContext: UIContext, durationMs: number,
  curve: ICurve, update: () => void): void {
  const safeDuration: number = sanitizeAnimationDurationMs(durationMs);
  if (safeDuration <= 0) {
    update();
    return;
  }
  let applied: boolean = false;
  try {
    const options: AnimateParam = { duration: safeDuration, curve: curve };
    if (canRequestHighRefresh()) { options.expectedFrameRateRange = FRAME_RATE_120HZ; }
    uiContext.animateTo(options, (): void => {
      applied = true;
      update();
    });
  } catch (err) {
    // AnimateParam rejected (detached context / invalid curve): never leave
    // the state half-applied.
    if (!applied) {
      update();
    }
  }
}

/** Optional per-frame observer: receives the current frame timestamp (ns). */
export type DisplaySyncFrameListener = (timestampNanos: number) => void;

/**
 * Clock + timer seam for the booster's idle window. Production uses
 * `Date.now` / `setTimeout`; unit tests inject a deterministic fake so timer
 * arming, clearing and leak-freedom are asserted without real waits.
 */
export interface FrameBoostTimerHost {
  /** Current wall-clock time in ms. */
  nowMs(): number;
  /** Schedules `callback` after `delayMs`; returns a cancellation id. */
  armTimeout(callback: () => void, delayMs: number): number;
  /** Cancels a timer previously returned by `armTimeout`. */
  clearTimeout(timerId: number): void;
}

/** Default timer host backed by the global wall clock + `setTimeout`. */
class SystemFrameBoostTimerHost implements FrameBoostTimerHost {
  nowMs(): number {
    return Date.now();
  }

  armTimeout(callback: () => void, delayMs: number): number {
    return setTimeout(callback, delayMs);
  }

  clearTimeout(timerId: number): void {
    clearTimeout(timerId);
  }
}

const SYSTEM_FRAME_BOOST_TIMER_HOST: FrameBoostTimerHost = new SystemFrameBoostTimerHost();

/**
 * Minimal display-sync pump surface. The production adapter wraps
 * `displaySync.DisplaySync`; unit tests inject a fake to drive frames and
 * assert start/stop teardown without any graphics kit.
 */
export interface DisplaySyncPump {
  setFrameRateRange(range: ExpectedFrameRateRange): void;
  onFrame(handler: DisplaySyncFrameListener): void;
  offFrame(handler: DisplaySyncFrameListener): void;
  start(): void;
  stop(): void;
}

/** Creates the pump on first boost; may throw when displaySync is absent. */
export type DisplaySyncPumpFactory = () => DisplaySyncPump;

/** Production adapter over `@ohos.graphics.displaySync`. */
class SystemDisplaySyncPump implements DisplaySyncPump {
  private readonly sync: displaySync.DisplaySync;
  private handler: DisplaySyncFrameListener | null = null;
  /** Stable wrapper so `off('frame', ...)` always matches `on(...)`. */
  private readonly wrappedHandler: (info: displaySync.IntervalInfo) => void =
    (info: displaySync.IntervalInfo): void => {
      const current: DisplaySyncFrameListener | null = this.handler;
      if (current !== null) {
        current(info.timestamp);
      }
    };

  constructor() {
    this.sync = displaySync.create();
  }

  setFrameRateRange(range: ExpectedFrameRateRange): void {
    this.sync.setExpectedFrameRateRange(range);
  }

  onFrame(handler: DisplaySyncFrameListener): void {
    this.handler = handler;
    this.sync.on('frame', this.wrappedHandler);
  }

  offFrame(handler: DisplaySyncFrameListener): void {
    if (this.handler === handler) {
      this.handler = null;
    }
    this.sync.off('frame', this.wrappedHandler);
  }

  start(): void {
    this.sync.start();
  }

  stop(): void {
    this.sync.stop();
  }
}

const createSystemDisplaySyncPump: DisplaySyncPumpFactory =
  (): DisplaySyncPump => new SystemDisplaySyncPump();

/**
 * Lifecycle-safe 120 Hz `displaySync` burst controller.
 *
 * Typical gesture usage:
 *   `onTouch` Down / Move    → `booster.boostFor(600)` (see
 *                              `shouldRearmFrameBoost` for the coalesced
 *                              Move cadence, or `coalescedBoostFor` when the
 *                              caller does not track its own arm timestamp)
 *   `onTouch` Up / Cancel    → `booster.boostFor(FRAME_BOOST_FLING_MS)`
 *   gesture end / page hide  → `booster.stop()` (idle timeout does it anyway)
 *   component unmount        → `booster.dispose()`
 *
 * Every `boostFor()` call re-arms the idle timeout, so a continuous gesture
 * keeps the 120 Hz pump alive while a single stray event relaxes after the
 * requested window. The deadline is monotonic while a window is alive: a
 * shorter request can never cut an active fling budget short. `stop()` is
 * idempotent; `dispose()` permanently disables the booster so a late async
 * continuation cannot restart the pump.
 */
export class DisplaySync120HzBooster {
  private pump: DisplaySyncPump | null = null;
  private idleTimer: number = -1;
  private running: boolean = false;
  private disposed: boolean = false;
  private frameListener: DisplaySyncFrameListener | null = null;
  private frameSubscribed: boolean = false;
  /** The SDK needs an active frame subscription to honor the HGM vote even
   * when the caller has no per-frame observer. Keep this callback stable so
   * `offFrame` can remove the exact function before stopping the pump. */
  private readonly noopFrameHandler: DisplaySyncFrameListener =
    (_timestampNanos: number): void => {};
  private frameSubscriptionHandler: DisplaySyncFrameListener | null = null;
  private readonly timerHost: FrameBoostTimerHost;
  private readonly pumpFactory: DisplaySyncPumpFactory;
  /** Wall-clock deadline of the current 120 Hz window (0 = none). */
  private deadlineMs: number = 0;
  /** False until `boostFor()` arms the first window. */
  private hasDeadline: boolean = false;
  /** Wall-clock timestamp of the last forwarded `coalescedBoostFor` request. */
  private lastCoalescedArmMs: number = 0;
  /** False until the first `coalescedBoostFor` request passes through. */
  private hasCoalescedArm: boolean = false;

  /** Stable pump handler so `offFrame(handler)` matches `onFrame(...)`. */
  private readonly pumpFrameHandler: DisplaySyncFrameListener =
    (timestampNanos: number): void => {
      if (!canRequestHighRefresh()) { this.stop(); return; }
      const listener: DisplaySyncFrameListener | null = this.frameListener;
      if (!this.disposed && listener !== null) {
        listener(timestampNanos);
      }
    };

  /**
   * The optional seams default to the real wall clock / `setTimeout` and the
   * real `displaySync` pump, so production call sites stay `new
   * DisplaySync120HzBooster()` (or with just a frame listener).
   */
  constructor(frameListener?: DisplaySyncFrameListener,
    timerHost?: FrameBoostTimerHost, pumpFactory?: DisplaySyncPumpFactory) {
    this.frameListener = frameListener === undefined ? null : frameListener;
    this.timerHost = timerHost === undefined ? SYSTEM_FRAME_BOOST_TIMER_HOST : timerHost;
    this.pumpFactory = pumpFactory === undefined ? createSystemDisplaySyncPump : pumpFactory;
  }

  /** True while the 120 Hz pump is started. */
  isRunning(): boolean {
    return this.running;
  }

  /** True after `dispose()` — the booster can never start again. */
  isDisposed(): boolean {
    return this.disposed;
  }

  /**
   * Requests a adaptive 120 Hz burst for `durationMs`, restarting the pump if
   * it had already relaxed. Re-entrant and safe to call on every gesture
   * event.
   *
   * The deadline is EXTEND-ONLY while the current window is alive: a shorter
   * request (a 600 ms touch sample right after a 1600 ms fling release)
   * keeps the longer deadline instead of cancelling it, so the panel never
   * drops to 60 Hz mid-fling. A fresh window starts only after idle expiry.
   */
  boostFor(durationMs: number): void {
    if (this.disposed) {
      return;
    }
    if (!canRequestHighRefresh()) { this.stop(); return; }
    if (!this.ensureRunning()) {
      return;
    }
    const nowMs: number = this.timerHost.nowMs();
    const previousDeadlineMs: number = this.hasDeadline ? this.deadlineMs : 0;
    const nextDeadlineMs: number = resolveBoostDeadlineMs(previousDeadlineMs, nowMs,
      durationMs);
    this.deadlineMs = nextDeadlineMs;
    this.hasDeadline = true;
    // Gestures extend the deadline in place. The existing timer checks it
    // when due, so move events do not allocate and cancel timers per sample.
    if (this.idleTimer === -1) {
      this.armIdleTimer(boostRemainingMs(nextDeadlineMs, nowMs));
    }
  }

  /**
   * Coalescing variant of `boostFor`: forwards at most ONE request per
   * `minRearmGapMs` window (default `FRAME_BOOST_REARM_COALESCE_MS`), so a
   * caller that does not track its own arm timestamp can drive this straight
   * from a per-frame gesture callback without cancelling + recreating the
   * idle timeout on every sample.
   *
   * Returns true when the request was forwarded to `boostFor` and false when
   * it was swallowed by the coalescing window (or the booster is disposed).
   * A non-positive / non-finite gap disables coalescing entirely — use that
   * for touch Down / Up / Cancel, which must always arm immediately.
   */
  coalescedBoostFor(durationMs: number, minRearmGapMs?: number): boolean {
    if (this.disposed) {
      return false;
    }
    let gapMs: number = FRAME_BOOST_REARM_COALESCE_MS;
    if (minRearmGapMs !== undefined) {
      gapMs = (isFinite(minRearmGapMs) && minRearmGapMs > 0) ? minRearmGapMs : 0;
    }
    const nowMs: number = this.timerHost.nowMs();
    if (this.hasCoalescedArm) {
      const elapsedMs: number = nowMs - this.lastCoalescedArmMs;
      if (elapsedMs >= 0 && elapsedMs < gapMs) {
        return false;
      }
    }
    this.hasCoalescedArm = true;
    this.lastCoalescedArmMs = nowMs;
    this.boostFor(durationMs);
    return true;
  }

  /** Stops the pump and relaxes to the compositor's idle frame rate. */
  stop(): void {
    this.clearIdleTimer();
    // Drop the deadline so the next gesture starts a fresh extend-only
    // window instead of inheriting a stale one.
    this.hasDeadline = false;
    this.deadlineMs = 0;
    // Coalescing only applies inside one continuous gesture; a stopped
    // window must never swallow the next gesture's first sample.
    this.hasCoalescedArm = false;
    this.lastCoalescedArmMs = 0;
    const pump: DisplaySyncPump | null = this.pump;
    this.pump = null;
    this.running = false;
    if (pump === null) {
      return;
    }
    if (this.frameSubscribed) {
      this.frameSubscribed = false;
      const handler: DisplaySyncFrameListener | null = this.frameSubscriptionHandler;
      this.frameSubscriptionHandler = null;
      try {
        if (handler !== null) {
          pump.offFrame(handler);
        }
      } catch (err) {
        // Already detached — nothing to unsubscribe.
      }
    }
    try {
      pump.stop();
    } catch (err) {
      // Already stopped — idempotent by contract.
    }
  }

  /** Permanent teardown for `aboutToDisappear()`. Idempotent. */
  dispose(): void {
    if (this.disposed) {
      return;
    }
    this.disposed = true;
    this.frameListener = null;
    this.stop();
  }

  /** Creates + starts the displaySync pump on first use. */
  private ensureRunning(): boolean {
    if (this.running && this.pump !== null) {
      return true;
    }
    let created: DisplaySyncPump | null = null;
    let frameSubscribed: boolean = false;
    let frameSubscriptionHandler: DisplaySyncFrameListener | null = null;
    try {
      created = this.pumpFactory();
      created.setFrameRateRange(FRAME_RATE_120HZ);
      frameSubscriptionHandler = this.frameListener === null
        ? this.noopFrameHandler : this.pumpFrameHandler;
      created.onFrame(frameSubscriptionHandler);
      frameSubscribed = true;
      created.start();
      this.pump = created;
      this.frameSubscribed = frameSubscribed;
      this.frameSubscriptionHandler = frameSubscriptionHandler;
      this.running = true;
      return true;
    } catch (err) {
      // displaySync unavailable / rejected the range: stay on the default
      // frame rate instead of throwing into the gesture handler.
      if (created !== null) {
        if (frameSubscribed) {
          try {
            if (frameSubscriptionHandler !== null) {
              created.offFrame(frameSubscriptionHandler);
            }
          } catch (offErr) {
            // Subscription already detached.
          }
        }
        try {
          created.stop();
        } catch (stopErr) {
          // Never started.
        }
      }
      this.pump = null;
      this.frameSubscribed = false;
      this.frameSubscriptionHandler = null;
      this.running = false;
      return false;
    }
  }

  /** Wake once at the scheduled deadline, then account for any later fling. */
  private armIdleTimer(durationMs: number): void {
    const scheduledDeadline: number = this.deadlineMs;
    this.idleTimer = this.timerHost.armTimeout((): void => {
      this.idleTimer = -1;
      const now: number = this.timerHost.nowMs();
      if (this.deadlineMs > scheduledDeadline && this.deadlineMs > now) {
        this.armIdleTimer(boostRemainingMs(this.deadlineMs, now));
        return;
      }
      this.stop();
    }, durationMs);
  }

  private clearIdleTimer(): void {
    if (this.idleTimer !== -1) {
      this.timerHost.clearTimeout(this.idleTimer);
      this.idleTimer = -1;
    }
  }
}
