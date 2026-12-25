/**
 * Process-owned transport barrier. All ArkWeb HTTP(S), including DIRECT,
 * enters this loopback proxy. Native socket shutdown preserves the DOM while
 * closing existing CONNECT/WebSocket/SSE traffic during a network handoff.
 */
import { webview } from '@kit.ArkWeb';
import { BusinessError } from '@kit.BasicServicesKit';
import mihomoNative from 'libmihomo.so';
import { DirectNetworkGrant } from '../../contracts/ProxyContracts';
import { appLogger } from '../../core/logging/SafeLogger';
import { monotonicNowMs } from '../../core/performance/Wave3Telemetry';

const HANDOFF_WAIT_MS: number = 12000;

export class WebEgressGate {
  private static port: number = 0;
  private static ingressApplied: boolean = false;
  private static initializing: Promise<void> | null = null;
  private static cancelIngress: (() => void) | null = null;
  private static nativeBlockFailed: boolean = false;
  private static ingressAttempt: number = 0;
  private static repair: Promise<void> | null = null;
  private static refreshAfterRepair: (() => void) | null = null;
  private static needsRepair: boolean = false;
  private static lastOpenedPort: number = -1;
  private static handoffStartedAt: number = 0;
  private static handoffExpired: boolean = false;
  private static directAuthority: (() => DirectNetworkGrant | undefined) | null = null;
  private static cutDirect: boolean = false;
  private static epoch: number = 0;
  private static routeKey: string = '';
  private static pausedKey: string = '';
  private static pausedProxyPort: number = -1;
  private static advancedSecurityReady: boolean = false;

  static generation(): number {
    return WebEgressGate.epoch;
  }

  static isOpen(): boolean {
    return WebEgressGate.lastOpenedPort >= 0;
  }

  static isWaitingForRoute(): boolean {
    if (WebEgressGate.handoffStartedAt === 0) { return false; }
    if (WebEgressGate.withinHandoffWindow()) { return true; }
    WebEgressGate.handoffExpired = true;
    WebEgressGate.block();
    return false;
  }

  private static withinHandoffWindow(): boolean {
    const elapsed: number = monotonicNowMs() - WebEgressGate.handoffStartedAt;
    return elapsed >= 0 && elapsed < HANDOFF_WAIT_MS;
  }

  static isProtected(): boolean {
    return WebEgressGate.ingressApplied;
  }

  /** Proxy-required ingress is unavailable until ArkWeb hardening succeeds. */
  static setAdvancedSecurityReady(ready: boolean): void {
    WebEgressGate.advancedSecurityReady = ready;
    if (!ready && (WebEgressGate.lastOpenedPort > 0 || WebEgressGate.pausedProxyPort > 0)) {
      WebEgressGate.block();
    }
  }

  private static livePort(): number {
    try {
      const port: number = mihomoNative.webEgressPort();
      return Number.isInteger(port) && port > 0 && port <= 65535 ? port : 0;
    } catch (err) { return 0; }
  }

  static initialize(): Promise<void> {
    if (WebEgressGate.ingressApplied) {
      if (WebEgressGate.livePort() === WebEgressGate.port) { return Promise.resolve(); }
      WebEgressGate.block(true);
      WebEgressGate.needsRepair = true;
    }
    if (WebEgressGate.initializing !== null) { return WebEgressGate.initializing; }
    const attempt: Promise<void> = WebEgressGate.applyIngress();
    WebEgressGate.initializing = attempt;
    const release = (): void => {
      if (WebEgressGate.initializing === attempt) { WebEgressGate.initializing = null; }
    };
    attempt.then(release, release);
    return attempt;
  }

  static reapplyProxyOverride(): Promise<void> {
    WebEgressGate.block(true);
    return WebEgressGate.initialize();
  }

  // Keep a single acknowledgement and the latest coordinator, never a captured route.
  private static repairIngress(refresh?: () => void): void {
    if (WebEgressGate.repair === null) {
      const pending: Promise<void> = WebEgressGate.initialize();
      WebEgressGate.repair = pending;
      pending.then((): void => {
        if (WebEgressGate.repair !== pending) { return; }
        WebEgressGate.repair = null;
        const project: (() => void) | null = WebEgressGate.refreshAfterRepair;
        WebEgressGate.refreshAfterRepair = null;
        if (project !== null && WebEgressGate.ingressApplied) { project(); }
      }).catch((): void => {
        if (WebEgressGate.repair === pending) {
          WebEgressGate.repair = null;
          WebEgressGate.refreshAfterRepair = null;
        }
        appLogger.error('WebEgressGate', 'ingress recovery failed');
      });
    }
    if (refresh !== undefined) { WebEgressGate.refreshAfterRepair = refresh; }
  }

