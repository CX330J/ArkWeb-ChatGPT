/**
 * MihomoCore.ets — ArkTS wrapper over the mihomo NAPI bridge (libmihomo.so).
 *
 * The kernel is our own cross-compiled stock mihomo exposed as a Go c-shared
 * library, dlopen'd by the NAPI layer at runtime. Goal: proxy ONLY this app's
 * Web component (local mixed inbound + ArkWeb applyProxyOverride) — no VPN
 * permission, no TUN, no global traffic takeover.
 *
 * Loading contract (verified against the NAPI bridge):
 * - `load(bundleCodeDir, safeDir)` must be called BEFORE any start: safeDir is
 *   forwarded to the kernel's SAFE_PATHS during Go package init, which runs at
 *   dlopen time; setting it afterwards has no effect.
 * - `loadAsync(bundleCodeDir, safeDir)` is the non-blocking variant: the same
 *   load runs on a native worker thread (single-flight, so concurrent callers
 *   share one in-flight Promise), and it falls back to the synchronous native
 *   call on a legacy binary / test stub that lacks `loadCoreAsync`.
 * - `start(configPath)` parses config on a worker pool and resolves back on
 *   the JS thread; it is safe to await it from lifecycle code.
 * - `stop()` invalidates pending starts and queues Go cleanup off the JS thread.
 *   Its accepted result precedes teardown; status may report lifecycle busy.
 *   Await `stopAsync()` to join queued/in-flight teardown. A still-running
 *   start only acknowledges cancellation and retains ownership of its cleanup.
 * - Every result is a structured object with in-band error strings; nothing
 *   throws across the NAPI boundary.
 *
 * Result types are imported from the native module's own declaration file
 * (entry/src/main/cpp/types/libmihomo/index.d.ts, wired through oh-package),
 * so no structural re-declaration is needed.
 */

import mihomoNative, {
  CoreLoadResult,
  CoreOpResult,
  CoreStatusResult
} from 'libmihomo.so';
import {
  KERNEL_START_RETRY_DELAY_MS,
  KERNEL_START_STOP_WAIT_MS,
  KERNEL_STOP_START_GRACE_MS,
  shouldRetryKernelStart
} from './ProxyRecoveryPolicy';

/** Bound a replacement start while the previous native stop is still draining. */
const CORE_STOP_WAIT_CAP_MS: number = 4000;

/**
 * TEST-ONLY seam: the local unit-test JSVM resolves `libmihomo.so` to
 * `undefined`, so a real start/stop race cannot be scripted through the NAPI
 * bridge. When set, `start()` and the stop paths call these hooks instead of
 * the native module. Production code NEVER assigns this field.
 */
export interface MihomoCoreTestHooks {
  start: (configPath: string) => Promise<CoreOpResult>;
  stop: () => void;
}

/** Proxy kernel singleton facade. */
export class MihomoCore {
  private static readonly MAX_NORMALIZE_INPUT_BYTES: number = 32 * 1024 * 1024;
  private static loaded: boolean = false;
  private static loadResult: CoreLoadResult | null = null;
  /** Test-only native seam (see {@link MihomoCoreTestHooks}); null in prod. */
  static testHooks: MihomoCoreTestHooks | null = null;
  /**
   * Single-flight slot: concurrent `loadAsync()` calls share this ONE native
   * load instead of queueing a second dlopen. Cleared as soon as that exact
   * attempt settles (identity-guarded so a late settlement can never clear a
   * newer attempt started after a failure).
   */
  private static inFlight: Promise<CoreLoadResult> | null = null;
  /**
   * Serialize starts until settlement or cancellation. The native generation
   * owns cleanup of abandoned workers and prevents overlapping kernel boots.
   */
  private static startTail: Promise<void> = Promise.resolve();
  /** Only the current owner of startTail can install or clear this resolver. */
  private static abortStart: (() => void) | null = null;
  /**
   * Monotonic stop epoch. A `stop()` issued while a start is queued (or
   * between its port-conflict retries) increments this, and the start aborts
   * with `start canceled by stop` instead of booting a kernel after the
   * caller already tore it down.
   */
  private static stopEpoch: number = 0;
  /** Timestamp of the last `stop()`; feeds the socket-release grace. */
  private static lastStopAtMs: number = 0;
  /** A timed-out native stop remains a non-overlap barrier for later starts. */
  private static stopBarrier: Promise<void> = Promise.resolve();

