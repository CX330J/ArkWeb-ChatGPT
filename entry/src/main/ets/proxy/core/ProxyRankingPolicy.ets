import {
  CandidateVerifyResult, DEFAULT_MOBILE_STICKY_POLICY, DRAMATIC_UPGRADE_COOLDOWN_SEC,
  DRAMATIC_UPGRADE_MIN_ADVANTAGE_MS, DRAMATIC_UPGRADE_MIN_ADVANTAGE_RATIO,
  FAILOVER_MAX_CANDIDATES, FAILOVER_MAX_WALL_MS, NodeHealthStats, PoolTier, STICKY_MAX_TRACKED_NODES, STICKY_PROBE_OFFLINE,
  StickyHealthController, StickyPersistedState, StickyPersistedTimestamp, StickyProbeFn, StickySwitchFn,
  StickyTickDecision
} from '../chain/StickyHealthController';
import { DEFAULT_AUTO_GAIN_MS } from './ProxySettings';
import { AutoSwitchPolicy } from './AutoSwitchPolicy';

const FAILOVER_COMPARE_MS: number = 500;
const FAILOVER_COMMIT_MARGIN_MS: number = 100;

export interface RouteSample {
  name: string;
  delay: number;
  score: number;
  /** Used only when live cost and delay tie, after the incumbent. */
  historyCost?: number;
}

export function validLatency(delay: number): boolean {
  return Number.isFinite(delay) && delay > 0;
}

export function compareRoutes(a: RouteSample, b: RouteSample, active: string): number {
  if (a.score !== b.score) { return a.score - b.score; }
  if (a.delay !== b.delay) { return a.delay - b.delay; }
  if (a.name === b.name) { return 0; }
  if (a.name === active || b.name === active) { return a.name === active ? -1 : 1; }
  const aHistory: number = a.historyCost ?? Number.MAX_SAFE_INTEGER;
  const bHistory: number = b.historyCost ?? Number.MAX_SAFE_INTEGER;
  if (aHistory !== bHistory) { return aHistory - bHistory; }
  return a.name < b.name ? -1 : 1;
}

/** History orders work only. A missing or failed probe cannot win a live comparison. */
export function orderByLatencyHint(names: Array<string>, hints: Map<string, number>,
  historicalCosts?: Map<string, number>): Array<string> {
  const ordered: Array<string> = names.slice();
  ordered.sort((a: string, b: string): number => {
    const left: number = hints.get(a) ?? 0;
    const right: number = hints.get(b) ?? 0;
    if (validLatency(left) || validLatency(right)) {
      return (validLatency(left) ? left : Number.MAX_SAFE_INTEGER) -
        (validLatency(right) ? right : Number.MAX_SAFE_INTEGER);
    }
    if (!historicalCosts || historicalCosts.size === 0) { return 0; }
    const priorLeft: number = hints.has(a) ? Number.MAX_SAFE_INTEGER : historicalCosts.get(a) ?? Number.MAX_SAFE_INTEGER;
    const priorRight: number = hints.has(b) ? Number.MAX_SAFE_INTEGER : historicalCosts.get(b) ?? Number.MAX_SAFE_INTEGER;
    return priorLeft - priorRight;
  });
  return ordered;
}

