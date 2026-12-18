/**
 * StickyHealthController.ets — pure-ArkTS port of the OpenWrt v3.1
 * `webshare-health-v3.1.rb` stability-first sticky health controller.
 *
 * Policy summary (verbatim from the router source):
 *   * The active chain is kept unless it fails ACTIVE_FAIL_ROUNDS consecutive
 *     health rounds; every round itself tries two probe URLs (primary, then
 *     secondary only when the primary reports a probe failure).
 *   * A replacement must be verified with multiple probes and have a proven
 *     recent history; one lucky probe is never enough.
 *   * Proactive (latency) switching is seamless: a verified candidate that
 *     meets the configured median RTT gain is adopted without dropping
 *     connections. Anti-thrash comes from cooldown + verification gates, not
 *     from a hidden gain floor.
 *   * Every switch starts a cooldown; the node we left is temporarily
 *     abandoned and, after an emergency failure switch, quarantined.
 *   * `isEmergencyFailover` distinguishes a 3-consecutive-round dead-node
 *     switch (ProxyManager may flush connections) from a seamless proactive
 *     upgrade / promotion (no connections are dropped).
 *   * Flaky nodes accumulate an EWMA failure penalty and exponential probe
 *     backoff so they cannot win the ranking with a short lucky streak.
 *
 * Mobile adaptation notes:
 *   - No Ruby / curl / YAML / filesystem. All I/O is injected:
 *     `StickyProbeFn` probes a node through mihomo's `/proxies/<name>/delay`
 *     API and returns `> 0` (ms), `STICKY_PROBE_FAIL` (-1) or
 *     `STICKY_PROBE_OFFLINE` (-2); `StickySwitchFn` performs the actual
 *     group selection and returns whether mihomo accepted it.
 *   - `ClockFn` returns epoch seconds so the whole state machine is
 *     deterministic in unit tests.
 *   - The router updates the shared front-host EWMA only from an explicit
 *     1-hop front probe. On mobile the caller can supply that probe via the
 *     optional `frontProbeFn` argument of `tickActiveHealth`; a 2-hop chain
 *     failure whose 1-hop front still succeeds is attributed to the
 *     exit/transit hop and does NOT inflate the shared front-host EWMA.
 *     Without a separate front probe the chain probe itself updates the
 *     host reputation (legacy behaviour, still meaningful for the 800 ms
 *     host penalty).
 *   - `onNetworkChanged(online)` marks transport handoffs: it resets the
 *     consecutive failure streak and, while offline, makes every tick
 *     short-circuit with `offline` so a tunnel ride never quarantines a
 *     healthy node.
 *   - `tickWarmReserve` runs ONE dual-URL probe of the stalest diverse
 *     reserve per healthy heartbeat, so failover always has a proven standby.
 *   - `tickWarmReserveBatch(probeFn, 2)` probes the stalest near standby plus
 *     one round-robin explorer from the stage-selected tier, keeping the
 *     candidates' delays fresh under low load.
 *   - OpenWrt v3.1 `@stage` parity: `near-only` is the normal state and the
 *     only one that may pick/warm a transit (HK/TW/JP/KR/SG first); FAR is
 *     emergency-only after a PROVEN near outage (`reserve-probing`) and the
 *     controller promotes back to NEAR as soon as near recovers.
 *   - AI/speed/UDP dimensions of the router daemon are intentionally out of
 *     scope; this controller owns probing, scoring, stickiness and failover.
 *
 * A route starts at 100 points. Weighted penalties use live end-to-end
 * samples and history. Sorting uses total points lost (lower is better).
 * Time gates always compare actual RTT, never weighted points.
 */

import { AutoSelectScoreWeights } from '../../contracts/ProxyContracts';
import { defaultAutoSelectScoreWeights, normalizeAutoSelectScoreWeights, evaluateRouteScore, RouteScoreBreakdown } from '../core/AutoSelectScorePolicy';
import { FALLBACK_PROBE_URL, PRIMARY_PROBE_URL } from '../core/ProxyConstants';
import { AutoSwitchPolicy } from '../core/AutoSwitchPolicy';
import { DEFAULT_AUTO_GAIN_MS, clampAutoGainMs } from '../core/ProxySettings';

/** Two-tier topology. `NEAR` = JP/HK/TW/SG/KR; `FAR` = US/EU/other. */
export enum PoolTier {
  NEAR = 'near',
  FAR = 'far'
}

/**
 * OpenWrt v3.1 `@stage` state machine (`webshare-health-v3.1.rb:643-668`):
 *  - `near-only`: the normal state. Boot, manual auto-select and background
 *    warming touch ONLY the near pool — a US/FAR transit is never chosen
 *    while any near node is alive.
 *  - `reserve-probing`: every near node has been sampled and fewer than 3 are
 *    confirmed viable (a total near outage). FAR emergency backups are probed
 *    and may be used, and the controller keeps probing near so it can promote
 *    back automatically once near recovers.
 */
export type StickyStage = 'near-only' | 'reserve-probing';

/** Probe sentinel: the probe ran but the chain failed. */
export const STICKY_PROBE_FAIL = -1;
/** Probe sentinel: the local controller is unreachable (device offline). */
export const STICKY_PROBE_OFFLINE = -2;

/** Injectable probe: `> 0` = delay ms, -1 = chain failure, -2 = offline. */
export type StickyProbeFn = (nodeName: string, url: string, timeoutMs: number) => Promise<number>;

/** Injectable switch: perform the group selection, return true on success. */
export type StickySwitchFn = (nodeName: string, tier: PoolTier, reason: string) => Promise<boolean>;

/** Injectable clock: epoch seconds (deterministic tests). */
export type ClockFn = () => number;

/** Stable decision actions returned by the tick APIs (UI/log friendly). */
export const STICKY_ACTION_NO_ACTIVE = 'no-active';
export const STICKY_ACTION_KEEP = 'keep';
export const STICKY_ACTION_RECOVERED = 'keep-recovered';
export const STICKY_ACTION_ACTIVE_FAILING = 'active-failing';
export const STICKY_ACTION_OFFLINE = 'offline';
export const STICKY_ACTION_FAILOVER_SWITCHED = 'failover-switched';
export const STICKY_ACTION_FAILOVER_DEFERRED = 'failover-deferred';
export const STICKY_ACTION_FAILOVER_EXHAUSTED = 'failover-exhausted';
export const STICKY_ACTION_SWITCH_FAILED = 'switch-failed';
export const STICKY_ACTION_PROMOTED = 'promoted';
export const STICKY_ACTION_PROACTIVE_SWITCHED = 'proactive-switched';
export const STICKY_ACTION_PROACTIVE_DEFERRED = 'proactive-deferred';
export const STICKY_ACTION_PROACTIVE_UNPROVEN = 'proactive-unproven';
export const STICKY_ACTION_NO_CANDIDATE = 'no-candidate';
export const STICKY_ACTION_SKIPPED = 'skipped';

/**
 * Dramatic-upgrade cooldown acceleration (healthy active node).
 *
 * A clean candidate that beats the current active by at least 150 ms AND a
 * 40% median RTT advantage is a user-visible latency win, so it may be
 * adopted after the accelerated 60 s gate instead of the full proactive
 * cooldown (180 s by default, up to 300 s). The accelerated gate is floored
 * at `emergencyMinGapSec` so two switches can never stack closer than the
 * emergency anti-thrash gap.
 */
export const DRAMATIC_UPGRADE_MIN_ADVANTAGE_MS: number = 150;
export const DRAMATIC_UPGRADE_MIN_ADVANTAGE_RATIO: number = 0.40;
export const DRAMATIC_UPGRADE_COOLDOWN_SEC: number = 60;

/**
 * Hop attribution tokens surfaced on every tick. They mirror the router
 * daemon's 1-hop vs 2-hop attribution: a 2-hop chain failure whose 1-hop
 * front probe still succeeds is an exit/transit failure, NOT a front failure,
 * so the shared front-host reputation must not be poisoned by it.
 */
export const STICKY_ATTRIBUTION_OK = 'ok';
export const STICKY_ATTRIBUTION_FRONT_FAIL = 'front_fail';
export const STICKY_ATTRIBUTION_EXIT_OR_TRANSIT_FAIL = 'exit_or_transit_fail';
export const STICKY_ATTRIBUTION_OFFLINE = 'offline';

/** Persistence schema version (bump only when the JSON shape changes). */
export const STICKY_STATE_VERSION = 1;

/**
 * P1-6: hard bounds on one emergency failover pass.
 *
 * The pool can hold up to 60 chains; verifying EVERY dead candidate
 * sequentially (1-3 `/delay` calls at ~5 s each) used to let a single
 * failover attempt run for MINUTES while the live route was dead and the gate
 * open. Stop after this many candidates OR this much wall-clock; if nothing
 * verified, the pass reports `failover-exhausted` (which the manager now
 * surfaces) instead of stalling the heartbeat indefinitely.
 */
export const FAILOVER_MAX_CANDIDATES: number = 8;
export const FAILOVER_MAX_WALL_MS: number = 10000;

/**
 * Fast verified boot race sizing. Wave 1 is deliberately small (12) so a
 * working airport reaches `RUNNING` in ~1-2 s; fallback waves only run when
 * every earlier candidate failed (fail-closed expansion), never on the happy
 * path.
 */
const FAST_BOOT_WAVE1_SIZE = 12;
/**
 * Fallback waves are chunked to at most 12 candidates. The old "wave 3 =
 * everything left" batch could probe 32+ dead nodes at once and push a total
 * outage past a minute; chunks keep every expansion step bounded.
 */
const FAST_BOOT_FALLBACK_WAVE_SIZE = 12;
/** Up to 3 proven / recently-fast nodes join the active route in Wave 1. */
const FAST_BOOT_FRONT_LOAD_MAX = 3;
/** Fallback waves are slightly more patient: they only run when wave 1 died. */
const FAST_BOOT_FALLBACK_BUDGET_MS = 3000;
const FAST_BOOT_FALLBACK_GRACE_MS = 600;
/**
 * HARD wall-clock cap for the whole boot race (all phases, all waves). A dead
 * airport can no longer stack wave after wave into a >60 s tap-to-RUNNING;
 * the race fails closed at the deadline instead.
 */
const FAST_BOOT_TOTAL_BUDGET_MS = 8000;
/** Never start another wave with less than this much budget left (ms). */
const FAST_BOOT_MIN_REMAINING_MS = 400;
/**
 * Maximum number of probe-verified last-good routes remembered across boots.
 *
 * The boot race front-loads ALL of them (most recently verified first) into
 * Wave 1 and races the first `FAST_BOOT_HEADSTART_PACK_SIZE` of them
 * concurrently at `t = 0 ms`, so a dead remembered route can never stall the
 * other proven routes behind it.
 */
export const FAST_BOOT_TOP_GOOD_MAX: number = 4;
/** Hard ceiling for live node/host bookkeeping, independent of input size. */
export const STICKY_MAX_TRACKED_NODES: number = 512;
export const MAX_HISTORY_NODES: number = 512;
export const STICKY_MAX_TRACKED_HOSTS: number = 512;
/** History policy may be tuned, but never retain an unbounded per-node sample list. */
export const STICKY_MAX_HISTORY_PER_NODE: number = 256;
/** Bound on any persisted key (node / host name) accepted from storage. */
const MAX_STATE_KEY_LENGTH: number = 512;

/**
 * Fast-pack size of the `targetSuccesses === 1` boot head start.
 *
 * Iteration 32B: the old head start probed ONE remembered route alone while
 * all 11 siblings waited 1050 ms. When that single remembered route had died
 * overnight (or after a Wi-Fi/cellular change) every other Wave-1 node sat
 * idle for the whole window, pushing cold boot past the timeout and flashing
 * `'代理不可用'`. The first `FAST_BOOT_HEADSTART_PACK_SIZE` workers now start
 * IMMEDIATELY at `t = 0 ms` and race the persisted Top-4 last-good / diverse
 * fast routes concurrently; only the unknown tail is staggered.
 */
export const FAST_BOOT_HEADSTART_PACK_SIZE: number = 4;

/**
 * Sibling stagger for the `targetSuccesses === 1` boot wave (ms).
 *
 * Workers beyond the fast pack wait on ONE shared gate that opens on this
 * timer, IMMEDIATELY when every fast-pack probe has failed first, or when the
 * wave settles (success) — whichever happens first. The four proven routes
 * are already being re-verified in parallel, so 250 ms only throttles the
 * unknown tail while they answer; the old 1050 ms window (Iteration 22C, sized
 * for a SINGLE cold 2-hop TLS probe) is no longer needed because a dead
 * remembered route can no longer freeze its three proven siblings.
 */
export const FAST_BOOT_SLOT0_HEADSTART_MS: number = 250;

/** Name delimiter used by `Webshare | <airport> | <label>` chains. */
const NAME_DELIMITER = ' | ';

/**
 * `<airport> | <label>` part of a chain name ('' when there is no prefix).
 * Used to survive a landing-prefix rename between sessions:
 * `落地出口 | example-airport | 🇭🇰 V-HK 01` -> `203.0.113.7 | example-airport | 🇭🇰 V-HK 01`.
 */
function chainNameSuffix(name: string): string {
  const parts: Array<string> = name.split(NAME_DELIMITER);
  if (parts.length < 2) {
    return '';
  }
  const tail: Array<string> = [];
  for (let i = 1; i < parts.length; i++) {
    tail.push(parts[i]);
  }
  return tail.join(NAME_DELIMITER).trim();
}

/**
 * Resolve a persisted last-good route against the live candidate pool.
 *
 * Exact name match wins. When the landing proxy name changed between sessions
 * (the landing IP literal replaced the old `落地出口` role prefix) the shared
 * `<airport> | <label>` suffix identifies the same route. Returns '' when the
 * route cannot be found — never a guess: the boot race then simply falls back
 * to its normal provider-diverse ordering. This is ONLY a probe-order hint;
 * the route is never trusted without a fresh live probe.
 */
export function resolveLastGoodInPool(lastGood: string, pool: Array<string>): string {
  const wanted: string = lastGood.trim();
  if (wanted.length === 0 || pool.length === 0) {
    return '';
  }
  if (pool.indexOf(wanted) >= 0) {
    return wanted;
  }
  const suffix: string = chainNameSuffix(wanted);
  if (suffix.length === 0) {
    return '';
  }
  for (const name of pool) {
    if (chainNameSuffix(name) === suffix) {
      return name;
    }
  }
  return '';
}

/**
 * Configurable policy. Defaults mirror `webshare-health-v3.1.rb` exactly;
 * tests may override individual fields without touching the controller.
 */
export interface StickyHealthPolicy {
  /**
   * Dual-URL round-robin probe endpoints.
   *
   * `primaryUrl` is the REAL `chatgpt.com` edge probe (`favicon.ico`, HEAD
   * 200, no redirect). mihomo's `/delay` is called without `expected=`, so
   * ANY HTTP response is alive and the delay is the true TCP + TLS + HTTP
   * TTFB to the exact edge the app browses — the dominant controllable
   * variable in Level-2/3 menu latency. `secondaryUrl` is the neutral
   * `generate_204` fallback used whenever the ChatGPT probe fails, so a
   * chatgpt.com edge hiccup never masquerades as a dead transit node.
   */
  primaryUrl: string;
  secondaryUrl: string;
  /** Rolling sample window (seconds) and hard history cap. */
  windowSec: number;
  historyMax: number;
  /** Anti-flap: consecutive failed rounds required to evict the active. */
  activeFailRounds: number;
  /** Proactive switch cooldown (also reported as the normal switch gap). */
  switchCooldownSec: number;
  /** Conservative promotion/proactive switch cooldown. */
  proactiveCooldownSec: number;
  /**
   * Proactive / fast-upgrade switching. Emergency 3-round dead-node failover
   * is a separate path and stays enabled while this is false — use
   * `autoSwitchEnabled` for the user's master switch.
   */
  proactiveEnabled: boolean;
  /**
   * User's `自动切换` master switch (the SAME switch surfaced in
   * ProxyTabView, no extra toggle). When false the route is a STRICT FIXED
   * IP: the active node is still probed every heartbeat (live latency /
   * status), but NEITHER proactive upgrades NOR emergency dead-node failover
   * may switch away from the user's chosen node. The node only changes on an
   * explicit user tap or a fresh cold-start selection.
   */
  autoSwitchEnabled: boolean;
  /** Minimum gap between two emergency failover switches. */
  emergencyMinGapSec: number;
  /** Recently-left node deprioritisation window. */
  abandonCooldownSec: number;
  /** Failed-out node quarantine window. */
  quarantineSec: number;
  /** Exponential probe backoff for chronically failing nodes. */
  backoffScheduleSec: Array<number>;
  /** Score: minimum samples before the history is fully trusted. */
  minSamples: number;
  /** Candidate gate: minimum samples / success rate. */
  candidateMinSamples: number;
  candidateMinSuccess: number;
  /** Multi-probe candidate verification (2/3 proven, 3/3 unproven). */
  candidateVerifyProbes: number;
  candidateVerifyRequired: number;
  /** Warm-standby reserve cap per shared front host (policy parity). */
  hostReserveMax: number;
  /** Proactive switching gates (degraded active). */
  proactiveMinSamples: number;
  proactiveMinSpanSec: number;
  proactiveMinSuccess: number;
  proactiveDegradedMedianMs: number;
  proactiveDegradedSuccess: number;
  /** Seamless upgrade gates (healthy active). */
  fastUpgradeMinSamples: number;
  /** Far -> near promotion gates. */
  promoteMinSamples: number;
  promoteMinSuccess: number;
  promoteMinSpanSec: number;
  promoteFreshnessSec: number;
  /** Seconds near must stay confirmed before `reserve-probing` -> `near-only`
   * (router `RESTORE_WAIT = 180`). */
  restoreWaitSec: number;
  /** General viability gate (`viable?`). */
  viableMinSuccess: number;
  viableMaxEwmaFail: number;
  /** A backed-off node is blocked once its failure streak reaches this. */
  candidateBlockStreak: number;
  /** Budget defaults (dynamic probe timeout). */
  defaultMedianMs: number;
  probeMinBudgetMs: number;
  probeMaxBudgetMs: number;
  verifyProbeBudgetMs: number;
  promoteProbeBudgetMs: number;
  /** Cold-start screening. */
  initialProbeBudgetMs: number;
  initialConcurrency: number;
}

/** Default policy = OpenWrt v3.1 mobile adaptation. */
export const DEFAULT_MOBILE_STICKY_POLICY: StickyHealthPolicy = {
  primaryUrl: PRIMARY_PROBE_URL,
  secondaryUrl: FALLBACK_PROBE_URL,
  windowSec: 1800,
  historyMax: 40,
  activeFailRounds: 3,
  switchCooldownSec: 120,
  proactiveCooldownSec: 180,
  proactiveEnabled: true,
  autoSwitchEnabled: true,
  emergencyMinGapSec: 30,
  abandonCooldownSec: 300,
  quarantineSec: 900,
  backoffScheduleSec: [30, 60, 120, 240, 600, 1200, 1800, 3600],
  minSamples: 4,
  candidateMinSamples: 2,
  candidateMinSuccess: 0.75,
  candidateVerifyProbes: 3,
  candidateVerifyRequired: 2,
  hostReserveMax: 2,
  proactiveMinSamples: 3,
  proactiveMinSpanSec: 45,
  proactiveMinSuccess: 0.85,
  proactiveDegradedMedianMs: 280,
  proactiveDegradedSuccess: 0.85,
  fastUpgradeMinSamples: 2,
  // Mobile adaptation: a far -> near promotion is the single most important
  // recovery action (the landing exit is already in the US, so staying on a
  // US transit is pure added latency). Two samples at 85% are enough.
  promoteMinSamples: 2,
  promoteMinSuccess: 0.85,
  promoteMinSpanSec: 0,
  promoteFreshnessSec: 300,
  restoreWaitSec: 180,
  viableMinSuccess: 0.65,
  viableMaxEwmaFail: 0.35,
  candidateBlockStreak: 3,
  defaultMedianMs: 250,
  probeMinBudgetMs: 5500,
  probeMaxBudgetMs: 6000,
  verifyProbeBudgetMs: 5000,
  promoteProbeBudgetMs: 5500,
  initialProbeBudgetMs: 4000,
  initialConcurrency: 4
};

