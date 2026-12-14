/**
 * PreferencesStore.ets — preferences-backed key-value store facade.
 *
 * Implements `IPreferencesStore` from the locked Phase 0 contracts using
 * `@kit.ArkData` preferences (`getPreferencesSync`, API 26 signature
 * verified). Every write updates the in-memory instance synchronously and
 * flushes to disk asynchronously (fire-and-forget, failures logged).
 *
 * Before `init(context)` completes, every accessor is a safe no-op that
 * logs a warning and returns the caller's fallback — it must never crash.
 */
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { IPreferencesStore } from '../../contracts/CoreContracts';
import { RetryableInit } from '../RetryableInit';
import { appLogger } from '../logging/SafeLogger';

const TAG: string = 'PrefsStore';

/** Preferences file name (appears as `arkweb_chatgpt_prefs` under app data). */
export const PREFS_FILE_NAME: string = 'arkweb_chatgpt_prefs';

/**
 * Key-value persistent store facade over the preferences module.
 */
export class PreferencesStore implements IPreferencesStore {
  private store: preferences.Preferences | null = null;
  /**
   * P1-APP-9: a rejected init (locked/corrupt prefs file) must not be cached
   * forever; RetryableInit allows the next caller to retry.
   */
  private readonly initGate: RetryableInit = new RetryableInit();
  /**
   * Single-flight flush pump for the non-durable writers. Synchronous bursts
   * of putString/putNumber/putBoolean/remove coalesce into ONE disk flush
   * (the first request defers one microtask so same-tick siblings join it),
   * and a write that lands while a flush is in flight marks the loop dirty so
   * one follow-up flush covers it. This prevents overlapping native flush
   * calls and cuts cold-start / settings-save disk I/O without changing the
   * awaited contract (every non-durable put still resolves after its write
   * has been flushed, or after the flush failure has been logged).
   */
  private flushInFlight: Promise<void> | null = null;
  private flushDirty: boolean = false;

  /**
   * Idempotent async init. Accepts the broad `common.Context` contract type
   * (BaseContext) exactly as the SDK's `getPreferencesSync` expects.
   *
   * The native `getPreferencesSync` is synchronous, so the store is assigned
   * BEFORE the returned promise settles: callers that run immediately after
   * the first init() invocation (EntryAbility's locale guard, first-frame
   * prefs reads) observe `isReady() === true` without waiting a microtask.
   */
  init(context: Object): Promise<void> {
    return this.initGate.run((): Promise<void> => {
      try {
        // common.Context is the SDK-documented parameter type for
        // getPreferencesSync; `Object` here only satisfies the contract.
        const ctx: common.Context = context as common.Context;
        const options: preferences.Options = {
          name: PREFS_FILE_NAME
        };
        this.store = preferences.getPreferencesSync(ctx, options);
        return Promise.resolve();
      } catch (err) {
        const businessError: BusinessError = err as BusinessError;
        appLogger.error(TAG, 'openStore failed: ' + businessError.message);
        return Promise.reject(businessError);
      }
    });
  }

  /** Whether the store is usable. */
  isReady(): boolean {
    return this.store !== null;
  }

  /** Durable writes report initialization, write and flush failures. */
  async putStringDurable(key: string, value: string): Promise<void> {
    const store: preferences.Preferences | null = this.store;
    if (store === null) { throw new Error('存储尚未就绪，已中止操作，请重试'); }
    try {
      store.putSync(key, value);
      await this.flushDurable(store);
    } catch (err) {
      appLogger.error(TAG, 'durable string write failed; key=' + key);
      throw new Error('关键状态保存失败，已中止操作，请重试');
    }
  }

  getString(key: string, fallback: string): string {
    const store: preferences.Preferences | null = this.store;
    if (store === null) {
      this.warnNotReady('getString', key);
      return fallback;
    }
    try {
      return store.getSync(key, fallback) as string;
    } catch (err) {
      appLogger.errorObject(TAG, 'getString failed for ' + key, err as Object);
      return fallback;
    }
  }