/** A successful worker starts a comparison window. Never settle ahead of the incumbent. */
export async function compareProbeWindow(names: Array<string>, concurrency: number, budgetMs: number,
  graceMs: number, incumbent: string, probe: (name: string, remainingMs: number) => Promise<number>,
  current: () => boolean, compareBy: number = 0): Promise<Array<RouteSample>> {
  const rows: Array<RouteSample> = [];
  if (names.length === 0 || budgetMs <= 0) { return rows; }
  let end: number = Date.now() + budgetMs;
  let cursor: number = 0;
  let closed: boolean = false;
  let compared: boolean = incumbent.length === 0;
  let success: boolean = false;
  let deadline: number = -1;
  let grace: number = -1;
  const window: Promise<void> = new Promise<void>((resolve: () => void, reject: (err: Error) => void): void => {
    deadline = setTimeout(resolve, budgetMs);
    const worker = async (): Promise<void> => {
      while (!closed && cursor < names.length && current()) {
        const remaining: number = end - Date.now();
        if (remaining <= 0) { return; }
        const name: string = names[cursor++];
        let delay: number = -1;
        try { delay = await probe(name, remaining); } catch (err) { delay = STICKY_PROBE_OFFLINE; }
        if (closed || Date.now() >= end || !current()) { return; }
        rows.push({ name: name, delay: delay, score: 0 });
        if (name === incumbent) { compared = true; }
        if (validLatency(delay)) { success = true; }
        if (success && compared && grace < 0 && graceMs > 0) {
          // During handoff the primary already ran in parallel. Preserve the
          // full window for early results. A late reserve still gets 100 ms
          // for close competitors, without adding a fresh 350 ms stall.
          const now: number = Date.now();
          const graceBudget: number = compareBy > 0 ? Math.min(graceMs, Math.max(100, compareBy - now)) : graceMs;
          end = Math.min(end, now + graceBudget);
          grace = setTimeout(resolve, graceBudget);
        }
      }
    };
    const workers: Array<Promise<void>> = [];
    for (let i = 0; i < Math.min(names.length, Math.max(1, concurrency)); i++) {
      workers.push(worker());
    }
    Promise.all(workers).then((): void => resolve()).catch((err: Error): void => reject(err));
  });
  try {
    await window;
  } finally {
    closed = true;
    clearTimeout(deadline);
    if (grace >= 0) { clearTimeout(grace); }
  }
  return rows;
}

function dramaticGain(active: number, candidate: number): boolean {
  return active - candidate >= Math.max(DRAMATIC_UPGRADE_MIN_ADVANTAGE_MS,
    active * DRAMATIC_UPGRADE_MIN_ADVANTAGE_RATIO);
}

/** Keep a slow historical favorite out of a fresh race after a dramatic RTT loss. */
export function rankLiveRoutes(rows: Array<RouteSample>, active: string): Array<RouteSample> {
  let fastest: number = Number.MAX_SAFE_INTEGER;
  for (const row of rows) {
    if (validLatency(row.delay)) { fastest = Math.min(fastest, row.delay); }
  }
  return rows.filter((row: RouteSample): boolean => validLatency(row.delay) && !dramaticGain(row.delay, fastest))
    .sort((a: RouteSample, b: RouteSample): number => compareRoutes(a, b, active));
}

export function upgradeAllowed(active: number, candidate: number, elapsed: number, cooldown: number,
  promotion: boolean, minGainMs: number = DEFAULT_AUTO_GAIN_MS): boolean {
  if (!validLatency(active) || !validLatency(candidate) || candidate >= active) { return false; }
  const policy = DEFAULT_MOBILE_STICKY_POLICY;
  if (!AutoSwitchPolicy.evaluateGain(active, candidate, minGainMs).eligible) { return false; }
  const gate: number = promotion ? policy.emergencyMinGapSec :
    (dramaticGain(active, candidate) ? Math.min(cooldown, DRAMATIC_UPGRADE_COOLDOWN_SEC) : cooldown);
  return elapsed >= Math.max(policy.emergencyMinGapSec, gate);
}

/**
 * Keep the controller's active health, host attribution, emergency cooldown,
 * quarantine and persistence. Its emergency loop asks for NEAR then FAR and
 * stops on the first accepted verification. Compare one shared bounded set
 * before admitting a winner to that loop, without recording synthetic failures.
 */
export class LatencyHealthController extends StickyHealthController {
  private changedAt: number = Date.now();
  private readonly held: Map<string, number> = new Map<string, number>();
  private emergency: boolean = false;
  private compared: boolean = false;
  private shortlist: Array<string> = [];
  private readonly checks: Map<string, CandidateVerifyResult> = new Map<string, CandidateVerifyResult>();
  private winner: string = '';

  reset(): void {
    super.reset();
    this.held.clear();
    this.changedAt = Date.now();
  }

  trimProbeHistory(): void {
    super.trimProbeHistory();
    this.held.clear();
    this.changedAt = Date.now();
  }

  observeActive(name: string, tier: PoolTier): void {
    if (this.getActiveNode() !== name) { this.changedAt = Date.now(); }
    super.observeActive(name, tier);
  }

  elapsedSeconds(): number {
    return (Date.now() - this.changedAt) / 1000;
  }

  markUpgrade(previous: string): void {
    const now: number = Date.now();
    this.held.forEach((until: number, name: string): void => {
      if (until <= now) { this.held.delete(name); }
    });
    this.held.set(previous, now + DEFAULT_MOBILE_STICKY_POLICY.abandonCooldownSec * 1000);
  }