/** Topology metadata for one chain node. */
export interface NodeTopologyMeta {
  /** Chain (landing) proxy name. */
  name: string;
  /** 1-hop front proxy name (diagnostics). */
  frontName: string;
  /** Shared front server host (the host-diversity key). */
  frontHost: string;
  /** Subscription provider / airport (the provider-diversity key). */
  provider: string;
  /** Pool tier. */
  tier: PoolTier;
}

/** Composite health statistics for one node (lower score is better). */
export interface NodeHealthStats {
  name: string;
  /** Samples inside the rolling window (successes + failures). */
  samples: number;
  /** Successful samples inside the window. */
  ok: number;
  /** Raw success rate `ok / samples`. */
  successRate: number;
  /** Laplace-smoothed success `(ok + 2) / (samples + 4)`. */
  adjustedSuccess: number;
  /** P50 delay (ms), null when every sample failed. */
  median: number | null;
  /** P90 delay (ms), null when every sample failed. */
  p90: number | null;
  /** Largest successful delay (ms), null when every sample failed. */
  maxDelay: number | null;
  /** `max(p90 - median, median - p10, 0)`, null when unmeasurable. */
  jitter: number | null;
  firstAt: number;
  lastAt: number;
  /** `lastAt - firstAt` (seconds). */
  spanSec: number;
  /** Last recorded sample delay, null when the last sample failed. */
  lastDelay: number | null;
  ewmaFail: number;
  failStreak: number;
  samplePenalty: number;
  failPenalty: number;
  jitterPenalty: number;
  ewmaPenalty: number;
  host: string;
  provider: string;
  hostEwmaFail: number;
  hostPenalty: number;
  /** Points lost (lower is better). */
  score: number;
  /** Display score in [0, 100]. */
  quality: number;
}

/** Result of the multi-probe candidate verification. */
export interface CandidateVerifyResult {
  nodeName: string;
  /** Enough probes succeeded (`required`). */
  ok: boolean;
  /** Candidate was already proven before verification (2/3 vs 3/3). */
  proven: boolean;
  /** Successes required by this verification. */
  required: number;
  /** Probes actually executed (early exit may stop before 3). */
  probes: number;
  successes: number;
  failures: number;
  /** Raw probe values in execution order. */
  results: Array<number>;
}

/** Structured result of one active-health / proactive tick. */
export interface StickyTickDecision {
  action: string;
  active: string;
  tier: PoolTier | null;
  /** Probe delay that produced this decision (-1/-2 on failure/offline). */
  delayMs: number;
  /** Failed rounds at decision time (the trigger count after a switch). */
  failRounds: number;
  failThreshold: number;
  switched: boolean;
  switchedTo: string;
  switchedTier: PoolTier | null;
  reason: string;
  candidatesTried: number;
  candidateScore: number;
  advantageMs: number;
  /** Hop attribution for the tick (`ok` / `front_fail` / `exit_or_transit_fail` / `offline`). */
  attributionStatus: string;
  /** 1-hop front probe delay (ms) when it was measured this tick, else 0. */
  frontDelayMs: number;
  /**
   * True ONLY for a 3-consecutive-round dead-node failover. False for
   * seamless proactive latency upgrades, fast upgrades and promotions, so
   * ProxyManager can switch those without flushing live connections.
   */
  isEmergencyFailover: boolean;
  /** Human-readable detail for logs / status surfaces. */
  detail: string;
}

/** Result of one warm-standby reserve probe (`tickWarmReserve`). */
export interface WarmReserveResult {
  /** Reserve candidate probed this call ('' when none eligible). */
  nodeName: string;
  tier: PoolTier | null;
  /** Probe delay (ms); -1 on failure, -2 on offline. */
  delayMs: number;
  /** Probe succeeded and the sample was recorded. */
  ok: boolean;
  /** True when the reserve pool was empty / fully excluded this call. */
  skipped: boolean;
  detail: string;
}

/** One slot decision inside `tickWarmReserveBatch`. */
interface WarmReservePick {
  name: string;
  tier: PoolTier | null;
}

/** One node screened during cold-start selection. */
export interface InitialProbeRow {
  name: string;
  tier: PoolTier;
  delayMs: number;
  ok: boolean;
  score: number;
}

/** Result of `selectInitialBest`. */
export interface InitialPickResult {
  selected: string | null;
  tier: PoolTier | null;
  score: number;
  probed: number;
  succeeded: number;
  rows: Array<InitialProbeRow>;
  /**
   * True when the verified pick was slot 0 of the fast race's first NEAR wave
   * (the head of the probe-verified last-known-good fast pack). Pure boot
   * telemetry: callers log it as the numeric `slot0=1` / `slot0=0` marker,
   * never a node name. With the Iteration 32B fast pack, a sibling pack route
   * that wins instead still reports `false` (slot 0 itself did not win).
   */
  slot0Hit: boolean;
}

/** Persisted node reputation (survives app restarts). */
export interface StickyPersistedNodeState {
  name?: string;
  ewmaFail?: number;
  failStreak?: number;
  lastFailureAt?: number;
}

/** Persisted shared front-host reputation. */
export interface StickyPersistedHostState {
  host?: string;
  ewmaFail?: number;
  failStreak?: number;
  lastFailureAt?: number;
  lastProbeAt?: number;
  lastOkAt?: number;
}

/** Persisted timestamp entry (abandoned / quarantine). */
export interface StickyPersistedTimestamp {
  name?: string;
  at?: number;
}

/** JSON persistence envelope (lightweight sticky reputation only). */
export interface StickyPersistedState {
  version?: number;
  savedAt?: number;
  lastSwitchAt?: number;
  /**
   * Last VERIFIED-healthy route of the previous session. Restored as the
   * observed active so `selectInitialBestFast` probes it on tick 0 of Wave 1
   * instead of waiting for a round-robin slot (a proven ~300 ms chain is
   * re-verified immediately after a cold start). Always the head of
   * `lastGoodNodes`; kept for backward compatibility with legacy blobs.
   */
  lastGoodNode?: string;
  /**
   * Up to `FAST_BOOT_TOP_GOOD_MAX` VERIFIED-healthy routes of the previous
   * session, most recently verified first. The boot race front-loads all of
   * them into Wave 1 and re-verifies the leading
   * `FAST_BOOT_HEADSTART_PACK_SIZE` concurrently at tick 0. Legacy blobs
   * without this field restore as a 1-entry pack from `lastGoodNode`.
   */
  lastGoodNodes?: Array<string>;
  nodeState?: Array<StickyPersistedNodeState>;
  hostState?: Array<StickyPersistedHostState>;
  abandoned?: Array<StickyPersistedTimestamp>;
  quarantine?: Array<StickyPersistedTimestamp>;
}

/** Internal rolling sample. `delayMs === null` means a recorded failure. */
interface StickySample {
  at: number;
  delayMs: number | null;
}

/** Mutable node failure reputation. */
export interface StickyNodeState {
  ewmaFail: number;
  failStreak: number;
  lastFailureAt: number;
}

/** Mutable shared front-host failure reputation. */
export interface StickyHostState {
  ewmaFail: number;
  failStreak: number;
  lastFailureAt: number;
  lastProbeAt: number;
  lastOkAt: number;
}

/** Shared cursor for the bounded-concurrency cold-start screen. */
interface ScreeningCursor {
  nextIndex: number;
}

/** One raw screening outcome before stats are attached. */
interface ScreeningResult {
  name: string;
  tier: PoolTier;
  delayMs: number;
}

/** Result of one bounded fast-boot wave. */
interface FastWaveResult {
  rows: Array<InitialProbeRow>;
  succeeded: number;
  /** A probe reported the controller offline: stop expanding waves. */
  offline: boolean;
  /** First candidate of the phase's first wave ('' when no wave ran). */
  slot0Name: string;
}

/**
 * Mutable bookkeeping for one fast-boot wave. A class (not a closure) keeps
 * the worker pool ArkTS-safe: nested functions are not allowed.
 */
class FastBootWaveState {
  deadlineTimer: number = -1;
  deadlineMs: number = 0;
  wave: Array<string> = [];
  cursor: number = 0;
  workersDone: number = 0;
  workerCount: number = 1;
  succeeded: number = 0;
  offline: boolean = false;
  firstSuccessAt: number = 0;
  targetSuccesses: number = 3;
  graceAfterFirstMs: number = 800;
  settled: boolean = false;
  graceTimer: number = -1;
  rows: Array<InitialProbeRow> = [];
  slot0Name: string = '';
  /** Uncontested slot-0 head start active for this wave. */
  slot0HeadStart: boolean = false;
  /** Workers that start immediately at `t = 0` during a head start. */
  headStartPackSize: number = 0;
  /** Fast-pack probes still outstanding WITHOUT a verified success. */
  headStartPackPending: number = 0;
  /** Shared sibling wake-up gate (resolved exactly once). */
  headStartGate: Promise<void> | null = null;
  releaseHeadStartFn: (() => void) | null = null;
  headStartTimer: number = -1;
  headStartReleased: boolean = false;
  resolveFn: ((value: FastWaveResult) => void) | null = null;
  onProbeResult: ((nodeName: string, delayMs: number) => void) | null = null;
}

/**
 * Stability-first sticky controller.
 *
 * Call order for a normal mobile session:
 * 1. `setTopology(near, far)` after a profile/chain build.
 * 2. `selectInitialBest(probeFn)` on a cold start (or `observeActive` when
 *    mihomo already has a selection).
 * 3. every heartbeat: `tickActiveHealth(probeFn, switchFn)`.
 * 4. periodically: `evaluateProactiveOrPromote(probeFn, switchFn)`.
 * 5. persist/restore with `exportStateJson()` / `importStateJson()`.
 */
/** Deep-enough copy of a policy (array copied, primitives by value). */
function clonePolicy(policy: StickyHealthPolicy): StickyHealthPolicy {
  const copy: StickyHealthPolicy = {
    primaryUrl: policy.primaryUrl,
    secondaryUrl: policy.secondaryUrl,
    windowSec: policy.windowSec,
    historyMax: policy.historyMax,
    activeFailRounds: policy.activeFailRounds,
    switchCooldownSec: policy.switchCooldownSec,
    proactiveCooldownSec: policy.proactiveCooldownSec,
    proactiveEnabled: policy.proactiveEnabled,
    autoSwitchEnabled: policy.autoSwitchEnabled,
    emergencyMinGapSec: policy.emergencyMinGapSec,
    abandonCooldownSec: policy.abandonCooldownSec,
    quarantineSec: policy.quarantineSec,
    backoffScheduleSec: policy.backoffScheduleSec.slice(),
    minSamples: policy.minSamples,
    candidateMinSamples: policy.candidateMinSamples,
    candidateMinSuccess: policy.candidateMinSuccess,
    candidateVerifyProbes: policy.candidateVerifyProbes,
    candidateVerifyRequired: policy.candidateVerifyRequired,
    hostReserveMax: policy.hostReserveMax,
    proactiveMinSamples: policy.proactiveMinSamples,
    proactiveMinSpanSec: policy.proactiveMinSpanSec,
    proactiveMinSuccess: policy.proactiveMinSuccess,
    proactiveDegradedMedianMs: policy.proactiveDegradedMedianMs,
    proactiveDegradedSuccess: policy.proactiveDegradedSuccess,
    fastUpgradeMinSamples: policy.fastUpgradeMinSamples,
    promoteMinSamples: policy.promoteMinSamples,
    promoteMinSuccess: policy.promoteMinSuccess,
    promoteMinSpanSec: policy.promoteMinSpanSec,
    promoteFreshnessSec: policy.promoteFreshnessSec,
    restoreWaitSec: policy.restoreWaitSec,
    viableMinSuccess: policy.viableMinSuccess,
    viableMaxEwmaFail: policy.viableMaxEwmaFail,
    candidateBlockStreak: policy.candidateBlockStreak,
    defaultMedianMs: policy.defaultMedianMs,
    probeMinBudgetMs: policy.probeMinBudgetMs,
    probeMaxBudgetMs: policy.probeMaxBudgetMs,
    verifyProbeBudgetMs: policy.verifyProbeBudgetMs,
    promoteProbeBudgetMs: policy.promoteProbeBudgetMs,
    initialProbeBudgetMs: policy.initialProbeBudgetMs,
    initialConcurrency: policy.initialConcurrency
  };
  return copy;
}

export class StickyHealthController {
  private policy: StickyHealthPolicy;
  private configuredMinGainMs: number = DEFAULT_AUTO_GAIN_MS;
  private scoreWeights: AutoSelectScoreWeights = defaultAutoSelectScoreWeights();

  /** Live scoring update; existing history, cooldown and active route are preserved. */
  applyScoreWeights(weights: AutoSelectScoreWeights | undefined): void {
    this.scoreWeights = normalizeAutoSelectScoreWeights(weights);
  }
  private readonly clockFn: ClockFn;

  private topology: Map<string, NodeTopologyMeta> = new Map<string, NodeTopologyMeta>();
  private nearPool: Array<string> = [];
  private farPool: Array<string> = [];

  private history: Map<string, Array<StickySample>> = new Map<string, Array<StickySample>>();
  /**
   * Monotonic revision of everything `getLatestDelays()` reads (topology
   * membership + per-node history). ProxyManager's mirrored-delay cache uses
   * it as a cheap dirty flag: unchanged revision + unchanged measured-delay
   * version + unchanged loaded-pool reference = reuse the mirrored map
   * without rebuilding the lookup indexes or re-mirroring every sample.
   */
  private delayRevision: number = 0;
  private nodeState: Map<string, StickyNodeState> = new Map<string, StickyNodeState>();
  private hostState: Map<string, StickyHostState> = new Map<string, StickyHostState>();
  private abandoned: Map<string, number> = new Map<string, number>();
  private quarantine: Map<string, number> = new Map<string, number>();
  private backoffUntil: Map<string, number> = new Map<string, number>();

  private active: string | null = null;
  private activeTier: PoolTier | null = null;
  private activeFailRounds: number = 0;
  private lastSwitchAt: number = 0;
  /**
   * Routes that a REAL positive-delay probe verified, most recently verified
   * first (deduplicated, capped at `FAST_BOOT_TOP_GOOD_MAX`). Persisted across
   * cold starts so the next boot re-verifies the whole fast pack on tick 0
   * instead of rediscovering routes through a round-robin wave.
   */
  private lastGoodNodes: Array<string> = [];
  /**
   * Head of `lastGoodNodes` ('' when the pack is empty). Kept in sync on every
   * mutation so `getLastGoodNode()` and every legacy caller stay exact.
   */
  private lastGoodNode: string = '';
  private probePhase: number = 0;
  /** Network-handoff guard: while offline, ticks short-circuit (no quarantine). */
  private networkOffline: boolean = false;
  /** Warm-reserve scan cursor: rotated per call so probes spread across the pool. */
  private warmReserveCursor: number = 0;
  /** Tier-scoped round-robin cursor for batch explorer probes. */
  private warmExplorerCursor: number = 0;
  /** Background slot counter driving the OpenWrt `slot % 3` FAR interleave. */
  private warmSlotCount: number = 0;
  /** OpenWrt v3.1 `@stage`: near-only until a proven total near outage. */
  private stage: StickyStage = 'near-only';
  /** First moment near was confirmed again while in `reserve-probing` (0 = none). */
  private nearRecoveredAt: number = 0;

  constructor(clockFn?: ClockFn, policy?: StickyHealthPolicy) {
    this.clockFn = clockFn !== undefined ? clockFn : (): number => Math.floor(Date.now() / 1000);
    this.policy = policy !== undefined ? policy : DEFAULT_MOBILE_STICKY_POLICY;
    this.lastSwitchAt = this.now();
  }

  /** Retain only the active route's bounded samples, topology, and live route. */
  trimProbeHistory(): void {
    const activeName: string | null = this.active;
    const activeRows: Array<StickySample> | undefined = activeName !== null
      ? this.history.get(activeName) : undefined;
    this.history.clear();
    if (activeName !== null && activeRows !== undefined) {
      const start: number = Math.max(activeRows.length - this.historySampleLimit(), 0);
      this.history.set(activeName, activeRows.slice(start));
    }
    this.nodeState.clear();
    this.hostState.clear();
    this.abandoned.clear();
    this.quarantine.clear();
    this.backoffUntil.clear();
    this.lastGoodNodes = activeName !== null && this.lastGoodNodes.indexOf(activeName) >= 0
      ? [activeName] : [];
    this.syncLastGoodNode();
    this.resetTransientTracking();
    this.delayRevision++;
  }

  /**
   * Deterministic full reset (dispose / profile switch): drops topology,
   * observed route, histories, reputations, cooldowns and transient probe
   * cursors so no stale reference survives across sessions.
   */
  reset(): void {
    this.topology = new Map<string, NodeTopologyMeta>();
    this.nearPool = [];
    this.farPool = [];
    this.history.clear();
    this.nodeState.clear();
    this.hostState.clear();
    this.abandoned.clear();
    this.quarantine.clear();
    this.backoffUntil.clear();
    this.active = null;
    this.activeTier = null;
    this.lastGoodNodes = [];
    this.lastGoodNode = '';
    this.networkOffline = false;
    this.resetTransientTracking();
    this.delayRevision++;
  }

  /** Clear transient failure/cooldown/probe state without touching history. */
  private resetTransientTracking(): void {
    this.activeFailRounds = 0;
    this.probePhase = 0;
    this.warmReserveCursor = 0;
    this.warmExplorerCursor = 0;
    this.warmSlotCount = 0;
    this.stage = 'near-only';
    this.nearRecoveredAt = 0;
    this.lastSwitchAt = this.now();
  }

  // --------------------------------------------------------------------------
  // topology / active observation
  // --------------------------------------------------------------------------

  /**
   * Register the two-tier topology. Re-registering the same nodes keeps their
   * sticky reputation; entries that disappeared from the pool are pruned.
   */
  setTopology(nearNodes: Array<NodeTopologyMeta>, farNodes: Array<NodeTopologyMeta>): void {
    // Topology membership (and the pruned history) feeds getLatestDelays().
    this.delayRevision++;
    this.topology = new Map<string, NodeTopologyMeta>();
    this.nearPool = [];
    this.farPool = [];
    this.registerPool(nearNodes, PoolTier.NEAR, this.nearPool);
    this.registerPool(farNodes, PoolTier.FAR, this.farPool);

    const known: Set<string> = new Set<string>();
    for (const name of this.nearPool) {
      known.add(name);
    }
    for (const name of this.farPool) {
      known.add(name);
    }
    // Host reputations follow the live topology too: a removed subscription
    // must not leave its front hosts in memory or poison a later re-add.
    const knownHosts: Set<string> = new Set<string>();
    this.topology.forEach((meta: NodeTopologyMeta): void => {
      if (meta.frontHost.length > 0 && meta.frontHost !== 'unknown') {
        knownHosts.add(meta.frontHost);
      }
    });
    // P2-PROXY-16: an observed active that vanished from the new topology
    // must be cleared — otherwise failover keeps excluding a ghost node and
    // `getActiveNode()` reports a route that no longer exists.
    if (this.active !== null && !known.has(this.active)) {
      this.active = null;
      this.activeTier = null;
      this.activeFailRounds = 0;
    }
    this.pruneMapToKnown(this.history, known);
    this.pruneMapToKnown(this.nodeState, known);
    this.pruneMapToKnown(this.abandoned, known);
    this.pruneMapToKnown(this.quarantine, known);
    this.pruneMapToKnown(this.backoffUntil, known);
    this.pruneMapToKnown(this.hostState, knownHosts);
    const nowSec: number = this.now();
    this.pruneTimestampMap(this.abandoned, nowSec, this.policy.abandonCooldownSec);
    this.pruneTimestampMap(this.quarantine, nowSec, this.policy.quarantineSec);
    this.pruneExpiredBackoff(nowSec);
    const liveLastGood: Array<string> = [];
    for (const name of this.lastGoodNodes) {
      if (known.has(name)) {
        liveLastGood.push(name);
      }
    }
    this.lastGoodNodes = liveLastGood;
    this.syncLastGoodNode();
  }

