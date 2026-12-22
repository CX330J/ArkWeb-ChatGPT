import { appLogger } from '../../core/logging/SafeLogger';
/**
 * SubscriptionUpdater.ets — foreground interval-based subscription refresh.
 *
 * Design (carried from the vetted reference, adapted to the DI contract):
 *  - FOREGROUND ONLY: callers (Phase 2 page lifecycle) invoke maybeUpdate()
 *    when returning to foreground / on timers. Background updates fight the
 *    continuous task and kernel rebuilds.
 *  - Persisted 6-HOUR idle throttle so each cold start does not immediately
 *    repeat the same subscription due-check and network fetch.
 *  - SKIP WHEN BUSY: refreshing the active subscription may restart the
 *    kernel; interleaving with a mode switch or probe batch fails both.
 *  - NEVER auto-updates a subscription that has never been fetched
 *    (updatedAt == 0): adding already fetched it once.
 *  - ANY successful refresh (active or not) triggers the pool-reload
 *    callback: every saved airport contributes to the live merged Mihomo
 *    pool, so a non-active provider update changes the kernel config too.
 */

import { redactUrlSecrets, Subscriptions } from './Subscriptions';
import { SubscriptionRecord } from '../../contracts/ProxyContracts';

/** Default hours when the subscription did not declare an interval. */
const DEFAULT_INTERVAL_HOURS: number = 24;
/** Minimum idle gap between persisted subscription due-checks (6 hours). */
const CHECK_THROTTLE_MS: number = 6 * 60 * 60 * 1000;
const RETRY_BACKOFF_MS: number = 10 * 60 * 1000;

export interface UpdateOutcome {
  updated: boolean;
  subscriptionId: string;
  error?: string;
}

/**
 * Optional silent-refresh hooks (all optional so existing call sites and
 * unit-test signatures stay 100 % source compatible).
 */
export interface UpdateHooks {
  /**
   * Signature of the live candidate pool BEFORE the fetch. When the signature
   * after the refresh is identical, `onPoolReload` is skipped entirely: a
   * provider that returns the same node list must never restart the kernel.
   */
  computeSignature?: () => string;
  /** Called only when the pool actually changed (kernel reload / hot reload). */
  onPoolReload?: () => Promise<boolean>;
  /** Persist the due-check time so a process restart keeps the idle TTL. */
  onCheckedAt?: (timestamp: number) => void;
}

/** Pure due-check (unit-testable): lastFetchAt<=0 means "never fetched". */
export function subscriptionDue(updatedAt: number, intervalHours: number, now: number): boolean {
  if (updatedAt <= 0) {
    return false;
  }
  const hours: number = intervalHours > 0 ? intervalHours : DEFAULT_INTERVAL_HOURS;
  return now - updatedAt >= hours * 3600000;
}

export class SubscriptionUpdater {
  /** Single-flight guard: concurrent triggers share one round. */
  private static inFlight: Promise<UpdateOutcome | null> | null = null;
  private static lastCheckAt: number = 0;

  /**
   * Restore the persisted due-check time. A timestamp from the future (clock
   * moved backwards) is ignored so it cannot suppress checks indefinitely.
   */
  static restoreLastCheckedAt(timestamp: number): void {
    if (Number.isFinite(timestamp) && timestamp <= Date.now() &&
      timestamp > SubscriptionUpdater.lastCheckAt) {
      SubscriptionUpdater.lastCheckAt = timestamp;
    }
  }

  /** Best-effort persistence hook: a failing writer never aborts the round. */
  private static reportCheckedAt(hook: ((timestamp: number) => void) | undefined,
    timestamp: number): void {
    if (hook === undefined) {
      return;
    }
    try {
      hook(timestamp);
    } catch (err) {
      appLogger.warn('SubscriptionUpdater', 'persist check time hook failed');
    }
  }