  isAbandoned(name: string): boolean {
    return (this.held.get(name) ?? 0) > Date.now() || super.isAbandoned(name);
  }

  /** Persist proactive holds in the existing quarantine-free abandonment list. */
  exportStateJson(): string {
    const base: string = super.exportStateJson();
    if (this.held.size === 0) { return base; }
    const state: StickyPersistedState = JSON.parse(base);
    const entries: Array<StickyPersistedTimestamp> = state.abandoned ?? [];
    this.held.forEach((until: number, name: string): void => {
      if (until <= Date.now()) { return; }
      const at: number = Math.floor(until / 1000) - DEFAULT_MOBILE_STICKY_POLICY.abandonCooldownSec;
      entries.push({ name: name, at: at });
    });
    state.abandoned = entries.slice(-STICKY_MAX_TRACKED_NODES);
    return JSON.stringify(state);
  }

  eligible(name: string): boolean {
    if (this.isAbandoned(name) || this.isQuarantined(name)) {
      return false;
    }
    if (this.isBackedOff(name)) { return false; }
    const stats: NodeHealthStats | null = this.computeStats(name);
    return stats === null || stats.ewmaFail <= DEFAULT_MOBILE_STICKY_POLICY.viableMaxEwmaFail;
  }

  canUpgrade(active: string, baseline: number, row: RouteSample, promotion: boolean): boolean {
    if (active === row.name || !this.eligible(row.name) ||
      !upgradeAllowed(baseline, row.delay, this.elapsedSeconds(), this.getProactiveCooldownSec(), promotion,
        this.getUpgradeThreshold())) {
      return false;
    }
    const policy = DEFAULT_MOBILE_STICKY_POLICY;
    const stats: NodeHealthStats | null = this.computeStats(row.name);
    const incumbent: NodeHealthStats | null = this.computeStats(active);
    if (stats === null || !this.hasFreshStats(stats) ||
      (incumbent !== null && !this.hasFreshStats(incumbent)) ||
      stats.successRate < policy.proactiveMinSuccess ||
      incumbent === null || incumbent.host === 'unknown' || stats.host === 'unknown' ||
      incumbent.host === stats.host) { return false; }
    if (!dramaticGain(baseline, row.delay) &&
      this.liveRouteCost(row.name, row.delay) > this.liveRouteCost(active, baseline)) { return false; }
    // A large gain is still multi-verified on both endpoints before switching.
    if (dramaticGain(baseline, row.delay)) { return true; }
    if (promotion) {
      return stats.samples >= policy.promoteMinSamples && stats.successRate >= policy.promoteMinSuccess &&
        stats.spanSec >= policy.promoteMinSpanSec;
    }
    if (baseline >= policy.proactiveDegradedMedianMs) {
      return stats.samples >= policy.proactiveMinSamples && stats.spanSec >= policy.proactiveMinSpanSec;
    }
    return stats.samples >= policy.fastUpgradeMinSamples;
  }

  async tickActiveHealth(probe: StickyProbeFn, apply: StickySwitchFn,
    front?: StickyProbeFn): Promise<StickyTickDecision> {
    this.emergency = true;
    try {
      const decision: StickyTickDecision = await super.tickActiveHealth(probe, apply, front);
      if (decision.switched) { this.changedAt = Date.now(); }
      return decision;
    } finally {
      this.emergency = false;
      this.compared = false;
      this.shortlist = [];
      this.checks.clear();
      this.winner = '';
    }
  }