  async putString(key: string, value: string): Promise<void> {
    const store: preferences.Preferences | null = this.store;
    if (store === null) {
      this.warnNotReady('putString', key);
      return;
    }
    try {
      store.putSync(key, value);
    } catch (err) {
      appLogger.errorObject(TAG, 'putString failed for ' + key, err as Object);
      return;
    }
    await this.scheduleFlush();
  }

  getNumber(key: string, fallback: number): number {
    const store: preferences.Preferences | null = this.store;
    if (store === null) {
      this.warnNotReady('getNumber', key);
      return fallback;
    }
    try {
      return store.getSync(key, fallback) as number;
    } catch (err) {
      appLogger.errorObject(TAG, 'getNumber failed for ' + key, err as Object);
      return fallback;
    }
  }

  async putNumber(key: string, value: number): Promise<void> {
    const store: preferences.Preferences | null = this.store;
    if (store === null) {
      this.warnNotReady('putNumber', key);
      return;
    }
    try {
      store.putSync(key, value);
    } catch (err) {
      appLogger.errorObject(TAG, 'putNumber failed for ' + key, err as Object);
      return;
    }
    await this.scheduleFlush();
  }

  getBoolean(key: string, fallback: boolean): boolean {
    const store: preferences.Preferences | null = this.store;
    if (store === null) {
      this.warnNotReady('getBoolean', key);
      return fallback;
    }
    try {
      return store.getSync(key, fallback) as boolean;
    } catch (err) {
      appLogger.errorObject(TAG, 'getBoolean failed for ' + key, err as Object);
      return fallback;
    }
  }

  async putBoolean(key: string, value: boolean): Promise<void> {
    const store: preferences.Preferences | null = this.store;
    if (store === null) {
      this.warnNotReady('putBoolean', key);
      return;
    }
    try {
      store.putSync(key, value);
    } catch (err) {
      appLogger.errorObject(TAG, 'putBoolean failed for ' + key, err as Object);
      return;
    }
    await this.scheduleFlush();
  }

  async remove(key: string): Promise<void> {
    const store: preferences.Preferences | null = this.store;
    if (store === null) {
      this.warnNotReady('remove', key);
      return;
    }
    try {
      store.deleteSync(key);
    } catch (err) {
      appLogger.errorObject(TAG, 'remove failed for ' + key, err as Object);
      return;
    }
    await this.scheduleFlush();
  }

  /**
   * Queue a non-durable flush. The first caller owns the pump; concurrent
   * callers join the same promise and mark it dirty so their write is
   * covered by the next pass. Failures are logged, never thrown.
   */
  private scheduleFlush(): Promise<void> {
    if (this.flushInFlight !== null) {
      this.flushDirty = true;
      return this.flushInFlight;
    }
    const loop: Promise<void> = this.drainFlush();
    this.flushInFlight = loop;
    return loop;
  }

  /** Serialized flush pump: coalesces a microtask burst and dirty follow-ups. */
  private async drainFlush(): Promise<void> {
    // Defer one microtask so synchronous putX bursts join the same flush.
    await Promise.resolve();
    try {
      while (true) {
        this.flushDirty = false;
        const store: preferences.Preferences | null = this.store;
        if (store === null) {
          return;
        }
        try {
          await store.flush();
        } catch (err) {
          appLogger.errorObject(TAG, 'flush failed', err as Object);
        }
        if (!this.flushDirty) {
          return;
        }
      }
    } finally {
      this.flushInFlight = null;
    }
  }

  /**
   * Durable write flush: wait out any in-flight coalesced pump first so two
   * native flushes never overlap, then flush directly so the caller observes
   * the failure (putStringDurable aborts on rejection).
   */
  private async flushDurable(store: preferences.Preferences): Promise<void> {
    const pending: Promise<void> | null = this.flushInFlight;
    if (pending !== null) {
      await pending;
    }
    try {
      await store.flush();
    } catch (err) {
      // Propagate as a rejection; the durable caller maps it to the abort error.
      throw new Error('flush failed');
    }
  }

  private warnNotReady(op: string, key: string): void {
    appLogger.warn(TAG, op + ' called before init; key=' + key + ' (no-op)');
  }
}