  private registerPool(nodes: Array<NodeTopologyMeta>, tier: PoolTier, target: Array<string>): void {
    for (const node of nodes) {
      if (node.name.length === 0 || this.topology.has(node.name) ||
        this.topology.size >= STICKY_MAX_TRACKED_NODES) {
        continue;
      }
      const frontHost: string = node.frontHost.length > 0 ? node.frontHost : 'unknown';
      const meta: NodeTopologyMeta = {
        name: node.name,
        frontName: node.frontName,
        frontHost: frontHost,
        provider: node.provider,
        tier: tier
      };
      this.topology.set(node.name, meta);
      target.push(node.name);
    }
  }

  private pruneMapToKnown<T>(map: Map<string, T>, known: Set<string>): void {
    const stale: Array<string> = [];
    map.forEach((value: T, key: string): void => {
      if (!known.has(key)) {
        stale.push(key);
      }
    });
    for (const key of stale) {
      map.delete(key);
    }
  }

  /**
   * Ensure `map` has room for `key`: when full, evict the oldest entry that
   * is not `protectKey` (the active route). Every per-node map is capped so
   * multi-day sessions cannot grow without bound.
   */
  private reserveMapSlot<T>(map: Map<string, T>, key: string, cap: number,
    protectKey: string = ''): boolean {
    if (map.has(key)) {
      return true;
    }
    if (cap <= 0) {
      return false;
    }
    if (map.size < cap) {
      return true;
    }
    let evicted: boolean = false;
    for (const existing of map.keys()) {
      if (protectKey.length === 0 || existing !== protectKey) {
        map.delete(existing);
        evicted = true;
        break;
      }
    }
    if (!evicted) {
      return key === protectKey;
    }
    return map.size < cap;
  }

  /** Drop timestamp entries that are expired or future-dated (corrupt clock). */
  private pruneTimestampMap(map: Map<string, number>, nowSec: number,
    windowSec: number): void {
    if (!Number.isFinite(windowSec) || windowSec < 0) {
      return;
    }
    const stale: Array<string> = [];
    map.forEach((stamp: number, name: string): void => {
      if (!Number.isFinite(stamp) || stamp > nowSec || nowSec - stamp >= windowSec) {
        stale.push(name);
      }
    });
    for (const name of stale) {
      map.delete(name);
    }
  }

  /** Drop backoff entries whose deadline has already passed. */
  private pruneExpiredBackoff(nowSec: number): void {
    const stale: Array<string> = [];
    this.backoffUntil.forEach((until: number, name: string): void => {
      if (!Number.isFinite(until) || until <= nowSec) {
        stale.push(name);
      }
    });
    for (const name of stale) {
      this.backoffUntil.delete(name);
    }
  }

  /**
   * Observe the externally selected route. A genuine route change resets the
   * failure counter and starts the switch cooldown (port of `observe_route`).
   */
  observeActive(nodeName: string, tier: PoolTier): void {
    if (nodeName.length === 0) {
      this.active = null;
      this.activeTier = null;
      this.activeFailRounds = 0;
      return;
    }
    const changed: boolean = this.active !== nodeName || this.activeTier !== tier;
    this.active = nodeName;
    this.activeTier = tier;
    if (changed) {
      this.lastSwitchAt = this.now();
      this.activeFailRounds = 0;
    }
    if (!this.history.has(nodeName) && this.history.size >= STICKY_MAX_TRACKED_NODES) {
      const oldestName: string | undefined = this.history.keys().next().value;
      if (oldestName !== undefined && oldestName !== nodeName) {
        this.history.delete(oldestName);
      }
    }
  }

  getActiveNode(): string {
    return this.active !== null ? this.active : '';
  }

  /**
   * Last route verified healthy by a real positive-delay probe ('' when the
   * controller has never seen one). Used by the boot race to front-load the
   * proven chain on tick 0. Always the head of `getLastGoodNodes()`.
   */
  getLastGoodNode(): string {
    return this.lastGoodNode;
  }

  /**
   * Probe-verified last-good routes, most recently verified first (at most
   * `FAST_BOOT_TOP_GOOD_MAX`). Returns a copy so callers can never mutate the
   * controller's boot memory.
   */
  getLastGoodNodes(): Array<string> {
    return this.lastGoodNodes.slice(0);
  }

  /**
   * Promote a probe-verified route to the front of `lastGoodNodes`: move to
   * index 0 when already present, deduplicate, trim to
   * `FAST_BOOT_TOP_GOOD_MAX`. `lastGoodNode` always mirrors index 0.
   */
  private promoteLastGood(nodeName: string): void {
    if (nodeName.length === 0) {
      return;
    }
    const next: Array<string> = [nodeName];
    for (const name of this.lastGoodNodes) {
      if (name !== nodeName) {
        next.push(name);
      }
    }
    this.lastGoodNodes = next.slice(0, FAST_BOOT_TOP_GOOD_MAX);
    this.syncLastGoodNode();
  }

  /**
   * Evict a route that just failed a live probe (or was abandoned /
   * quarantined by a failover) from `lastGoodNodes`: a stale dead route must
   * never keep occupying a fast-pack slot of the next boot race.
   */
  private demoteLastGood(nodeName: string): void {
    if (this.lastGoodNodes.indexOf(nodeName) < 0) {
      return;
    }
    const next: Array<string> = [];
    for (const name of this.lastGoodNodes) {
      if (name !== nodeName) {
        next.push(name);
      }
    }
    this.lastGoodNodes = next;
    this.syncLastGoodNode();
  }

  /** `lastGoodNode` is always the head of `lastGoodNodes` (legacy mirror). */
  private syncLastGoodNode(): void {
    this.lastGoodNode = this.lastGoodNodes.length > 0 ? this.lastGoodNodes[0] : '';
  }

  getActiveTier(): PoolTier | null {
    return this.activeTier;
  }

  getActiveFailRounds(): number {
    return this.activeFailRounds;
  }

  /**
   * Network handoff hook (Wi-Fi <-> cellular, offline transitions).
   *
   * A transport change invalidates every in-flight failure streak: the very
   * first probes after a handoff routinely fail while routes/DNS settle, and
   * without this reset two handoffs in quick succession would accumulate
   * `activeFailRounds` and falsely quarantine a perfectly healthy node.
   *
   * While offline the heartbeat must not probe at all — `tickActiveHealth`
   * short-circuits with `offline` and records nothing, so a long tunnel ride
   * cannot poison the reputation either.
   */
  onNetworkChanged(online: boolean): void {
    this.activeFailRounds = 0;
    this.networkOffline = !online;
  }

  isNetworkOffline(): boolean {
    return this.networkOffline;
  }

  /**
   * Apply the user's chain policy (P1-UI-20):
   *  - `activeFailRounds`: consecutive failed rounds before failover (1..10);
   *  - `switchCooldownSec`: normal switch cooldown (30..3600 s).
   *
   * The policy object is COPIED first so the shared module default is never
   * mutated across controllers/tests.
   */
  applyPolicyOverrides(activeFailRounds: number, switchCooldownSec: number): void {
    const next: StickyHealthPolicy = clonePolicy(this.policy);
    if (Number.isFinite(activeFailRounds)) {
      next.activeFailRounds = Math.max(1, Math.min(10, Math.round(activeFailRounds)));
    }
    if (Number.isFinite(switchCooldownSec)) {
      next.switchCooldownSec = Math.max(30, Math.min(3600, Math.round(switchCooldownSec)));
    }
    this.policy = next;
  }

  /**
   * Apply the user's auto-optimisation schedule LIVE (no controller rebuild,
   * no kernel restart).
   *
   * `autoSwitchEnabled` is the user's EXISTING `自动切换` switch and the
   * master gate: when it is OFF the controller runs in STRICT FIXED-IP mode —
   * proactive upgrades AND emergency dead-node failover are both suppressed
   * (the active node is still probed for live latency/status). No separate
   * toggle exists or is needed.
   */
  applyAutoSchedule(probeIntervalSec: number, switchCooldownSec: number,
    autoSwitchEnabled: boolean): void {
    const next: StickyHealthPolicy = clonePolicy(this.policy);
    if (Number.isFinite(switchCooldownSec)) {
      const cooldown: number = Math.max(30, Math.min(3600, Math.round(switchCooldownSec)));
      next.switchCooldownSec = cooldown;
      next.proactiveCooldownSec = cooldown;
    }
    next.proactiveEnabled = autoSwitchEnabled;
    next.autoSwitchEnabled = autoSwitchEnabled;
    this.policy = next;
  }

  setUpgradeThreshold(minGainMs: number): void {
    this.configuredMinGainMs = clampAutoGainMs(minGainMs);
  }

  getUpgradeThreshold(): number {
    return this.configuredMinGainMs;
  }

  protected gainEligible(activeMedianMs: number, candidateMedianMs: number): boolean {
    return AutoSwitchPolicy.evaluateGain(activeMedianMs, candidateMedianMs,
      this.configuredMinGainMs).eligible;
  }

  protected hasFreshStats(stats: NodeHealthStats, maxAgeSec: number = 30): boolean {
    const ageSec: number = this.now() - stats.lastAt;
    return ageSec >= 0 && ageSec <= maxAgeSec;
  }

  /** True when proactive / fast-upgrade switching is currently allowed. */
  isProactiveEnabled(): boolean {
    return this.policy.proactiveEnabled;
  }

  /**
   * True when the user's `自动切换` master switch allows ANY automatic route
   * change (proactive upgrade or emergency failover). False = strict fixed IP.
   */
  isAutoSwitchEnabled(): boolean {
    return this.policy.autoSwitchEnabled;
  }

  /** Current normal switch cooldown (seconds). */
  getSwitchCooldownSec(): number {
    return this.policy.switchCooldownSec;
  }

  /** Current proactive switch cooldown (seconds). */
  getProactiveCooldownSec(): number {
    return this.policy.proactiveCooldownSec;
  }

  // --------------------------------------------------------------------------
  // near-only stage machine (OpenWrt v3.1 `update_stage`)
  // --------------------------------------------------------------------------

  /** Current near-only stage (`near-only` / `reserve-probing`). */
  getStage(): string {
    return this.stage;
  }

  /**
   * Recompute the OpenWrt v3.1 `@stage`.
   *
   * `reserve-probing` is entered ONLY on a PROVEN near outage: every near
   * node must already carry >= 2 samples (`min(8, nearPool.length)` proven
   * nodes) and fewer than 3 must be confirmed viable. A cold start with zero
   * samples therefore stays `near-only` — the old "fewer than 3 confirmed ->
   * probe FAR" rule fired on an EMPTY history and sent the very first boot
   * probes to the US.
   *
   * Recovery is deliberately patient (router `RESTORE_WAIT = 180`): 3+
   * confirmed near nodes with a near error rate <= 0.5 must hold for 180 s
   * before the stage flips back to `near-only`.
   */
  updateStage(): string {
    const near: Array<string> = this.nearPool;
    const sampled: Array<NodeHealthStats> = [];
    let nearProven: number = 0;
    let confirmedNear: number = 0;
    for (const name of near) {
      const stats: NodeHealthStats | null = this.computeStats(name);
      if (stats !== null && stats.samples >= 2) {
        nearProven++;
        sampled.push(stats);
      }
      if (this.viableStats(stats, 2)) {
        confirmedNear++;
      }
    }
    let nearError: number = 0;
    if (sampled.length > 0) {
      let errored: number = 0;
      for (const stats of sampled) {
        if (stats.successRate < 0.5) {
          errored++;
        }
      }
      nearError = errored / sampled.length;
    }
    const enough: boolean = nearProven >= Math.min(8, near.length) && near.length > 0;
    // P2-PROXY-15: a 1-2 node NEAR pool can never produce 3 confirmed nodes,
    // so the healthy threshold scales down to the pool size. Without this the
    // stage latched in `reserve-probing` forever on tiny pools.
    const minHealthy: number = Math.min(3, near.length);
    if (near.length === 0 || (enough && confirmedNear < minHealthy)) {
      this.stage = 'reserve-probing';
      this.nearRecoveredAt = 0;
    } else if (this.stage === 'reserve-probing') {
      if (confirmedNear >= minHealthy && (sampled.length === 0 || nearError <= 0.5)) {
        if (this.nearRecoveredAt === 0) {
          this.nearRecoveredAt = this.now();
        }
        if (this.now() - this.nearRecoveredAt >= this.policy.restoreWaitSec) {
          this.stage = 'near-only';
          this.nearRecoveredAt = 0;
        }
      } else {
        this.nearRecoveredAt = 0;
      }
    }
    return this.stage;
  }

  // --------------------------------------------------------------------------
  // scoring
  // --------------------------------------------------------------------------

  /** No cached RTT may substitute for the current race. Unseen routes get a one-sample prior. */
  liveRouteCost(name: string, delay: number, stats: NodeHealthStats | null = this.computeStats(name)): number {
    if (!Number.isFinite(delay) || delay <= 0) { return Number.MAX_SAFE_INTEGER; }
    return evaluateRouteScore(this.scoreWeights, delay, stats?.successRate ?? 1,
      stats?.jitter ?? 0, stats?.ewmaFail ?? 0, stats?.hostEwmaFail ?? 0,
      Math.max(1, stats?.samples ?? 0), this.policy.minSamples).cost;
  }

  /** Exact composite stats / score for one node, or null with no samples. */
  computeStats(nodeName: string): NodeHealthStats | null {
    const allRows: Array<StickySample> | undefined = this.history.get(nodeName);
    if (allRows === undefined || allRows.length === 0) {
      return null;
    }
    const cutoff: number = this.now() - this.policy.windowSec;
    const delays: Array<number> = [];
    let total: number = 0;
    let firstAt: number = 0;
    let lastAt: number = 0;
    let lastDelay: number | null = null;
    for (const row of allRows) {
      if (row.at < cutoff) {
        continue;
      }
      if (total === 0) {
        firstAt = row.at;
      }
      lastAt = row.at;
      lastDelay = row.delayMs;
      total++;
      if (row.delayMs !== null) {
        delays.push(row.delayMs);
      }
    }
    if (total === 0) {
      return null;
    }
    delays.sort((a: number, b: number): number => a - b);

    const ok: number = delays.length;
    const median: number | null = this.percentile(delays, 0.5);
    const p90: number | null = this.percentile(delays, 0.90);
    let jitter: number | null = null;
    if (median !== null && p90 !== null) {
      // A large RTT decrease is also variability. A one-sided spread penalizes
      // the more stable route when verification converges to the same RTT.
      const p10: number = this.percentile(delays, 0.10) ?? median;
      jitter = Math.max(p90 - median, median - p10, 0);
    }
    const adjustedSuccess: number = (ok + 2.0) / (total + 4.0);
    const successRate: number = ok / total;

    const node: StickyNodeState | undefined = this.nodeState.get(nodeName);
    const ewma: number = node !== undefined ? node.ewmaFail : 0;
    const failStreak: number = node !== undefined ? node.failStreak : 0;

    const host: string = this.hostFor(nodeName);
    const hostRep: StickyHostState | undefined = this.hostState.get(host);
    const hostEwma: number = hostRep !== undefined ? hostRep.ewmaFail : 0;

    const evaluation: RouteScoreBreakdown = evaluateRouteScore(this.scoreWeights, median ?? 0,
      successRate, jitter ?? 0, ewma, hostEwma, total, this.policy.minSamples);

    const stats: NodeHealthStats = {
      name: nodeName,
      samples: total,
      ok: ok,
      successRate: successRate,
      adjustedSuccess: adjustedSuccess,
      median: median,
      p90: p90,
      maxDelay: ok > 0 ? delays[ok - 1] : null,
      jitter: jitter,
      firstAt: firstAt,
      lastAt: lastAt,
      spanSec: Math.max(lastAt - firstAt, 0),
      lastDelay: lastDelay,
      ewmaFail: ewma,
      failStreak: failStreak,
      samplePenalty: evaluation.samplePenalty,
      failPenalty: evaluation.failPenalty,
      jitterPenalty: evaluation.jitterPenalty,
      ewmaPenalty: evaluation.ewmaPenalty,
      host: host,
      provider: this.providerFor(nodeName),
      hostEwmaFail: hostEwma,
      hostPenalty: evaluation.hostPenalty,
      score: evaluation.cost,
      quality: evaluation.quality
    };
    return stats;
  }

  /**
   * Record one probe result. `-2` (controller offline) is not a node failure
   * and is ignored, exactly like `record()` in the router daemon.
   */
  recordProbe(nodeName: string, delayMs: number): void {
    this.recordProbeWithHostPolicy(nodeName, delayMs, true);
  }

  /**
   * Record a CHAIN-ONLY probe sample (silent pool screening / background
   * candidate probes): the node history + EWMA are updated, but the shared
   * front-host reputation is left untouched. A 2-hop chain failure is not
   * proof that the shared airport front is bad — the same attribution
   * protection the fast-boot race uses.
   */
  recordChainProbe(nodeName: string, delayMs: number): void {
    this.recordProbeWithHostPolicy(nodeName, delayMs, false);
  }

  /**
   * `recordProbe` with control over the shared front-host EWMA.
   *
   * `penaliseHost === false` is the 1-hop/2-hop attribution protection: the
   * chain failure still counts against the node (history + node EWMA), but
   * the shared front host is spared because its own 1-hop probe succeeded.
   * On a SUCCESS the host always gets the positive update (decay/lastOkAt),
   * which is safe and keeps the host reputation honest.
   */
  private recordProbeWithHostPolicy(nodeName: string, delayMs: number, penaliseHost: boolean): void {
    if (delayMs === STICKY_PROBE_OFFLINE) {
      return;
    }
    // A real sample (success or failure) changed the latest-delay view.
    this.delayRevision++;
    const atSec: number = this.now();
    const success: boolean = this.isSuccess(delayMs);
    const rows: Array<StickySample> = this.recent(nodeName);
    const sample: StickySample = {
      at: atSec,
      delayMs: success ? delayMs : null
    };
    rows.push(sample);
    const start: number = Math.max(rows.length - this.historySampleLimit(), 0);
    if (this.reserveMapSlot(this.history, nodeName, STICKY_MAX_TRACKED_NODES,
      this.active !== null ? this.active : '')) {
      this.history.set(nodeName, rows.slice(start));
    }

    this.updateNodeReputation(nodeName, success, atSec);
    // Remember the ACTIVE route for the NEXT cold start. A standby /
    // warm-reserve / candidate probe proves a node exists, not that it is the
    // route this device actually uses, so only the observed active qualifies.
    // A failure proves the opposite: evict the route from the fast pack so a
    // dead remembered node cannot occupy a head-start slot on the next boot.
    if (success) {
      if (this.active !== null && this.active === nodeName) {
        this.promoteLastGood(nodeName);
      }
    } else {
      this.demoteLastGood(nodeName);
    }
    if (success || penaliseHost) {
      this.updateHostReputation(this.hostFor(nodeName), success, atSec);
    }
  }

