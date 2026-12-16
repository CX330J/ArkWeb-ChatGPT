/**
 * ScreeningPipeline.ets — multi-stage async smart screening orchestrator.
 *
 * Ports the OpenWrt pipeline phases (analysis-openwrt.md §3.5.1):
 * `network → screen → planning → verify → evaluated`, plus the
 * "never apply empty pool" invariant (§3.10: `no-vetted-nodes-current-pool-preserved`).
 *
 * All I/O is injectable, keeping the orchestrator unit-testable:
 * - `probeDelayFn(name, url, timeoutMs) => ms` (-1 = probe fail, -2 = offline)
 * - `probeChatGptFn(name) => bool` (optional ChatGPT transport check)
 * - `fetchPurityFn(name) => snapshot|null` (optional IP purity sampling)
 */

import {
  NodeFilterConfig,
  NodePuritySnapshot,
  ProxyNode,
  ScreeningPhase,
  ScreeningProgress
} from '../../contracts/ProxyContracts';
import { STICKY_PROBE_OFFLINE } from '../chain/StickyHealthController';
import { validLatency } from '../core/ProxyRankingPolicy';
import { applyStaticFilters, StaticFilterReport } from './FilterEngine';
import { CompositeScoreInput, computeCompositeScore, defaultScoreWeights, tierRank } from './SmartScorer';

/** Default connectivity probe URL (gstatic 204, source convention). */
export const PROBE_URL = 'https://www.gstatic.com/generate_204';
/**
 * Default per-probe timeout (ms).
 *
 * P1-13: raised 4000 -> 6000 to match the empirical 2-hop chained dial +
 * TLS wall-clock (a healthy chain takes 1.45-2.20 s solo and 3.6-5.8 s on
 * badly-peered transit). A 4 s budget cut healthy-but-slow chains, marking
 * them dead before they could answer — so they never reached the finalists
 * and a worse route could win.
 */
export const PROBE_TIMEOUT_MS = 6000;
/**
 * Default bounded concurrency for the network phase.
 *
 * Iter 51: lowered 4 -> 2. Screening runs on a live mobile link while the
 * user keeps browsing, so a gentle two-probe window avoids saturating the
 * tunnel (and the extra fallback retry) with bursty traffic.
 */
export const DEFAULT_CONCURRENCY = 2;
/** Finalist count: max(6, 2 × slots) — `pw2-scan-session.lua:3`. */
export function finalistLimit(slots: number): number {
  return Math.max(6, 2 * slots);
}

/**
 * True only when the caller explicitly opted into the 3-sample
 * (`oks >= 2`) verification. Default `false` = fast 1-sample qualification
 * using the network-phase result.
 */
export function isMultiVerifyEnabled(config: NodeFilterConfig): boolean {
  return config.enableMultiVerify === true;
}

/**
 * True only when the caller explicitly opted into composite weighted-score
 * scoring. Within a safety tier, the score breaks equal-latency ties.
 */
export function isScoringEnabled(config: NodeFilterConfig): boolean {
  return config.enableScoring === true;
}

/** Stable name comparison used as the final ranking tiebreak. */
function compareNames(a: string, b: string): number {
  if (a < b) {
    return -1;
  }
  if (a > b) {
    return 1;
  }
  return 0;
}

/**
 * Latency-derived display score for the non-scoring ranking path: 100 at
 * 0 ms, 1 at >= 2475 ms. Clamped into [1..100] so the UI always renders a
 * sensible number.
 */
function latencyDerivedScore(delayMs: number): number {
  const raw: number = Math.round(100 - delayMs / 25);
  if (raw < 1) {
    return 1;
  }
  if (raw > 100) {
    return 100;
  }
  return raw;
}

