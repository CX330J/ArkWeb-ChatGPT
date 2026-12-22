/**
 * MyAbilityStage — application-level lifecycle entry.
 *
 * Initializes the ArkWeb engine as early as possible (process-global, once)
 * so the first <Web> attach does not pay engine startup on the critical path,
 * and applies HarmonyOS 7 / API 26 web acceleration, isolation and security
 * defaults.
 *
 * Cold-start overlap (ported from ArkWeb-Muse):
 * - The proxy kernel dlopen starts first, on a native libuv worker thread
 *   (`MihomoCore.loadAsync`, single-flight), alongside `CoreServices.init()`.
 *   Both overlap EntryAbility onCreate + loadContent instead of blocking the
 *   ArkUI main thread later. The stage makes that preload once per process
 *   and never retries a failure; see `proxyCorePreloadStarted`.
 *
 * Every warm-up call is individually wrapped in try/catch: a failure or a
 * missing API on an emulator/older device build must never prevent app
 * launch — the engine simply runs with its defaults.
 */
import { AbilityConstant, AbilityStage } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { deviceInfo } from '@kit.BasicServicesKit';
import { webview } from '@kit.ArkWeb';
import { BusinessError } from '@kit.BasicServicesKit';
import { LAST_PROXY_MODE, LAST_PROXY_NETWORK_KEY, STAGE_STARTED_AT_MS } from '../core/constants/StorageKeys';
import { WEB_CONNECTION_TIMEOUT_S, WEB_SOCKET_IDLE_TIMEOUT_S } from '../core/constants/AppConfig';
import { CoreServices } from '../core/CoreServices';
import { appLogger } from '../core/logging/SafeLogger';
import { MihomoCore } from '../proxy/core/MihomoCore';
import { WebEgressGate } from '../proxy/core/WebEgressGate';
import { CoreLoadResult } from 'libmihomo.so';
import appRecovery from '@ohos.app.ability.appRecovery';
import { Wave3Telemetry, monotonicNowMs } from '../core/performance/Wave3Telemetry';
import { MemoryPressureBridge } from '../core/performance/MemoryPressureBridge';
import { NetworkEnvironmentSnapshot, NetworkTransportType } from '../contracts/NetworkAutomationContracts';
import { networkKeysEqual } from '../app/LastExitMemory';
import { NetworkWatcher } from '../proxy/core/NetworkWatcher';

const TAG: string = 'WebWarmup';
const PREFS_FILE_NAME: string = 'arkweb_chatgpt_prefs';

/**
 * Process-global guard. `initializeWebEngine` is documented to take effect
 * globally and to be needed only once per application lifecycle; the guard
 * also makes a defensive re-entry a no-op instead of a second engine boot.
 */
let webEngineInitialized: boolean = false;

/**
 * Process-global: the stage starts at most one kernel preload. A failed
 * dlopen is not retried from here. AppCoordinator's runtime branch makes the
 * authoritative load (it joins this one while it is still in flight), and
 * the gate's 重试 owns every later attempt.
 */
let proxyCorePreloadStarted: boolean = false;
let directOriginPreconnectIssued: boolean = false;

export default class MyAbilityStage extends AbilityStage {
  onCreate(): void {
    try {
      appRecovery.enableAppRecovery(appRecovery.RestartFlag.RESTART_WHEN_JS_CRASH,
        appRecovery.SaveOccasionFlag.SAVE_WHEN_ERROR | appRecovery.SaveOccasionFlag.SAVE_WHEN_BACKGROUND,
        appRecovery.SaveModeFlag.SAVE_WITH_SHARED_MEMORY);
    } catch (_) { /* Optional; normal cold launch always remains available. */ }
    // Publish the real AbilityStage entry timestamp (AppStorage) so
    // AppCoordinator's monotonic startup timeline measures from this point.
    try {
      AppStorage.setOrCreate(STAGE_STARTED_AT_MS, Date.now());
    } catch (err) {
      // Non-UI harnesses have no AppStorage; the coordinator falls back.
    }
    // Start the native kernel load as early as possible. loadAsync receives
    // filesDir as its safe directory before it begins the native load.
    this.preloadProxyCore();
    this.initializeCoreServices();
    const automaticPreconnectDisabled: boolean = this.disableAutomaticPreconnect();

    this.warmUpWebEngine();
    this.scheduleDirectOriginPreconnect(automaticPreconnectDisabled);
    this.applyWebEngineOptimizations();
  }