  private updateNodeReputation(nodeName: string, success: boolean, atSec: number): void {
    if (!this.reserveMapSlot(this.nodeState, nodeName, STICKY_MAX_TRACKED_NODES,
      this.active !== null ? this.active : '')) {
      return;
    }
    let state: StickyNodeState | undefined = this.nodeState.get(nodeName);
    if (state === undefined) {
      state = { ewmaFail: 0, failStreak: 0, lastFailureAt: 0 };
    }
    if (success) {
      state.failStreak = 0;
      state.ewmaFail = state.ewmaFail * 0.90;
      if (state.ewmaFail < 0.01) {
        state.ewmaFail = 0;
      }
      this.backoffUntil.delete(nodeName);
    } else {
      state.failStreak = state.failStreak + 1;
      state.ewmaFail = Math.min(state.ewmaFail * 0.82 + 0.18, 1.0);
      state.lastFailureAt = atSec;
      this.reserveMapSlot(this.backoffUntil, nodeName, STICKY_MAX_TRACKED_NODES,
        this.active !== null ? this.active : '');
      if (this.backoffUntil.has(nodeName) || this.backoffUntil.size < STICKY_MAX_TRACKED_NODES) {
        this.backoffUntil.set(nodeName, atSec + this.backoffSecondsFor(state.failStreak));
      }
    }
    this.nodeState.set(nodeName, state);
  }

  private updateHostReputation(host: string, success: boolean, atSec: number): void {
    if (host === 'unknown') {
      return;
    }
    let state: StickyHostState | undefined = this.hostState.get(host);
    if (state === undefined) {
      state = { ewmaFail: 0, failStreak: 0, lastFailureAt: 0, lastProbeAt: 0, lastOkAt: 0 };
    }
    state.lastProbeAt = atSec;
    if (success) {
      state.failStreak = 0;
      state.ewmaFail = state.ewmaFail * 0.85;
      if (state.ewmaFail < 0.01) {
        state.ewmaFail = 0;
      }
      state.lastOkAt = atSec;
    } else {
      state.failStreak = state.failStreak + 1;
      state.ewmaFail = Math.min(state.ewmaFail * 0.75 + 0.25, 1.0);
      state.lastFailureAt = atSec;
    }
    if (!this.reserveMapSlot(this.hostState, host, STICKY_MAX_TRACKED_HOSTS)) {
      return;
    }
    this.hostState.set(host, state);
  }

  // --------------------------------------------------------------------------
  // probing
  // --------------------------------------------------------------------------

  /**
   * One dual-URL round. The probe phase alternates PRIMARY/SECONDARY every
   * call. A primary `-1` immediately retries the other URL; a primary `-2`
   * (controller offline) is returned as-is. Offline is never synthesised.
   */
  async checkRouteDualUrl(nodeName: string, probeFn: StickyProbeFn): Promise<number> {
    const stats: NodeHealthStats | null = this.computeStats(nodeName);
    const good: number = stats !== null && stats.median !== null ? stats.median : this.policy.defaultMedianMs;
    let budget: number = Math.round(good * 3 + 1000);
    budget = Math.max(budget, this.policy.probeMinBudgetMs);
    budget = Math.min(budget, this.policy.probeMaxBudgetMs);

    const firstIsPrimary: boolean = (this.probePhase % 2) === 0;
    const first: string = firstIsPrimary ? this.policy.primaryUrl : this.policy.secondaryUrl;
    const second: string = firstIsPrimary ? this.policy.secondaryUrl : this.policy.primaryUrl;

    let result: number;
    const firstResult: number = await probeFn(nodeName, first, budget);
    if (firstResult === STICKY_PROBE_OFFLINE) {
      result = STICKY_PROBE_OFFLINE;
    } else if (!this.isSuccess(firstResult)) {
      result = await probeFn(nodeName, second, budget);
    } else {
      result = firstResult;
    }
    this.probePhase = this.probePhase === 0 ? 1 : 0;
    return result;
  }

  /**
   * Multi-probe candidate verification: proven candidates need 2/3,
   * unproven candidates need 3/3. Healthy upgrades can pin all rounds to the
   * primary URL so RTTs stay comparable; emergency recovery may alternate
   * endpoints to avoid treating a single-origin outage as a dead node.
   */
  async verifyCandidate(nodeName: string, probeFn: StickyProbeFn,
    sameUrlOnly: boolean = false): Promise<CandidateVerifyResult> {
    const stats: NodeHealthStats | null = this.computeStats(nodeName);
    const proven: boolean = stats !== null && stats.samples >= this.policy.candidateMinSamples &&
      stats.successRate >= this.policy.candidateMinSuccess;
    const required: number = proven ? this.policy.candidateVerifyRequired : this.policy.candidateVerifyProbes;
    const results: Array<number> = [];
    let successes: number = 0;
    let failures: number = 0;

    for (let index = 0; index < this.policy.candidateVerifyProbes; index++) {
      const url: string = sameUrlOnly || (index % 2) === 0
        ? this.policy.primaryUrl : this.policy.secondaryUrl;
      const value: number = await probeFn(nodeName, url, this.policy.verifyProbeBudgetMs);
      // Chain-only probe: never poison the shared front-host EWMA.
      this.recordProbeWithHostPolicy(nodeName, value, false);
      results.push(value);
      if (this.isSuccess(value)) {
        successes++;
      } else {
        failures++;
      }
      if (successes >= required) {
        break;
      }
      if (failures > this.policy.candidateVerifyProbes - required) {
        break;
      }
    }

    const verify: CandidateVerifyResult = {
      nodeName: nodeName,
      ok: successes >= required,
      proven: proven,
      required: required,
      probes: results.length,
      successes: successes,
      failures: failures,
      results: results
    };
    return verify;
  }

  // --------------------------------------------------------------------------
  // ranking / ordering
  // --------------------------------------------------------------------------

  /**
   * Failover order for a tier: strict candidates first, then relaxed ones.
   * Within each bucket the router sorts by
   * `[proven, same_host, same_provider, score, -last_probe_at, name]`, so a
   * proven node wins, then an independent front host, then an independent
   * provider, then the lowest composite score and the freshest sample.
   */
  orderedCandidates(tier: PoolTier, excludeNode: string): Array<string> {
    const pool: Array<string> = this.poolFor(tier);
    const statsByName: Map<string, NodeHealthStats> = new Map<string, NodeHealthStats>();
    const strict: Array<string> = [];
    const relaxed: Array<string> = [];
    for (const name of pool) {
      if (name === excludeNode) {
        continue;
      }
      const stats: NodeHealthStats | null = this.computeStats(name);
      if (stats !== null) {
        statsByName.set(name, stats);
      }
      if (this.candidateOk(name, stats)) {
        strict.push(name);
      } else {
        relaxed.push(name);
      }
    }
    const currentHost: string = this.hostFor(excludeNode);
    const currentProvider: string = this.providerFor(excludeNode);
    strict.sort((a: string, b: string): number =>
      this.compareCandidates(a, b, currentHost, currentProvider, statsByName));
    relaxed.sort((a: string, b: string): number =>
      this.compareCandidates(a, b, currentHost, currentProvider, statsByName));
    const ordered: Array<string> = [];
    for (const name of strict) {
      ordered.push(name);
    }
    for (const name of relaxed) {
      ordered.push(name);
    }
    return ordered;
  }

  private compareCandidates(a: string, b: string, currentHost: string, currentProvider: string,
    statsByName: Map<string, NodeHealthStats>): number {
    const saValue: NodeHealthStats | undefined = statsByName.get(a);
    const sbValue: NodeHealthStats | undefined = statsByName.get(b);
    const sa: NodeHealthStats | null = saValue !== undefined ? saValue : null;
    const sb: NodeHealthStats | null = sbValue !== undefined ? sbValue : null;
    const provenA: number = sa !== null && sa.samples >= this.policy.candidateMinSamples &&
      sa.successRate >= this.policy.candidateMinSuccess ? 0 : 1;
    const provenB: number = sb !== null && sb.samples >= this.policy.candidateMinSamples &&
      sb.successRate >= this.policy.candidateMinSuccess ? 0 : 1;
    if (provenA !== provenB) {
      return provenA - provenB;
    }
    const sameHostA: number = currentHost !== 'unknown' && this.hostFor(a) === currentHost ? 1 : 0;
    const sameHostB: number = currentHost !== 'unknown' && this.hostFor(b) === currentHost ? 1 : 0;
    if (sameHostA !== sameHostB) {
      return sameHostA - sameHostB;
    }
    const sameProviderA: number = currentProvider !== 'unknown' && this.providerFor(a) === currentProvider ? 1 : 0;
    const sameProviderB: number = currentProvider !== 'unknown' && this.providerFor(b) === currentProvider ? 1 : 0;
    if (sameProviderA !== sameProviderB) {
      return sameProviderA - sameProviderB;
    }
    const scoreA: number = sa !== null ? sa.score : Number.MAX_SAFE_INTEGER;
    const scoreB: number = sb !== null ? sb.score : Number.MAX_SAFE_INTEGER;
    if (scoreA !== scoreB) {
      return scoreA < scoreB ? -1 : 1;
    }
    const lastA: number = this.lastProbeAt(a);
    const lastB: number = this.lastProbeAt(b);
    if (lastA !== lastB) {
      return lastA > lastB ? -1 : 1;
    }
    if (a === b) {
      return 0;
    }
    return a < b ? -1 : 1;
  }

  private ranked(tier: PoolTier, minimum: number): Array<string> {
    const statsByName: Map<string, NodeHealthStats> = new Map<string, NodeHealthStats>();
    const out: Array<string> = [];
    for (const name of this.poolFor(tier)) {
      const stats: NodeHealthStats | null = this.computeStats(name);
      if (this.viableStats(stats, minimum)) {
        out.push(name);
        if (stats !== null) {
          statsByName.set(name, stats);
        }
      }
    }
    out.sort((a: string, b: string): number => {
      const sa: NodeHealthStats | undefined = statsByName.get(a);
      const sb: NodeHealthStats | undefined = statsByName.get(b);
      const scoreA: number = sa !== undefined ? sa.score : Number.MAX_SAFE_INTEGER;
      const scoreB: number = sb !== undefined ? sb.score : Number.MAX_SAFE_INTEGER;
      if (scoreA !== scoreB) {
        return scoreA < scoreB ? -1 : 1;
      }
      if (a === b) {
        return 0;
      }
      return a < b ? -1 : 1;
    });
    return out;
  }

  private viableStats(stats: NodeHealthStats | null, minimum: number): boolean {
    if (stats === null) {
      return false;
    }
    if (stats.samples < minimum) {
      return false;
    }
    if (stats.lastDelay === null) {
      return false;
    }
    if (stats.successRate < this.policy.viableMinSuccess) {
      return false;
    }
    if (stats.ewmaFail > this.policy.viableMaxEwmaFail) {
      return false;
    }
    return true;
  }

  private candidateOk(name: string, stats: NodeHealthStats | null): boolean {
    if (!this.topology.has(name)) {
      return false;
    }
    if (this.candidateBlocked(name)) {
      return false;
    }
    if (stats === null) {
      return true;
    }
    if (stats.samples >= this.policy.candidateMinSamples && stats.successRate < this.policy.candidateMinSuccess) {
      return false;
    }
    if (stats.samples >= this.policy.candidateMinSamples && stats.lastDelay === null) {
      return false;
    }
    if (stats.samples >= 2 && stats.successRate === 0) {
      return false;
    }
    return true;
  }

  private candidateBlocked(name: string): boolean {
    if (this.isQuarantined(name)) {
      return true;
    }
    if (this.abandonedNow(name)) {
      return true;
    }
    const state: StickyNodeState | undefined = this.nodeState.get(name);
    const ewma: number = state !== undefined ? state.ewmaFail : 0;
    if (ewma > this.policy.viableMaxEwmaFail) {
      return true;
    }
    const streak: number = state !== undefined ? state.failStreak : 0;
    if (this.isBackedOff(name) && streak >= this.policy.candidateBlockStreak) {
      return true;
    }
    return false;
  }

  // --------------------------------------------------------------------------
  // cold start
  // --------------------------------------------------------------------------

  /**
   * Fast cold-start screening. The near pool is screened first (ordered so
   * independent front hosts and providers are probed early) with bounded
   * concurrency; the far pool is only touched when every near probe failed.
   * All outcomes seed the rolling history, then the best successful node
   * becomes the observed active route.
   */
  async selectInitialBest(probeFn: StickyProbeFn, concurrency?: number): Promise<InitialPickResult> {
    const requested: number = concurrency !== undefined ? concurrency : this.policy.initialConcurrency;
    const rows: Array<InitialProbeRow> = [];

    const nearResults: Array<ScreeningResult> = await this.screenPool(PoolTier.NEAR, probeFn, requested);
    for (const result of nearResults) {
      rows.push(this.toInitialRow(result));
    }
    if (!this.hasScreenSuccess(nearResults) && this.farPool.length > 0) {
      const farResults: Array<ScreeningResult> = await this.screenPool(PoolTier.FAR, probeFn, requested);
      for (const result of farResults) {
        rows.push(this.toInitialRow(result));
      }
    }

    let best: InitialProbeRow | null = null;
    let succeeded: number = 0;
    for (const row of rows) {
      if (!row.ok) {
        continue;
      }
      succeeded++;
      if (best === null || row.score < best.score || (row.score === best.score && row.name < best.name)) {
        best = row;
      }
    }

    if (best !== null) {
      this.observeActive(best.name, best.tier);
      // A verified cold-start pick is a fresh proof of health: front of the
      // fast pack for the next boot.
      this.promoteLastGood(best.name);
      const picked: InitialPickResult = {
        selected: best.name,
        tier: best.tier,
        score: best.score,
        probed: rows.length,
        succeeded: succeeded,
        rows: rows,
        // The slow screening path has no boot waves, so it never reports a
        // slot-0 hit (that marker is fast-race telemetry only).
        slot0Hit: false
      };
      return picked;
    }
    const none: InitialPickResult = {
      selected: null,
      tier: null,
      score: 0,
      probed: rows.length,
      succeeded: 0,
      rows: rows,
      slot0Hit: false
    };
    return none;
  }

  /**
   * Fast verified boot race (`~0.5-1.5 s` on the happy path), STRICT NEAR-ONLY.
   *
   * Phase 1 (NEAR ONLY): waves 1-3 draw exclusively from the NEAR pool. The
   * race stops as soon as ANY near node succeeds — a FAR (`美国`) transit is
   * never probed, let alone selected, while a near node is alive.
   *
   * Phase 2 (FAR EMERGENCY ONLY): runs only when every NEAR wave failed (or
   * the near pool is empty) and the controller is not offline. FAR rows are
   * then raced as the last-resort emergency backup and `reserve-probing` is
   * entered by the trailing `updateStage()`.
   *
   * Wave sizing / early exit semantics: Wave 1 = 12 (manual auto-select passes
   * 24); every fallback wave is chunked to at most 12 candidates; fallback
   * waves get a 3 s budget and 600 ms grace. A wave ALSO settles
   * `graceAfterFirstMs` after its FIRST verified success regardless of how
   * many siblings are still in flight (boot: 150 ms, so a ~300 ms winner
   * settles the race at ~450 ms even when other airport probes hang).
   * `totalBudgetMs` is a HARD wall-clock cap across every phase (8000 ms by
   * default, `0` = unbounded for legacy callers): once less than 400 ms
   * remains no further wave starts, and each in-flight wave is raced against
   * the remaining time so even a misbehaving transport cannot hold the boot
   * past the deadline.
   *
   * Every probe is recorded into the rolling history as it resolves. Probes
   * still in flight when the race settles keep running quietly in the
   * background and record their samples (`getLatestDelays()` sees them) but
   * never block or reject the boot.
   *
   * `headStartMs` overrides the sibling stagger of the fast-pack head start
   * for tests (production always uses `FAST_BOOT_SLOT0_HEADSTART_MS` =
   * 250 ms). The fast-fail immediate wake and the 8000 ms hard cap are
   * unaffected.
   */
  async selectInitialBestFast(probeFn: StickyProbeFn, concurrency: number = 8,
    targetSuccesses: number = 3, graceAfterFirstMs: number = 800,
    probeBudgetMs: number = 2500,
    onProbeResult?: (nodeName: string, delayMs: number) => void,
    firstWaveSize: number = FAST_BOOT_WAVE1_SIZE,
    totalBudgetMs: number = FAST_BOOT_TOTAL_BUDGET_MS,
    headStartMs: number = FAST_BOOT_SLOT0_HEADSTART_MS): Promise<InitialPickResult> {
    const allRows: Array<InitialProbeRow> = [];
    if (this.nearPool.length === 0 && this.farPool.length === 0) {
      const empty: InitialPickResult = {
        selected: null, tier: null, score: 0, probed: 0, succeeded: 0, rows: allRows,
        slot0Hit: false
      };
      return empty;
    }
    const targets: number = Math.max(1, targetSuccesses);
    const budget: number = Math.max(1, probeBudgetMs);
    const limit: number = Math.max(1, concurrency);
    // Wall-clock deadline shared by every phase (`0` = unbounded).
    const deadlineMs: number = totalBudgetMs > 0 ? Date.now() + totalBudgetMs : 0;

    // ---- Phase 1: NEAR ONLY. Never touch FAR while any near node succeeds.
    // This is the ONLY phase allowed a slot-0 head start: the remembered
    // last-known-good route lives in the NEAR pool and Wave 1 is the boot wave.
    const nearPhase: FastWaveResult = await this.runFastBootPhase(PoolTier.NEAR, probeFn,
      limit, targets, graceAfterFirstMs, budget, onProbeResult, firstWaveSize, deadlineMs, true,
      headStartMs);
    for (const row of nearPhase.rows) {
      allRows.push(row);
    }
    let succeededTotal: number = nearPhase.succeeded;
    let offline: boolean = nearPhase.offline;
    const slot0Name: string = nearPhase.slot0Name;

    // ---- Phase 1b: ONE bounded SECONDARY-URL near wave (P2-PROXY-17).
    // A primary URL can be blocked on an otherwise healthy near route; a
    // single secondary-URL pass over the first unblocked near candidates
    // avoids a needless FAR emergency fallback.
    if (succeededTotal === 0 && !offline && this.nearPool.length > 0 &&
      this.fastBootHasBudget(deadlineMs)) {
      const secondaryPhase: FastWaveResult = await this.runSecondaryNearWave(probeFn,
        limit, targets, graceAfterFirstMs, budget, onProbeResult, firstWaveSize, deadlineMs);
      for (const row of secondaryPhase.rows) {
        allRows.push(row);
      }
      succeededTotal += secondaryPhase.succeeded;
      if (secondaryPhase.offline) {
        offline = true;
      }
    }

    // ---- Phase 2: FAR EMERGENCY FALLBACK ONLY (total near outage).
    if (succeededTotal === 0 && !offline && this.farPool.length > 0 &&
      this.fastBootHasBudget(deadlineMs)) {
      const farPhase: FastWaveResult = await this.runFastBootPhase(PoolTier.FAR, probeFn,
        limit, targets, graceAfterFirstMs, budget, onProbeResult, firstWaveSize, deadlineMs, false,
        headStartMs);
      for (const row of farPhase.rows) {
        allRows.push(row);
      }
      succeededTotal += farPhase.succeeded;
    }

    let best: InitialProbeRow | null = null;
    for (const row of allRows) {
      if (!row.ok) {
        continue;
      }
      if (best === null || row.score < best.score ||
        (row.score === best.score && row.delayMs < best.delayMs) ||
        (row.score === best.score && row.delayMs === best.delayMs && row.name < best.name)) {
        best = row;
      }
    }
    if (best !== null) {
      this.observeActive(best.name, best.tier);
      // The verified boot winner is a fresh proof of health: front of the
      // fast pack for the next boot.
      this.promoteLastGood(best.name);
    }
    this.updateStage();
    if (best !== null) {
      const picked: InitialPickResult = {
        selected: best.name,
        tier: best.tier,
        score: best.score,
        probed: allRows.length,
        succeeded: succeededTotal,
        rows: allRows,
        slot0Hit: slot0Name.length > 0 && best.name === slot0Name
      };
      return picked;
    }
    const none: InitialPickResult = {
      selected: null,
      tier: null,
      score: 0,
      probed: allRows.length,
      succeeded: 0,
      rows: allRows,
      slot0Hit: false
    };
    return none;
  }

