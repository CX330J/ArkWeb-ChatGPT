/**
 * NetworkWatcher.ets — dual-channel network environment listener.
 *
 * Why a second watcher (on top of the reference ArkWeb-ChatGPT one):
 * the automation engine needs to know WHICH network the device is on
 * (Wi-Fi SSID vs cellular vs ethernet), not just that "a network came back".
 *
 * Channels:
 *  1. NetConnection (connection.createNetConnection): netAvailable /
 *     netCapabilitiesChange / netLost / netUnavailable — authoritative for
 *     "is there a default network and which bearer".
 *  2. wifiManager.on('wifiConnectionChange') — catches SSID switches between
 *     two remembered Wi-Fi networks that may not flip the default-net handle.
 *     Wrapped in try/catch: devices without Wi-Fi STA (or missing
 *     GET_WIFI_INFO permission) must not break the watcher.
 *
 * Event flow: raw system events -> queryCurrentEnvironment() -> asymmetric
 * debounce timer -> notify listeners ONLY when networkKey or online actually
 * changed. Forced refresh (refreshNow) bypasses the debounce.
 *
 * Asymmetric debounce (why): during a Wi-Fi <-> 5G handoff HarmonyOS often
 * emits `netLost` (no default net) 500-1000ms before `netAvailable(CELLULAR)`
 * arrives. A single short window would publish a spurious OFFLINE snapshot
 * mid-handoff, so transitions that END online are confirmed fast
 * (ONLINE_DEBOUNCE_MS) while transitions that END offline wait out a longer
 * grace window (OFFLINE_DEBOUNCE_MS). The choice is delegated to the pure
 * `classifyTransitionDebounceMs` in NetworkAutoRuleEngine.
 *
 * Delayed SSID stabilization: `netAvailable` for Wi-Fi can fire 200-500ms
 * before `getLinkedInfoSync()` reports the real SSID (returning ''). When a
 * debounced evaluation lands on Wi-Fi with an unreadable SSID, ONE bounded
 * retry is scheduled (SSID_RETRY_MS) before `wifi:<unknown>` is published, so
 * dorm Wi-Fi (`out world`) is identified before automation runs.
 *
 * Synchronization note: system event callbacks run on the same JS thread as
 * the timer callback, so scheduleFire dedupes naturally by clearing the
 * previous timer id before setting a new one.
 */

import { connection } from '@kit.NetworkKit';
import { wifiManager } from '@kit.ConnectivityKit';
import { appLogger } from '../../core/logging/SafeLogger';
import {
  NetworkEnvironmentSnapshot,
  NetworkTransportType
} from '../../contracts/NetworkAutomationContracts';
import {
  buildNetworkKey,
  classifyTransitionDebounceMs,
  isUnknownWifiSsid,
  normalizeSsid
} from './NetworkAutoRuleEngine';

/** Callback fired on a confirmed environment change (or forced refresh). */
export type NetworkEnvironmentListener = (env: NetworkEnvironmentSnapshot) => void;

/**
 * Debounce window for transitions that END online (incl. bearer switches).
 * 80 ms keeps the confirmed handoff policy fast on a Wi-Fi -> cellular switch
 * while still coalescing the OS's back-to-back bearer callbacks.
 */
const ONLINE_DEBOUNCE_MS: number = 80;

/**
 * Grace window for transitions that END offline. Long enough to swallow the
 * 500-1000ms `netLost` gap HarmonyOS emits during a Wi-Fi <-> 5G handoff, so
 * the gap coalesces into `wifi:out world -> cellular` with no OFFLINE blip.
 */
const OFFLINE_DEBOUNCE_MS: number = 1200;

/** Delay before retrying an unreadable Wi-Fi SSID (once per transition). */
const SSID_RETRY_MS: number = 600;

interface BearerProbe {
  transport: NetworkTransportType;
  ssid: string;
  online: boolean;
  probeError: string;
}

export class NetworkWatcher {
  private static netConnection: connection.NetConnection | null = null;
  private static wifiRegistered: boolean = false;
  private static listener: NetworkEnvironmentListener | null = null;
  private static debounceTimer: number = 0;
  /** Last environment handed to listeners; used for change detection. */
  private static lastEnv: NetworkEnvironmentSnapshot | null = null;
  /** Serialized monotonic counter so late timers cannot fire stale snapshots. */
  private static pendingGeneration: number = 0;
  /** Pending bounded SSID retry timer (0 = none). */
  private static ssidRetryTimer: number = 0;
  /** Set once the one allowed SSID retry was spent for the current transition. */
  private static ssidRetryUsed: boolean = false;
  private static transitionListener: (() => void) | null = null;
  private static transitionPending: boolean = false;
  private static lastNetId: number = 0;
  private static registration: number = 0;
  private static burstAt: number = 0;

