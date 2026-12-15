/**
 * PreferencesStore.ets — preferences-backed key-value store facade.
 *
 * Implements `IPreferencesStore` from the locked Phase 0 contracts using
 * `@kit.ArkData` preferences (`getPreferencesSync`, API 26 signature
 * verified). Durable edits expose the previous value until disk acknowledges
 * the write. Ordinary preference edits retain the shared flush pump.
 *
 * Before `init(context)` completes, non-durable access is a safe no-op that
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

interface DurableStringWrite {
  previous: string | null;
  flushed: Promise<number>;
}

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
   * All writers share one pump. Its result identifies the last successful
   * snapshot so a later failed flush cannot invalidate an earlier durable write.
   */
  private flushInFlight: Promise<number> | null = null;
  private writeRevision: number = 0;
  private readonly durableWrites: Map<string, DurableStringWrite> = new Map();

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
    let pending: DurableStringWrite | undefined = this.durableWrites.get(key);
    while (pending !== undefined) {
      await pending.flushed;
      pending = this.durableWrites.get(key);
    }
    try {
      // ArkData returns the fallback when its type differs from the stored
      // value. Keep an explicitly saved empty string distinct from a miss.
      const prior: preferences.ValueType | undefined = store.getSync?.(key, '');
      const previous: string | null = typeof prior === 'string' &&
        (prior.length > 0 || store.hasSync?.(key) === true) ? prior : null;
      store.putSync(key, value);
      const write: DurableStringWrite = { previous: previous, flushed: this.scheduleFlush() };
      const revision: number = this.writeRevision;
      this.durableWrites.set(key, write);
      if ((await write.flushed) < revision) {
        // ArkData retains failed writes in memory. A later unrelated flush
        // must not silently commit the rejected draft.
        if (previous === null) {
          store.deleteSync(key);
        } else {
          store.putSync(key, previous);
        }
        throw new Error('Preferences flush failed');
      }
    } catch (err) {
      appLogger.error(TAG, 'durable string write failed; key=' + key);
      throw new Error('关键状态保存失败，已中止操作，请重试');
    } finally {
      this.durableWrites.delete(key);
    }
  }

  getString(key: string, fallback: string): string {
    const pending: DurableStringWrite | undefined = this.durableWrites.get(key);
    if (pending !== undefined) {
      return pending.previous !== null ? pending.previous : fallback;
    }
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

  private scheduleFlush(): Promise<number> {
    this.writeRevision++;
    if (this.flushInFlight === null) {
      this.flushInFlight = this.drainFlush();
    }
    return this.flushInFlight;
  }

  private async drainFlush(): Promise<number> {
    // Defer one microtask so synchronous putX bursts join the same flush.
    await Promise.resolve();
    let persisted: number = 0;
    try {
      let snapshot: number;
      do {
        snapshot = this.writeRevision;
        try {
          const store: preferences.Preferences | null = this.store;
          if (store === null) { return persisted; }
          await store.flush();
          persisted = snapshot;
        } catch (err) {
          appLogger.errorObject(TAG, 'flush failed', err as Object);
        }
      } while (snapshot !== this.writeRevision);
      return persisted;
    } finally {
      // Retire synchronously with the last revision check so no writer joins a settled pump.
      this.flushInFlight = null;
    }
  }

  private warnNotReady(op: string, key: string): void {
    appLogger.warn(TAG, op + ' called before init; key=' + key + ' (no-op)');
  }
}