  /**
   * Run a throttled check. Fire-and-forget friendly; resolves null when the
   * round was skipped (throttled / busy / nothing due / nothing updated).
   */
  static maybeUpdate(subs: Subscriptions, isBusy: () => boolean,
    onActiveUpdated: () => Promise<boolean>, hooks?: UpdateHooks): Promise<UpdateOutcome | null> {
    if (SubscriptionUpdater.inFlight !== null) {
      return SubscriptionUpdater.inFlight;
    }
    const now: number = Date.now();
    if (now - SubscriptionUpdater.lastCheckAt < CHECK_THROTTLE_MS) {
      return Promise.resolve(null);
    }
    const task: Promise<UpdateOutcome | null> =
      SubscriptionUpdater.run(subs, isBusy, onActiveUpdated, hooks).then(
        (value: UpdateOutcome | null): UpdateOutcome | null => {
          SubscriptionUpdater.inFlight = null;
          return value;
        },
        (err: Object): null => {
          // Release the single-flight guard BEFORE logging: a throwing logger
          // or a non-serialisable error must never wedge future rounds.
          SubscriptionUpdater.inFlight = null;
          try {
            // Redacted: exception text may embed the failing subscription URL.
            appLogger.warn('SubscriptionUpdater', 'redacted diagnostic');
          } catch (ignored) {
            // Best-effort logging only.
          }
          return null;
        });
    SubscriptionUpdater.inFlight = task;
    return task;
  }

  private static async run(subs: Subscriptions, isBusy: () => boolean,
    onActiveUpdated: () => Promise<boolean>, hooks?: UpdateHooks): Promise<UpdateOutcome | null> {
    await subs.init();
    const now: number = Date.now();
    const signatureHook: (() => string) | undefined =
      hooks !== undefined ? hooks.computeSignature : undefined;
    const checkedAtHook: ((timestamp: number) => void) | undefined =
      hooks !== undefined ? hooks.onCheckedAt : undefined;
    const signatureBefore: string = signatureHook !== undefined ? signatureHook() : '';
    const records: Array<SubscriptionRecord> = subs.list();
    const due: Array<SubscriptionRecord> = [];
    for (let i = 0; i < records.length; i++) {
      const s: SubscriptionRecord = records[i];
      // Paste-only subscriptions and unrecoverable redacted-only records have
      // no fetchable source: attempting them every interval would only log a
      // failure and poison the round outcome, so they are never "due".
      if (subs.hasRefreshableSource(s.id) &&
        subscriptionDue(s.updatedAt, s.updateIntervalHours, now)) {
        due.push(s);
      }
    }
    if (due.length === 0) {
      SubscriptionUpdater.lastCheckAt = now;
      SubscriptionUpdater.reportCheckedAt(checkedAtHook, now);
      return null;
    }
    // Kernel busy (switching / probing): do not interleave. The throttle is
    // deliberately NOT advanced: a foreground return that lands during a mode
    // switch must not postpone the next attempt by a full 30 minutes.
    if (isBusy()) {
      return null;
    }
    const activeId: string = subs.getActiveId();
    let updatedAny: boolean = false;
    let freshAny: boolean = false;
    let errorText: string = '';
    try {
      for (let i = 0; i < due.length; i++) {
        const sub: SubscriptionRecord = due[i];
        const result = await subs.refreshSubscription(sub.id);
        if (result.ok) {
          updatedAny = true;
          if (result.error === undefined) {
            freshAny = true;
          } else {
            // Fetch failed but the last-known-good cache was kept: surface it
            // (redacted) without failing the round.
            appLogger.warn('SubscriptionUpdater', 'redacted diagnostic');
          }
        } else {
          errorText = result.error !== undefined ? result.error : 'subscription update failed';
          appLogger.warn('SubscriptionUpdater', 'redacted diagnostic');
        }
      }
      // EVERY saved airport feeds the live merged pool, so a successful update
      // of ANY subscription (not just the active one) needs a kernel reload —
      // but ONLY when the real candidate pool actually changed. An identical
      // node list skips the reload entirely (zero disconnect).
      if (updatedAny) {
        const signatureAfter: string = signatureHook !== undefined ? signatureHook() : '';
        const unchanged: boolean = signatureHook !== undefined && signatureBefore === signatureAfter;
        if (unchanged) {
          return {
            updated: true,
            subscriptionId: activeId,
            error: errorText.length > 0 ? errorText : undefined
          };
        }
        const reload: () => Promise<boolean> = hooks !== undefined && hooks.onPoolReload !== undefined
          ? hooks.onPoolReload : onActiveUpdated;
        const restarted: boolean = await reload();
        if (!restarted) {
          errorText = errorText.length > 0 ? errorText : 'kernel reload after update failed';
        }
      }
      return {
        updated: updatedAny,
        subscriptionId: activeId,
        error: errorText.length > 0 ? errorText : undefined
      };
    } finally {
      const checkedAt: number = freshAny ? now : now - CHECK_THROTTLE_MS + RETRY_BACKOFF_MS;
      SubscriptionUpdater.lastCheckAt = checkedAt;
      SubscriptionUpdater.reportCheckedAt(checkedAtHook, checkedAt);
    }
  }
}