  /** Start listening; idempotent, re-invocations only swap the listener. */
  static start(listener: NetworkEnvironmentListener, onTransition?: () => void): void {
    NetworkWatcher.listener = listener;
    NetworkWatcher.transitionListener = onTransition !== undefined ? onTransition : null;
    if (NetworkWatcher.netConnection !== null) {
      return;
    }
    NetworkWatcher.registration++;
    NetworkWatcher.lastEnv = NetworkWatcher.queryCurrentEnvironment();
    NetworkWatcher.lastNetId = NetworkWatcher.currentNetId();
    try {
      const net: connection.NetConnection = connection.createNetConnection();
      // Register the reference before register(): the callback is async, and
      // this reference blocks a second start() from double-registering.
      NetworkWatcher.netConnection = net;
      net.on('netAvailable', (handle: connection.NetHandle) => {
        if (NetworkWatcher.netConnection !== net) { return; }
        NetworkWatcher.handleSystemEvent();
      });
      net.on('netCapabilitiesChange', (info: connection.NetCapabilityInfo) => {
        if (NetworkWatcher.netConnection !== net) { return; }
        NetworkWatcher.handleSystemEvent();
      });
      net.on('netLost', (handle: connection.NetHandle) => {
        if (NetworkWatcher.netConnection !== net) { return; }
        const id: number = NetworkWatcher.currentNetId();
        if (handle && handle.netId > 0 && id > 0 && handle.netId !== id && id === NetworkWatcher.lastNetId &&
          !NetworkWatcher.transitionPending && NetworkWatcher.lastEnv !== null &&
          NetworkWatcher.queryCurrentEnvironment().networkKey === NetworkWatcher.lastEnv.networkKey) { return; }
        NetworkWatcher.handleSystemEvent(true);
      });
      net.on('netUnavailable', () => {
        if (NetworkWatcher.netConnection !== net) { return; }
        NetworkWatcher.handleSystemEvent(true);
      });
      net.register((err: Object) => {
        if (!err) {
          return;
        }
        appLogger.warn('NetworkWatcher',
          'netConnection register failed ' + JSON.stringify(err));
        if (NetworkWatcher.netConnection === net) {
          NetworkWatcher.netConnection = null;
        }
        try {
          net.unregister(() => {});
        } catch (unregisterError) {
          // Never registered; nothing to undo.
        }
      });
    } catch (err) {
      // Missing GET_NETWORK_INFO permission or missing capability: degrade to
      // "wifi events only" instead of failing the whole watcher.
      appLogger.warn('NetworkWatcher',
        'netConnection init failed ' + JSON.stringify(err));
      NetworkWatcher.netConnection = null;
    }
    NetworkWatcher.registerWifiChannel();
  }

  /** Swap the change listener without touching system registrations. */
  static setListener(listener: NetworkEnvironmentListener): void {
    NetworkWatcher.listener = listener;
  }

  /** Stop all listeners and release system registrations. */
  static stop(): void {
    NetworkWatcher.registration++;
    NetworkWatcher.burstAt = 0;
    NetworkWatcher.listener = null;
    NetworkWatcher.transitionListener = null;
    NetworkWatcher.transitionPending = false;
    NetworkWatcher.lastNetId = 0;
    NetworkWatcher.lastEnv = null;
    if (NetworkWatcher.debounceTimer !== 0) {
      clearTimeout(NetworkWatcher.debounceTimer);
      NetworkWatcher.debounceTimer = 0;
    }
    NetworkWatcher.cancelSsidRetry();
    NetworkWatcher.pendingGeneration++;
    const net: connection.NetConnection | null = NetworkWatcher.netConnection;
    NetworkWatcher.netConnection = null;
    if (net !== null) {
      try {
        net.unregister((err: Object) => {
          if (err) {
            appLogger.warn('NetworkWatcher',
              'netConnection unregister failed ' + JSON.stringify(err));
          }
        });
      } catch (err) {
        // Already unregistered or capability missing: nothing to undo.
      }
    }
    NetworkWatcher.unregisterWifiChannel();
  }