  /**
   * Run the fast-boot waves for ONE tier. Wave 1 and every fallback wave are
   * drawn from the unblocked candidates only; quarantined / backed-off nodes
   * are last-resort tail material (see `fastBootOrderForTier`). Fallback waves
   * are chunked to `FAST_BOOT_FALLBACK_WAVE_SIZE` candidates, and no wave is
   * started (or allowed to run) past the shared wall-clock deadline.
   */
  private async runFastBootPhase(tier: PoolTier, probeFn: StickyProbeFn, limit: number,
    targets: number, graceAfterFirstMs: number, budget: number,
    onProbeResult: ((nodeName: string, delayMs: number) => void) | undefined,
    firstWaveSize: number, deadlineMs: number,
    slot0HeadStartAllowed: boolean,
    headStartMs: number = FAST_BOOT_SLOT0_HEADSTART_MS): Promise<FastWaveResult> {
    const rows: Array<InitialProbeRow> = [];
    let succeeded: number = 0;
    let offline: boolean = false;
    let slot0Name: string = '';
    const ordered: Array<string> = this.fastBootOrderForTier(tier);
    if (ordered.length === 0) {
      const empty: FastWaveResult = { rows: rows, succeeded: 0, offline: false, slot0Name: slot0Name };
      return empty;
    }
    const unblockedCount: number = this.fastBootUnblockedCountForTier(tier);
    let cursor: number = 0;
    let isFirstWave: boolean = true;
    while (cursor < ordered.length) {
      // HARD total-boot budget: stop expanding instead of stacking waves.
      if (!this.fastBootHasBudget(deadlineMs)) {
        break;
      }
      const firstWave: boolean = isFirstWave;
      const fallback: boolean = !isFirstWave;
      let end: number;
      if (isFirstWave) {
        end = Math.min(Math.max(1, firstWaveSize), unblockedCount);
        isFirstWave = false;
        if (end <= cursor) {
          // Every candidate is blocked: jump straight to the last-resort tail.
          continue;
        }
      } else if (cursor < unblockedCount) {
        end = Math.min(cursor + FAST_BOOT_FALLBACK_WAVE_SIZE, unblockedCount);
      } else {
        end = Math.min(cursor + FAST_BOOT_FALLBACK_WAVE_SIZE, ordered.length);
      }
      const wave: Array<string> = ordered.slice(cursor, end);
      cursor = end;
      if (firstWave && wave.length > 0) {
        slot0Name = wave[0];
      }
      const remainingMs: number = deadlineMs > 0 ? deadlineMs - Date.now() : 0;
      const baseBudget: number = fallback ? Math.max(budget, FAST_BOOT_FALLBACK_BUDGET_MS) : budget;
      // Clamp the per-probe budget to the time actually left in the race.
      const waveBudget: number = deadlineMs > 0
        ? Math.min(baseBudget, Math.max(1, remainingMs)) : baseBudget;
      // Fast-pack head start: boot wave only (`targets === 1`), and only when
      // slot 0 actually IS a remembered last-known-good route — an unknown /
      // unverified slot 0 keeps the old full parallel wave. The first
      // `FAST_BOOT_HEADSTART_PACK_SIZE` workers then race the persisted Top-4
      // routes at `t = 0`; only the unknown tail is staggered.
      const slot0HeadStart: boolean = firstWave && slot0HeadStartAllowed && targets === 1 &&
        this.isRememberedSlot0(wave, tier);
      const result: FastWaveResult = await this.runFastWaveBounded(wave, probeFn, limit, targets,
        fallback ? FAST_BOOT_FALLBACK_GRACE_MS : Math.max(0, graceAfterFirstMs),
        waveBudget, onProbeResult, this.policy.primaryUrl, deadlineMs, slot0HeadStart, headStartMs);
      for (const row of result.rows) {
        rows.push(row);
      }
      succeeded += result.succeeded;
      if (result.offline) {
        offline = true;
      }
      if (result.succeeded > 0 || result.offline) {
        break;
      }
    }
    const phase: FastWaveResult = {
      rows: rows, succeeded: succeeded, offline: offline, slot0Name: slot0Name
    };
    return phase;
  }

  /**
   * True when `wave[0]` is a probe-verified last-known-good route of this tier
   * (resolved across a landing-prefix rename). ONLY a remembered slot 0 may
   * claim the fast-pack head start: an arbitrary / unverified slot 0 still
   * races the full parallel wave so boot is never delayed by a node with no
   * proven history.
   */
  private isRememberedSlot0(wave: Array<string>, tier: PoolTier): boolean {
    if (wave.length === 0 || this.lastGoodNodes.length === 0) {
      return false;
    }
    const pool: Array<string> = this.poolFor(tier);
    for (const remembered of this.lastGoodNodes) {
      const resolved: string = resolveLastGoodInPool(remembered, pool);
      if (resolved.length > 0 && wave[0] === resolved) {
        return true;
      }
    }
    return false;
  }

  /**
   * ONE bounded SECONDARY-URL wave over the first unblocked NEAR candidates
   * (P2-PROXY-17). Runs only when every primary-URL near wave failed and the
   * controller is not offline, so a blocked primary probe endpoint does not
   * force an unnecessary FAR (US) emergency fallback.
   */
  private async runSecondaryNearWave(probeFn: StickyProbeFn, limit: number,
    targets: number, graceAfterFirstMs: number, budget: number,
    onProbeResult: ((nodeName: string, delayMs: number) => void) | undefined,
    firstWaveSize: number, deadlineMs: number): Promise<FastWaveResult> {
    const ordered: Array<string> = this.fastBootOrderForTier(PoolTier.NEAR);
    if (ordered.length === 0) {
      const empty: FastWaveResult = { rows: [], succeeded: 0, offline: false, slot0Name: '' };
      return empty;
    }
    const unblockedCount: number = this.fastBootUnblockedCountForTier(PoolTier.NEAR);
    // One bounded fallback wave: at most 12 candidates even for the manual
    // (24-wide) pass, and never past the shared boot deadline.
    const end: number = Math.min(Math.max(1, firstWaveSize),
      Math.min(unblockedCount, FAST_BOOT_FALLBACK_WAVE_SIZE));
    const wave: Array<string> = ordered.slice(0, end);
    if (wave.length === 0) {
      const empty: FastWaveResult = { rows: [], succeeded: 0, offline: false, slot0Name: '' };
      return empty;
    }
    const remainingMs: number = deadlineMs > 0 ? deadlineMs - Date.now() : 0;
    const waveBudget: number = deadlineMs > 0
      ? Math.min(budget, Math.max(1, remainingMs)) : budget;
    return this.runFastWaveBounded(wave, probeFn, limit, targets,
      Math.max(0, graceAfterFirstMs), waveBudget, onProbeResult,
      this.policy.secondaryUrl, deadlineMs);
  }

  /**
   * Candidate ordering for one tier's fast boot race:
   *  1. the LAST-KNOWN-GOOD routes of THAT tier (the REAL probe-verified
   *     routes of the previous session, most recently verified first,
   *     resolved across a landing-prefix rename) at slots `0..k-1` — ALWAYS
   *     ahead of `this.active`, which on a cold start is just mihomo's
   *     arbitrary index-0 default (`store-selected: false`) and is routinely
   *     an unverified, dead member;
   *  2. the observed active of THAT tier, when different and unblocked;
   *  3. up to 3 proven / recently-measured-fast nodes of THAT tier;
   *  4. every remaining unblocked node in THAT tier, round-robin across
   *     providers (so one dead airport cannot monopolise Wave 1);
   *  5. blocked (quarantined / backed-off / abandoned) nodes last, so they can
   *     only ever be probed by the last-resort fallback tail.
   *
   * NEAR and FAR are never mixed in the same wave.
   */
  private fastBootOrderForTier(tier: PoolTier): Array<string> {
    const pool: Array<string> = this.poolFor(tier);
    const taken: Set<string> = new Set<string>();
    const primary: Array<string> = [];

    // 1. Probe-verified last-known-good routes FIRST, most recently verified
    //    first (up to `FAST_BOOT_TOP_GOOD_MAX`). `this.active` must never
    //    outrank them: at boot mihomo (store-selected: false) defaults every
    //    select group to index 0, so `this.active` is an arbitrary unverified
    //    member. The remembered list is NOT trusted here either — it is
    //    simply the first candidates the fail-closed race re-probes, and the
    //    leading `FAST_BOOT_HEADSTART_PACK_SIZE` of them race concurrently.
    for (const remembered of this.lastGoodNodes) {
      const resolved: string = resolveLastGoodInPool(remembered, pool);
      if (resolved.length > 0 && !taken.has(resolved) && !this.candidateBlocked(resolved)) {
        primary.push(resolved);
        taken.add(resolved);
      }
    }

    // 2. The externally observed active of this tier (when different).
    const active: string | null = this.active !== null && this.active.length > 0
      ? this.active : null;
    if (active !== null && !taken.has(active) && !this.candidateBlocked(active)) {
      const meta: NodeTopologyMeta | undefined = this.topology.get(active);
      if (meta !== undefined && meta.tier === tier) {
        primary.push(active);
        taken.add(active);
      }
    }

    // 3. Proven / recently-fast front-load (max 3).
    const frontLoad: Array<string> = this.fastBootFrontLoadForTier(tier, taken);
    for (const name of frontLoad) {
      primary.push(name);
    }

    // 4. Airport-diverse round-robin for the rest of Wave 1.
    const diverse: Array<string> = this.diverseProviderOrder(pool, taken);
    for (const name of diverse) {
      primary.push(name);
    }

    // Remaining names were all blocked above: last-resort fallback material.
    const fallback: Array<string> = [];
    for (const name of pool) {
      if (!taken.has(name)) {
        fallback.push(name);
      }
    }
    return primary.concat(fallback);
  }

  /**
   * Up to `FAST_BOOT_FRONT_LOAD_MAX` proven / recently-measured-fast candidates
   * for Wave 1 of one tier. "Proven" keeps the router's sample + success gate;
   * the remaining slots are filled by the latest positive measurement so a
   * node that was fast minutes ago is re-verified immediately instead of after
   * a dozen unknown candidates. Emitted names are added to `taken`.
   */
  private fastBootFrontLoadForTier(tier: PoolTier, taken: Set<string>): Array<string> {
    const pool: Array<string> = this.poolFor(tier);
    const out: Array<string> = [];
    const proven: Array<string> = [];
    const scores: Map<string, number> = new Map<string, number>();
    const statsByName: Map<string, NodeHealthStats> = new Map<string, NodeHealthStats>();
    for (const name of pool) {
      if (taken.has(name) || this.candidateBlocked(name)) {
        continue;
      }
      const stats: NodeHealthStats | null = this.computeStats(name);
      if (stats !== null) {
        statsByName.set(name, stats);
      }
      if (stats !== null && stats.samples >= this.policy.candidateMinSamples &&
        stats.successRate >= this.policy.candidateMinSuccess && stats.lastDelay !== null) {
        proven.push(name);
        scores.set(name, stats.score);
      }
    }
    proven.sort((a: string, b: string): number => {
      const sa: number | undefined = scores.get(a);
      const sb: number | undefined = scores.get(b);
      const va: number = sa !== undefined ? sa : Number.MAX_SAFE_INTEGER;
      const vb: number = sb !== undefined ? sb : Number.MAX_SAFE_INTEGER;
      if (va !== vb) {
        return va - vb;
      }
      return a < b ? -1 : (a > b ? 1 : 0);
    });
    for (const name of proven) {
      if (out.length >= FAST_BOOT_FRONT_LOAD_MAX) {
        break;
      }
      out.push(name);
      taken.add(name);
    }
    if (out.length >= FAST_BOOT_FRONT_LOAD_MAX) {
      return out;
    }
    // Fill with the fastest recent positive measurement (not yet proven).
    const measured: Array<string> = [];
    const lastDelays: Map<string, number> = new Map<string, number>();
    for (const name of pool) {
      if (taken.has(name) || this.candidateBlocked(name)) {
        continue;
      }
      const cached: NodeHealthStats | undefined = statsByName.get(name);
      const stats: NodeHealthStats | null = cached !== undefined ? cached : this.computeStats(name);
      const lastDelay: number | null = stats !== null ? stats.lastDelay : null;
      if (lastDelay !== null && lastDelay > 0) {
        measured.push(name);
        lastDelays.set(name, lastDelay);
      }
    }
    measured.sort((a: string, b: string): number => {
      const da: number | undefined = lastDelays.get(a);
      const db: number | undefined = lastDelays.get(b);
      const va: number = da !== undefined ? da : Number.MAX_SAFE_INTEGER;
      const vb: number = db !== undefined ? db : Number.MAX_SAFE_INTEGER;
      if (va !== vb) {
        return va - vb;
      }
      return a < b ? -1 : (a > b ? 1 : 0);
    });
    for (const name of measured) {
      if (out.length >= FAST_BOOT_FRONT_LOAD_MAX) {
        break;
      }
      out.push(name);
      taken.add(name);
    }
    return out;
  }

  /** True while the shared boot deadline still allows another wave. */
  private fastBootHasBudget(deadlineMs: number): boolean {
    if (deadlineMs <= 0) {
      return true;
    }
    return deadlineMs - Date.now() > FAST_BOOT_MIN_REMAINING_MS;
  }

  /** Count of tier candidates placed before the blocked fallback. */
  private fastBootUnblockedCountForTier(tier: PoolTier): number {
    let count: number = 0;
    for (const name of this.poolFor(tier)) {
      if (!this.candidateBlocked(name)) {
        count++;
      }
    }
    return count;
  }

  /**
   * Provider round-robin ordering: one node per provider per round so a dead
   * airport can never monopolise the first wave. Names already in `taken` are
   * skipped and appended to `taken` as they are emitted.
   */
  private diverseProviderOrder(pool: Array<string>, taken: Set<string>): Array<string> {
    const byProvider: Map<string, Array<string>> = new Map<string, Array<string>>();
    const providerOrder: Array<string> = [];
    for (const name of pool) {
      if (taken.has(name) || this.candidateBlocked(name)) {
        continue;
      }
      const provider: string = this.providerFor(name);
      let list: Array<string> | undefined = byProvider.get(provider);
      if (list === undefined) {
        list = [];
        byProvider.set(provider, list);
        providerOrder.push(provider);
      }
      list.push(name);
    }
    const out: Array<string> = [];
    let round: number = 0;
    let added: boolean = true;
    while (added) {
      added = false;
      for (const provider of providerOrder) {
        const list: Array<string> | undefined = byProvider.get(provider);
        if (list !== undefined && round < list.length) {
          out.push(list[round]);
          added = true;
        }
      }
      round++;
    }
    for (const name of out) {
      taken.add(name);
    }
    return out;
  }

  /**
   * `runFastWave` with a HARD wall-clock bound. The wave normally resolves via
   * its own early-exit (settle) path; this race guarantees that even a probe
   * transport that never settles cannot hold the boot past the deadline.
   * A timed-out wave contributes no rows and is treated as "no success".
   */
  private runFastWaveBounded(wave: Array<string>, probeFn: StickyProbeFn, concurrency: number,
    targetSuccesses: number, graceAfterFirstMs: number, probeBudgetMs: number,
    onProbeResult: ((nodeName: string, delayMs: number) => void) | undefined,
    probeUrl: string, deadlineMs: number, slot0HeadStart: boolean = false,
    headStartMs: number = FAST_BOOT_SLOT0_HEADSTART_MS): Promise<FastWaveResult> {
    return new Promise<FastWaveResult>((resolve: (value: FastWaveResult) => void): void => {
      const state: FastBootWaveState = new FastBootWaveState();
      state.resolveFn = resolve;
      state.deadlineMs = deadlineMs;
      if (deadlineMs > 0) {
        const remaining: number = deadlineMs - Date.now();
        if (remaining <= 0) { this.settleFastWave(state); return; }
        state.deadlineTimer = setTimeout((): void => { this.settleFastWave(state); }, remaining);
      }
      state.wave = wave;
      state.targetSuccesses = targetSuccesses;
      state.graceAfterFirstMs = graceAfterFirstMs;
      state.workerCount = Math.max(1, Math.min(concurrency, wave.length));
      state.onProbeResult = onProbeResult !== undefined ? onProbeResult : null;
      state.slot0Name = wave.length > 0 ? wave[0] : '';
      // Fast-pack head start: ONLY a single-success boot wave with siblings to
      // stagger can claim it (defense in depth on top of the caller's
      // Wave-1/remembered-route gate).
      state.slot0HeadStart = slot0HeadStart && targetSuccesses === 1 && wave.length > 1 &&
        state.workerCount > 1;
      if (state.slot0HeadStart) {
        // The fast pack races the persisted Top-4 routes at t = 0; only the
        // remaining workers wait on ONE shared wake-up gate. It is resolved
        // by `releaseHeadStart`: the 250 ms stagger timer, the failure of
        // EVERY fast-pack probe, or a wave settle (success) — whichever
        // first.
        state.headStartPackSize = Math.min(FAST_BOOT_HEADSTART_PACK_SIZE,
          state.workerCount, wave.length);
        state.headStartPackPending = state.headStartPackSize;
        state.headStartGate = new Promise<void>((openGate: () => void): void => {
          state.releaseHeadStartFn = openGate;
        });
        state.headStartTimer = setTimeout((): void => {
          this.releaseHeadStart(state);
        }, headStartMs);
      }
      // Workers 0..packSize-1 start first and synchronously grab cursor slots
      // 0..packSize-1, so the persisted Top-4 routes are re-probed completely
      // uncontested; every later worker blocks on the gate.
      for (let worker = 0; worker < state.workerCount; worker++) {
        this.fastWaveWorker(state, probeFn, probeBudgetMs, probeUrl, worker).catch((): void => {
          // A worker rejection must never reject the boot race.
        });
      }
    });
  }

  /**
   * Open the shared tail wake-up gate of a fast-pack head start. Idempotent:
   * clears the stagger timer and resolves the gate exactly once, so a settled
   * wave can never leave a live stagger timer behind.
   */
  private releaseHeadStart(state: FastBootWaveState): void {
    if (state.headStartReleased) {
      return;
    }
    state.headStartReleased = true;
    if (state.headStartTimer !== -1) {
      clearTimeout(state.headStartTimer);
      state.headStartTimer = -1;
    }
    const releaseFn: (() => void) | null = state.releaseHeadStartFn;
    state.releaseHeadStartFn = null;
    if (releaseFn !== null) {
      releaseFn();
    }
  }