/** Injectable delay probe. -1 = fail, -2 = offline. */
export type ProbeDelayFn = (nodeName: string, url: string, timeoutMs: number) => Promise<number>;
/** Optional ChatGPT reachability probe. */
export type ProbeChatGptFn = (nodeName: string) => Promise<boolean>;
/** Optional purity sampler. */
export type FetchPurityFn = (nodeName: string) => Promise<NodePuritySnapshot | null>;
/** Progress listener. */
export type ProgressFn = (p: ScreeningProgress) => void;

/** Final pipeline verdict for one node. */
export interface ScreeningVerdict {
  node: ProxyNode;
  status: string;
  compositeScore: number;
  healthScore: number;
}

/** Outcome of one full screening run. */
export interface ScreeningReport {
  phase: ScreeningPhase;
  /** Vetted nodes, ranked best first. */
  evaluated: Array<ScreeningVerdict>;
  /** True when the input pool was preserved because nothing qualified. */
  preservedPrevious: boolean;
  cancelled: boolean;
}

/** Simple cooperative cancellation token. */
export class CancellationToken {
  private cancelled: boolean = false;

  cancel(): void {
    this.cancelled = true;
  }

  isCancelled(): boolean {
    return this.cancelled;
  }
}

function progressOf(phase: ScreeningPhase, completed: number, total: number, qualified: number,
  message: string): ScreeningProgress {
  const p: ScreeningProgress = {
    phase: phase,
    completed: completed,
    total: total,
    qualifiedCount: qualified,
    message: message
  };
  return p;
}

/**
 * Smart screening orchestrator. Instantiate per run; `cancel()` stops the
 * next phase boundary.
 */
export class ScreeningPipeline {
  private config: NodeFilterConfig;
  private probeDelay: ProbeDelayFn;
  private probeChatGpt?: ProbeChatGptFn;
  private fetchPurity?: FetchPurityFn;
  private onProgress?: ProgressFn;
  private token: CancellationToken;
  private slots: number;
  private concurrency: number;
  /** URL used for the single transient-failure retry (defaults to PROBE_URL). */
  private fallbackProbeUrl: string;

  constructor(config: NodeFilterConfig, probeDelay: ProbeDelayFn, token?: CancellationToken,
    probeChatGpt?: ProbeChatGptFn, fetchPurity?: FetchPurityFn, onProgress?: ProgressFn,
    slots?: number, concurrency?: number, fallbackProbeUrl?: string) {
    this.config = config;
    this.probeDelay = probeDelay;
    this.probeChatGpt = probeChatGpt;
    this.fetchPurity = fetchPurity;
    this.onProgress = onProgress;
    this.token = token !== undefined ? token : new CancellationToken();
    const rawSlots: number = slots !== undefined ? slots : 5;
    this.slots = Number.isFinite(rawSlots) && rawSlots >= 0 ? Math.floor(rawSlots) : 5;
    const rawConcurrency: number = concurrency !== undefined ? concurrency : DEFAULT_CONCURRENCY;
    // Guard against 0 / negative / NaN concurrency: the batched loop below
    // would otherwise spin forever or silently skip every candidate.
    this.concurrency = Number.isFinite(rawConcurrency) && rawConcurrency >= 1
      ? Math.floor(rawConcurrency) : DEFAULT_CONCURRENCY;
    this.fallbackProbeUrl = fallbackProbeUrl !== undefined && fallbackProbeUrl.length > 0
      ? fallbackProbeUrl : PROBE_URL;
  }

  /** A thrown or rejected probe counts as one failed sample, just like a timeout. */
  private async sampleDelay(nodeName: string, url: string): Promise<number> {
    try {
      const delay: number = await this.probeDelay(nodeName, url, PROBE_TIMEOUT_MS);
      // Screening accepts a real sub-millisecond sample rounded to zero.
      if (delay === STICKY_PROBE_OFFLINE || delay === 0) { return delay; }
      return validLatency(delay) ? delay : -1;
    } catch (err) {
      return -1;
    }
  }

