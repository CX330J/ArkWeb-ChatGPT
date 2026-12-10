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
/** Default bounded concurrency for the network phase. */
export const DEFAULT_CONCURRENCY = 4;
/** Finalist count: max(6, 2 × slots) — `pw2-scan-session.lua:3`. */
export function finalistLimit(slots: number): number {
  return Math.max(6, 2 * slots);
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

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(resolve, ms);
  });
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

  constructor(config: NodeFilterConfig, probeDelay: ProbeDelayFn, token?: CancellationToken,
    probeChatGpt?: ProbeChatGptFn, fetchPurity?: FetchPurityFn, onProgress?: ProgressFn,
    slots?: number, concurrency?: number) {
    this.config = config;
    this.probeDelay = probeDelay;
    this.probeChatGpt = probeChatGpt;
    this.fetchPurity = fetchPurity;
    this.onProgress = onProgress;
    this.token = token !== undefined ? token : new CancellationToken();
    this.slots = slots !== undefined ? slots : 5;
    this.concurrency = concurrency !== undefined ? concurrency : DEFAULT_CONCURRENCY;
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
    const alive: Array<ProxyNode> = [];
    let done = 0;
    const batches: Array<Array<ProxyNode>> = [];
    for (let i = 0; i < candidates.length; i += this.concurrency) {
      batches.push(candidates.slice(i, i + this.concurrency));
    }
    this.emit(ScreeningPhase.NETWORK, 0, candidates.length, 0, '连通性探测');
    for (const batch of batches) {
      if (this.isCancelled()) {
        return this.cancelledReport();
      }
      const results = await Promise.all(batch.map((n: ProxyNode): Promise<number> =>
        this.probeDelay(n.name, PROBE_URL, PROBE_TIMEOUT_MS)));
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
    }

    // Phase: PLANNING — freeze the shortlist: max(6, 2 × slots).
    if (this.isCancelled()) {
      return this.cancelledReport();
    }
    this.emit(ScreeningPhase.PLANNING, 0, alive.length, alive.length, '候选冻结');
    const shortlist = this.rankForShortlist(alive).slice(0, finalistLimit(this.slots));
    this.emit(ScreeningPhase.PLANNING, shortlist.length, alive.length, shortlist.length, '候选冻结完成');

    // Phase: VERIFY — ChatGPT + purity sampling + multi-sample re-probe.
    const verified: Array<ScreeningVerdict> = [];
    let vDone = 0;
    this.emit(ScreeningPhase.VERIFY, 0, shortlist.length, 0, '多重复核');
    for (const node of shortlist) {
      if (this.isCancelled()) {
        return this.cancelledReport();
      }
      // 3-sample verification (source: candidate verification 3 probes).
      let oks = 0;
      let totalMs = 0;
      for (let sample = 0; sample < 3; sample++) {
        const d = await this.probeDelay(node.name, PROBE_URL, PROBE_TIMEOUT_MS);
        if (d >= 0) {
          oks++;
          totalMs += d;
        }
      }
      if (oks === 0) {
        vDone++;
        this.emit(ScreeningPhase.VERIFY, vDone, shortlist.length, verified.length, '多重复核');
        continue;
      }
      const avgDelay = totalMs / oks;
      node.delayMs = Math.round(avgDelay);

      let chatgptReachable = false;
      if (this.probeChatGpt !== undefined) {
        chatgptReachable = await this.probeChatGpt(node.name);
      }
      let purity: NodePuritySnapshot | null = null;
      if (this.fetchPurity !== undefined) {
        purity = await this.fetchPurity(node.name);
      }

      const ipurePurity = purity !== null && purity.ipure !== undefined ? purity.ipure.purity : 0;
      const ipcecePurity = purity !== null && purity.ipcece !== undefined ? purity.ipcece.purity : 0;
      const input: CompositeScoreInput = {
        avgDelayMs: avgDelay,
        reliability: oks / 3.0,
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
      // Verification gate: 2/3 samples must pass (proven nodes) — a single
      // lucky probe never qualifies.
      if (oks >= 2) {
        verified.push({
          node: node,
          status: 'qualified',
          compositeScore: scored.score,
          healthScore: node.delayMs
        });
      }
      vDone++;
      this.emit(ScreeningPhase.VERIFY, vDone, shortlist.length, verified.length, '多重复核');
    }

    // Phase: EVALUATED — rank; enforce never-empty-pool.
    if (this.isCancelled()) {
      return this.cancelledReport();
    }
    verified.sort((a: ScreeningVerdict, b: ScreeningVerdict): number => {
      if (a.compositeScore !== b.compositeScore) {
        return b.compositeScore - a.compositeScore;
      }
      return a.node.name < b.node.name ? -1 : 1;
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
  private rankForShortlist(alive: Array<ProxyNode>): Array<ProxyNode> {
    const ranked = alive.slice();
    ranked.sort((a: ProxyNode, b: ProxyNode): number => {
      if (a.delayMs !== b.delayMs) {
        return a.delayMs - b.delayMs;
      }
      const ta = tierRank(a.regionTier);
      const tb = tierRank(b.regionTier);
      if (ta !== tb) {
        return ta - tb;
      }
      return a.name < b.name ? -1 : 1;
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