  /** Normalize a subscription payload (YAML / Base64 / URI list) into mihomo YAML. */
  static normalizeSubscription(input: string): string {
    const error: string = MihomoCore.normalizeInputError(input);
    if (error.length > 0) {
      return error;
    }
    return mihomoNative.normalizeSubscription(input);
  }

  static async normalizeSubscriptionAsync(inputJson: string): Promise<string> {
    const error: string = MihomoCore.normalizeInputError(inputJson);
    if (error.length > 0) {
      return error;
    }
    if (mihomoNative && typeof mihomoNative.normalizeSubscriptionAsync === 'function') {
      return await mihomoNative.normalizeSubscriptionAsync(inputJson);
    }
    return MihomoCore.normalizeSubscription(inputJson);
  }

  private static normalizeInputError(input: string): string {
    const tooLarge: string = '{"ok":false,"error":"subscription input exceeds native limit (33554432 UTF-8 bytes)","providers":[]}';
    if (input.length > MihomoCore.MAX_NORMALIZE_INPUT_BYTES) {
      return tooLarge;
    }
    let bytes: number = 0;
    let embeddedNul: boolean = false;
    // Count UTF-8 without allocating another payload; lone surrogates encode as U+FFFD.
    for (let index: number = 0; index < input.length; index++) {
      const code: number = input.charCodeAt(index);
      embeddedNul = embeddedNul || code === 0;
      if (code < 0x80) {
        bytes++;
      } else if (code < 0x800) {
        bytes += 2;
      } else if (code >= 0xD800 && code <= 0xDBFF && index + 1 < input.length &&
        input.charCodeAt(index + 1) >= 0xDC00 && input.charCodeAt(index + 1) <= 0xDFFF) {
        bytes += 4;
        index++;
      } else {
        bytes += 3;
      }
      if (bytes > MihomoCore.MAX_NORMALIZE_INPUT_BYTES) {
        return tooLarge;
      }
    }
    return embeddedNul ? '{"ok":false,"error":"subscription input contains embedded NUL bytes","providers":[]}' : '';
  }

  /**
   * Idempotently dlopen the kernel and bind symbols.
   *
   * safeDir MUST be set before dlopen (see module header). Repeated calls
   * return the first result without re-loading.
   */
  static load(bundleCodeDir: string, safeDir: string): CoreLoadResult {
    if (MihomoCore.loaded && MihomoCore.loadResult !== null) {
      return MihomoCore.loadResult;
    }
    let result: CoreLoadResult;
    try {
      result = mihomoNative.loadCore(bundleCodeDir, safeDir);
    } catch (err) {
      const failResult: CoreLoadResult = {
        ok: false,
        path: '',
        version: '',
        error: 'NAPI exception: ' + MihomoCore.errText(err)
      };
      result = failResult;
    }
    MihomoCore.loaded = result.ok;
    MihomoCore.loadResult = result;
    return result;
  }

  /**
   * Non-blocking, single-flight dlopen.
   *
   * The native `loadCoreAsync` performs setenv/dlopen/dlsym/MihomoVersion on
   * a libuv worker thread, so the ArkUI main JS thread is never blocked by
   * the kernel load. Concurrent calls (MyAbilityStage preload, AppCoordinator
   * wiring, ProxyManager.startCore) all join the SAME in-flight Promise, so
   * exactly one native load ever runs.
   *
   * The returned Promise never rejects: a NAPI failure / missing native
   * binding is reported in-band through `CoreLoadResult.ok === false`, so
   * callers fail closed exactly like the synchronous `load()`.
   */
  static loadAsync(bundleCodeDir: string, safeDir: string): Promise<CoreLoadResult> {
    if (MihomoCore.loaded && MihomoCore.loadResult !== null) {
      return Promise.resolve(MihomoCore.loadResult);
    }
    const running: Promise<CoreLoadResult> | null = MihomoCore.inFlight;
    if (running !== null) {
      return running;
    }
    const attempt: Promise<CoreLoadResult> = MihomoCore.runAsyncLoad(bundleCodeDir, safeDir);
    MihomoCore.inFlight = attempt;
    const clearIfCurrent = (): void => {
      if (MihomoCore.inFlight === attempt) {
        MihomoCore.inFlight = null;
      }
    };
    attempt.then(clearIfCurrent).catch(clearIfCurrent);
    return attempt;
  }