  /** Route module-level pressure events into the shared active trim path. */
  onMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    MemoryPressureBridge.dispatch(level);
  }

  private disableAutomaticPreconnect(): boolean {
    try {
      webview.WebviewController.setAutoPreconnect(false);
      appLogger.info(TAG, 'setAutoPreconnect(false) (proxy-gate safety)');
      return true;
    } catch (err) {
      appLogger.errorObject(TAG, 'setAutoPreconnect exception', err as Object);
      return false;
    }
  }

  /** Preconnect only for a remembered DIRECT route on the same known Wi-Fi. */
  private scheduleDirectOriginPreconnect(automaticPreconnectDisabled: boolean): void {
    if (directOriginPreconnectIssued || !webEngineInitialized || !automaticPreconnectDisabled) {
      return;
    }
    setTimeout((): void => {
      try {
        if (directOriginPreconnectIssued || !webEngineInitialized || !automaticPreconnectDisabled) {
          return;
        }
        const store: preferences.Preferences = preferences.getPreferencesSync(this.context, {
          name: PREFS_FILE_NAME
        });
        const modeValue: preferences.ValueType = store.getSync(LAST_PROXY_MODE, '');
        const networkValue: preferences.ValueType = store.getSync(LAST_PROXY_NETWORK_KEY, '');
        const lastMode: string = typeof modeValue === 'string' ? modeValue : '';
        const lastNetworkKey: string = typeof networkValue === 'string' ? networkValue : '';
        if (lastMode.trim().toLowerCase() !== 'direct' || !this.isKnownWifiNetworkKey(lastNetworkKey)) {
          return;
        }
        const current: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
        if (!current.online || current.transport !== NetworkTransportType.WIFI ||
          this.isUnknownWifiValue(current.ssid) || !this.isKnownWifiNetworkKey(current.networkKey) ||
          !networkKeysEqual(lastNetworkKey, current.networkKey)) {
          return;
        }
        webview.WebviewController.prepareForPageLoad('https://chatgpt.com', true, 2);
        directOriginPreconnectIssued = true;
        appLogger.info(TAG, 'remembered Wi-Fi direct origin preconnect scheduled');
      } catch (err) {
        appLogger.warn(TAG, 'remembered Wi-Fi direct origin preconnect skipped');
      }
    }, 0);
  }

  private isKnownWifiNetworkKey(networkKey: string): boolean {
    const normalizedKey: string = networkKey.trim().toLowerCase();
    if (!normalizedKey.startsWith('wifi:')) {
      return false;
    }
    return !this.isUnknownWifiValue(normalizedKey.substring(5));
  }

  private isUnknownWifiValue(value: string): boolean {
    const normalizedValue: string = value.trim().toLowerCase();
    return normalizedValue.length === 0 || normalizedValue === '<unknown>' ||
      normalizedValue === '<unknown ssid>';
  }

  /** Starts core services (prefs + HUKS vault); failures are non-fatal. */
  private initializeCoreServices(): void {
    try {
      // No kernel preload after this resolves: that second stage attempt only
      // ever re-ran a dlopen that had just failed.
      CoreServices.init(this.context).catch((err: BusinessError) => {
        appLogger.errorObject(TAG, 'CoreServices.init failed: ' + err.message, err);
      });
    } catch (err) {
      appLogger.errorObject(TAG, 'CoreServices.init exception', err as Object);
    }
  }

  /**
   * Cold-start overlap: dlopen the mihomo kernel on a native libuv worker
   * thread while EntryAbility.onCreate + loadContent are still running.
   * `MihomoCore.loadAsync()` is single-flight, so AppCoordinator /
   * ProxyManager.startCore() join the exact same in-flight Promise instead
   * of blocking the ArkUI main JS thread with a second synchronous dlopen.
   *
   * Fire-and-forget and fully non-fatal: a missing/broken kernel is reported
   * in-band (`ok=0`) and simply leaves the proxy unavailable exactly as
   * before. Only numeric timing is logged — no paths, no secrets.
   */
  private preloadProxyCore(): void {
    if (proxyCorePreloadStarted || MihomoCore.isAvailable()) {
      return;
    }
    proxyCorePreloadStarted = true;
    try {
      const startMs: number = monotonicNowMs();
      MihomoCore.loadAsync(this.context.bundleCodeDir, this.context.filesDir)
        .then((result: CoreLoadResult): void => {
          Wave3Telemetry.phase(2, monotonicNowMs() - startMs);
          appLogger.info(TAG, 'corePreload ok=' + (result.ok ? '1' : '0')
            + ' in ' + (monotonicNowMs() - startMs).toString() + 'ms');
        })
        .catch((err: Object): void => {
          // loadAsync maps native failures in-band; this only guards an
          // unexpected harness rejection. Never break launch.
          appLogger.errorObject(TAG, 'corePreload ok=0 exception', err);
        });
    } catch (err) {
      // A failed pre-load must never break launch: ProxyManager.startCore()
      // retries through the same single-flight path and the gate stays closed.
      appLogger.errorObject(TAG, 'corePreload ok=0 exception', err as Object);
    }
  }

  /**
   * Boots the web engine on the main thread, once, and enables
   * BackForwardCache with the lean flag set: media takeover ON (instant
   * media-page restore) and native embed OFF. ChatGPT renders no same-layer
   * native embeds, so retaining their BFCache surfaces would only pin extra
   * renderer memory.
   *
   * `initializeWebEngine` loads libarkweb.so ahead of the first <Web>
   * attach. Auto-preconnect is explicitly OFF (see
   * applyWebEngineOptimizations) so engine startup never opens a direct
   * connection before the proxy gate is confirmed.
   */
  private warmUpWebEngine(): void {
    try {
      // Pick the newest evergreen kernel (API 23+). Must run BEFORE
      // initializeWebEngine. On the x86_64 emulator the evergreen kernel
      // crashes (VizCompositor NULL deref), so the emulator keeps the system
      // default kernel; arm64 devices still get ARKWEB_EVERGREEN.
      try {
        if (deviceInfo.abiList.indexOf('x86_64') < 0) {
          webview.WebviewController.setActiveWebEngineVersion(
            webview.ArkWebEngineVersion.ARKWEB_EVERGREEN);
          appLogger.info(TAG, 'evergreen engine selected');
        }
      } catch (engineErr) {
        appLogger.warn(TAG, 'setActiveWebEngineVersion failed');
      }
      // CDP debugging stays OFF in production: it would let any local
      // process read page content and the signed-in session.
      try {
        webview.WebviewController.setWebDebuggingAccess(false);
        appLogger.info(TAG, 'web debugging access disabled');
      } catch (debugErr) {
        appLogger.warn(TAG, 'setWebDebuggingAccess failed');
      }
      // API 26 signature is enableBackForwardCache(features), not a pair of
      // booleans. nativeEmbed OFF / mediaTakeOver ON bounds renderer memory.
      const features: webview.BackForwardCacheSupportedFeatures =
        new webview.BackForwardCacheSupportedFeatures();
      features.nativeEmbed = false;
      features.mediaTakeOver = true;
      webview.WebviewController.enableBackForwardCache(features);
      appLogger.info(TAG, 'back-forward cache enabled (mediaTakeOver only; nativeEmbed off)');
    } catch (err) {
      appLogger.errorObject(TAG, 'enableBackForwardCache exception', err as Object);
    }
    if (!webEngineInitialized) {
      try {
        webview.WebviewController.initializeWebEngine();
        webEngineInitialized = true;
        appLogger.info(TAG, 'web engine initialized');
      } catch (err) {
        appLogger.errorObject(TAG, 'web engine init exception', err as Object);
      }
    }
  }

  /**
   * API 26 performance / isolation / security defaults. Each call degrades
   * safely: unsupported emulator or device builds log and continue.
   *
   * Auto-preconnect remains disabled. The only startup origin warm-up is the
   * guarded direct-mode Wi-Fi path scheduled after `initializeWebEngine()`;
   * proxy-required and unknown-network routes never enter that path.
   */
  private applyWebEngineOptimizations(): void {
    // Multi-render-process mode: each <Web> component gets its own renderer
    // subprocess (prerequisite for strict site isolation).
    try {
      webview.WebviewController.setRenderProcessMode(webview.RenderProcessMode.MULTIPLE);
      appLogger.info(TAG, 'render process mode = MULTIPLE');
    } catch (err) {
      appLogger.errorObject(TAG, 'setRenderProcessMode exception', err as Object);
    }

    // Strict site isolation: cross-site iframes run in separate processes.
    try {
      webview.WebviewController.setSiteIsolationMode(webview.SiteIsolationMode.STRICT);
      appLogger.info(TAG, 'site isolation mode = STRICT');
    } catch (err) {
      appLogger.errorObject(TAG, 'setSiteIsolationMode exception', err as Object);
    }

    // User-Agent Client Hints for modern UA negotiation.
    try {
      webview.WebviewController.setUserAgentClientHintsEnabled(true);
      appLogger.info(TAG, 'user-agent client hints enabled');
    } catch (err) {
      appLogger.errorObject(TAG, 'setUserAgentClientHintsEnabled exception', err as Object);
    }

    // Socket connection timeout (seconds). The proxy chain's first packet
    // can be slow; 15 s surfaces failures earlier and lets the page retry
    // instead of waiting out the 30 s default.
    try {
      webview.WebviewController.setConnectionTimeout(WEB_CONNECTION_TIMEOUT_S);
      appLogger.info(TAG, 'setConnectionTimeout(' + WEB_CONNECTION_TIMEOUT_S.toString() + 's)');
    } catch (err) {
      appLogger.errorObject(TAG, 'setConnectionTimeout exception', err as Object);
    }

    // Socket idle timeout (seconds; engine clamps to [30, 300]). 90 s
    // releases idle sockets earlier than the 300 s default while keeping
    // active HTTP/2 sessions warm.
    try {
      webview.WebviewController.setSocketIdleTimeout(WEB_SOCKET_IDLE_TIMEOUT_S);
      appLogger.info(TAG, 'setSocketIdleTimeout(' + WEB_SOCKET_IDLE_TIMEOUT_S.toString() + 's)');
    } catch (err) {
      appLogger.errorObject(TAG, 'setSocketIdleTimeout exception', err as Object);
    }

    // Blankless first-screen cache budget (24 MB). Unsupported devices
    // return -1 and keep normal loading.
    // Blankless capacity is configured lazily before an eligible static-shell load.

    // Advanced security mode (API 26): force WebRTC through the proxy tunnel
    // (no direct UDP — prevents real-IP leakage). Service Workers stay
    // ENABLED: ChatGPT's PWA/asset caching depends on them, and the proxy
    // gate already routes every request through the verified tunnel. A failed
    // hardening call leaves proxy-required ingress closed.
    WebEgressGate.setAdvancedSecurityReady(false);
    try {
      const securityParams: webview.SecurityParams = {
        disableNonProxyUDP: true,
        disableServiceWorker: true
      };
      webview.WebviewController.enableAdvancedSecurityMode(securityParams);
      appLogger.info(TAG, 'advanced security mode enabled (disableNonProxyUDP=1, disableServiceWorker=1)');
      WebEgressGate.setAdvancedSecurityReady(true);
    } catch (err) {
      appLogger.errorObject(TAG, 'enableAdvancedSecurityMode exception', err as Object);
    }
  }
}
