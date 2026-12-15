/**
 * FastFailoverPolicy.ets — pure, zero-I/O fast failover re-probe policy.
 *
 * Problem: the sticky health heartbeat probes the active node on the user's
 * normal cadence (60 s / 180 s / 300 s). Waiting for `activeFailRounds`
 * consecutive NORMAL rounds before evicting a dead node therefore took up to
 * ~3 minutes — a dead node stayed active long after it stopped forwarding.
 *
 * Solution: a deterministic "burst re-probe" cadence:
 *   - healthy active (`failStreak === 0`) -> the user's normal interval
 *     (zero extra battery cost while everything works);
 *   - first failed probe (`failStreak >= 1`) -> immediately re-probe every
 *     `fastRetryIntervalSec` (default 10 s, clamped 5..30 s) until
 *     `fastConfirmRounds` failures (default 3) confirm the node is dead, so a
 *     genuinely dead node is confirmed in ~15–20 s instead of ~3 minutes;
 *   - a successful probe resets `failStreak` to 0 and the very next delay is
 *     the normal interval again.
 *
 * This file owns decisions only — ProxyManager / StickyHealthController own
 * the timers and probes. Everything here is a pure function of its inputs,
 * imports no HarmonyOS Kit, and is therefore fully unit-testable.
 */

/** Tunables for the rapid confirmation burst. */
export interface FastFailoverConfig {
  /** Delay between two probes once the active node has failed (5..30 s). */
  fastRetryIntervalSec: number;
  /** Consecutive failed probes that confirm a dead node (2..5). */
  fastConfirmRounds: number;
}

/** Fast re-probe interval bounds (seconds). */
export const FAST_RETRY_MIN_SEC: number = 5;
export const FAST_RETRY_MAX_SEC: number = 30;
export const FAST_RETRY_DEFAULT_SEC: number = 10;

/** Rapid confirmation round bounds. */
export const FAST_CONFIRM_MIN_ROUNDS: number = 2;
export const FAST_CONFIRM_MAX_ROUNDS: number = 5;
/**
 * Default: 3 failures at a 10 s cadence confirm death ~20 s after the first
 * failure — the same anti-flap evidence the normal path required, just
 * gathered in seconds instead of minutes.
 */
export const FAST_CONFIRM_DEFAULT_ROUNDS: number = 3;

/** Normal heartbeat interval bounds (seconds). */
export const NORMAL_INTERVAL_MIN_SEC: number = 5;
export const NORMAL_INTERVAL_MAX_SEC: number = 3600;
export const NORMAL_INTERVAL_DEFAULT_SEC: number = 60;

/** Switch-cooldown bounds used by the compact policy summary (seconds). */
export const SWITCH_COOLDOWN_DEFAULT_SEC: number = 120;
export const SWITCH_COOLDOWN_MAX_SEC: number = 86400;

/** Clamps a numeric value into an integer range with a finite fallback. */
function clampInt(value: number, min: number, max: number, fallback: number): number {
  if (!Number.isFinite(value)) {
    return fallback;
  }
  const rounded: number = Math.round(value);
  if (rounded < min) {
    return min;
  }
  if (rounded > max) {
    return max;
  }
  return rounded;
}

/**
 * Normalises a fail streak for policy decisions. NaN / -Infinity map to the
 * healthy 0 state; +Infinity maps to the largest safe streak so a corrupt
 * persisted counter can never suppress the fast burst (it used to fall back
 * to the slow normal interval and never confirm failover).
 */
function normalizeFailStreak(value: number): number {
  if (typeof value !== 'number' || Number.isNaN(value)) {
    return 0;
  }
  if (value === Number.POSITIVE_INFINITY) {
    return Number.MAX_SAFE_INTEGER;
  }
  if (value === Number.NEGATIVE_INFINITY) {
    return 0;
  }
  return value;
}

/** Default burst policy (10 s retry, 3 confirmation rounds). */
export function defaultFastFailoverConfig(): FastFailoverConfig {
  const config: FastFailoverConfig = {
    fastRetryIntervalSec: FAST_RETRY_DEFAULT_SEC,
    fastConfirmRounds: FAST_CONFIRM_DEFAULT_ROUNDS
  };
  return config;
}

/** Clamps a raw fast-retry value into `5..30 s` (NaN/inf -> 10 s). */
export function clampFastRetrySec(value: number): number {
  return clampInt(value, FAST_RETRY_MIN_SEC, FAST_RETRY_MAX_SEC, FAST_RETRY_DEFAULT_SEC);
}

/** Clamps a raw confirmation-round value into `2..5` (NaN/inf -> 3). */
export function clampFastConfirmRounds(value: number): number {
  return clampInt(value, FAST_CONFIRM_MIN_ROUNDS, FAST_CONFIRM_MAX_ROUNDS,
    FAST_CONFIRM_DEFAULT_ROUNDS);
}

/** Clamps a raw normal interval into `5..3600 s` (NaN/inf -> 60 s). */
export function clampNormalIntervalSec(value: number): number {
  return clampInt(value, NORMAL_INTERVAL_MIN_SEC, NORMAL_INTERVAL_MAX_SEC,
    NORMAL_INTERVAL_DEFAULT_SEC);
}