  /**
   * Query the environment synchronously from the system.
   * Never throws: failures degrade to OFFLINE/UNKNOWN with the error captured.
   */
  static queryCurrentEnvironment(): NetworkEnvironmentSnapshot {
    const probe: BearerProbe = NetworkWatcher.probeBearer();
    const now: number = Date.now();
    if (!probe.online) {
      return {
        transport: NetworkTransportType.OFFLINE,
        ssid: '',
        networkKey: buildNetworkKey(NetworkTransportType.OFFLINE, ''),
        online: false,
        detectedAt: now
      };
    }
    const key: string = buildNetworkKey(probe.transport, probe.ssid);
    return {
      transport: probe.transport,
      ssid: probe.ssid,
      networkKey: key,
      online: true,
      detectedAt: now
    };
  }

  /**
   * Force a re-query and notify subscribers even if nothing changed.
   * Used right after start() and by applyAutomationNow().
   */
  static refreshNow(): void {
    // A manual refresh publishes immediately; a pending SSID stabilization
    // retry would only duplicate that, so drop it.
    NetworkWatcher.cancelSsidRetry();
    if (NetworkWatcher.debounceTimer !== 0) {
      clearTimeout(NetworkWatcher.debounceTimer);
      NetworkWatcher.debounceTimer = 0;
    }
    NetworkWatcher.pendingGeneration++;
    NetworkWatcher.burstAt = 0;
    NetworkWatcher.evaluateAndNotify(true);
  }

  // --------------------------------------------------------------------------
  // internals
  // --------------------------------------------------------------------------

  static currentNetId(): number {
    try {
      return connection.getDefaultNetSync().netId;
    } catch (err) {
      return 0;
    }
  }

  private static handleSystemEvent(forceBarrier: boolean = false): void {
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    const previous: NetworkEnvironmentSnapshot | null = NetworkWatcher.lastEnv;
    const changed: boolean = forceBarrier || previous === null ||
      env.networkKey !== previous.networkKey || env.online !== previous.online ||
      NetworkWatcher.currentNetId() !== NetworkWatcher.lastNetId;
    if (changed && !NetworkWatcher.transitionPending) {
      NetworkWatcher.transitionPending = true;
      // Safety is immediate; the old debounce is kept only for policy/SSID
      // stabilization. Never wait 350–1200 ms before cutting old sockets.
      const suspend: (() => void) | null = NetworkWatcher.transitionListener;
      if (suspend !== null) {
        suspend();
      }
    }
    NetworkWatcher.scheduleFire();
  }

  /**
   * Debounced evaluation: rapid flaps coalesce into one snapshot query after
   * the LAST raw event. The window length is asymmetric — see
   * classifyTransitionDebounceMs — so a handoff's offline gap is absorbed
   * while genuine online arrivals are confirmed fast.
   */
  private static scheduleFire(): void {
    // Any raw event supersedes a pending SSID retry and starts a fresh
    // transition, re-arming the one-retry budget.
    if (NetworkWatcher.ssidRetryTimer !== 0) { return; }
    if (NetworkWatcher.burstAt === 0) { NetworkWatcher.burstAt = Date.now(); }
    NetworkWatcher.ssidRetryUsed = false;
    if (NetworkWatcher.debounceTimer !== 0) {
      clearTimeout(NetworkWatcher.debounceTimer);
    }
    NetworkWatcher.pendingGeneration++;
    const generation: number = NetworkWatcher.pendingGeneration;
    NetworkWatcher.debounceTimer = setTimeout(() => {
      NetworkWatcher.debounceTimer = 0;
      if (generation !== NetworkWatcher.pendingGeneration) {
        // A newer schedule replaced this one; nothing to do.
        return;
      }
      NetworkWatcher.burstAt = 0;
      NetworkWatcher.evaluateAndNotify(false);
    }, Math.min(NetworkWatcher.currentDebounceMs(), Math.max(0, 1200 - (Date.now() - NetworkWatcher.burstAt))));
  }