  private static applyIngress(): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      const attempt: number = ++WebEgressGate.ingressAttempt;
      WebEgressGate.ingressApplied = false;
      let settled: boolean = false;
      let timer: number = -1;
      const finish = (failure?: Error): void => {
        if (settled) { return; }
        settled = true;
        clearTimeout(timer);
        if (attempt !== WebEgressGate.ingressAttempt) {
          reject(new Error('本地网络保护入口已重置'));
          return;
        }
        WebEgressGate.cancelIngress = null;
        if (failure !== undefined || WebEgressGate.livePort() !== WebEgressGate.port) {
          WebEgressGate.block();
          reject(failure ?? new Error('本地网络保护入口已变更'));
          return;
        }
        WebEgressGate.ingressApplied = true;
        WebEgressGate.needsRepair = false;
        resolve();
        appLogger.info('WebEgressGate', 'ingress ready=1');
      };
      try {
        const port: number = WebEgressGate.livePort();
        if (port === 0) {
          finish(new Error('本地网络保护入口启动失败'));
          return;
        }
        WebEgressGate.port = port;
        WebEgressGate.block();
        if (WebEgressGate.nativeBlockFailed) {
          finish(new Error('本地网络保护模块不可用'));
          return;
        }
        const config: webview.ProxyConfig = new webview.ProxyConfig();
        config.clearImplicitRules();
        // One loopback proxy for HTTP and HTTPS, without a DIRECT fallback.
        config.insertProxyRule('http://127.0.0.1:' + port.toString());
        WebEgressGate.cancelIngress = (): void => finish(new Error('本地网络保护入口已重置'));
        timer = setTimeout((): void => {
          finish(new Error('本地网络保护入口配置超时'));
        }, 5000);
        webview.ProxyController.applyProxyOverride(config, (error?: BusinessError): void => {
          finish(error === undefined || error === null ? undefined : new Error('本地网络保护入口配置失败'));
        });
      } catch (err) {
        finish(new Error('本地网络保护入口配置失败'));
      }
    });
  }

  /** Ordinary cuts retain the acknowledgement. Teardown also retires pending IPC. */
  static block(browserReset: boolean = false): void {
    WebEgressGate.refreshAfterRepair = null;
    if (browserReset) {
      WebEgressGate.ingressAttempt++;
      WebEgressGate.ingressApplied = false;
      WebEgressGate.initializing = null;
      WebEgressGate.repair = null;
      WebEgressGate.needsRepair = false;
      const cancel: (() => void) | null = WebEgressGate.cancelIngress;
      WebEgressGate.cancelIngress = null;
      if (cancel !== null) { cancel(); }
    }
    if (WebEgressGate.isOpen() || WebEgressGate.handoffStartedAt > 0) {
      WebEgressGate.epoch++;
    }
    if (WebEgressGate.handoffStartedAt > 0) {
      WebEgressGate.handoffExpired = WebEgressGate.handoffExpired || !WebEgressGate.withinHandoffWindow();
      WebEgressGate.handoffStartedAt = 0;
    }
    if (WebEgressGate.handoffExpired) { WebEgressGate.directAuthority = null; }
    WebEgressGate.routeKey = '';
    WebEgressGate.pausedKey = '';
    WebEgressGate.pausedProxyPort = -1;
    WebEgressGate.cutDirect = false;
    const wasOpen: boolean = WebEgressGate.isOpen();
    WebEgressGate.lastOpenedPort = -1;
    WebEgressGate.nativeBlockFailed = false;
    try { mihomoNative.webEgressBlock(); } catch (err) {
      WebEgressGate.nativeBlockFailed = true;
      WebEgressGate.ingressApplied = false;
      appLogger.error('WebEgressGate', 'native block unavailable');
    }
    if (wasOpen) { appLogger.info('WebEgressGate', 'transport blocked'); }
  }

  static beginHandoff(): void {
    WebEgressGate.refreshAfterRepair = null;
    WebEgressGate.directAuthority = null;
    // Repeated bearer events must not invalidate the pending ingress queue.
    if (WebEgressGate.isWaitingForRoute() || WebEgressGate.handoffExpired) { return; }
    const startedAt: number = monotonicNowMs();
    if (!WebEgressGate.ingressApplied || !(startedAt > 0)) {
      WebEgressGate.block();
      return;
    }
    WebEgressGate.epoch++;
    WebEgressGate.pausedKey = WebEgressGate.routeKey;
    WebEgressGate.cutDirect = WebEgressGate.lastOpenedPort === 0;
    WebEgressGate.pausedProxyPort = WebEgressGate.lastOpenedPort > 0
      ? WebEgressGate.lastOpenedPort : -1;
    WebEgressGate.handoffStartedAt = startedAt;
    WebEgressGate.lastOpenedPort = -1;
    try {
      mihomoNative.webEgressBlock(true);
    } catch (err) {
      WebEgressGate.block();
      appLogger.error('WebEgressGate', 'native handoff unavailable');
      return;
    }
    appLogger.info('WebEgressGate', 'cut epoch=' + WebEgressGate.epoch.toString());
  }

  static setDirectAuthority(authority: (() => DirectNetworkGrant | undefined) | null): void {
    if (authority !== null) {
      WebEgressGate.isWaitingForRoute();
      WebEgressGate.handoffExpired = false;
    }
    WebEgressGate.directAuthority = authority;
  }

  static currentDirectGrant(): DirectNetworkGrant | undefined {
    WebEgressGate.isWaitingForRoute();
    const current: (() => DirectNetworkGrant | undefined) | null = WebEgressGate.directAuthority;
    if (WebEgressGate.handoffExpired || current === null) { return undefined; }
    try {
      const live: DirectNetworkGrant | undefined = current();
      if (current !== WebEgressGate.directAuthority) { return undefined; }
      if (live !== undefined && live.validated === true) { return live; }
    } catch (err) {
      appLogger.error('WebEgressGate', 'direct network verification failed');
    }
    if (current === WebEgressGate.directAuthority) { WebEgressGate.directAuthority = null; }
    return undefined;
  }

  /**
   * Called only by the coordinator's authoritative gate projection.
   * Repeating an allowed route does not disconnect existing streams.
   */
  static open(proxyRequired: boolean, mixedPort: number, directNetworkId: number, key: string = '',
    refresh?: () => void, grant?: DirectNetworkGrant): boolean {
    const waiting: boolean = WebEgressGate.isWaitingForRoute();
    if (!proxyRequired && WebEgressGate.handoffExpired) { return false; }
    if (!WebEgressGate.ingressApplied && WebEgressGate.needsRepair) {
      WebEgressGate.repairIngress(refresh);
      return false;
    }
    if (!WebEgressGate.ingressApplied) {
      return false;
    }
    const livePort: number = WebEgressGate.livePort();
    if (livePort !== WebEgressGate.port) {
      WebEgressGate.block(true);
      WebEgressGate.needsRepair = true;
      if (livePort > 0) { WebEgressGate.repairIngress(refresh); }
      return false;
    }
    if (proxyRequired && !WebEgressGate.advancedSecurityReady) {
      WebEgressGate.block();
      appLogger.error('WebEgressGate', 'proxy route denied: ArkWeb security hardening unavailable');
      return false;
    }
    const port: number = proxyRequired ? mixedPort : 0;
    if (!proxyRequired && (grant === undefined || !Number.isInteger(directNetworkId) || directNetworkId <= 0 ||
      grant.networkId !== directNetworkId || WebEgressGate.currentDirectGrant() !== grant)) {
      WebEgressGate.block();
      return false;
    }
    if (proxyRequired && (!Number.isInteger(port) || port <= 0 || port > 65535)) {
      WebEgressGate.block();
      return false;
    }
    if (proxyRequired && key.length === 0) {
      WebEgressGate.block();
      return false;
    }
    // A DIRECT cut already shut down every old socket. Only new, unsent
    // requests are waiting. A paused proxy, in contrast, can retain live
    // tunnels and may resume them only for the identical verified route.
    const canResume: boolean = proxyRequired && key.length > 0 &&
      (WebEgressGate.cutDirect ||
        (port === WebEgressGate.pausedProxyPort && key === WebEgressGate.pausedKey));
    const changed: boolean = WebEgressGate.lastOpenedPort > 0 &&
      (WebEgressGate.lastOpenedPort !== port || WebEgressGate.routeKey !== key);
    if ((waiting && !canResume) || changed) {
      WebEgressGate.block();
      if (!WebEgressGate.ingressApplied || (!proxyRequired && WebEgressGate.handoffExpired)) { return false; }
    }
    WebEgressGate.pausedKey = '';
    WebEgressGate.pausedProxyPort = -1;
    WebEgressGate.cutDirect = false;
    WebEgressGate.routeKey = proxyRequired ? key : '';
    let opened: boolean = false;
    try { opened = mihomoNative.webEgressRoute(port, directNetworkId); } catch (err) {
      WebEgressGate.block();
      return false;
    }
    if (!opened) {
      WebEgressGate.block();
      return false;
    }
    WebEgressGate.handoffStartedAt = 0;
    if (proxyRequired) {
      WebEgressGate.directAuthority = null;
      WebEgressGate.handoffExpired = false;
    }
    // A concurrent projection can already have consumed a synchronous acknowledgement.
    WebEgressGate.refreshAfterRepair = null;
    if (opened && WebEgressGate.lastOpenedPort !== port) {
      WebEgressGate.lastOpenedPort = port;
      appLogger.info('WebEgressGate', 'route opened mode=' + (port === 0 ? 'direct' : 'proxy')
        + ' epoch=' + WebEgressGate.epoch.toString());
    }
    return opened;
  }
}