  /**
   * Network-phase probe with ONE retry on a transient timeout.
   *
   * `-1` is a transient probe failure (timeout / TLS hiccup); retrying once on
   * the fallback URL costs a single extra probe and rescues healthy-but-slow
   * chains. `-2` means offline and is never retried. Any other result is a
   * real delay in ms.
   */
  private async probeWithFallback(nodeName: string): Promise<number> {
    const primary: number = await this.sampleDelay(nodeName, PROBE_URL);
    return primary === -1 ? this.sampleDelay(nodeName, this.fallbackProbeUrl) : primary;
  }

  isCancelled(): boolean {
    return this.token.isCancelled();
  }

  private emit(phase: ScreeningPhase, completed: number, total: number, qualified: number,
    message: string): void {
    if (this.onProgress !== undefined) {
      this.onProgress(progressOf(phase, completed, total, qualified, message));
    }
  }

  /**
   * Run the full pipeline over the raw node pool.
   *
   * Invariant: when 0 nodes qualify, `preservedPrevious` is true and
   * `evaluated` is empty — the caller must keep the previous vetted list
   * (never apply an empty pool).
   */
  async run(nodes: Array<ProxyNode>, previousVetted: Array<ProxyNode>): Promise<ScreeningReport> {
    // Phase: SCREEN (static) — cheap and pure, runs before NETWORK so the
    // probe budget only covers admissible nodes.
    this.emit(ScreeningPhase.SCREEN, 0, nodes.length, 0, '静态筛选');
    if (this.isCancelled()) {
      return this.cancelledReport();
    }
    const report: StaticFilterReport = applyStaticFilters(nodes, this.config);
    const candidates = report.kept;
    this.emit(ScreeningPhase.SCREEN, candidates.length, nodes.length, 0, '静态筛选完成');

    // Phase: NETWORK — bounded-concurrency connectivity probes.
    // Stream batches lazily instead of materializing one array per batch for
    // the whole pool up front (200+ candidates allocated ~100 throwaway arrays
    // even when the run is cancelled early).
    const alive: Array<ProxyNode> = [];
    let done = 0;
    this.emit(ScreeningPhase.NETWORK, 0, candidates.length, 0, '连通性探测');
    let cursor: number = 0;
    while (cursor < candidates.length) {
      if (this.isCancelled()) {
        return this.cancelledReport();
      }
      const end: number = Math.min(cursor + this.concurrency, candidates.length);
      const batch: Array<ProxyNode> = candidates.slice(cursor, end);
      const probes: Array<Promise<number>> = [];
      for (let i = 0; i < batch.length; i++) {
        probes.push(this.probeWithFallback(batch[i].name));
      }
      const results: Array<number> = await Promise.all(probes.map((probe: Promise<number>): Promise<number> =>
        probe.catch((): number => -1)));
      for (let j = 0; j < batch.length; j++) {
        const delay = results[j];
        const node = batch[j];
        if (delay >= 0) {
          node.delayMs = delay;
          node.alive = true;
          alive.push(node);
        } else {
          node.alive = false;
        }
        done++;
      }
      this.emit(ScreeningPhase.NETWORK, done, candidates.length, alive.length, '连通性探测');
      cursor = end;
    }

    // Phase: PLANNING — freeze the shortlist: max(6, 2 × slots).
    if (this.isCancelled()) {
      return this.cancelledReport();
    }
    this.emit(ScreeningPhase.PLANNING, 0, alive.length, alive.length, '候选冻结');
    const shortlist = this.rankForShortlist(alive).slice(0, finalistLimit(this.slots));
    this.emit(ScreeningPhase.PLANNING, shortlist.length, alive.length, shortlist.length, '候选冻结完成');

    // Phase: VERIFY — ChatGPT + purity sampling (+ optional multi-sample
    // re-probe). Multi-verify is OFF by default: every shortlisted alive node
    // already passed the network probe, so it qualifies immediately with
    // `oks = 1` / `reliability = 1.0` and the network delay as its average.
    const multiVerify: boolean = isMultiVerifyEnabled(this.config);
    const verifyMessage: string = multiVerify ? '多重复核' : '快速复核';
    const verified: Array<ScreeningVerdict> = [];
    const safety: Map<string, number> = new Map<string, number>();
    let vDone = 0;
    this.emit(ScreeningPhase.VERIFY, 0, shortlist.length, 0, verifyMessage);
    for (const node of shortlist) {
      if (this.isCancelled()) {
        return this.cancelledReport();
      }
      let oks = 0;
      let totalMs = 0;
      if (multiVerify) {
        // 3-sample verification (source: candidate verification 3 probes).
        for (let sample = 0; sample < 3; sample++) {
          const d: number = await this.sampleDelay(node.name, PROBE_URL);
          if (d >= 0) {
            oks++;
            totalMs += d;
          }
        }
      } else if (node.delayMs >= 0) {
        // Fast path: the NETWORK phase success IS the qualification sample.
        oks = 1;
        totalMs = node.delayMs;
      }
      if (oks === 0) {
        vDone++;
        this.emit(ScreeningPhase.VERIFY, vDone, shortlist.length, verified.length, verifyMessage);
        continue;
      }
      const avgDelay = totalMs / oks;
      node.delayMs = Math.round(avgDelay);
      const reliability: number = multiVerify ? oks / 3.0 : 1.0;

      let chatgptReachable = false;
      let purity: NodePuritySnapshot | null = null;
      // Start the independent ChatGPT + purity I/O together; the shortlist
      // verification previously awaited them serially per node.
      let chatgptTask: Promise<boolean> | null = null;
      let purityTask: Promise<NodePuritySnapshot | null> | null = null;
      try {
        if (this.probeChatGpt !== undefined) {
          chatgptTask = this.probeChatGpt(node.name).catch((): boolean => false);
        }
      } catch (err) {
        chatgptTask = Promise.resolve(false);
      }
      try {
        if (this.fetchPurity !== undefined) {
          purityTask = this.fetchPurity(node.name).catch((): NodePuritySnapshot | null => null);
        }
      } catch (err) {
        purityTask = Promise.resolve(null);
      }
      if (chatgptTask !== null) {
        chatgptReachable = await chatgptTask;
      }
      if (purityTask !== null) {
        purity = await purityTask;
      }

      const ipurePurity = purity !== null && purity.ipure !== undefined ? purity.ipure.purity : 0;
      const ipcecePurity = purity !== null && purity.ipcece !== undefined ? purity.ipcece.purity : 0;
      const input: CompositeScoreInput = {
        avgDelayMs: avgDelay,
        reliability: reliability,
        ipurePurity: ipurePurity,
        ipcecePurity: ipcecePurity,
        ipureComplete: purity !== null && purity.ipure !== undefined && purity.ipure.complete,
        ipceceComplete: purity !== null && purity.ipcece !== undefined && purity.ipcece.complete,
        ai: chatgptReachable ? 100 : 0,
        social: 0,
        streaming: 0,
        gaming: 0,
        ecommerce: 0,
        email: 0
      };
      const scored = computeCompositeScore(input, this.config.weights, this.config.requireStrictUnknownNotClean);
      // Verification gate: with multi-verify ON, 2/3 samples must pass (a
      // single lucky probe never qualifies); with it OFF the network-phase
      // success already qualified the node.
      const veto: boolean = purity !== null && (purity.isolated ||
        purity.ipure?.hardVeto === true || purity.ipcece?.hardVeto === true);
      const risk: boolean = purity !== null &&
        (purity.ipure?.riskFlag === true || purity.ipcece?.riskFlag === true);
      const unknown: boolean = scored.estimated || purity?.ipure?.estimated === true ||
        purity?.ipcece?.estimated === true;
      const qualified: boolean = !veto && (!multiVerify || oks >= 2);
      if (qualified) {
        const reachability: number = this.probeChatGpt !== undefined && !chatgptReachable ? 3 : 0;
        safety.set(node.name, reachability + (risk ? 2 :
          (this.config.requireStrictUnknownNotClean && unknown ? 1 : 0)));
        verified.push({
          node: node,
          status: 'qualified',
          compositeScore: scored.score,
          healthScore: node.delayMs
        });
      }
      vDone++;
      this.emit(ScreeningPhase.VERIFY, vDone, shortlist.length, verified.length, verifyMessage);
    }

    // Phase: EVALUATED — rank; enforce never-empty-pool.
    if (this.isCancelled()) {
      return this.cancelledReport();
    }
    const weighted: boolean = isScoringEnabled(this.config);
    if (!weighted) {
      for (const verdict of verified) {
        verdict.compositeScore = latencyDerivedScore(verdict.node.delayMs);
      }
    }
    verified.sort((a: ScreeningVerdict, b: ScreeningVerdict): number => {
      const tier: number = (safety.get(a.node.name) ?? 0) - (safety.get(b.node.name) ?? 0);
      if (tier !== 0) { return tier; }
      const left: number = this.preferenceDelay(a.node);
      const right: number = this.preferenceDelay(b.node);
      if (left !== right) { return left - right; }
      if (a.node.delayMs !== b.node.delayMs) { return a.node.delayMs - b.node.delayMs; }
      if (weighted && a.compositeScore !== b.compositeScore) { return b.compositeScore - a.compositeScore; }
      return tierRank(a.node.regionTier) - tierRank(b.node.regionTier) || compareNames(a.node.name, b.node.name);
    });
    if (verified.length === 0 && previousVetted.length > 0) {
      this.emit(ScreeningPhase.EVALUATED, shortlist.length, shortlist.length, 0,
        '无合格节点，保留既有名单');
      const out: ScreeningReport = {
        phase: ScreeningPhase.EVALUATED,
        evaluated: [],
        preservedPrevious: true,
        cancelled: false
      };
      return out;
    }
    this.emit(ScreeningPhase.EVALUATED, shortlist.length, shortlist.length, verified.length, '评估完成');
    const finalOut: ScreeningReport = {
      phase: ScreeningPhase.EVALUATED,
      evaluated: verified,
      preservedPrevious: false,
      cancelled: false
    };
    return finalOut;
  }

