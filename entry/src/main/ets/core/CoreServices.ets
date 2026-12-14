/**
 * CoreServices.ets — process-wide singleton holder for the core layer.
 *
 * Owns the SafeLogger / HuksVault / PreferencesStore singletons and runs
 * their idempotent async init exactly once. AbilityStage/UIAbility code
 * calls `CoreServices.init(context)` as early as possible; feature modules
 * read `CoreServices.logger` / `.vault` / `.prefs` afterwards.
 */
import { common } from '@kit.AbilityKit';
import { SafeLogger, appLogger } from './logging/SafeLogger';
import { RetryableInit } from './RetryableInit';
import { HuksVault } from './security/HuksVault';
import { PreferencesStore } from './storage/PreferencesStore';

/**
 * Static holder — no instances of CoreServices are ever created.
 */
export class CoreServices {
  private static loggerInstance: SafeLogger = appLogger;
  private static vaultInstance: HuksVault = new HuksVault();
  private static prefsInstance: PreferencesStore = new PreferencesStore();
  /**
   * P1-APP-9: the init gate clears its in-flight slot on rejection, so a
   * transient failure (locked prefs file / TEE error) is retryable instead
   * of caching a permanent rejection for the whole process lifetime.
   */
  private static initGate: RetryableInit = new RetryableInit();

  /** Redacting logger (usable even before init). */
  static get logger(): SafeLogger {
    return CoreServices.loggerInstance;
  }

  /** HUKS-backed secure vault (call only after init resolves). */
  static get vault(): HuksVault {
    return CoreServices.vaultInstance;
  }

  /** Preferences-backed KV store (safe no-ops before init completes). */
  static get prefs(): PreferencesStore {
    return CoreServices.prefsInstance;
  }

  /** Whether init has fully completed. */
  static get isInitialized(): boolean {
    return CoreServices.initGate.isCompleted();
  }

  /**
   * Initializes logger + vault + preferences. Idempotent: concurrent and
   * repeated calls share one in-flight promise; a REJECTED attempt is not
   * cached, so the next call retries. Never throws synchronously — failures
   * are rethrown to the awaiting caller only.
   *
   * Preferences open and HUKS master-key ensure are independent, so both are
   * started together: the TEE key probe overlaps preference-file open instead
   * of waiting behind it. `Promise.all` observes either rejection while still
   * attaching handlers to both promises (no unhandled rejection).
   */
  static init(context: common.Context): Promise<void> {
    return CoreServices.initGate.run((): Promise<void> => {
      const prefsReady: Promise<void> = CoreServices.prefsInstance.init(context);
      const vaultReady: Promise<void> = CoreServices.vaultInstance.init();
      return Promise.all([prefsReady, vaultReady]).then((): void => {
        CoreServices.loggerInstance.info('CoreServices', 'core services initialized');
      });
    });
  }
}