  /** Shared body of loadAsync (fallback + in-band error mapping). */
  private static async runAsyncLoad(bundleCodeDir: string,
    safeDir: string): Promise<CoreLoadResult> {
    let result: CoreLoadResult;
    try {
      if (typeof mihomoNative.loadCoreAsync === 'function') {
        result = await mihomoNative.loadCoreAsync(bundleCodeDir, safeDir);
      } else {
        // Legacy binary / local test stub: fall back to the synchronous NAPI
        // call so behavior is exactly the pre-iter38b one.
        result = mihomoNative.loadCore(bundleCodeDir, safeDir);
      }
    } catch (err) {
      const failResult: CoreLoadResult = {
        ok: false,
        path: '',
        version: '',
        error: 'NAPI exception: ' + MihomoCore.errText(err)
      };
      result = failResult;
    }
    // A synchronous caller may win the race with this earlier async load.
    // Never let the late result (success or failure) replace the already-
    // bound process-wide native handle or make concurrent callers disagree.
    if (MihomoCore.loaded && MihomoCore.loadResult !== null) {
      return MihomoCore.loadResult;
    }
    MihomoCore.loaded = result.ok;
    MihomoCore.loadResult = result;
    return result;
  }

  /**
   * Parse config and start listening; resolves once the kernel accepted it.
   *
   * Rapid-switch hardening:
   *  - starts are strictly serialized through `startTail` (two boots can
   *    never overlap, even if a caller bypasses ProxyManager's busy guard);
   *  - a start issued right after `stop()` waits `KERNEL_STOP_START_GRACE_MS`
   *    for the OS to release the mixed/controller sockets;
   *  - a transient port-bind conflict (`isPortConflictError`) is retried
   *    ONCE after a clean `stop()` + short delay;
   *  - a `stop()` that lands while this start is queued aborts it, so a
   *    timed-out/abandoned boot can never resurrect a kernel behind the
   *    caller's back.
   */
  static async start(configPath: string): Promise<CoreOpResult> {
    const previous: Promise<void> = MihomoCore.startTail;
    let releaseGate: () => void = (): void => {
    };
    const gate: Promise<void> = new Promise<void>(
      (resolve: () => void): void => {
        releaseGate = (): void => {
          resolve();
        };
      });
    // The tail only ever exposes resolved gates, so a failed start can never
    // poison the next caller's `await previous`.
    MihomoCore.startTail = previous.then((): Promise<void> => gate);
    const stopEpoch: number = MihomoCore.stopEpoch;
    try {
      await previous;
      if (stopEpoch !== MihomoCore.stopEpoch) {
        return MihomoCore.canceledResult();
      }
      const canceled: Promise<CoreOpResult> = new Promise<CoreOpResult>(
        (resolve: (value: CoreOpResult) => void): void => {
          MihomoCore.abortStart = (): void => resolve(MihomoCore.canceledResult());
        });
      // Cover grace, native init AND retry cleanup. Never stop from a late
      // completion: a replacement kernel may already own the native singleton.
      const result: CoreOpResult = await Promise.race([
        MihomoCore.startWithRetry(configPath, stopEpoch), canceled
      ]);
      return stopEpoch === MihomoCore.stopEpoch ? result : MihomoCore.canceledResult();
    } finally {
      MihomoCore.abortStart = null;
      releaseGate();
    }
  }

