/** Shared limits for the persisted minimum available-node target. */
export const DEFAULT_POOL_TARGET_COUNT: number = 10;
export const MIN_POOL_TARGET_COUNT: number = 1;
export const MAX_POOL_TARGET_COUNT: number = 60;

export function normalizePoolTargetCount(value: number | undefined): number {
  if (value === undefined || !Number.isFinite(value)) {
    return DEFAULT_POOL_TARGET_COUNT;
  }
  return Math.max(MIN_POOL_TARGET_COUNT, Math.min(MAX_POOL_TARGET_COUNT, Math.floor(value)));
}
