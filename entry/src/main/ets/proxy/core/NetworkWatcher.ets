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
 * resolved Wi-Fi identities use the normal 80 ms online confirmation. An
 * unresolved identity or pending SSID recheck uses one 500 ms settling read.
 * A replacement handle can also briefly report the last Wi-Fi's SSID.
 *
 * Debounce and SSID stabilization share one timer. A cancelled callback may
 * already be queued, so only its owning generation can consume the slot.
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
const HANDOFF_SETTLE_MS: number = 500;
/** Bounded offsets for Wi-Fi identity confirmation, capped at 500 ms. */
const WIFI_CONFIRM_STEPS: number[] = [80, 160, 280, 400, 500];
/** Wi-Fi radio shutdown guard remains separate from SSID confirmation. */
const WIFI_SETTLE_RECHECK_MS: number = 500;

interface BearerProbe {
  transport: NetworkTransportType;
  ssid: string;
  online: boolean;
  probeError: string;
}

export class NetworkWatcher {
  private static netConnection: connection.NetConnection | null = null;
  private static wifiLink: ((status: number) => void) | null = null;
  private static wifiPower: ((status: number) => void) | null = null;
  private static wifiDisablingListener: (() => void) | null = null;
  private static wifiClosing: boolean = false;
  private static wifiPowerTimer: number = -1;
  private static listener: NetworkEnvironmentListener | null = null;
  private static pendingTimer: number = -1;
  private static confirmingWifiId: number = 0;
  private static wifiStepActive: boolean = false;
  private static wifiStepIndex: number = 0;
  private static wifiStepStartedAt: number = 0;
  private static wifiStepLastKey: string = '';
  private static wifiStepMatchingReads: number = 0;
  /** A full anonymous retry on this same handle already paid the settling delay. */
  private static settledAnonymousId: number = 0;
  // Compatibility alias for diagnostics/tests that used the old timer name;
  // both fields always reference the same single timer, never two timers.
  private static debounceTimer: number = 0;
  /** Last environment handed to listeners; used for change detection. */
  private static lastEnv: NetworkEnvironmentSnapshot | null = null;
  /** Serialized monotonic counter so late timers cannot fire stale snapshots. */
  private static pendingGeneration: number = 0;
  private static retryPending: boolean = false;
  private static lastWifiKey: string = '';
  private static lastWifiId: number = 0;
  private static wifiRecheckPending: boolean = false;
  private static evaluating: boolean = false;
  private static started: boolean = false;
  private static transitionListener: (() => void) | null = null;
  private static transitionPending: boolean = false;
  private static cellularValidationSettleArmed: boolean = false;
  private static cellularValidationDueAt: number = 0;
  private static cellularValidationNetId: number = 0;
  private static lastNetId: number = 0;
  private static lastValidatedNetId: number = 0;
  private static lastDefaultValidated: boolean = false;
  private static observedId: number = 0;
  private static observedKey: string = '';
  private static observation: number = 0;
  private static registration: number = 0;
  private static burstAt: number = 0;
  /** True only while an online -> offline grace timer is still outstanding. */
  private static offlineGracePending: boolean = false;