  orderedCandidates(tier: PoolTier, exclude: string): Array<string> {
    if (!this.emergency) { return super.orderedCandidates(tier, exclude); }
    const near: Array<string> = super.orderedCandidates(PoolTier.NEAR, exclude);
    const far: Array<string> = super.orderedCandidates(PoolTier.FAR, exclude);
    if (this.shortlist.length === 0) {
      const diverse: Array<string> = [];
      for (let i = 0; i < Math.max(near.length, far.length); i++) {
        if (i < near.length) { diverse.push(near[i]); }
        if (i < far.length) { diverse.push(far[i]); }
      }
      const ordered: Array<string> = orderByLatencyHint(diverse, this.getLatestDelays());
      const healthy: Array<string> = [];
      const reserve: Array<string> = [];
      for (const name of ordered) {
        if (this.eligible(name)) { healthy.push(name); }
        else { reserve.push(name); }
      }
      this.shortlist = healthy.concat(reserve).slice(0, FAILOVER_MAX_CANDIDATES);
      // Cached measurements from one region must not fill every verification slot.
      if (healthy.length > FAILOVER_MAX_CANDIDATES) {
        const nearNames: Set<string> = new Set<string>(near);
        const firstNear: boolean = nearNames.has(this.shortlist[0]);
        const otherRegion = (name: string): boolean => nearNames.has(name) !== firstNear;
        if (!this.shortlist.some(otherRegion)) {
          const other: string | undefined = healthy.find(otherRegion);
          if (other !== undefined) { this.shortlist[this.shortlist.length - 1] = other; }
        }
      }
    }
    const pool: Array<string> = tier === PoolTier.NEAR ? near : far;
    return this.shortlist.filter((name: string): boolean => pool.indexOf(name) >= 0);
  }

  async compareVerified(names: Array<string>, probe: StickyProbeFn, valid: () => boolean,
    budgetMs: number, graceMs: number, checks?: Map<string, CandidateVerifyResult>): Promise<Array<RouteSample>> {
    let open: boolean = true;
    const current = (): boolean => open && valid();
    const verify = async (candidate: string, remaining: number): Promise<number> => {
      const end: number = Date.now() + remaining;
      const bounded: StickyProbeFn = async (leaf: string, url: string, timeout: number): Promise<number> => {
        const left: number = end - Date.now();
        if (!current() || left <= 0) { return STICKY_PROBE_OFFLINE; }
        const delay: number = await probe(leaf, url, Math.min(left, timeout));
        return current() && Date.now() < end ? delay : STICKY_PROBE_OFFLINE;
      };
      const result: CandidateVerifyResult = await super.verifyCandidate(candidate, bounded, !this.emergency);
      if (!current()) { return STICKY_PROBE_OFFLINE; }
      if (checks !== undefined) { checks.set(candidate, result); }
      // Primary samples occupy even positions. Secondary samples prove reachability only.
      if (!result.ok || result.results.indexOf(STICKY_PROBE_OFFLINE) >= 0) { return -1; }
      return validLatency(result.results[2]) ? result.results[2] : result.results[0];
    };
    try {
      const rows: Array<RouteSample> = await compareProbeWindow(names, FAILOVER_MAX_CANDIDATES,
        budgetMs, graceMs, '', verify, current);
      const passed: Array<RouteSample> = rows.filter((row: RouteSample): boolean => validLatency(row.delay));
      for (const row of passed) {
        const stats: NodeHealthStats | null = this.computeStats(row.name);
        row.historyCost = stats?.score;
        row.score = this.liveRouteCost(row.name, row.delay, stats);
      }
      const available: Array<RouteSample> = passed.filter((row: RouteSample): boolean => this.eligible(row.name));
      return rankLiveRoutes(available.length > 0 ? available : passed, '');
    } finally {
      open = false;
    }
  }

  async verifyCandidate(name: string, probe: StickyProbeFn,
    sameUrlOnly: boolean = false): Promise<CandidateVerifyResult> {
    if (!this.emergency || this.shortlist.length === 0) {
      return super.verifyCandidate(name, probe, sameUrlOnly);
    }
    if (!this.compared) {
      this.compared = true;
      const slate: Array<string> = this.shortlist;
      const passed: Array<RouteSample> = await this.compareVerified(slate, probe,
        (): boolean => this.emergency && slate === this.shortlist,
        FAILOVER_MAX_WALL_MS - FAILOVER_COMMIT_MARGIN_MS, FAILOVER_COMPARE_MS, this.checks);
      const available: Array<RouteSample> = passed.filter((row: RouteSample): boolean => this.eligible(row.name));
      if (passed.length > 0) { this.winner = available.length > 0 ? available[0].name : passed[0].name; }
    }
    const result: CandidateVerifyResult | undefined = this.checks.get(name);
    if (result !== undefined) {
      result.ok = result.ok && this.winner === name;
      return result;
    }
    return { nodeName: name, ok: false, proven: false, required: DEFAULT_MOBILE_STICKY_POLICY.candidateVerifyProbes, probes: 0,
      successes: 0, failures: 0, results: [] };
  }
}