  /**
   * Window for the NEXT evaluation, derived from the transition direction:
   * `lastEnv.online -> probed.online`. Probing here costs one cheap sync call
   * and keeps the timing decision identical to what the fired snapshot sees.
   */
  private static currentDebounceMs(): number {
    const prevOnline: boolean = NetworkWatcher.lastEnv !== null
      ? NetworkWatcher.lastEnv.online : true;
    let nextOnline: boolean = true;
    try {
      nextOnline = NetworkWatcher.probeBearer().online;
    } catch (err) {
      // Probe failures degrade to "assume online" (fast window).
      nextOnline = true;
    }
    return classifyTransitionDebounceMs(prevOnline, nextOnline,
      ONLINE_DEBOUNCE_MS, OFFLINE_DEBOUNCE_MS);
  }

  private static evaluateAndNotify(forced: boolean): void {
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    // Wi-Fi arrived but the OS has not exposed the SSID yet: give it ONE
    // bounded retry before publishing `wifi:<unknown>`.
    if (!forced && NetworkWatcher.shouldRetrySsid(env)) {
      NetworkWatcher.scheduleSsidRetry();
      return;
    }
    NetworkWatcher.publish(env, forced);
  }

  /** One retry per transition, and only for a Wi-Fi snapshot with no SSID. */
  private static shouldRetrySsid(env: NetworkEnvironmentSnapshot): boolean {
    if (NetworkWatcher.ssidRetryUsed) {
      return false;
    }
    if (env.transport !== NetworkTransportType.WIFI) {
      return false;
    }
    return isUnknownWifiSsid(env.ssid);
  }

  private static scheduleSsidRetry(): void {
    NetworkWatcher.cancelSsidRetry();
    NetworkWatcher.ssidRetryUsed = true;
    NetworkWatcher.pendingGeneration++;
    const generation: number = NetworkWatcher.pendingGeneration;
    NetworkWatcher.ssidRetryTimer = setTimeout(() => {
      NetworkWatcher.ssidRetryTimer = 0;
      if (generation !== NetworkWatcher.pendingGeneration) {
        return;
      }
      // ssidRetryUsed stays true, so this evaluation publishes even if the
      // SSID is still unreadable — the retry budget is spent.
      NetworkWatcher.evaluateAndNotify(false);
    }, SSID_RETRY_MS);
  }

  private static cancelSsidRetry(): void {
    if (NetworkWatcher.ssidRetryTimer !== 0) {
      clearTimeout(NetworkWatcher.ssidRetryTimer);
      NetworkWatcher.ssidRetryTimer = 0;
    }
  }

  /** Emit the snapshot to the listener when it represents a real change. */
  private static publish(env: NetworkEnvironmentSnapshot, forced: boolean): void {
    const prev: NetworkEnvironmentSnapshot | null = NetworkWatcher.lastEnv;
    if (!forced && !NetworkWatcher.transitionPending && prev !== null &&
      prev.networkKey === env.networkKey && prev.online === env.online &&
        NetworkWatcher.currentNetId() === NetworkWatcher.lastNetId) {
      // Nothing actually changed; keep lastEnv.detectedAt fresh but stay quiet.
      NetworkWatcher.lastEnv = env;
      return;
    }
    NetworkWatcher.lastEnv = env;
    NetworkWatcher.lastNetId = NetworkWatcher.currentNetId();
    NetworkWatcher.transitionPending = false;
    const listener: NetworkEnvironmentListener | null = NetworkWatcher.listener;
    if (listener === null) {
      return;
    }
    try {
      listener(env);
    } catch (err) {
      // A throwing listener must not break the watcher loop.
      appLogger.error('NetworkWatcher', 'listener exception ' + JSON.stringify(err));
    }
  }