  private async fastWaveWorker(state: FastBootWaveState, probeFn: StickyProbeFn,
    probeBudgetMs: number, probeUrl: string, workerIndex: number): Promise<void> {
    const gate: Promise<void> | null = state.headStartGate;
    if (state.slot0HeadStart && gate !== null && workerIndex >= state.headStartPackSize) {
      // Tail workers wait for the fast pack's stagger window. The gate opens
      // on the stagger timer, immediately when EVERY fast-pack probe has
      // failed first, or when the wave settles — the loop below then exits
      // without probing.
      try {
        await gate;
      } catch (err) {
        // The gate never rejects; a defensive catch keeps the race alive.
      }
    }
    while (!state.settled) {
      if (state.deadlineMs > 0 && Date.now() >= state.deadlineMs) { this.settleFastWave(state); break; }
      const index: number = state.cursor;
      state.cursor = index + 1;
      if (index >= state.wave.length) {
        break;
      }
      const name: string = state.wave[index];
      let delay: number = STICKY_PROBE_FAIL;
      try {
        delay = await probeFn(name, probeUrl, probeBudgetMs);
      } catch (err) {
        delay = STICKY_PROBE_FAIL;
      }
      if (state.settled || (state.deadlineMs > 0 && Date.now() >= state.deadlineMs)) {
        this.settleFastWave(state);
        break;
      }
      if (delay === STICKY_PROBE_OFFLINE) {
        state.offline = true;
      }
      // Record immediately: even probes that finish after the race settles
      // seed the rolling history / UI latencies. These are chain-only
      // measurements, so the shared front-host EWMA stays untouched.
      this.recordProbeWithHostPolicy(name, delay, false);
      const onProbe: ((nodeName: string, delayMs: number) => void) | null = state.onProbeResult;
      if (onProbe !== null) {
        try {
          onProbe(name, delay);
        } catch (err) {
          // A UI callback must never break the race.
        }
      }
      const row: InitialProbeRow = this.toFastRow(name, delay);
      state.rows.push(row);
      if (this.isSuccess(delay)) {
        state.succeeded++;
        if (state.firstSuccessAt === 0) {
          state.firstSuccessAt = Date.now();
          state.graceTimer = setTimeout((): void => {
            this.settleFastWave(state);
          }, state.graceAfterFirstMs);
        }
        if (state.succeeded >= state.targetSuccesses) {
          this.settleFastWave(state);
          break;
        }
      } else if (state.slot0HeadStart && index < state.headStartPackSize) {
        // One fast-pack route failed / timed out. Once EVERY fast-pack probe
        // has failed, wake the gated tail immediately instead of making it
        // wait out the stagger timer.
        if (state.headStartPackPending > 0) {
          state.headStartPackPending--;
          if (state.headStartPackPending === 0) {
            this.releaseHeadStart(state);
          }
        }
      }
    }
    state.workersDone++;
    if (state.workersDone >= state.workerCount) {
      this.settleFastWave(state);
    }
  }

  /** Idempotent early-exit: snapshot the rows so far and resolve the wave. */
  private settleFastWave(state: FastBootWaveState): void {
    if (state.settled) {
      return;
    }
    state.settled = true;
    if (state.deadlineTimer !== -1) { clearTimeout(state.deadlineTimer); state.deadlineTimer = -1; }
    if (state.graceTimer !== -1) {
      clearTimeout(state.graceTimer);
      state.graceTimer = -1;
    }
    // Wake every gated sibling and cancel the head-start timer: a settled
    // wave must never leave a live timer that fires afterwards.
    this.releaseHeadStart(state);
    const result: FastWaveResult = {
      rows: state.rows.slice(0),
      succeeded: state.succeeded,
      offline: state.offline,
      slot0Name: state.slot0Name
    };
    const resolveFn: ((value: FastWaveResult) => void) | null = state.resolveFn;
    state.resolveFn = null;
    if (resolveFn !== null) {
      resolveFn(result);
    }
  }

  private toFastRow(name: string, delayMs: number): InitialProbeRow {
    const meta: NodeTopologyMeta | undefined = this.topology.get(name);
    const stats: NodeHealthStats | null = this.computeStats(name);
    const row: InitialProbeRow = {
      name: name,
      tier: meta !== undefined ? meta.tier : PoolTier.FAR,
      delayMs: delayMs,
      ok: this.isSuccess(delayMs),
      score: stats !== null ? stats.score : Number.MAX_SAFE_INTEGER
    };
    return row;
  }

  private async screenPool(tier: PoolTier, probeFn: StickyProbeFn,
    concurrency: number): Promise<Array<ScreeningResult>> {
    const order: Array<string> = this.screeningOrder(tier);
    const total: number = order.length;
    const results: Array<ScreeningResult> = [];
    if (total === 0) {
      return results;
    }
    const delays: Array<number> = [];
    for (let index = 0; index < total; index++) {
      delays.push(STICKY_PROBE_FAIL);
    }
    const limit: number = Math.max(1, Math.min(concurrency, total));
    const cursor: ScreeningCursor = { nextIndex: 0 };
    const workers: Array<Promise<void>> = [];
    for (let worker = 0; worker < limit; worker++) {
      workers.push(this.screenWorker(order, delays, cursor, probeFn));
    }
    await Promise.all(workers);

    // Record in screening order so history/EWMA updates are deterministic
    // even when probe promises resolve out of order. Screening probes are
    // chain-only: the shared front-host EWMA is never penalised here.
    for (let index = 0; index < total; index++) {
      this.recordProbeWithHostPolicy(order[index], delays[index], false);
      const result: ScreeningResult = {
        name: order[index],
        tier: tier,
        delayMs: delays[index]
      };
      results.push(result);
    }
    return results;
  }

  private async screenWorker(order: Array<string>, delays: Array<number>, cursor: ScreeningCursor,
    probeFn: StickyProbeFn): Promise<void> {
    while (true) {
      const index: number = cursor.nextIndex;
      cursor.nextIndex = index + 1;
      if (index >= order.length) {
        return;
      }
      const name: string = order[index];
      const first: number = await probeFn(name, this.policy.primaryUrl, this.policy.initialProbeBudgetMs);
      if (first === STICKY_PROBE_OFFLINE) {
        delays[index] = STICKY_PROBE_OFFLINE;
        continue;
      }
      if (this.isSuccess(first)) {
        delays[index] = first;
        continue;
      }
      delays[index] = await probeFn(name, this.policy.secondaryUrl, this.policy.initialProbeBudgetMs);
    }
  }

  /** Host diversity first, then provider diversity, then registration order. */
  private screeningOrder(tier: PoolTier): Array<string> {
    const pool: Array<string> = this.poolFor(tier);
    const out: Array<string> = [];
    const taken: Set<string> = new Set<string>();
    const hosts: Set<string> = new Set<string>();
    for (const name of pool) {
      const host: string = this.hostFor(name);
      if (!hosts.has(host)) {
        hosts.add(host);
        out.push(name);
        taken.add(name);
      }
    }
    const providers: Set<string> = new Set<string>();
    for (const name of out) {
      providers.add(this.providerFor(name));
    }
    for (const name of pool) {
      if (taken.has(name)) {
        continue;
      }
      const provider: string = this.providerFor(name);
      if (!providers.has(provider)) {
        providers.add(provider);
        out.push(name);
        taken.add(name);
      }
    }
    for (const name of pool) {
      if (!taken.has(name)) {
        out.push(name);
      }
    }
    return out;
  }

  private toInitialRow(result: ScreeningResult): InitialProbeRow {
    const stats: NodeHealthStats | null = this.computeStats(result.name);
    const row: InitialProbeRow = {
      name: result.name,
      tier: result.tier,
      delayMs: result.delayMs,
      ok: this.isSuccess(result.delayMs),
      score: stats !== null ? stats.score : Number.MAX_SAFE_INTEGER
    };
    return row;
  }

  private hasScreenSuccess(results: Array<ScreeningResult>): boolean {
    for (const result of results) {
      if (this.isSuccess(result.delayMs)) {
        return true;
      }
    }
    return false;
  }

  // --------------------------------------------------------------------------
  // active heartbeat / failover
  // --------------------------------------------------------------------------

  /**
   * One active heartbeat. A dual-URL failure increments the consecutive
   * counter; only the 3rd consecutive failure starts a verified near-first
   * failover. The emergency gap (60 s) gates the actual switch.
   *
   * `frontProbeFn` (optional) is the 1-HOP front-transit probe. When the
   * active node is a 2-hop chain (`meta.frontName !== meta.name`) and the
   * chain round fails, the front is probed once:
   *  - front OK   -> `exit_or_transit_fail`; the chain failure is recorded
   *                  WITHOUT inflating the shared front-host EWMA (a brief
   *                  Webshare exit hiccup must not poison healthy airports);
   *  - front FAIL -> `front_fail`; the normal host-penalty path runs.
   * Without `frontProbeFn` the 1-hop probe is routed through `probeFn`.
   */
  async tickActiveHealth(probeFn: StickyProbeFn, switchFn: StickySwitchFn,
    frontProbeFn?: StickyProbeFn): Promise<StickyTickDecision> {
    if (this.active === null || this.active.length === 0) {
      const noActive: StickyTickDecision = this.baseDecision(STICKY_ACTION_NO_ACTIVE, STICKY_PROBE_FAIL);
      noActive.detail = 'no observed active node';
      return noActive;
    }
    if (this.networkOffline) {
      const offline: StickyTickDecision = this.baseDecision(STICKY_ACTION_OFFLINE, STICKY_PROBE_OFFLINE);
      offline.attributionStatus = STICKY_ATTRIBUTION_OFFLINE;
      offline.detail = 'network offline (handoff); active node not probed or penalised';
      return offline;
    }
    const activeName: string = this.active;
    const delay: number = await this.checkRouteDualUrl(activeName, probeFn);

    if (delay === STICKY_PROBE_OFFLINE) {
      const offline: StickyTickDecision = this.baseDecision(STICKY_ACTION_OFFLINE, delay);
      offline.attributionStatus = STICKY_ATTRIBUTION_OFFLINE;
      offline.detail = 'controller offline; active node not penalised';
      return offline;
    }

    const twoHop: boolean = this.isTwoHopNode(activeName);
    let attribution: string = STICKY_ATTRIBUTION_OK;
    let frontDelayMs: number = 0;
    if (!this.isSuccess(delay) && twoHop) {
      const front: string = this.frontNameFor(activeName);
      const frontProbe: StickyProbeFn = frontProbeFn !== undefined ? frontProbeFn : probeFn;
      const frontDelay: number = await frontProbe(front, this.policy.primaryUrl,
        this.policy.probeMinBudgetMs);
      if (frontDelay === STICKY_PROBE_OFFLINE) {
        const offline: StickyTickDecision = this.baseDecision(STICKY_ACTION_OFFLINE, delay);
        offline.attributionStatus = STICKY_ATTRIBUTION_OFFLINE;
        offline.detail = 'front probe reports controller offline; active not penalised';
        return offline;
      }
      if (this.isSuccess(frontDelay)) {
        attribution = STICKY_ATTRIBUTION_EXIT_OR_TRANSIT_FAIL;
        frontDelayMs = frontDelay;
      } else {
        attribution = STICKY_ATTRIBUTION_FRONT_FAIL;
      }
    }

    // The exit-or-transit verdict records the chain failure for the NODE but
    // leaves the shared front-host EWMA untouched (attribution protection).
    this.recordProbeWithHostPolicy(activeName, delay,
      attribution !== STICKY_ATTRIBUTION_EXIT_OR_TRANSIT_FAIL);

    if (!this.isSuccess(delay)) {
      this.activeFailRounds = this.activeFailRounds + 1;
      if (this.activeFailRounds >= this.policy.activeFailRounds) {
        if (!this.policy.autoSwitchEnabled) {
          // STRICT FIXED IP (用户关闭了 自动切换): keep probing the active
          // node for live latency/status, but NEVER call `switchFn` — no
          // proactive upgrade and no failover jump to another node/IP.
          const fixed: StickyTickDecision =
            this.baseDecision(STICKY_ACTION_ACTIVE_FAILING, delay);
          fixed.attributionStatus = attribution;
          fixed.frontDelayMs = frontDelayMs;
          fixed.detail = 'fixed mode (自动切换 OFF): failover suppressed, keeping ' +
            activeName + ' (round=' + this.activeFailRounds.toString() + ')';
          return fixed;
        }
        const failed: StickyTickDecision =
          await this.performFailover(probeFn, switchFn, delay, this.activeFailRounds);
        failed.attributionStatus = attribution;
        failed.frontDelayMs = frontDelayMs;
        return failed;
      }
      const failing: StickyTickDecision = this.baseDecision(STICKY_ACTION_ACTIVE_FAILING, delay);
      failing.attributionStatus = attribution;
      failing.frontDelayMs = frontDelayMs;
      failing.detail = 'active probe failed round=' + this.activeFailRounds.toString() + '/' +
        this.policy.activeFailRounds.toString() + ' node=' + activeName +
        (attribution === STICKY_ATTRIBUTION_EXIT_OR_TRANSIT_FAIL
          ? ' (front 1-hop OK: exit/transit fault, front host not penalised)' : '');
      return failing;
    }

    const recovered: boolean = this.activeFailRounds > 0;
    this.activeFailRounds = 0;
    const keep: StickyTickDecision = this.baseDecision(recovered ? STICKY_ACTION_RECOVERED : STICKY_ACTION_KEEP, delay);
    keep.attributionStatus = STICKY_ATTRIBUTION_OK;
    keep.detail = 'active healthy delay=' + delay.toString() + 'ms' +
      (recovered ? ' (recovered)' : '');
    return keep;
  }

  /**
   * Warm-standby reserve probing: keep at least one diverse, PROVEN standby
   * ready so a failover never has to gamble on a cold candidate.
   *
   * Selection rules (OpenWrt v3.1 near-only parity):
   *  - `near` pool in the `near-only` stage (including a cold start with no
   *    samples); the `far` pool only during a PROVEN near outage
   *    (`reserve-probing`), and then only on every 3rd background slot;
   *  - never the active node, a quarantined node, an abandoned node or a
   *    backed-off node;
   *  - at most `hostReserveMax` nodes per shared front host may be probed in
   *    one rotation, so the reserve never concentrates on one airport;
   *  - among eligible nodes the STALEST sample wins (rotation, not hot-spot).
   *
   * Exactly ONE dual-URL probe runs per call; success seeds history/EWMA.
   * Backward-compatible single-node wrapper around `tickWarmReserveBatch`.
   */
  async tickWarmReserve(probeFn: StickyProbeFn): Promise<WarmReserveResult> {
    if (this.networkOffline) {
      return this.offlineWarmReserve();
    }
    const rows: Array<WarmReserveResult> = await this.tickWarmReserveBatch(probeFn, 1);
    if (rows.length > 0) {
      return rows[0];
    }
    let tier: PoolTier = this.warmReserveTier();
    // An empty preferred pool (fresh near-only topology, or far-only setup)
    // must not disable warm standby entirely: fall back to the other tier.
    if (this.poolFor(tier).length === 0) {
      const other: PoolTier = tier === PoolTier.NEAR ? PoolTier.FAR : PoolTier.NEAR;
      if (this.poolFor(other).length > 0) {
        tier = other;
      }
    }
    const none: WarmReserveResult = {
      nodeName: '',
      tier: tier,
      delayMs: 0,
      ok: false,
      skipped: true,
      detail: 'no eligible warm reserve candidate in ' + tier.toString() + ' pool'
    };
    return none;
  }

  /**
   * Low-load rolling probe of the candidate pool, OpenWrt v3.1 stage-aware.
   *
   * `near-only` stage: BOTH slots probe ONLY the near pool — zero FAR warming
   * even at cold start with zero confirmed near samples.
   *
   * `reserve-probing` stage (proven near outage, or an empty near pool):
   * `slot % 3 === 0` (or no near nodes at all) probes FAR; the other slots
   * keep probing NEAR so recovery is detected and `updateStage()` can promote
   * back automatically.
   *
   * Slot 1: the stalest diverse warm-standby candidate (host-capped).
   * Slot 2+: one tier-scoped round-robin explorer, skipping the active /
   * quarantined / abandoned / backed-off nodes. Every probed row is returned
   * so callers can refresh UI latencies; an offline probe stops the batch
   * immediately (nothing is recorded).
   */
  async tickWarmReserveBatch(probeFn: StickyProbeFn,
    batchSize: number = 2): Promise<Array<WarmReserveResult>> {
    const results: Array<WarmReserveResult> = [];
    if (this.networkOffline) {
      return results;
    }
    this.updateStage();
    const limit: number = Math.max(1, Math.floor(batchSize));
    const exclude: Set<string> = new Set<string>();
    for (let slot = 0; slot < limit; slot++) {
      const pick: WarmReservePick = slot === 0
        ? this.pickStandbyCandidate(exclude)
        : this.pickExplorerCandidate(exclude);
      if (pick.name.length === 0 || pick.tier === null) {
        break;
      }
      exclude.add(pick.name);
      const delay: number = await this.checkRouteDualUrl(pick.name, probeFn);
      const ok: boolean = this.isSuccess(delay);
      if (delay !== STICKY_PROBE_OFFLINE) {
        // Chain-only probe: node reputation updates, host EWMA is spared.
        this.recordProbeWithHostPolicy(pick.name, delay, false);
      }
      const row: WarmReserveResult = {
        nodeName: pick.name,
        tier: pick.tier,
        delayMs: delay,
        ok: ok,
        skipped: false,
        detail: 'warm reserve ' + (ok ? 'proven ' : 'probe failed ') + pick.name +
          (ok ? ' delay=' + delay.toString() + 'ms' : '')
      };
      results.push(row);
      if (delay === STICKY_PROBE_OFFLINE) {
        break;
      }
    }
    this.warmSlotCount++;
    return results;
  }

  private offlineWarmReserve(): WarmReserveResult {
    const offline: WarmReserveResult = {
      nodeName: '',
      tier: null,
      delayMs: STICKY_PROBE_OFFLINE,
      ok: false,
      skipped: true,
      detail: 'network offline; warm reserve probing skipped'
    };
    return offline;
  }

  /** Slot 1: stalest diverse standby from the preferred tier. */
  private pickStandbyCandidate(exclude: Set<string>): WarmReservePick {
    let tier: PoolTier = this.warmReserveTier();
    if (this.poolFor(tier).length === 0) {
      const other: PoolTier = tier === PoolTier.NEAR ? PoolTier.FAR : PoolTier.NEAR;
      if (this.poolFor(other).length > 0) {
        tier = other;
      }
    }
    const pool: Array<string> = this.poolFor(tier);
    // Warm nodes already held per shared front host (a recent sample inside
    // the rolling window). A host that already holds `hostReserveMax` warm
    // reserves is capped: no further node from that host may become a reserve
    // until one of its samples ages out. This keeps the standby set diverse
    // instead of collapsing onto one airport's servers.
    const warmHosts: Map<string, number> = new Map<string, number>();
    for (const name of pool) {
      if (name === this.active || exclude.has(name) || !this.hasRecentSample(name)) {
        continue;
      }
      const warmHost: string = this.hostFor(name);
      const warmCount: number = warmHosts.has(warmHost) ? warmHosts.get(warmHost)! : 0;
      warmHosts.set(warmHost, warmCount + 1);
    }
    let candidate: string = '';
    let candidateLast: number = Number.MAX_SAFE_INTEGER;
    for (let offset = 0; offset < pool.length; offset++) {
      const index: number = (this.warmReserveCursor + offset) % pool.length;
      const name: string = pool[index];
      if (name === this.active || exclude.has(name)) {
        continue;
      }
      // Quarantined / abandoned / backed-off / EWMA-poisoned nodes are out.
      if (this.candidateBlocked(name)) {
        continue;
      }
      const host: string = this.hostFor(name);
      const held: number = warmHosts.has(host) ? warmHosts.get(host)! : 0;
      if (host !== 'unknown' && held >= this.policy.hostReserveMax) {
        continue;
      }
      // Stalest sample wins (a never-probed node is stalest of all); ties
      // break on the rotated scan order so consecutive calls spread out.
      const last: number = this.lastProbeAt(name);
      if (candidate.length === 0 || last < candidateLast) {
        candidate = name;
        candidateLast = last;
      }
    }
    if (candidate.length > 0) {
      // Rotate the cursor past the probed node so consecutive calls spread out.
      this.warmReserveCursor = (this.warmReserveCursor + 1) % Math.max(pool.length, 1);
    }
    const pick: WarmReservePick = {
      name: candidate,
      tier: candidate.length > 0 ? tier : null
    };
    return pick;
  }

  /**
   * Slot 2+: round-robin explorer scoped to the stage-selected tier. In
   * `near-only` this can never emit a FAR node; in `reserve-probing` the
   * `slot % 3` interleave decides whether this call explores FAR or keeps
   * probing NEAR for recovery.
   */
  private pickExplorerCandidate(exclude: Set<string>): WarmReservePick {
    const tier: PoolTier = this.warmReserveTier();
    const pool: Array<string> = this.poolFor(tier);
    let candidate: string = '';
    let candidateTier: PoolTier | null = null;
    for (let offset = 0; offset < pool.length; offset++) {
      const index: number = (this.warmExplorerCursor + offset) % pool.length;
      const name: string = pool[index];
      if (name === this.active || exclude.has(name)) {
        continue;
      }
      if (this.candidateBlocked(name)) {
        continue;
      }
      const meta: NodeTopologyMeta | undefined = this.topology.get(name);
      if (meta === undefined) {
        continue;
      }
      candidate = name;
      candidateTier = meta.tier;
      this.warmExplorerCursor = (index + 1) % Math.max(pool.length, 1);
      break;
    }
    const pick: WarmReservePick = { name: candidate, tier: candidateTier };
    return pick;
  }

