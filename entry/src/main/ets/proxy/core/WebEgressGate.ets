/**
 * Process-owned transport barrier. All ArkWeb HTTP(S), including DIRECT,
 * enters this loopback proxy. Native socket shutdown preserves the DOM while
 * closing existing CONNECT/WebSocket/SSE traffic during a network handoff.
 */
import { webview } from '@kit.ArkWeb';
import { BusinessError } from '@kit.BasicServicesKit';
import mihomoNative from 'libmihomo.so';
import { appLogger } from '../../core/logging/SafeLogger';

export class WebEgressGate {
  private static port: number = 0;
  private static ingressApplied: boolean = false;
  private static initializing: Promise<void> | null = null;
  private static lastOpenedPort: number = -1;
  private static waiting: boolean = false;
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
    return WebEgressGate.waiting;
  }

  static isProtected(): boolean {
    return WebEgressGate.ingressApplied;
  }

  /** Proxy-required ingress is unavailable until ArkWeb hardening succeeds. */
  static setAdvancedSecurityReady(ready: boolean): void {
    WebEgressGate.advancedSecurityReady = ready;
    if (!ready && WebEgressGate.lastOpenedPort > 0) {
      WebEgressGate.block();
    }
  }

  static initialize(): Promise<void> {
    if (WebEgressGate.ingressApplied) {
      return Promise.resolve();
    }
    if (WebEgressGate.initializing !== null) {
      return WebEgressGate.initializing;
    }
    const attempt: Promise<void> = WebEgressGate.applyIngress();
    WebEgressGate.initializing = attempt;
    attempt.then((): void => {
      WebEgressGate.initializing = null;
    }).catch((): void => {
      WebEgressGate.initializing = null;
    });
    return attempt;
  }

  private static applyIngress(): Promise<void> {
    WebEgressGate.ingressApplied = false;
    return new Promise<void>((resolve, reject) => {
      try {
        const port: number = mihomoNative.webEgressPort();
        if (port <= 0) {
          reject(new Error('本地网络保护入口启动失败'));
          return;
        }
        WebEgressGate.port = port;
        mihomoNative.webEgressBlock();
        const config: webview.ProxyConfig = new webview.ProxyConfig();
        config.clearImplicitRules();
        // One HTTP proxy also tunnels HTTPS with CONNECT. Never install
        // DIRECT fallback or bypass rules, including localhost defaults.
        config.insertProxyRule('http://127.0.0.1:' + port.toString());
        let expired: boolean = false;
        const timer: number = setTimeout((): void => {
          expired = true;
          WebEgressGate.ingressApplied = false;
          WebEgressGate.block();
          reject(new Error('本地网络保护入口配置超时'));
        }, 5000);
        try {
          // The current SDK declares a no-argument success callback; keep a
          // defensive rest parameter for runtimes that surface AsyncCallback errors.
          webview.ProxyController.applyProxyOverride(config, (...errors: Array<BusinessError>): void => {
            clearTimeout(timer);
            if (expired) {
              return;
            }
            expired = true;
            const err: BusinessError | undefined = errors.length > 0 ? errors[0] : undefined;
            if (err !== undefined && err !== null) {
              WebEgressGate.ingressApplied = false;
              WebEgressGate.block();
              appLogger.error('WebEgressGate', 'ingress callback reported an error');
              reject(new Error('本地网络保护入口配置失败'));
              return;
            }
            WebEgressGate.ingressApplied = true;
            appLogger.info('WebEgressGate', 'ingress ready=1');
            resolve();
          });
        } catch (err) {
          clearTimeout(timer);
          expired = true;
          WebEgressGate.ingressApplied = false;
          WebEgressGate.block();
          reject(new Error('本地网络保护入口配置失败'));
        }
      } catch (err) {
        reject(new Error('本地网络保护模块不可用'));
      }
    });
  }

  /** Native and synchronous: invalidates socket workers before returning. */
  static block(): void {
    if (WebEgressGate.isOpen() || WebEgressGate.waiting) {
      WebEgressGate.epoch++;
    }
    WebEgressGate.routeKey = '';
    WebEgressGate.pausedKey = '';
    WebEgressGate.pausedProxyPort = -1;
    WebEgressGate.cutDirect = false;
    WebEgressGate.waiting = false;
    mihomoNative.webEgressBlock();
    if (WebEgressGate.lastOpenedPort >= 0) {
      appLogger.info('WebEgressGate', 'transport blocked');
      WebEgressGate.lastOpenedPort = -1;
    }
  }

  static beginHandoff(): void {
    // Repeated bearer events must not invalidate the pending ingress queue.
    if (WebEgressGate.waiting) { return; }
    WebEgressGate.epoch++;
    WebEgressGate.pausedKey = WebEgressGate.routeKey;
    WebEgressGate.cutDirect = WebEgressGate.lastOpenedPort === 0;
    WebEgressGate.pausedProxyPort = WebEgressGate.lastOpenedPort > 0
      ? WebEgressGate.lastOpenedPort : -1;
    WebEgressGate.waiting = WebEgressGate.ingressApplied;
    WebEgressGate.lastOpenedPort = -1;
    if (WebEgressGate.port > 0) {
      mihomoNative.webEgressBlock(WebEgressGate.waiting);
    }
    appLogger.info('WebEgressGate', 'cut epoch=' + WebEgressGate.epoch.toString());
  }

  /**
   * Called only by the coordinator's authoritative gate projection.
   * Repeating an allowed route does not disconnect existing streams.
   */
  static open(proxyRequired: boolean, mixedPort: number, directNetworkId: number, key: string = ''): boolean {
    if (!WebEgressGate.ingressApplied) {
      return false;
    }
    if (proxyRequired && !WebEgressGate.advancedSecurityReady) {
      WebEgressGate.block();
      appLogger.error('WebEgressGate', 'proxy route denied: ArkWeb security hardening unavailable');
      return false;
    }
    const port: number = proxyRequired ? mixedPort : 0;
    if (!proxyRequired && (!Number.isInteger(directNetworkId) || directNetworkId <= 0)) {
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
    if (WebEgressGate.waiting && !canResume) {
      mihomoNative.webEgressBlock();
    }
    WebEgressGate.pausedKey = '';
    WebEgressGate.pausedProxyPort = -1;
    WebEgressGate.cutDirect = false;
    WebEgressGate.routeKey = proxyRequired ? key : '';
    const opened: boolean = mihomoNative.webEgressRoute(port, directNetworkId);
    WebEgressGate.waiting = false;
    if (!opened) {
      WebEgressGate.block();
      return false;
    }
    if (opened && WebEgressGate.lastOpenedPort !== port) {
      WebEgressGate.lastOpenedPort = port;
      appLogger.info('WebEgressGate', 'route opened mode=' + (port === 0 ? 'direct' : 'proxy')
        + ' epoch=' + WebEgressGate.epoch.toString());
    }
    return opened;
  }
}
