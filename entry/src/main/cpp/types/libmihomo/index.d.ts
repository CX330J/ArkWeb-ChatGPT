/**
 * Type declarations for the mihomo NAPI bridge (libmihomo.so).
 *
 * The native module is produced by entry/src/main/cpp (CMake target `mihomo`
 * -> libmihomo.so) and registers itself under the module name "mihomo".
 * All results are structured objects; errors are reported in-band, not thrown.
 */

export interface CoreLoadResult {
  ok: boolean;
  path: string;
  version: string;
  symbols?: number;
  note?: string;
  error?: string;
}

export interface CoreOpResult {
  ok: boolean;
  ret?: number;
  lastError?: string;
  error?: string;
}

export interface CoreStatusResult {
  ok: boolean;
  running?: number;
  version?: string;
  lastError?: string;
  path?: string;
  error?: string;
}

export interface MihomoNativeApi {
  /** Process-wide, initially blocked loopback HTTP ingress (0 = failed). */
  webEgressPort(): number;
  /** Synchronously close both legs of every ingress connection. */
  webEgressBlock(handoff?: boolean): void;
  /** Open intentional DIRECT (0) or a verified local mixed-proxy port. */
  webEgressRoute(upstreamPort: number, directNetworkId: number): boolean;
  /** dlopen the Go c-shared kernel. safeDir MUST be set before dlopen (SAFE_PATHS). */
  loadCore(bundleCodeDir: string, safeDir: string): CoreLoadResult;
  /**
   * Async variant of loadCore(): setenv/dlopen/dlsym/MihomoVersion run on a
   * libuv worker thread, never on the ArkUI main JS thread. An already-loaded
   * kernel resolves immediately without re-dlopening.
   */
  loadCoreAsync(bundleCodeDir: string, safeDir: string): Promise<CoreLoadResult>;
  /** Parse config and start listening on a worker pool; resolves on the JS thread. */
  coreStart(configPath: string): Promise<CoreOpResult>;
  /** Invalidate only the pending start without waiting for its worker. */
  coreCancelStart(): CoreOpResult;
  /** Stop listening. Safe to call while a start is pending (requests cancellation). */
  coreStop(): CoreOpResult;
  coreStopAsync(): Promise<CoreOpResult>;
  /** Query runtime status. */
  coreStatus(): CoreStatusResult;
  coreStatusAsync(): Promise<CoreStatusResult>;
  /** Normalize a subscription payload into mihomo provider JSON. */
  normalizeSubscription(input: string): string;
  normalizeSubscriptionAsync(inputJson: string): Promise<string>;
}

declare const mihomoNative: MihomoNativeApi;
export default mihomoNative;