  /**
   * Inspect the default network's bearer types and (for Wi-Fi) the SSID.
   * All queries are sync APIs with fallbacks — see SDK docs for
   * getDefaultNetSync / getNetCapabilitiesSync / getLinkedInfoSync.
   */
  private static probeBearer(): BearerProbe {
    const offline: BearerProbe = {
      transport: NetworkTransportType.OFFLINE,
      ssid: '',
      online: false,
      probeError: ''
    };
    let handle: connection.NetHandle;
    try {
      handle = connection.getDefaultNetSync();
    } catch (err) {
      const fail: BearerProbe = offline;
      fail.probeError = 'getDefaultNetSync failed: ' + JSON.stringify(err);
      return fail;
    }
    if (handle === undefined || handle === null || handle.netId === 0) {
      return offline;
    }
    let caps: connection.NetCapabilities;
    try {
      caps = connection.getNetCapabilitiesSync(handle);
    } catch (err) {
      const fail: BearerProbe = offline;
      fail.probeError = 'getNetCapabilitiesSync failed: ' + JSON.stringify(err);
      return fail;
    }
    if (caps === undefined || caps === null) {
      return offline;
    }
    const bearers: Array<connection.NetBearType> = caps.bearerTypes;
    if (bearers === undefined || bearers.length === 0) {
      const unknown: BearerProbe = {
        transport: NetworkTransportType.UNKNOWN,
        ssid: '',
        online: true,
        probeError: 'empty bearerTypes'
      };
      return unknown;
    }
    // Bearer priority: Wi-Fi SSID is the automation-critical case, then
    // ethernet, then cellular. Multiple bearers on one handle are possible.
    let sawWifi: boolean = false;
    let sawEthernet: boolean = false;
    let sawCellular: boolean = false;
    for (let i = 0; i < bearers.length; i++) {
      const bearer: connection.NetBearType = bearers[i];
      if (bearer === connection.NetBearType.BEARER_WIFI) {
        sawWifi = true;
      } else if (bearer === connection.NetBearType.BEARER_ETHERNET) {
        sawEthernet = true;
      } else if (bearer === connection.NetBearType.BEARER_CELLULAR) {
        sawCellular = true;
      }
    }
    if (sawWifi) {
      const wifi: BearerProbe = {
        transport: NetworkTransportType.WIFI,
        ssid: NetworkWatcher.readSsid(),
        online: true,
        probeError: ''
      };
      return wifi;
    }
    if (sawEthernet) {
      const ethernet: BearerProbe = {
        transport: NetworkTransportType.ETHERNET,
        ssid: '',
        online: true,
        probeError: ''
      };
      return ethernet;
    }
    if (sawCellular) {
      const cellular: BearerProbe = {
        transport: NetworkTransportType.CELLULAR,
        ssid: '',
        online: true,
        probeError: ''
      };
      return cellular;
    }
    const unknown: BearerProbe = {
      transport: NetworkTransportType.UNKNOWN,
      ssid: '',
      online: true,
      probeError: 'unrecognized bearerTypes'
    };
    return unknown;
  }

  /**
   * Read the linked Wi-Fi SSID. getLinkedInfoSync requires
   * ohos.permission.GET_WIFI_INFO (declared in module.json5) and throws
   * BusinessError when STA is disabled — degrade to '' and let the key fall
   * back to `wifi:<unknown>`. Surrounding quotes are stripped by
   * normalizeSsid, matching the rule engine's comparison path.
   */
  private static readSsid(): string {
    try {
      const info: wifiManager.WifiLinkedInfo = wifiManager.getLinkedInfoSync();
      if (info === undefined || info === null) {
        return '';
      }
      const ssid: string = info.ssid;
      if (ssid === undefined || ssid === null) {
        return '';
      }
      return normalizeSsid(ssid);
    } catch (err) {
      // STA disabled / permission denied / capability unsupported: not fatal.
      return '';
    }
  }

  private static registerWifiChannel(): void {
    if (NetworkWatcher.wifiRegistered) {
      return;
    }
    try {
      const registration: number = NetworkWatcher.registration;
      wifiManager.on('wifiConnectionChange', (status: number) => {
        // 0 = disconnected, 1 = connected; both can flip the SSID.
        if (registration !== NetworkWatcher.registration) { return; }
        const previous: NetworkEnvironmentSnapshot | null = NetworkWatcher.lastEnv;
        NetworkWatcher.handleSystemEvent(status === 0 && (previous === null || previous.transport === NetworkTransportType.WIFI));
      });
      NetworkWatcher.wifiRegistered = true;
    } catch (err) {
      // Devices without Wi-Fi STA or missing GET_WIFI_INFO: channel absent.
      appLogger.warn('NetworkWatcher',
        'wifi channel unavailable ' + JSON.stringify(err));
      NetworkWatcher.wifiRegistered = false;
    }
  }

  private static unregisterWifiChannel(): void {
    if (!NetworkWatcher.wifiRegistered) {
      return;
    }
    try {
      wifiManager.off('wifiConnectionChange');
      NetworkWatcher.wifiRegistered = false;
    } catch (err) {
      appLogger.warn('NetworkWatcher', 'wifi channel off failed ' + JSON.stringify(err));
    }
  }
}