  /** Start listening; idempotent, re-invocations only swap the listener. */
  static start(listener: NetworkEnvironmentListener, onTransition?: () => void,
    onWifiDisabling?: () => void): void {
    NetworkWatcher.listener = listener;
    NetworkWatcher.transitionListener = onTransition !== undefined ? onTransition : null;
    NetworkWatcher.wifiDisablingListener = onWifiDisabling !== undefined ? onWifiDisabling : null;
    if (NetworkWatcher.started) {
      return;
    }
    NetworkWatcher.started = true;
    const registration: number = ++NetworkWatcher.registration;
    NetworkWatcher.lastEnv = NetworkWatcher.queryCurrentEnvironment();
    NetworkWatcher.lastWifiKey = NetworkWatcher.lastEnv.transport === NetworkTransportType.WIFI
      ? NetworkWatcher.lastEnv.networkKey : '';
    NetworkWatcher.lastWifiId = NetworkWatcher.lastEnv.transport === NetworkTransportType.WIFI
      ? NetworkWatcher.currentNetId() : 0;
    NetworkWatcher.lastNetId = NetworkWatcher.currentNetId();
    NetworkWatcher.lastValidatedNetId = NetworkWatcher.lastNetId;
    NetworkWatcher.lastDefaultValidated = NetworkWatcher.isCurrentDefaultValidated();
    try {
      const net: connection.NetConnection = connection.createNetConnection();
      // Register the reference before register(): the callback is async, and
      // this reference blocks a second start() from double-registering.
      NetworkWatcher.netConnection = net;
      net.on('netAvailable', (handle: connection.NetHandle) => {
        if (registration !== NetworkWatcher.registration || NetworkWatcher.netConnection !== net) { return; }
        NetworkWatcher.handleSystemEvent(false, false, NetworkWatcher.isPendingLink(handle));
      });
      net.on('netCapabilitiesChange', (info: connection.NetCapabilityInfo) => {
        if (registration !== NetworkWatcher.registration || NetworkWatcher.netConnection !== net) { return; }
        const lostValidation: boolean = NetworkWatcher.lastDefaultValidated &&
          NetworkWatcher.lastValidatedNetId === NetworkWatcher.currentNetId() &&
          !NetworkWatcher.isCurrentDefaultValidated();
        NetworkWatcher.handleSystemEvent(lostValidation);
      });
      net.on('netConnectionPropertiesChange', (info: connection.NetConnectionPropertyInfo) => {
        if (registration !== NetworkWatcher.registration || NetworkWatcher.netConnection !== net) { return; }
        NetworkWatcher.handleSystemEvent(false, false,
          info !== undefined && NetworkWatcher.isPendingLink(info.netHandle));
      });
      net.on('netLost', (handle: connection.NetHandle) => {
        if (registration !== NetworkWatcher.registration || NetworkWatcher.netConnection !== net) { return; }
        const id: number = NetworkWatcher.currentNetId();
        if (handle && handle.netId > 0 && id > 0 && handle.netId !== id && id === NetworkWatcher.lastNetId &&
          !NetworkWatcher.transitionPending && NetworkWatcher.lastEnv !== null &&
          NetworkWatcher.queryCurrentEnvironment().networkKey === NetworkWatcher.lastEnv.networkKey) { return; }
        NetworkWatcher.handleSystemEvent(true);
      });
      net.on('netUnavailable', () => {
        if (registration !== NetworkWatcher.registration || NetworkWatcher.netConnection !== net) { return; }
        NetworkWatcher.handleSystemEvent(true);
      });
      net.register((err: Object) => {
        if (!err) {
          return;
        }
        if (registration !== NetworkWatcher.registration) {
          try {
            net.unregister(() => {});
          } catch (staleUnregisterError) {
            appLogger.warn('NetworkWatcher', 'stale netConnection unregister failed ' +
              JSON.stringify(staleUnregisterError));
          }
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
    if (registration === NetworkWatcher.registration) { NetworkWatcher.registerWifiChannel(); }
  }

  /** Swap the change listener without touching system registrations. */
  static setListener(listener: NetworkEnvironmentListener): void {
    NetworkWatcher.listener = listener;
  }

  /** Stop all listeners and release system registrations. */
  static stop(): void {
    NetworkWatcher.registration++;
    NetworkWatcher.started = false;
    NetworkWatcher.evaluating = false;
    NetworkWatcher.cancelPending();
    NetworkWatcher.listener = null;
    NetworkWatcher.transitionListener = null;
    NetworkWatcher.wifiDisablingListener = null;
    NetworkWatcher.transitionPending = false;
    NetworkWatcher.lastWifiKey = '';
    NetworkWatcher.lastWifiId = 0;
    NetworkWatcher.lastNetId = 0;
    NetworkWatcher.lastValidatedNetId = 0;
    NetworkWatcher.lastDefaultValidated = false;
    NetworkWatcher.observedId = 0;
    NetworkWatcher.settledAnonymousId = 0;
    NetworkWatcher.observedKey = '';
    NetworkWatcher.observation++;
    NetworkWatcher.lastEnv = null;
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
    if (!NetworkWatcher.started || NetworkWatcher.evaluating) { return; }
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    if (NetworkWatcher.wifiPowerTimer >= 0 && !env.online) { return; }
    if (NetworkWatcher.deferReusedWifi(env)) { return; }
    if (env.transport === NetworkTransportType.CELLULAR && NetworkWatcher.cellularValidationSettleArmed &&
      NetworkWatcher.pendingTimer >= 0 && NetworkWatcher.cellularValidationNetId === NetworkWatcher.currentNetId() &&
      NetworkWatcher.isCurrentCellularValidated()) { return; }
    NetworkWatcher.cancelPending();
    NetworkWatcher.evaluateAndNotify(true, false);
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

  private static isPendingLink(handle: connection.NetHandle | undefined): boolean {
    return handle !== undefined && handle.netId > 0 && handle.netId !== NetworkWatcher.currentNetId();
  }

  static isCurrentDefaultValidated(expectedId: number = 0): boolean {
    return NetworkWatcher.hasValidatedDefault(false, expectedId);
  }

  private static isCurrentCellularValidated(): boolean {
    return NetworkWatcher.hasValidatedDefault(true);
  }

  private static hasValidatedDefault(cellularOnly: boolean, expectedId: number = 0): boolean {
    try {
      const handle: connection.NetHandle = connection.getDefaultNetSync();
      if (handle.netId <= 0 || (expectedId !== 0 && handle.netId !== expectedId)) { return false; }
      const capabilities: connection.NetCapabilities = connection.getNetCapabilitiesSync(handle);
      return (!cellularOnly || capabilities.bearerTypes.indexOf(connection.NetBearType.BEARER_CELLULAR) >= 0) &&
        capabilities.networkCap !== undefined &&
        capabilities.networkCap.indexOf(connection.NetCap.NET_CAPABILITY_CHECKING_CONNECTIVITY) < 0 &&
        capabilities.networkCap.indexOf(connection.NetCap.NET_CAPABILITY_VALIDATED) >= 0 &&
        handle.netId === NetworkWatcher.currentNetId();
    } catch (err) {
      return false;
    }
  }

  static matchesValidatedDefault(id: number, networkKey: string, observation: number): boolean {
    if (NetworkWatcher.transitionPending || !Number.isInteger(id) || id <= 0 || !networkKey ||
      networkKey.indexOf(':') <= 0 || !Number.isSafeInteger(observation) || observation <= 0) { return false; }
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    const currentId: number = NetworkWatcher.currentNetId();
    const currentObservation: number = NetworkWatcher.observeIdentity(currentId, env.networkKey);
    if (!env.online || id !== currentId || networkKey !== env.networkKey || observation !== currentObservation) {
      return false;
    }
    if (!NetworkWatcher.isCurrentDefaultValidated(id)) {
      if (id === NetworkWatcher.lastValidatedNetId) { NetworkWatcher.lastDefaultValidated = false; }
      return false;
    }
    return !NetworkWatcher.transitionPending && observation === NetworkWatcher.observation;
  }

  /** A -> B -> A can collapse to one notification, but a manual exception
   * must expire on B even when the handle of A is immediately reused. */
  static observeIdentity(id: number, key: string): number {
    if (id !== NetworkWatcher.observedId || key !== NetworkWatcher.observedKey) {
      if (id !== NetworkWatcher.observedId) { NetworkWatcher.settledAnonymousId = 0; }
      NetworkWatcher.observedId = id;
      NetworkWatcher.observedKey = key;
      NetworkWatcher.observation++;
    }
    return NetworkWatcher.observation;
  }

  private static suspendIfChanged(env: NetworkEnvironmentSnapshot, forceBarrier: boolean): void {
    const id: number = NetworkWatcher.currentNetId();
    NetworkWatcher.observeIdentity(id, env.networkKey);
    const previous: NetworkEnvironmentSnapshot | null = NetworkWatcher.lastEnv;
    const changed: boolean = forceBarrier || previous === null ||
      env.networkKey !== previous.networkKey || env.online !== previous.online ||
      id !== NetworkWatcher.lastNetId;
    if (changed && !NetworkWatcher.transitionPending) {
      NetworkWatcher.transitionPending = true;
      // A delayed SSID read can be the first evidence of a new route.
      const suspend: (() => void) | null = NetworkWatcher.transitionListener;
      if (suspend !== null) {
        suspend();
      }
    }
  }

  /**
   * The default handle and Wi-Fi metadata come from different system services.
   * A resume or an explicit policy command can see the new handle before any
   * network callback. Use the same bounded confirmation for all three paths.
   */
  static deferReusedWifi(env: NetworkEnvironmentSnapshot, confirmedId: number = 0): boolean {
    if (!NetworkWatcher.started || env.transport !== NetworkTransportType.WIFI) { return false; }
    const id: number = NetworkWatcher.currentNetId();
    if (id <= 0 || id === confirmedId) { return false; }
    const confirming: boolean = id === NetworkWatcher.confirmingWifiId && NetworkWatcher.pendingTimer >= 0;
    if (isUnknownWifiSsid(env.ssid)) {
      if (confirming) { return true; }
      const previous: NetworkEnvironmentSnapshot | null = NetworkWatcher.lastEnv;
      if (id === NetworkWatcher.lastNetId && previous !== null && previous.networkKey === env.networkKey) {
        return false;
      }
      const registration: number = NetworkWatcher.registration;
      const generation: number = NetworkWatcher.pendingGeneration;
      NetworkWatcher.suspendIfChanged(env, true);
      if (registration !== NetworkWatcher.registration || generation !== NetworkWatcher.pendingGeneration ||
        !NetworkWatcher.started) { return true; }
      NetworkWatcher.cancelPending();
      NetworkWatcher.startWifiConfirmation(id, env.networkKey);
      return true;
    }
    // Once the stepped sequence owns this handle, changed metadata must earn
    // its second matching read instead of falling back to the 80 ms path.
    if (confirming && NetworkWatcher.wifiStepActive) { return true; }
    // A same-handle Wi-Fi signal already owns a single debounce and recheck.
    // A foreground command must not publish the stale name in between.
    if (NetworkWatcher.wifiRecheckPending && NetworkWatcher.pendingTimer >= 0 &&
      id === NetworkWatcher.lastNetId && env.networkKey === NetworkWatcher.lastWifiKey) { return true; }
    if (env.networkKey !== NetworkWatcher.lastWifiKey ||
      (id === NetworkWatcher.lastNetId &&
        (NetworkWatcher.lastEnv?.networkKey === env.networkKey || NetworkWatcher.settledAnonymousId === id))) {
      return false;
    }
    if (confirming) { return true; }
    const registration: number = NetworkWatcher.registration;
    const generation: number = NetworkWatcher.pendingGeneration;
    NetworkWatcher.suspendIfChanged(env, true);
    if (registration !== NetworkWatcher.registration || generation !== NetworkWatcher.pendingGeneration ||
      !NetworkWatcher.started) { return true; }
    NetworkWatcher.cancelPending();
    NetworkWatcher.confirmingWifiId = id;
    NetworkWatcher.burstAt = Date.now();
    NetworkWatcher.startWifiConfirmation(id, env.networkKey);
    return true;
  }

  /** A confirmed bearer switch preempts a stale Wi-Fi timer, even without a callback. */
  static reconcileWifi(env: NetworkEnvironmentSnapshot): boolean {
    if (NetworkWatcher.deferReusedWifi(env)) { return true; }
    if (NetworkWatcher.confirmingWifiId <= 0) { return false; }
    NetworkWatcher.refreshNow();
    return true;
  }

  /**
   * A usable Wi-Fi/cellular bearer that replaces the last confirmed bearer is
   * enough to end an offline grace period. Unknown/empty capabilities are not
   * a confirmation: queryCurrentEnvironment() maps those to UNKNOWN, which
   * must continue through the normal debounce path.
   */
  private static isFreshConfirmedWifiCellularSwap(env: NetworkEnvironmentSnapshot,
    networkId: number): boolean {
    if (!NetworkWatcher.offlineGracePending || !env.online || networkId <= 0) { return false; }
    const currentIsWifi: boolean = env.transport === NetworkTransportType.WIFI;
    const currentIsCellular: boolean = env.transport === NetworkTransportType.CELLULAR;
    if (!currentIsWifi && !currentIsCellular) { return false; }
    const previous: NetworkEnvironmentSnapshot | null = NetworkWatcher.lastEnv;
    if (previous === null || !previous.online) { return false; }
    const previousIsWifi: boolean = previous.transport === NetworkTransportType.WIFI;
    const previousIsCellular: boolean = previous.transport === NetworkTransportType.CELLULAR;
    if ((!previousIsWifi && !previousIsCellular) ||
      (previousIsWifi === currentIsWifi && previousIsCellular === currentIsCellular)) {
      return false;
    }
    return previous.networkKey !== env.networkKey || networkId !== NetworkWatcher.lastNetId;
  }

  private static handleSystemEvent(forceBarrier: boolean = false, wifiSignal: boolean = false,
    linkPending: boolean = false): void {
    const generation: number = NetworkWatcher.pendingGeneration;
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    const networkId: number = NetworkWatcher.currentNetId();
    const newHandle: boolean = networkId !== NetworkWatcher.lastNetId;
    if (env.transport !== NetworkTransportType.CELLULAR || !env.online || forceBarrier ||
      networkId !== NetworkWatcher.cellularValidationNetId) {
      NetworkWatcher.cellularValidationSettleArmed = false;
    }
    const staleWifi: boolean = (wifiSignal || newHandle || NetworkWatcher.transitionPending) &&
      env.transport === NetworkTransportType.WIFI && env.networkKey === NetworkWatcher.lastWifiKey &&
      !isUnknownWifiSsid(env.ssid);
    NetworkWatcher.suspendIfChanged(env, forceBarrier || staleWifi);
    // The synchronous barrier can stop, restart or force-refresh the watcher.
    if (!NetworkWatcher.started || generation !== NetworkWatcher.pendingGeneration) { return; }
    const changedName: boolean = !newHandle && env.transport === NetworkTransportType.WIFI &&
      env.networkKey !== NetworkWatcher.lastWifiKey && NetworkWatcher.lastEnv?.networkKey === NetworkWatcher.lastWifiKey;
    if (staleWifi || changedName) { NetworkWatcher.wifiRecheckPending = true; }
    if ((staleWifi || changedName) && !NetworkWatcher.wifiStepActive) {
      NetworkWatcher.startWifiConfirmation(networkId, env.networkKey);
      return;
    }
    if (NetworkWatcher.deferReusedWifi(env)) { return; }
    if (NetworkWatcher.confirmingWifiId > 0) {
      NetworkWatcher.cancelPending();
    }
    // A Wi-Fi callback storm must not continually replace the final read.
    if (NetworkWatcher.retryPending && env.transport === NetworkTransportType.WIFI) { return; }
    // Metadata on an existing handle can briefly disappear or change, then
    // revert to the old name at the 80 ms read. Recheck only if it reverts.
    if (NetworkWatcher.isFreshConfirmedWifiCellularSwap(env, networkId)) {
      // The barrier above is deliberately first: fail closed before the old
      // route is released. Once the new bearer is capability-confirmed, drop
      // the stale grace/debounce and start a fresh online debounce. The
      // evaluator still owns Wi-Fi SSID settling, so an unreadable SSID cannot
      // publish early.
      NetworkWatcher.cancelPending();
      NetworkWatcher.scheduleFire(env, linkPending);
      return;
    }
    NetworkWatcher.scheduleFire(env, linkPending);
  }

  /** Recheck the same validated default once. Duplicate callbacks share its first deadline. */
  private static cellularRecheckDelay(now: number, id: number): number {
    if (id <= 0 || id !== NetworkWatcher.currentNetId() || !NetworkWatcher.isCurrentCellularValidated()) {
      NetworkWatcher.cellularValidationSettleArmed = false;
      return HANDOFF_SETTLE_MS;
    }
    if (!NetworkWatcher.cellularValidationSettleArmed || id !== NetworkWatcher.cellularValidationNetId) {
      NetworkWatcher.cellularValidationSettleArmed = true;
      NetworkWatcher.cellularValidationNetId = id;
      NetworkWatcher.cellularValidationDueAt = now + ONLINE_DEBOUNCE_MS;
    }
    return Math.max(0, Math.min(ONLINE_DEBOUNCE_MS, NetworkWatcher.cellularValidationDueAt - now));
  }

  /**
   * Debounced evaluation: rapid flaps coalesce into one snapshot query after
   * the LAST raw event. The window length is asymmetric — see
   * classifyTransitionDebounceMs — so a handoff's offline gap is absorbed
   * while genuine online arrivals are confirmed fast.
   */
  private static scheduleFire(env: NetworkEnvironmentSnapshot, linkPending: boolean = false): void {
    const now: number = Date.now();
    if (NetworkWatcher.burstAt === 0) { NetworkWatcher.burstAt = now; }
    const prevOnline: boolean = NetworkWatcher.lastEnv !== null
      ? NetworkWatcher.lastEnv.online : true;
    const cellularHandoff: boolean = env.online && env.transport === NetworkTransportType.CELLULAR &&
      NetworkWatcher.transitionPending;
    const delay: number = cellularHandoff && !linkPending ?
      NetworkWatcher.cellularRecheckDelay(now, NetworkWatcher.currentNetId()) : linkPending ? HANDOFF_SETTLE_MS :
      classifyTransitionDebounceMs(prevOnline, env.online, ONLINE_DEBOUNCE_MS, OFFLINE_DEBOUNCE_MS);
    const remaining: number = OFFLINE_DEBOUNCE_MS - (now - NetworkWatcher.burstAt);
    NetworkWatcher.offlineGracePending = !env.online;
    NetworkWatcher.armTimer(cellularHandoff ? delay : Math.min(delay, Math.max(0, remaining)), false);
  }

  /** Begin one shared, bounded confirmation sequence for a reused handle. */
  private static startWifiConfirmation(id: number, key: string): void {
    NetworkWatcher.wifiStepActive = true;
    NetworkWatcher.wifiStepIndex = 0;
    NetworkWatcher.wifiStepStartedAt = Date.now();
    NetworkWatcher.wifiStepLastKey = key;
    NetworkWatcher.wifiStepMatchingReads = 0;
    NetworkWatcher.confirmingWifiId = id;
    NetworkWatcher.armTimer(WIFI_CONFIRM_STEPS[0], true);
  }

  /**
   * Re-poll at bounded offsets. A stale previously approved SSID is never
   * published for a replacement handle; at the hard cap it settles as UNKNOWN.
   */
  private static evaluateWifiStep(): void {
    const id: number = NetworkWatcher.currentNetId();
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    if (!NetworkWatcher.started) { return; }
    if (id !== NetworkWatcher.confirmingWifiId) {
      NetworkWatcher.clearWifiStep();
      NetworkWatcher.handleSystemEvent();
      return;
    }
    const unknown: boolean = env.transport !== NetworkTransportType.WIFI || isUnknownWifiSsid(env.ssid);
    if (!unknown && env.networkKey === NetworkWatcher.wifiStepLastKey) {
      NetworkWatcher.wifiStepMatchingReads++;
    } else if (!unknown) {
      NetworkWatcher.wifiStepLastKey = env.networkKey;
      NetworkWatcher.wifiStepMatchingReads = 1;
    } else {
      NetworkWatcher.wifiStepLastKey = '';
      NetworkWatcher.wifiStepMatchingReads = 0;
    }
    const returnedToKnownWifi: boolean = NetworkWatcher.lastEnv !== null &&
      NetworkWatcher.lastEnv.transport === NetworkTransportType.CELLULAR &&
      NetworkWatcher.lastWifiKey.length > 0 && env.networkKey === NetworkWatcher.lastWifiKey;
    // The initial sample is not enough: require two reads with a non-zero gap.
    if (!unknown && NetworkWatcher.wifiStepMatchingReads >= 2 &&
      (env.networkKey !== NetworkWatcher.lastWifiKey || id === NetworkWatcher.lastWifiId || returnedToKnownWifi) &&
      NetworkWatcher.wifiStepIndex > 0) {
      NetworkWatcher.clearWifiStep();
      NetworkWatcher.evaluateAndNotify(true, true, id);
      return;
    }
    if (NetworkWatcher.wifiStepIndex + 1 < WIFI_CONFIRM_STEPS.length) {
      NetworkWatcher.wifiStepIndex++;
      const previousOffset: number = WIFI_CONFIRM_STEPS[NetworkWatcher.wifiStepIndex - 1];
      const nextDelay: number = WIFI_CONFIRM_STEPS[NetworkWatcher.wifiStepIndex] - previousOffset;
      NetworkWatcher.armTimer(nextDelay, true);
      return;
    }
    // At 500 ms, unknown and suspected stale identities remain non-authorizing.
    const staleApprovedName: boolean = env.transport === NetworkTransportType.WIFI &&
      !isUnknownWifiSsid(env.ssid) && env.networkKey === NetworkWatcher.lastWifiKey;
    const unconfirmedName: boolean = !unknown && NetworkWatcher.wifiStepMatchingReads < 2;
    NetworkWatcher.clearWifiStep();
    if (staleApprovedName || unconfirmedName) {
      const held: NetworkEnvironmentSnapshot = {
        transport: NetworkTransportType.UNKNOWN,
        ssid: '',
        networkKey: buildNetworkKey(NetworkTransportType.UNKNOWN, ''),
        online: true,
        detectedAt: Date.now()
      };
      NetworkWatcher.wifiRecheckPending = false;
      NetworkWatcher.burstAt = 0;
      NetworkWatcher.publish(held, true);
      return;
    }
    NetworkWatcher.evaluateAndNotify(true, true, id);
  }

  private static clearWifiStep(): void {
    NetworkWatcher.wifiStepActive = false;
    NetworkWatcher.wifiStepIndex = 0;
    NetworkWatcher.wifiStepStartedAt = 0;
    NetworkWatcher.wifiStepLastKey = '';
    NetworkWatcher.wifiStepMatchingReads = 0;
    NetworkWatcher.confirmingWifiId = 0;
  }

  private static evaluateAndNotify(forced: boolean, retried: boolean, confirmedId: number = 0): void {
    if (!NetworkWatcher.started || NetworkWatcher.evaluating) { return; }
    const registration: number = NetworkWatcher.registration;
    NetworkWatcher.evaluating = true;
    try {
      const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
      NetworkWatcher.suspendIfChanged(env, false);
      if (registration !== NetworkWatcher.registration || !NetworkWatcher.started) { return; }
      // A replaced Wi-Fi handle may still expose the former SSID after its
      // settling read. Keep that identity behind the bounded recheck.
      if (NetworkWatcher.deferReusedWifi(env, confirmedId)) { return; }
      if (env.online && env.transport === NetworkTransportType.CELLULAR &&
        NetworkWatcher.transitionPending) {
        if (!NetworkWatcher.isCurrentCellularValidated()) {
          NetworkWatcher.cellularValidationSettleArmed = false;
          NetworkWatcher.armTimer(HANDOFF_SETTLE_MS, true);
          return;
        }
        if (!NetworkWatcher.cellularValidationSettleArmed ||
          NetworkWatcher.cellularValidationNetId !== NetworkWatcher.currentNetId()) {
          NetworkWatcher.armTimer(NetworkWatcher.cellularRecheckDelay(Date.now(), NetworkWatcher.currentNetId()), true);
          return;
        }
      }
      if (!forced && !retried && env.transport === NetworkTransportType.WIFI) {
        const unknown: boolean = isUnknownWifiSsid(env.ssid);
        if (unknown || (NetworkWatcher.wifiRecheckPending && env.networkKey === NetworkWatcher.lastWifiKey)) {
          NetworkWatcher.startWifiConfirmation(NetworkWatcher.currentNetId(), env.networkKey);
          return;
        }
      }
      if (retried && env.transport === NetworkTransportType.WIFI && isUnknownWifiSsid(env.ssid)) {
        NetworkWatcher.settledAnonymousId = NetworkWatcher.currentNetId();
      }
      // Even a still-unknown SSID must settle a barrier on its last read.
      NetworkWatcher.wifiRecheckPending = false;
      NetworkWatcher.burstAt = 0;
      NetworkWatcher.publish(env, forced || retried);
    } finally {
      if (registration === NetworkWatcher.registration) { NetworkWatcher.evaluating = false; }
    }
  }

  private static armTimer(delay: number, retry: boolean): void {
    const generation: number = ++NetworkWatcher.pendingGeneration;
    if (NetworkWatcher.debounceTimer !== 0) { clearTimeout(NetworkWatcher.debounceTimer); }
    NetworkWatcher.retryPending = retry;
    NetworkWatcher.pendingTimer = setTimeout(() => {
      if (generation !== NetworkWatcher.pendingGeneration || !NetworkWatcher.started) { return; }
      NetworkWatcher.pendingGeneration++;
      NetworkWatcher.pendingTimer = -1;
      NetworkWatcher.debounceTimer = 0;
      NetworkWatcher.retryPending = false;
      NetworkWatcher.offlineGracePending = false;
      const confirming: number = NetworkWatcher.confirmingWifiId;
      if (NetworkWatcher.wifiStepActive) {
        NetworkWatcher.evaluateWifiStep();
        return;
      }
      NetworkWatcher.confirmingWifiId = 0;
      if (confirming > 0 && confirming !== NetworkWatcher.currentNetId()) {
        NetworkWatcher.handleSystemEvent();
        return;
      }
      NetworkWatcher.evaluateAndNotify(false, retry, confirming);
    }, delay);
    NetworkWatcher.debounceTimer = NetworkWatcher.pendingTimer;
  }

  private static cancelPending(): void {
    NetworkWatcher.clearWifiStep();
    NetworkWatcher.pendingGeneration++;
    if (NetworkWatcher.debounceTimer !== 0) { clearTimeout(NetworkWatcher.debounceTimer); }
    NetworkWatcher.pendingTimer = -1;
    NetworkWatcher.debounceTimer = 0;
    NetworkWatcher.retryPending = false;
    NetworkWatcher.wifiRecheckPending = false;
    NetworkWatcher.burstAt = 0;
    NetworkWatcher.offlineGracePending = false;
    NetworkWatcher.cellularValidationSettleArmed = false;
    NetworkWatcher.cellularValidationNetId = 0;
  }

  /** Emit the snapshot to the listener when it represents a real change. */
  private static publish(env: NetworkEnvironmentSnapshot, forced: boolean): void {
    const prev: NetworkEnvironmentSnapshot | null = NetworkWatcher.lastEnv;
    const netId: number = NetworkWatcher.currentNetId();
    const validated: boolean = NetworkWatcher.isCurrentDefaultValidated();
    const validationRecovered: boolean = netId > 0 && netId === NetworkWatcher.lastValidatedNetId &&
      !NetworkWatcher.lastDefaultValidated && validated;
    if (!forced && !validationRecovered && !NetworkWatcher.transitionPending && prev !== null &&
      prev.networkKey === env.networkKey && prev.online === env.online &&
        netId === NetworkWatcher.lastNetId) {
      // Nothing actually changed; keep lastEnv.detectedAt fresh but stay quiet.
      NetworkWatcher.lastEnv = env;
      return;
    }
    NetworkWatcher.lastEnv = env;
    if (env.transport === NetworkTransportType.WIFI && !isUnknownWifiSsid(env.ssid)) {
      NetworkWatcher.lastWifiKey = env.networkKey;
      NetworkWatcher.lastWifiId = NetworkWatcher.currentNetId();
      NetworkWatcher.settledAnonymousId = 0;
    }
    NetworkWatcher.lastNetId = netId;
    NetworkWatcher.lastValidatedNetId = netId;
    NetworkWatcher.lastDefaultValidated = validated;
    NetworkWatcher.transitionPending = false;
    NetworkWatcher.cellularValidationSettleArmed = false;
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
      // The old handle and SSID can outlive the radio. A new cellular
      // default never goes through this check or waits for the power timer.
      if (NetworkWatcher.wifiClosing) {
        if (NetworkWatcher.wifiPowerTimer >= 0) { return offline; }
        try {
          if (!wifiManager.isWifiActive() || !wifiManager.isConnected()) { return offline; }
        } catch (err) { return offline; }
        NetworkWatcher.wifiClosing = false;
      }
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

  /** Stop accepting the old Wi-Fi identity as soon as the radio starts
   * shutting down. A canceled shutdown may lack a follow-up power event. */
  private static onWifiPower(status: number): void {
    const closing: boolean = status === 3 || status === 0;
    if (closing) {
      if (NetworkWatcher.wifiClosing || NetworkWatcher.lastEnv?.transport !== NetworkTransportType.WIFI) { return; }
      NetworkWatcher.wifiClosing = true;
      NetworkWatcher.cancelPending();
    } else if (status !== 1 || !NetworkWatcher.wifiClosing) { return; }
    const registration: number = NetworkWatcher.registration;
    if (NetworkWatcher.wifiPowerTimer >= 0) { clearTimeout(NetworkWatcher.wifiPowerTimer); }
    const timer: number = setTimeout((): void => {
      if (registration !== NetworkWatcher.registration || timer !== NetworkWatcher.wifiPowerTimer) { return; }
      NetworkWatcher.wifiPowerTimer = -1;
      // Do not restart a settled cellular proof. If the default stayed on
      // Wi-Fi, a live radio and association are required before reading it.
      const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
      if (env.transport === NetworkTransportType.WIFI || NetworkWatcher.transitionPending) {
        NetworkWatcher.handleSystemEvent();
      }
    }, closing ? OFFLINE_DEBOUNCE_MS : WIFI_SETTLE_RECHECK_MS);
    NetworkWatcher.wifiPowerTimer = timer;
    if (closing) {
      const prearm: (() => void) | null = NetworkWatcher.wifiDisablingListener;
      if (prearm !== null) {
        try { prearm(); } catch (err) {
          appLogger.warn('NetworkWatcher', 'Wi-Fi disabling pre-arm callback failed');
        }
      }
      NetworkWatcher.handleSystemEvent(true);
    }
  }

  private static registerWifiChannel(): void {
    const registration: number = NetworkWatcher.registration;
    const power = (status: number): void => {
      if (registration === NetworkWatcher.registration) { NetworkWatcher.onWifiPower(status); }
    };
    try {
      wifiManager.on('wifiStateChange', power);
      NetworkWatcher.wifiPower = power;
    } catch (err) {
      appLogger.warn('NetworkWatcher', 'Wi-Fi power events unavailable');
    }
    const link = (status: number): void => {
      // 0 = disconnected, 1 = connected; both can flip the SSID.
      if (registration !== NetworkWatcher.registration) { return; }
      if (status === 1) {
        try {
          if (!wifiManager.isConnected()) { return; }
        } catch (err) { return; }
      }
      const previous: NetworkEnvironmentSnapshot | null = NetworkWatcher.lastEnv;
      NetworkWatcher.handleSystemEvent(status === 0 &&
        (previous === null || previous.transport === NetworkTransportType.WIFI), true);
    };
    try {
      wifiManager.on('wifiConnectionChange', link);
      NetworkWatcher.wifiLink = link;
    } catch (err) {
      appLogger.warn('NetworkWatcher', 'Wi-Fi connection events unavailable');
    }
  }

  private static unregisterWifiChannel(): void {
    const power: ((status: number) => void) | null = NetworkWatcher.wifiPower;
    const link: ((status: number) => void) | null = NetworkWatcher.wifiLink;
    NetworkWatcher.wifiPower = null;
    NetworkWatcher.wifiLink = null;
    NetworkWatcher.wifiClosing = false;
    if (NetworkWatcher.wifiPowerTimer >= 0) { clearTimeout(NetworkWatcher.wifiPowerTimer); }
    NetworkWatcher.wifiPowerTimer = -1;
    if (power !== null) {
      try { wifiManager.off('wifiStateChange', power); } catch (err) {
        appLogger.warn('NetworkWatcher', 'Wi-Fi power events cleanup failed');
      }
    }
    if (link !== null) {
      try { wifiManager.off('wifiConnectionChange', link); } catch (err) {
        appLogger.warn('NetworkWatcher', 'Wi-Fi connection events cleanup failed');
      }
    }
  }
}