  /**
   * Monotonic revision of the data behind `getLatestDelays()`. Incremented on
   * every recorded probe and every topology re-registration; never reset. A
   * consumer that caches a derived map can compare this counter instead of
   * diffing the whole latest-delay map.
   */
  getDelayRevision(): number {
    return this.delayRevision;
  }

  /**
   * Latest recorded probe delay per node (ms), for UI latency sync after
   * background probes. A node whose last sample failed maps to -1; nodes with
   * no recorded sample are omitted.
   */
  getLatestDelays(): Map<string, number> {
    const out: Map<string, number> = new Map<string, number>();
    const names: Array<string> = [];
    this.topology.forEach((meta: NodeTopologyMeta, name: string): void => {
      names.push(name);
    });
    names.sort();
    for (const name of names) {
      const rows: Array<StickySample> | undefined = this.history.get(name);
      if (rows === undefined || rows.length === 0) {
        continue;
      }
      const last: StickySample = rows[rows.length - 1];
      out.set(name, last.delayMs !== null ? last.delayMs : STICKY_PROBE_FAIL);
    }
    return out;
  }

  /**
   * Stage-aware warm-reserve tier (OpenWrt `background` region selection):
   *  - `near-only` (the normal state, including a cold start with ZERO
   *    confirmed near samples): ALWAYS near.
   *  - `reserve-probing`: FAR only on `slot % 3 === 0` or when the near pool
   *    is empty; the other slots keep probing NEAR so recovery is detected.
   */
  private warmReserveTier(): PoolTier {
    const nearOnly: boolean = this.stage === 'near-only';
    const testFar: boolean = !nearOnly &&
      (this.nearPool.length === 0 || this.warmSlotCount % 3 === 0);
    if (testFar && this.farPool.length > 0) {
      return PoolTier.FAR;
    }
    if (this.nearPool.length > 0) {
      return PoolTier.NEAR;
    }
    return PoolTier.FAR;
  }

  /** True when the node is a 2-hop chain (front transit differs from exit). */
  private isTwoHopNode(nodeName: string): boolean {
    const meta: NodeTopologyMeta | undefined = this.topology.get(nodeName);
    return meta !== undefined && meta.frontName.length > 0 && meta.frontName !== meta.name;
  }

  private frontNameFor(nodeName: string): string {
    const meta: NodeTopologyMeta | undefined = this.topology.get(nodeName);
    if (meta !== undefined && meta.frontName.length > 0) {
      return meta.frontName;
    }
    return nodeName;
  }

  private async performFailover(probeFn: StickyProbeFn, switchFn: StickySwitchFn,
    delayMs: number, triggerRounds: number): Promise<StickyTickDecision> {
    const failedActive: string = this.active !== null ? this.active : '';
    const tried: Array<string> = [];
    let verified: string = '';
    let verifiedTier: PoolTier | null = null;
    // P1-6: hard budget for ONE failover pass — never scan a 60-chain pool of
    // dead candidates sequentially for minutes. `Date.now()` (wall clock, not
    // the injectable seconds clock) is the real elapsed cost being bounded.
    const failoverStartedAt: number = Date.now();
    const budgetSpent = (): boolean => Date.now() - failoverStartedAt >= FAILOVER_MAX_WALL_MS;
    const outOfBudget = (): boolean => tried.length >= FAILOVER_MAX_CANDIDATES || budgetSpent();

    const nearCandidates: Array<string> = this.orderedCandidates(PoolTier.NEAR, failedActive);
    for (const name of nearCandidates) {
      if (outOfBudget()) {
        break;
      }
      if (!this.switchAllowed(true)) {
        return this.failoverDeferred(delayMs, triggerRounds, tried.length);
      }
      const result: CandidateVerifyResult = await this.verifyCandidate(name, probeFn);
      tried.push(name);
      if (result.ok) {
        verified = name;
        verifiedTier = PoolTier.NEAR;
        break;
      }
    }

    if (verified.length === 0 && !outOfBudget()) {
      const farCandidates: Array<string> = this.orderedCandidates(PoolTier.FAR, failedActive);
      for (const name of farCandidates) {
        if (outOfBudget()) {
          break;
        }
        if (!this.switchAllowed(true)) {
          return this.failoverDeferred(delayMs, triggerRounds, tried.length);
        }
        const result: CandidateVerifyResult = await this.verifyCandidate(name, probeFn);
        tried.push(name);
        if (result.ok) {
          verified = name;
          verifiedTier = PoolTier.FAR;
          break;
        }
      }
    }

    if (verified.length === 0 || verifiedTier === null) {
      const exhausted: StickyTickDecision = this.baseDecision(STICKY_ACTION_FAILOVER_EXHAUSTED, delayMs);
      exhausted.failRounds = triggerRounds;
      exhausted.candidatesTried = tried.length;
      exhausted.isEmergencyFailover = true;
      exhausted.detail = 'failover exhausted: no verified candidate, staying on ' + failedActive +
        (outOfBudget() ? ' (candidate/wall budget reached)' : '');
      return exhausted;
    }

    const reason: string = verifiedTier === PoolTier.NEAR
      ? 'active failed 3 consecutive rounds; verified nearby replacement'
      : 'nearby checks failed; verified remote replacement';
    const switched: boolean = await switchFn(verified, verifiedTier, reason);
    if (!switched) {
      const failed: StickyTickDecision = this.baseDecision(STICKY_ACTION_SWITCH_FAILED, delayMs);
      failed.failRounds = triggerRounds;
      failed.candidatesTried = tried.length;
      failed.reason = reason;
      failed.isEmergencyFailover = true;
      failed.detail = 'switch callback rejected candidate=' + verified;
      return failed;
    }

    const candidateStats: NodeHealthStats | null = this.computeStats(verified);
    this.applySwitch(verified, verifiedTier, true);
    const decision: StickyTickDecision = this.baseDecision(STICKY_ACTION_FAILOVER_SWITCHED, delayMs);
    // `baseDecision` reads `this.active`, which `applySwitch` just moved to the
    // verified REPLACEMENT. A failover decision is ABOUT the route that failed
    // (its `delayMs` is that route's failed probe), so report the failed route
    // as `active`; ProxyManager uses it to zero the dead route's stale sample.
    decision.active = failedActive;
    decision.failRounds = triggerRounds;
    decision.switched = true;
    decision.switchedTo = verified;
    decision.switchedTier = verifiedTier;
    decision.reason = reason;
    decision.candidatesTried = tried.length;
    decision.candidateScore = candidateStats !== null ? candidateStats.score : 0;
    // Dead-node failover: the ONLY path allowed to flush live connections.
    decision.isEmergencyFailover = true;
    decision.detail = 'SWITCH ' + failedActive + ' -> ' + verified + ' tier=' + verifiedTier +
      ' reason=' + reason;
    return decision;
  }

  private failoverDeferred(delayMs: number, triggerRounds: number, tried: number): StickyTickDecision {
    const deferred: StickyTickDecision = this.baseDecision(STICKY_ACTION_FAILOVER_DEFERRED, delayMs);
    deferred.failRounds = triggerRounds;
    deferred.candidatesTried = tried;
    deferred.isEmergencyFailover = true;
    const elapsed: number = this.now() - this.lastSwitchAt;
    deferred.detail = 'switch deferred: emergency gap remaining=' +
      Math.max(this.policy.emergencyMinGapSec - elapsed, 0).toString() + 's';
    return deferred;
  }

  // --------------------------------------------------------------------------
  // promotion / conservative proactive switching
  // --------------------------------------------------------------------------

  /**
   * Far -> near promotion and seamless proactive switching.
   *
   * Two proactive paths are allowed, both guarded by `proactiveCooldownSec`,
   * verified with `verifyCandidate` and skipping quarantined / abandoned /
   * failing nodes:
   *  1. degraded active (median >= 280 ms or success < 0.85): a proven,
   *     independent-host candidate with >= 60 ms AND >= 20% advantage;
   *  2. healthy active: a proven candidate with >= 2 samples, success
   *     >= 0.85 and a >= 80 ms AND >= 25% advantage (fast upgrade).
   *
   * A DRAMATIC fast upgrade (>= 150 ms AND >= 40% median RTT advantage)
   * uses the accelerated `min(proactiveCooldownSec, 60 s)` gate instead of the
   * full proactive cooldown, so a user-visible latency collapse is adopted
   * within a minute while the emergency gap (§30 s) still prevents thrash.
   *
   * A FAR -> NEAR promotion is evaluated FIRST whenever the active tier is
   * FAR, and only waits for `emergencyMinGapSec` (never the full proactive
   * cooldown), so the phone returns to a recovered HK/JP/SG transit quickly.
   * Proactive switches never drop live connections (`isEmergencyFailover`
   * stays false).
   */
  async evaluateProactiveOrPromote(probeFn: StickyProbeFn,
    switchFn: StickySwitchFn): Promise<StickyTickDecision> {
    if (this.active === null || this.active.length === 0) {
      const noActive: StickyTickDecision = this.baseDecision(STICKY_ACTION_NO_ACTIVE, STICKY_PROBE_FAIL);
      noActive.detail = 'no observed active node';
      return noActive;
    }
    if (!this.policy.proactiveEnabled || !this.policy.autoSwitchEnabled) {
      // User turned the 自动切换 switch OFF: strict fixed IP. Proactive
      // upgrades are muted here and emergency failover is gated in
      // `tickActiveHealth`, so NO automatic switch path remains.
      const disabled: StickyTickDecision =
        this.baseDecision(STICKY_ACTION_SKIPPED, STICKY_PROBE_FAIL);
      disabled.detail = this.policy.autoSwitchEnabled
        ? 'proactive switching disabled by user'
        : 'fixed mode (自动切换 OFF): proactive switching suppressed';
      return disabled;
    }
    if (this.activeFailRounds > 0) {
      const skipped: StickyTickDecision = this.baseDecision(STICKY_ACTION_SKIPPED, STICKY_PROBE_FAIL);
      skipped.detail = 'active is failing; proactive switching suppressed';
      return skipped;
    }

    const activeName: string = this.active;
    let candidate: string = '';
    let candidateTier: PoolTier | null = null;
    let reason: string = '';
    let promotion: boolean = false;

    if (this.activeTier === PoolTier.FAR) {
      candidate = this.findPromotionCandidate();
      if (candidate.length > 0) {
        candidateTier = PoolTier.NEAR;
        reason = 'stable nearby connection recovered';
        promotion = true;
      }
    }
    if (candidate.length === 0) {
      candidate = this.findProactiveCandidate();
      if (candidate.length > 0) {
        candidateTier = this.activeTier;
        reason = 'sustained median RTT advantage';
      }
    }
    if (candidate.length === 0) {
      candidate = this.findFastUpgradeCandidate();
      if (candidate.length > 0) {
        candidateTier = this.activeTier;
        reason = 'significantly faster proven candidate';
      }
    }

    if (candidate.length === 0 || candidateTier === null) {
      const none: StickyTickDecision = this.baseDecision(STICKY_ACTION_NO_CANDIDATE, STICKY_PROBE_FAIL);
      none.detail = 'no candidate satisfies the promotion/proactive gates';
      return none;
    }

    // Dramatic-upgrade detection uses the PRE-verification stats: the gate is
    // about the advantage that motivated this pass. `verifyCandidate()` still
    // runs its full multi-probe confirmation below and can veto the switch.
    let dramaticUpgrade: boolean = false;
    if (!promotion) {
      const gateCurrent: NodeHealthStats | null = this.computeStats(activeName);
      const gateCandidate: NodeHealthStats | null = this.computeStats(candidate);
      if (gateCurrent !== null && gateCandidate !== null) {
        dramaticUpgrade = this.isDramaticUpgrade(gateCurrent, gateCandidate);
      }
    }

    if (!this.promotionSwitchAllowed(promotion, dramaticUpgrade)) {
      const deferred: StickyTickDecision = this.baseDecision(STICKY_ACTION_PROACTIVE_DEFERRED, STICKY_PROBE_FAIL);
      const elapsed: number = this.now() - this.lastSwitchAt;
      const gateSec: number = this.proactiveGateSec(promotion, dramaticUpgrade);
      deferred.reason = reason;
      deferred.detail = 'switch deferred: cooldown remaining=' +
        Math.max(gateSec - elapsed, 0).toString() + 's';
      return deferred;
    }

    // Promotion keeps its single fresh probe; proactive upgrades are verified
    // with the multi-probe candidate gate (one lucky probe is never enough).
    let probe: number = 0;
    if (promotion) {
      probe = await probeFn(candidate, this.policy.primaryUrl, this.policy.promoteProbeBudgetMs);
      this.recordProbe(candidate, probe);
      if (!this.isSuccess(probe)) {
        const unproven: StickyTickDecision = this.baseDecision(STICKY_ACTION_PROACTIVE_UNPROVEN, probe);
        unproven.candidatesTried = 1;
        unproven.reason = reason;
        unproven.detail = 'candidate failed the pre-switch probe candidate=' + candidate;
        return unproven;
      }
    } else {
      const verify: CandidateVerifyResult = await this.verifyCandidate(candidate, probeFn, true);
      if (!verify.ok) {
        const lastProbe: number = verify.results.length > 0
          ? verify.results[verify.results.length - 1] : STICKY_PROBE_FAIL;
        const unproven: StickyTickDecision =
          this.baseDecision(STICKY_ACTION_PROACTIVE_UNPROVEN, lastProbe);
        unproven.candidatesTried = 1;
        unproven.reason = reason;
        unproven.detail = 'candidate failed verification (' + verify.successes.toString() + '/' +
          verify.probes.toString() + ', required ' + verify.required.toString() + ') candidate=' + candidate;
        return unproven;
      }
      probe = verify.results.length > 0 ? verify.results[verify.results.length - 1] : 0;
    }

    const currentStats: NodeHealthStats | null = this.computeStats(activeName);
    const candidateStats: NodeHealthStats | null = this.computeStats(candidate);
    if (currentStats && currentStats.median !== null && (!candidateStats || candidateStats.median === null ||
      !this.hasFreshStats(currentStats) || !this.hasFreshStats(candidateStats) ||
      !this.gainEligible(currentStats.median, candidateStats.median) ||
      !this.isSuccess(probe) || probe >= currentStats.median || candidateStats.score > currentStats.score)) {
      const refused: StickyTickDecision = this.baseDecision(STICKY_ACTION_PROACTIVE_UNPROVEN, probe);
      refused.detail = 'fresh candidate no longer improves the active route';
      return refused;
    }
    const switched: boolean = await switchFn(candidate, candidateTier, reason);
    if (!switched) {
      const failed: StickyTickDecision = this.baseDecision(STICKY_ACTION_SWITCH_FAILED, probe);
      failed.candidatesTried = 1;
      failed.reason = reason;
      failed.detail = 'switch callback rejected candidate=' + candidate;
      return failed;
    }

    this.applySwitch(candidate, candidateTier, false);
    const decision: StickyTickDecision = this.baseDecision(
      promotion ? STICKY_ACTION_PROMOTED : STICKY_ACTION_PROACTIVE_SWITCHED, probe);
    decision.switched = true;
    decision.switchedTo = candidate;
    decision.switchedTier = candidateTier;
    decision.reason = reason;
    decision.candidatesTried = 1;
    decision.candidateScore = candidateStats !== null ? candidateStats.score : 0;
    decision.advantageMs = currentStats !== null && candidateStats !== null
      ? (currentStats.median ?? 0) - (candidateStats.median ?? 0) : 0;
    decision.detail = (decision.action === STICKY_ACTION_PROMOTED ? 'PROMOTE ' : 'PROACTIVE SWITCH ') +
      activeName + ' -> ' + candidate + ' tier=' + candidateTier + ' advantage=' +
      decision.advantageMs.toString() + 'ms';
    return decision;
  }

  /** Stable, fresh, proven near node while the active sits in the far pool. */
  private findPromotionCandidate(): string {
    const near: Array<string> = this.ranked(PoolTier.NEAR, this.policy.promoteMinSamples);
    const nowSec: number = this.now();
    for (const name of near) {
      const stats: NodeHealthStats | null = this.computeStats(name);
      if (stats === null) {
        continue;
      }
      if (stats.successRate < this.policy.promoteMinSuccess) {
        continue;
      }
      if (stats.lastDelay === null) {
        continue;
      }
      if (nowSec - stats.lastAt > Math.min(this.policy.promoteFreshnessSec, 30)) {
        continue;
      }
      if (stats.spanSec < this.policy.promoteMinSpanSec) {
        // The mandatory 2-of-3 live verification below replaces a long
        // historical span for sparse pools; never require stale padding.
        if (stats.samples < this.policy.promoteMinSamples) { continue; }
      }
      const current: NodeHealthStats | null =
        this.active !== null ? this.computeStats(this.active) : null;
      if (current === null || current.median === null || stats.median === null ||
        !this.gainEligible(current.median, stats.median)) { continue; }
      if (this.candidateBlocked(name)) {
        continue;
      }
      return name;
    }
    return '';
  }

  /** True when the active node's own stats mark it as genuinely degraded. */
  private activeIsDegraded(current: NodeHealthStats): boolean {
    const median: number | null = current.median;
    if (median === null) {
      // Every recent sample failed: maximally degraded.
      return true;
    }
    return median >= this.policy.proactiveDegradedMedianMs ||
      current.successRate < this.policy.proactiveDegradedSuccess;
  }

  /**
   * Degraded-active path: a fresh, proven, independent-host candidate that
   * meets the configured median RTT gain.
   */
  private findProactiveCandidate(): string {
    if (this.activeTier === null) {
      return '';
    }
    const current: NodeHealthStats | null = this.computeStats(this.active !== null ? this.active : '');
    if (current === null) {
      return '';
    }
    if (!this.hasFreshStats(current)) { return ''; }
    if (!this.activeIsDegraded(current)) {
      return '';
    }
    const currentHost: string = this.hostFor(this.active !== null ? this.active : '');
    const candidates: Array<string> = this.ranked(this.activeTier, this.policy.proactiveMinSamples);
    for (const name of candidates) {
      if (name === this.active) {
        continue;
      }
      if (this.candidateBlocked(name)) {
        continue;
      }
      if (currentHost !== 'unknown' && this.hostFor(name) === currentHost) {
        continue;
      }
      const stats: NodeHealthStats | null = this.computeStats(name);
      if (stats === null) {
        continue;
      }
      if (stats.samples < this.policy.proactiveMinSamples) {
        continue;
      }
      if (stats.successRate < this.policy.proactiveMinSuccess) {
        continue;
      }
      if (!this.hasFreshStats(stats)) { continue; }
      if (stats.lastDelay === null) {
        continue;
      }
      if (current.median === null || stats.median === null || stats.score > current.score) { continue; }
      if (!this.gainEligible(current.median, stats.median)) {
        continue;
      }
      return name;
    }
    return '';
  }