  private static async startWithRetry(configPath: string, stopEpoch: number): Promise<CoreOpResult> {
    // Keep the native stop operation alive and let stopAsync retain its full
    // 10 s reporting deadline, but never leave a new start waiting forever on
    // a wedged teardown. A replacement start fails closed without overlapping
    // the unsettled native singleton.
    const barrier: Promise<void> = MihomoCore.stopBarrier;
    const drained: void | null = await MihomoCore.withTimeout<void>(barrier, CORE_STOP_WAIT_CAP_MS);
    if (drained === null) {
      return { ok: false, error: '内核停止超时，已暂缓新的启动' };
    }
    await MihomoCore.awaitPortReleaseGrace();
    let retries: number = 0;
    while (stopEpoch === MihomoCore.stopEpoch) {
      const result: CoreOpResult = await MihomoCore.invokeStart(configPath);
      if (stopEpoch !== MihomoCore.stopEpoch) {
        break;
      }
      if (result.ok || !shouldRetryKernelStart(MihomoCore.resultError(result), retries)) {
        return result;
      }
      retries++;
      // This cleanup belongs to the retry. Keep queued starts in the same epoch.
      MihomoCore.lastStopAtMs = Date.now();
      const stopped: CoreOpResult | null = await MihomoCore.withTimeout(
        MihomoCore.invokeStopAsync(), KERNEL_START_STOP_WAIT_MS);
      if (stopped === null || !stopped.ok) {
        return { ok: false, error: 'port-conflict retry aborted: kernel stop did not complete' };
      }
      if (stopEpoch !== MihomoCore.stopEpoch) {
        break;
      }
      const retryDelayMs: number = KERNEL_START_RETRY_DELAY_MS * (retries > 1 ? 2 : 1);
      await MihomoCore.sleep(retryDelayMs);
    }
    return MihomoCore.canceledResult();
  }

  private static invalidateStarts(): void {
    MihomoCore.stopEpoch++;
    MihomoCore.lastStopAtMs = Date.now();
    const abort: (() => void) | null = MihomoCore.abortStart;
    if (abort !== null) {
      abort();
    }
  }

  /** Invalidate starts, request cleanup without waiting, and always release the JS gate. */
  static cancelStart(): CoreOpResult {
    const pending: boolean = MihomoCore.abortStart !== null;
    MihomoCore.invalidateStarts();
    try {
      if (MihomoCore.testHooks === null && mihomoNative && typeof mihomoNative.coreCancelStart === 'function') {
        return mihomoNative.coreCancelStart();
      }
      if (pending && (MihomoCore.testHooks !== null || (mihomoNative && typeof mihomoNative.coreStop === 'function'))) {
        return MihomoCore.invokeStop();
      }
      return { ok: true };
    } catch (err) {
      return { ok: false, error: 'NAPI exception: ' + MihomoCore.errText(err) };
    }
  }

  /** Queue teardown; an accepted result does not confirm stop completion. */
  static stop(): CoreOpResult {
    MihomoCore.invalidateStarts();
    return MihomoCore.invokeStop();
  }

  /** Join queued/in-flight teardown; legacy bridges retain their synchronous contract. */
  static async stopAsync(): Promise<CoreOpResult> {
    if (!MihomoCore.hasAsyncStop()) {
      return MihomoCore.stop();
    }
    MihomoCore.invalidateStarts();
    const operation: Promise<CoreOpResult> = MihomoCore.invokeStopAsync();
    MihomoCore.stopBarrier = operation.then((): void => {}, (): void => {});
    const stopped: CoreOpResult | null = await MihomoCore.withTimeout(
      operation, KERNEL_START_STOP_WAIT_MS);
    if (stopped === null) {
      return { ok: false, error: 'kernel stop timed out; replacement start is held' };
    }
    return stopped;
  }

  private static hasAsyncStop(): boolean {
    return MihomoCore.testHooks === null && !!mihomoNative && typeof mihomoNative.coreStopAsync === 'function';
  }

  private static async invokeStopAsync(): Promise<CoreOpResult> {
    if (!MihomoCore.hasAsyncStop()) {
      return MihomoCore.invokeStop();
    }
    try {
      return await mihomoNative.coreStopAsync();
    } catch (err) {
      return { ok: false, error: 'NAPI exception: ' + MihomoCore.errText(err) };
    }
  }

  private static async withTimeout<T>(promise: Promise<T>, timeoutMs: number): Promise<T | null> {
    let timer: number = 0;
    const timeout: Promise<null> = new Promise<null>((resolve: (value: null) => void): void => {
      timer = setTimeout((): void => resolve(null), timeoutMs);
    });
    const result: T | null = await Promise.race([promise, timeout]);
    clearTimeout(timer);
    return result;
  }

