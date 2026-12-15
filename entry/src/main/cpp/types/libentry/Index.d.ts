// Extend the existing libmihomo.so API when this declaration is included.
import { CoreOpResult, CoreStatusResult } from '../libmihomo';

declare module '../libmihomo' {
  interface MihomoNativeApi {
    /** Abandon only the pending start. Repeated cancellation is a no-op. */
    coreCancelStart(): CoreOpResult;
    /** Cancel a pending start immediately or stop the kernel on a worker. */
    coreStopAsync(): Promise<CoreOpResult>;
    /** A lifecycle transition returns an in-band busy result. */
    coreStatusAsync(): Promise<CoreStatusResult>;
    /** Same JSON input, result and error format as normalizeSubscription. */
    normalizeSubscriptionAsync(inputJson: string): Promise<string>;
  }
}

export * from '../libmihomo';
export { default } from '../libmihomo';