/**
 * Resolves an optional policy into a fully clamped, immutable config.
 * Missing or partially invalid fields fall back to the defaults field by
 * field, so a corrupt persisted value can never disable fast failover.
 */
export function resolveFastFailoverConfig(policy?: FastFailoverConfig): FastFailoverConfig {
  const retrySource: number = policy !== undefined
    ? policy.fastRetryIntervalSec : FAST_RETRY_DEFAULT_SEC;
  const roundsSource: number = policy !== undefined
    ? policy.fastConfirmRounds : FAST_CONFIRM_DEFAULT_ROUNDS;
  const resolved: FastFailoverConfig = {
    fastRetryIntervalSec: clampFastRetrySec(retrySource),
    fastConfirmRounds: clampFastConfirmRounds(roundsSource)
  };
  return resolved;
}

/**
 * True when the active node needs the rapid confirmation burst.
 *
 * Offline is a network handoff, NOT a node failure: `StickyHealthController`
 * does not probe or penalise the active while offline, so no burst is needed
 * (and probing would waste battery on a link that cannot answer anyway).
 */
export function shouldUseFastBurst(failStreak: number, online: boolean): boolean {
  if (!online) {
    return false;
  }
  return normalizeFailStreak(failStreak) >= 1;
}

/**
 * Next heartbeat delay in milliseconds.
 *
 * Healthy (`failStreak <= 0`) -> the clamped normal interval.
 * Failing (`failStreak >= 1`)  -> the clamped fast-retry interval, so the
 * next evidence arrives in ~10 s and a dead node is confirmed in ~15–20 s.
 */
export function computeNextHeartbeatDelayMs(normalIntervalSec: number, failStreak: number,
  policy?: FastFailoverConfig): number {
  const normalSec: number = clampNormalIntervalSec(normalIntervalSec);
  const streak: number = normalizeFailStreak(failStreak);
  if (streak < 1) {
    return normalSec * 1000;
  }
  const resolved: FastFailoverConfig = resolveFastFailoverConfig(policy);
  return resolved.fastRetryIntervalSec * 1000;
}

/**
 * True once the burst has gathered enough consecutive failures to confirm
 * the active node is dead (the controller then starts failover).
 */
export function isFastBurstConfirmed(failStreak: number, policy?: FastFailoverConfig): boolean {
  const resolved: FastFailoverConfig = resolveFastFailoverConfig(policy);
  return normalizeFailStreak(failStreak) >= resolved.fastConfirmRounds;
}

/**
 * Time from the FIRST failed probe to the confirming failure (milliseconds).
 *
 * The first failure is already observed when the burst starts, so only
 * `fastConfirmRounds - 1` retry gaps remain. Default: (3 - 1) * 10 s = 20 s.
 */
export function computeFastConfirmWindowMs(policy?: FastFailoverConfig): number {
  const resolved: FastFailoverConfig = resolveFastFailoverConfig(policy);
  const gaps: number = resolved.fastConfirmRounds - 1;
  return gaps * resolved.fastRetryIntervalSec * 1000;
}

/**
 * ONE compact policy line for the proxy UI, e.g.
 * `探活 60s · 急检 10s×3 · 冷却 120s · 自动切换开 · Wi-Fi → 链式`.
 *
 * - `probeIntervalSec` is clamped like the heartbeat itself;
 * - the fast-burst segment only appears while auto switching is enabled
 *   (a disabled switcher never bursts);
 * - `netAutoEnabled === false` collapses the network segment to
 *   `网络自动化关`, so an empty/unknown env label never renders as noise.
 */
export function formatCompactAutoPolicySummary(probeIntervalSec: number,
  switchCooldownSec: number, autoSwitchEnabled: boolean, netAutoEnabled: boolean,
  envLabel: string, netActionLabel: string): string {
  const normalSec: number = clampNormalIntervalSec(probeIntervalSec);
  const cooldownSource: number = Number.isFinite(switchCooldownSec) && switchCooldownSec >= 0
    ? switchCooldownSec : SWITCH_COOLDOWN_DEFAULT_SEC;
  const cooldownSec: number = clampInt(cooldownSource, 0, SWITCH_COOLDOWN_MAX_SEC,
    SWITCH_COOLDOWN_DEFAULT_SEC);
  const fast: FastFailoverConfig = resolveFastFailoverConfig();
  const envTrimmed: string = envLabel.trim();
  const actionTrimmed: string = netActionLabel.trim();
  const env: string = envTrimmed.length > 0 ? envTrimmed : '当前网络';
  const action: string = actionTrimmed.length > 0 ? actionTrimmed : '保持';

  const parts: Array<string> = [];
  parts.push('探活 ' + normalSec.toString() + 's');
  if (autoSwitchEnabled) {
    parts.push('急检 ' + fast.fastRetryIntervalSec.toString() + 's×' +
      fast.fastConfirmRounds.toString());
  }
  parts.push('冷却 ' + cooldownSec.toString() + 's');
  parts.push(autoSwitchEnabled ? '自动切换开' : '自动切换关');
  parts.push(netAutoEnabled ? env + ' → ' + action : '网络自动化关');
  return parts.join(' · ');
}