  /** One native stop call with in-band error mapping (never throws). */
  private static invokeStop(): CoreOpResult {
    const hooks: MihomoCoreTestHooks | null = MihomoCore.testHooks;
    if (hooks !== null) {
      try {
        hooks.stop();
        const okResult: CoreOpResult = { ok: true };
        return okResult;
      } catch (err) {
        const hookFail: CoreOpResult = {
          ok: false,
          error: 'NAPI exception: ' + MihomoCore.errText(err)
        };
        return hookFail;
      }
    }
    try {
      return mihomoNative.coreStop();
    } catch (err) {
      const failResult: CoreOpResult = {
        ok: false,
        error: 'NAPI exception: ' + MihomoCore.errText(err)
      };
      return failResult;
    }
  }

  /** One native start call with in-band error mapping (never throws). */
  private static async invokeStart(configPath: string): Promise<CoreOpResult> {
    const hooks: MihomoCoreTestHooks | null = MihomoCore.testHooks;
    if (hooks !== null) {
      try {
        return await hooks.start(configPath);
      } catch (err) {
        const hookFail: CoreOpResult = {
          ok: false,
          error: 'NAPI exception: ' + MihomoCore.errText(err)
        };
        return hookFail;
      }
    }
    try {
      return await mihomoNative.coreStart(configPath);
    } catch (err) {
      const failResult: CoreOpResult = {
        ok: false,
        error: 'NAPI exception: ' + MihomoCore.errText(err)
      };
      return failResult;
    }
  }

  /** Wait out the remainder of the post-stop socket-release grace. */
  private static async awaitPortReleaseGrace(): Promise<void> {
    const lastStopAtMs: number = MihomoCore.lastStopAtMs;
    if (lastStopAtMs <= 0) {
      return;
    }
    const elapsedMs: number = Date.now() - lastStopAtMs;
    if (elapsedMs < KERNEL_STOP_START_GRACE_MS) {
      await MihomoCore.sleep(KERNEL_STOP_START_GRACE_MS - elapsedMs);
    }
  }

  private static canceledResult(): CoreOpResult {
    const result: CoreOpResult = { ok: false, error: 'start canceled by stop' };
    return result;
  }

  /** First non-empty error string of a native op result. */
  private static resultError(result: CoreOpResult): string {
    if (result.lastError !== undefined && result.lastError.length > 0) {
      return result.lastError;
    }
    if (result.error !== undefined) {
      return result.error;
    }
    return '';
  }

  private static sleep(ms: number): Promise<void> {
    if (ms <= 0) {
      return Promise.resolve();
    }
    return new Promise<void>((resolve: () => void): void => {
      setTimeout((): void => {
        resolve();
      }, ms);
    });
  }

  /** Query runtime status (running flag, version, last kernel error). */
  static status(): CoreStatusResult {
    try {
      return mihomoNative.coreStatus();
    } catch (err) {
      const failResult: CoreStatusResult = {
        ok: false,
        error: 'NAPI exception: ' + MihomoCore.errText(err)
      };
      return failResult;
    }
  }

  static async statusAsync(): Promise<CoreStatusResult> {
    try {
      if (mihomoNative && typeof mihomoNative.coreStatusAsync === 'function') {
        return await mihomoNative.coreStatusAsync();
      }
      return MihomoCore.status();
    } catch (err) {
      return { ok: false, error: 'NAPI exception: ' + MihomoCore.errText(err) };
    }
  }

  /** True once a successful load() completed in this process. */
  static isAvailable(): boolean {
    return MihomoCore.loaded;
  }

  private static errText(err: Object | null | undefined): string {
    if (err instanceof Error) {
      return err.message;
    }
    if (err === null || err === undefined) {
      return 'unknown error';
    }
    try {
      const serialized: string = JSON.stringify(err);
      return serialized !== undefined && serialized.length > 0
        ? serialized : 'unknown error';
    } catch (serializeErr) {
      // Native exception objects are not guaranteed to be plain JSON (some
      // bridge failures expose cyclic graphs). Keep the in-band contract
      // intact instead of letting error reporting reject the operation.
      return 'unserializable error';
    }
  }
}