  /**
   * Healthy-active fast-upgrade path: even a healthy active is upgraded
   * seamlessly when a fresh, proven candidate meets the configured gain.
   */
  private findFastUpgradeCandidate(): string {
    if (this.activeTier === null) {
      return '';
    }
    const activeName: string = this.active !== null ? this.active : '';
    const current: NodeHealthStats | null = this.computeStats(activeName);
    if (current === null) {
      return '';
    }
    if (!this.hasFreshStats(current)) { return ''; }
    // The degraded path owns the degraded case; this path is only for a
    // healthy active.
    if (this.activeIsDegraded(current)) {
      return '';
    }
    const currentHost: string = this.hostFor(activeName);
    const candidates: Array<string> = this.ranked(this.activeTier, this.policy.fastUpgradeMinSamples);
    for (const name of candidates) {
      if (name === activeName) {
        continue;
      }
      if (this.candidateBlocked(name)) {
        continue;
      }
      if (currentHost !== 'unknown' && this.hostFor(name) === currentHost) {
        continue;
      }
      const stats: NodeHealthStats | null = this.computeStats(name);
      if (stats === null) {
        continue;
      }
      if (stats.samples < this.policy.fastUpgradeMinSamples) {
        continue;
      }
      if (stats.successRate < this.policy.proactiveMinSuccess) {
        continue;
      }
      if (!this.hasFreshStats(stats)) { continue; }
      if (stats.lastDelay === null) {
        continue;
      }
      if (current.median === null || stats.median === null || stats.score > current.score) { continue; }
      if (!this.gainEligible(current.median, stats.median)) {
        continue;
      }
      return name;
    }
    return '';
  }

  // --------------------------------------------------------------------------
  // switch gates / application
  // --------------------------------------------------------------------------

  private switchAllowed(emergency: boolean): boolean {
    const elapsed: number = this.now() - this.lastSwitchAt;
    if (emergency) {
      return elapsed >= this.policy.emergencyMinGapSec;
    }
    return elapsed >= this.policy.proactiveCooldownSec;
  }

  /**
   * True when a candidate is a DRAMATIC upgrade over the current active:
   * >= `DRAMATIC_UPGRADE_MIN_ADVANTAGE_MS` AND
   * >= `DRAMATIC_UPGRADE_MIN_ADVANTAGE_RATIO` median RTT advantage.
   * Use the median RTT delta, with weighted cost as a separate veto.
   */
  private isDramaticUpgrade(current: NodeHealthStats, candidate: NodeHealthStats): boolean {
    if (current === null || candidate === null || current.median === null ||
      candidate.median === null || current.median <= 0 || candidate.score > current.score) {
      return false;
    }
    const advantage: number = current.median - candidate.median;
    if (advantage < DRAMATIC_UPGRADE_MIN_ADVANTAGE_MS) {
      return false;
    }
    return advantage >= current.median * DRAMATIC_UPGRADE_MIN_ADVANTAGE_RATIO;
  }

  /**
   * Cooldown (seconds) for one proactive pass.
   *
   * Priority: FAR -> NEAR promotion (emergency gap) > dramatic upgrade
   * (accelerated gate, floored at the emergency gap) > full proactive
   * cooldown.
   */
  private proactiveGateSec(promotion: boolean, dramaticUpgrade: boolean): number {
    if (promotion && this.activeTier === PoolTier.FAR) {
      return this.policy.emergencyMinGapSec;
    }
    if (dramaticUpgrade) {
      const accelerated: number = Math.min(this.policy.proactiveCooldownSec,
        DRAMATIC_UPGRADE_COOLDOWN_SEC);
      return Math.max(this.policy.emergencyMinGapSec, accelerated);
    }
    return this.policy.proactiveCooldownSec;
  }

  /**
   * Switch gate for a promotion / proactive pass.
   *
   * A FAR -> NEAR promotion is the phone's escape from a US transit node and
   * is the highest-value recovery action, so it only waits for the (much
   * shorter) emergency gap instead of the full 180 s proactive cooldown.
   * Without this the phone stayed stuck on a US transit for up to 30 minutes
   * after HK/JP/SG recovered.
   *
   * A dramatic healthy-active upgrade waits only
   * `min(proactiveCooldownSec, 60 s)` (never below `emergencyMinGapSec`).
   */
  private promotionSwitchAllowed(promotion: boolean, dramaticUpgrade: boolean = false): boolean {
    const elapsed: number = this.now() - this.lastSwitchAt;
    return elapsed >= this.proactiveGateSec(promotion, dramaticUpgrade);
  }

  private applySwitch(nodeName: string, tier: PoolTier, emergency: boolean): void {
    const atSec: number = this.now();
    const previous: string | null = this.active;
    this.active = nodeName;
    this.activeTier = tier;
    this.lastSwitchAt = atSec;
    this.activeFailRounds = 0;
    this.pruneTimestampMap(this.abandoned, atSec, this.policy.abandonCooldownSec);
    this.pruneTimestampMap(this.quarantine, atSec, this.policy.quarantineSec);
    this.pruneExpiredBackoff(atSec);
    if (previous !== null && previous.length > 0 && previous !== nodeName) {
      if (this.reserveMapSlot(this.abandoned, previous, STICKY_MAX_TRACKED_NODES, nodeName)) {
        this.abandoned.set(previous, atSec);
      }
      if (emergency &&
        this.reserveMapSlot(this.quarantine, previous, STICKY_MAX_TRACKED_NODES, nodeName)) {
        this.quarantine.set(previous, atSec);
      }
      // The previous route just failed over (and may be quarantined): it must
      // never keep a fast-pack slot of the next boot race.
      this.demoteLastGood(previous);
    }
    // Every `applySwitch` caller verified the new route with live probes
    // first, so it is a fresh proof of health: front of the fast pack.
    this.promoteLastGood(nodeName);
  }

  // --------------------------------------------------------------------------
  // persistence
  // --------------------------------------------------------------------------

  /**
   * Lightweight sticky-reputation export: node EWMA/streak, shared host
   * EWMA/streak, unexpired abandon/quarantine timestamps and the last switch
   * time. Rolling probe history is deliberately not persisted.
   */
  exportStateJson(): string {
    const nowSec: number = this.now();
    const nodes: Array<StickyPersistedNodeState> = [];
    // Only nodes with a non-trivial failure reputation are persisted. The
    // filter is independent of `active`, so export -> import -> export is
    // byte-identical (a clean active node carries no sticky information).
    const names: Array<string> = [];
    this.nodeState.forEach((state: StickyNodeState, name: string): void => {
      if (state.failStreak > 0 || state.ewmaFail >= 0.05) {
        names.push(name);
      }
    });
    names.sort();
    for (const name of names) {
      const state: StickyNodeState | undefined = this.nodeState.get(name);
      if (state === undefined) {
        continue;
      }
      const entry: StickyPersistedNodeState = {
        name: name,
        ewmaFail: state.ewmaFail,
        failStreak: state.failStreak,
        lastFailureAt: state.lastFailureAt
      };
      nodes.push(entry);
    }

    const hostNames: Array<string> = [];
    this.hostState.forEach((state: StickyHostState, host: string): void => {
      hostNames.push(host);
    });
    hostNames.sort();
    const hosts: Array<StickyPersistedHostState> = [];
    for (const host of hostNames) {
      const state: StickyHostState | undefined = this.hostState.get(host);
      if (state === undefined) {
        continue;
      }
      const entry: StickyPersistedHostState = {
        host: host,
        ewmaFail: state.ewmaFail,
        failStreak: state.failStreak,
        lastFailureAt: state.lastFailureAt,
        lastProbeAt: state.lastProbeAt,
        lastOkAt: state.lastOkAt
      };
      hosts.push(entry);
    }

    const abandonedEntries: Array<StickyPersistedTimestamp> = this.timestampEntries(this.abandoned, nowSec,
      this.policy.abandonCooldownSec);
    const quarantineEntries: Array<StickyPersistedTimestamp> = this.timestampEntries(this.quarantine, nowSec,
      this.policy.quarantineSec);

    const persisted: StickyPersistedState = {
      version: STICKY_STATE_VERSION,
      savedAt: nowSec,
      lastSwitchAt: this.lastSwitchAt,
      lastGoodNode: this.lastGoodNode,
      lastGoodNodes: this.lastGoodNodes.slice(0),
      nodeState: nodes,
      hostState: hosts,
      abandoned: abandonedEntries,
      quarantine: quarantineEntries
    };
    return JSON.stringify(persisted);
  }

  private timestampEntries(map: Map<string, number>, nowSec: number,
    windowSec: number): Array<StickyPersistedTimestamp> {
    const names: Array<string> = [];
    map.forEach((stamp: number, name: string): void => {
      if (Number.isFinite(stamp) && stamp <= nowSec && nowSec - stamp < windowSec) {
        names.push(name);
      }
    });
    names.sort();
    const entries: Array<StickyPersistedTimestamp> = [];
    for (const name of names) {
      const stamp: number | undefined = map.get(name);
      if (stamp === undefined) {
        continue;
      }
      const entry: StickyPersistedTimestamp = { name: name, at: stamp };
      entries.push(entry);
    }
    return entries;
  }

  /** Restore sticky reputation. Malformed input is ignored, never thrown. */
  importStateJson(json: string): void {
    let parsed: StickyPersistedState | null = null;
    try {
      parsed = JSON.parse(json) as StickyPersistedState | null;
    } catch (err) {
      return;
    }
    if (parsed === null || parsed === undefined) {
      return;
    }

    const nowSec: number = this.now();
    this.nodeState.clear();
    this.hostState.clear();
    this.abandoned.clear();
    this.quarantine.clear();
    this.backoffUntil.clear();
    this.history.clear();
    this.delayRevision++;
    // A restored last-good pack only primes the next boot race; it is never
    // trusted as an active selection until a probe verifies it again. Legacy
    // blobs carry only the single `lastGoodNode`: restore it as a 1-entry
    // pack so every caller sees the same head as before.
    this.lastGoodNodes = this.sanitizeLastGoodList(parsed.lastGoodNodes);
    if (this.lastGoodNodes.length === 0 && parsed.lastGoodNode !== undefined &&
      typeof parsed.lastGoodNode === 'string') {
      const legacy: string = parsed.lastGoodNode.trim();
      if (legacy.length > 0 && legacy.length <= MAX_STATE_KEY_LENGTH) {
        this.lastGoodNodes.push(legacy);
      }
    }
    this.syncLastGoodNode();

    const nodeEntries: Array<StickyPersistedNodeState> = parsed.nodeState !== undefined &&
      Array.isArray(parsed.nodeState) ? parsed.nodeState : [];
    for (const entry of nodeEntries) {
      if (entry === null || entry === undefined) {
        continue;
      }
      const name: string | undefined = entry.name;
      if (name === undefined || typeof name !== "string" || name.length === 0 ||
        name.length > MAX_STATE_KEY_LENGTH) {
        continue;
      }
      if (!this.reserveMapSlot(this.nodeState, name, STICKY_MAX_TRACKED_NODES,
        this.active !== null ? this.active : "")) {
        continue;
      }
      const state: StickyNodeState = {
        ewmaFail: this.safeEwma(entry.ewmaFail),
        failStreak: this.safeCount(entry.failStreak),
        lastFailureAt: this.safeTimestamp(entry.lastFailureAt)
      };
      this.nodeState.set(name, state);
    }

    const hostEntries: Array<StickyPersistedHostState> = parsed.hostState !== undefined &&
      Array.isArray(parsed.hostState) ? parsed.hostState : [];
    for (const entry of hostEntries) {
      if (entry === null || entry === undefined) {
        continue;
      }
      const host: string | undefined = entry.host;
      if (host === undefined || typeof host !== "string" || host.length === 0 ||
        host.length > MAX_STATE_KEY_LENGTH) {
        continue;
      }
      if (!this.reserveMapSlot(this.hostState, host, STICKY_MAX_TRACKED_HOSTS)) {
        continue;
      }
      const state: StickyHostState = {
        ewmaFail: this.safeEwma(entry.ewmaFail),
        failStreak: this.safeCount(entry.failStreak),
        lastFailureAt: this.safeTimestamp(entry.lastFailureAt),
        lastProbeAt: this.safeTimestamp(entry.lastProbeAt),
        lastOkAt: this.safeTimestamp(entry.lastOkAt)
      };
      this.hostState.set(host, state);
    }

    this.importTimestamps(parsed.abandoned, this.abandoned, nowSec, this.policy.abandonCooldownSec);
    this.importTimestamps(parsed.quarantine, this.quarantine, nowSec, this.policy.quarantineSec);

    const savedSwitch: number = this.safeTimestamp(parsed.lastSwitchAt);
    this.lastSwitchAt = savedSwitch >= 1 && savedSwitch <= nowSec ? savedSwitch : nowSec;
  }

  private importTimestamps(entries: Array<StickyPersistedTimestamp> | undefined,
    target: Map<string, number>, nowSec: number, windowSec: number): void {
    if (entries === undefined || !Array.isArray(entries)) {
      return;
    }
    for (const entry of entries) {
      if (entry === null || entry === undefined) {
        continue;
      }
      const name: string | undefined = entry.name;
      if (name === undefined || typeof name !== "string" || name.length === 0 ||
        name.length > MAX_STATE_KEY_LENGTH) {
        continue;
      }
      const at: number = this.safeTimestamp(entry.at);
      if (at <= 0 || at > nowSec || nowSec - at >= windowSec) {
        continue;
      }
      if (!this.reserveMapSlot(target, name, STICKY_MAX_TRACKED_NODES)) {
        continue;
      }
      target.set(name, at);
    }
  }

  /**
   * Sanitize a persisted last-good pack: string entries only, trimmed,
   * deduplicated and capped at `FAST_BOOT_TOP_GOOD_MAX`. Hostile / malformed
   * input yields an empty (or partial) pack, never an exception.
   */
  private sanitizeLastGoodList(value?: Array<string>): Array<string> {
    const out: Array<string> = [];
    if (value === undefined || !Array.isArray(value)) {
      return out;
    }
    for (const raw of value) {
      if (typeof raw !== 'string') {
        continue;
      }
      const name: string = raw.trim();
      if (name.length === 0 || name.length > MAX_STATE_KEY_LENGTH || out.indexOf(name) >= 0) {
        continue;
      }
      out.push(name);
      if (out.length >= FAST_BOOT_TOP_GOOD_MAX) {
        break;
      }
    }
    return out;
  }

  private safeEwma(value?: number): number {
    if (value === undefined || typeof value !== 'number' || !isFinite(value)) {
      return 0;
    }
    if (value < 0) {
      return 0;
    }
    if (value > 1) {
      return 1;
    }
    return value;
  }

  private safeCount(value?: number): number {
    if (value === undefined || typeof value !== 'number' || !isFinite(value)) {
      return 0;
    }
    if (value < 0) {
      return 0;
    }
    return Math.floor(value);
  }

  private safeTimestamp(value?: number): number {
    if (value === undefined || typeof value !== 'number' || !isFinite(value)) {
      return 0;
    }
    if (value < 0) {
      return 0;
    }
    return Math.floor(value);
  }

  // --------------------------------------------------------------------------
  // diagnostics
  // --------------------------------------------------------------------------

  /** Router `backoff_seconds`: streak 1..N maps onto the schedule, clamped. */
  backoffSecondsFor(streak: number): number {
    const schedule: Array<number> = this.policy.backoffScheduleSec;
    if (schedule.length === 0) {
      return 0;
    }
    const index: number = Math.min(Math.max(Math.floor(streak) - 1, 0), schedule.length - 1);
    // Preserve the safety floor when disabled. Stronger failure budgets
    // progressively space retries, bounded by the original one-hour cap.
    const multiplier: number = 1 + this.scoreWeights.nodeFailure / 36;
    return Math.min(3600, Math.round(schedule[index] * multiplier));
  }

  isBackedOff(nodeName: string): boolean {
    const until: number | undefined = this.backoffUntil.get(nodeName);
    return until !== undefined && until > this.now();
  }

  isQuarantined(nodeName: string): boolean {
    const stamp: number | undefined = this.quarantine.get(nodeName);
    if (stamp === undefined || !Number.isFinite(stamp)) {
      return false;
    }
    const nowSec: number = this.now();
    return stamp <= nowSec && nowSec - stamp < this.policy.quarantineSec;
  }

  isAbandoned(nodeName: string): boolean {
    return this.abandonedNow(nodeName);
  }

  // --------------------------------------------------------------------------
  // internals
  // --------------------------------------------------------------------------

  private now(): number {
    return this.clockFn();
  }

  private isSuccess(delayMs: number): boolean {
    return isFinite(delayMs) && delayMs > 0;
  }

  private recent(nodeName: string): Array<StickySample> {
    const rows: Array<StickySample> | undefined = this.history.get(nodeName);
    const out: Array<StickySample> = [];
    if (rows === undefined) {
      return out;
    }
    const cutoff: number = this.now() - this.policy.windowSec;
    for (const row of rows) {
      if (row.at >= cutoff) {
        out.push(row);
      }
    }
    return out;
  }

  private historySampleLimit(): number {
    const requested: number = Number.isFinite(this.policy.historyMax)
      ? Math.trunc(this.policy.historyMax) : DEFAULT_MOBILE_STICKY_POLICY.historyMax;
    return Math.max(1, Math.min(STICKY_MAX_HISTORY_PER_NODE, requested));
  }

  private lastProbeAt(nodeName: string): number {
    const rows: Array<StickySample> | undefined = this.history.get(nodeName);
    if (rows === undefined || rows.length === 0) {
      return 0;
    }
    return rows[rows.length - 1].at;
  }

  private percentile(sorted: Array<number>, quantile: number): number | null {
    if (sorted.length === 0) {
      return null;
    }
    if (sorted.length === 1) {
      return sorted[0];
    }
    const position: number = (sorted.length - 1) * quantile;
    const low: number = Math.floor(position);
    const high: number = Math.ceil(position);
    if (low === high) {
      return sorted[low];
    }
    return sorted[low] + (sorted[high] - sorted[low]) * (position - low);
  }

  private poolFor(tier: PoolTier): Array<string> {
    return tier === PoolTier.NEAR ? this.nearPool : this.farPool;
  }

  private hostFor(nodeName: string): string {
    const meta: NodeTopologyMeta | undefined = this.topology.get(nodeName);
    if (meta !== undefined && meta.frontHost.length > 0) {
      return meta.frontHost;
    }
    return 'unknown';
  }

  private providerFor(nodeName: string): string {
    const meta: NodeTopologyMeta | undefined = this.topology.get(nodeName);
    if (meta !== undefined && meta.provider.length > 0) {
      return meta.provider;
    }
    const first: number = nodeName.indexOf(NAME_DELIMITER);
    if (first >= 0) {
      const start: number = first + NAME_DELIMITER.length;
      const next: number = nodeName.indexOf(NAME_DELIMITER, start);
      const provider: string = next >= 0
        ? nodeName.substring(start, next) : nodeName.substring(start);
      if (provider.length > 0) {
        return provider;
      }
    }
    return 'unknown';
  }

  /** True when the node has at least one sample inside the rolling window. */
  private hasRecentSample(nodeName: string): boolean {
    const rows: Array<StickySample> | undefined = this.history.get(nodeName);
    if (rows === undefined || rows.length === 0) {
      return false;
    }
    const cutoff: number = this.now() - this.policy.windowSec;
    for (let i = rows.length - 1; i >= 0; i--) {
      if (rows[i].at >= cutoff) {
        return true;
      }
    }
    return false;
  }

  private abandonedNow(nodeName: string): boolean {
    const stamp: number | undefined = this.abandoned.get(nodeName);
    if (stamp === undefined || !Number.isFinite(stamp)) {
      return false;
    }
    const nowSec: number = this.now();
    return stamp <= nowSec && nowSec - stamp < this.policy.abandonCooldownSec;
  }

  private baseDecision(action: string, delayMs: number): StickyTickDecision {
    const decision: StickyTickDecision = {
      action: action,
      active: this.active !== null ? this.active : '',
      tier: this.activeTier,
      delayMs: delayMs,
      failRounds: this.activeFailRounds,
      failThreshold: this.policy.activeFailRounds,
      switched: false,
      switchedTo: '',
      switchedTier: null,
      reason: '',
      candidatesTried: 0,
      candidateScore: 0,
      advantageMs: 0,
      attributionStatus: STICKY_ATTRIBUTION_OK,
      frontDelayMs: 0,
      isEmergencyFailover: false,
      detail: ''
    };
    return decision;
  }
}