  /** Shortlist ordering: alive nodes by delay, then tier, then name. */
  private preferenceDelay(node: ProxyNode): number {
    const preferred: Array<string> = this.config.preferredRegions;
    if (!preferred || preferred.length === 0) { return node.delayMs; }
    const index: number = preferred.indexOf(node.regionCode);
    return node.delayMs + (index < 0 ? 30 : Math.min(30, index * 10));
  }

  private rankForShortlist(alive: Array<ProxyNode>): Array<ProxyNode> {
    const ranked = alive.slice();
    ranked.sort((a: ProxyNode, b: ProxyNode): number => {
      const left: number = this.preferenceDelay(a);
      const right: number = this.preferenceDelay(b);
      if (left !== right) { return left - right; }
      if (a.delayMs !== b.delayMs) {
        return a.delayMs - b.delayMs;
      }
      const ta = tierRank(a.regionTier);
      const tb = tierRank(b.regionTier);
      if (ta !== tb) {
        return ta - tb;
      }
      return compareNames(a.name, b.name);
    });
    return ranked;
  }

  private cancelledReport(): ScreeningReport {
    const out: ScreeningReport = {
      phase: ScreeningPhase.IDLE,
      evaluated: [],
      preservedPrevious: false,
      cancelled: true
    };
    return out;
  }
}

/** Re-export for typed imports downstream (kept minimal, no cycles). */
export { defaultScoreWeights };
