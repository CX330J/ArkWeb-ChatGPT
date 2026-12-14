/**
 * SmartScorer.ets — exact OpenWrt scoring formulas, EWMA updates, viability
 * gate, hysteresis, and the reputation isolation state machine.
 *
 * Sources (analysis-openwrt.md):
 * - §3.6.1 chain health score (lower is better) — `webshare-health-v3.1.rb:470-538`
 * - §3.6.2 composite score (higher is better) — `pw2-quick-policy.lua` +
 *   older `pw2-country-policy.lua:160-168` unknown≠clean semantics
 * - §3.6.4 anti-flap EWMA constants — `webshare-health-v3.1.rb:804-835`
 * - §3.7.3 reputation state machine — `pw2-stability.lua:54-78`
 * - §3.8.1 incumbent keep (dwell + both-gate replacement) — `pw2-stability.lua:96-101`
 */

import {
  NodeFilterConfig,
  RegionTier,
  ScoreWeights
} from '../../contracts/ProxyContracts';

/** Minimum samples before the Laplace-smoothed score is trusted. */
export const MIN_SAMPLES = 6;
/** Peer-relative speed/TLS penalty cap. */
const PEER_PENALTY_CAP = 250;
/** Isolation hold time after a hard flag (seconds). */
export const ISOLATION_HOLD_SECONDS = 1800;
/** Minimum spacing between reputation samples (seconds). */
export const MIN_SAMPLE_SPACING_SECONDS = 240;
/** Risk confirmations needed to isolate. */
export const RISK_CONFIRMATIONS = 2;
/** Clean confirmations needed to recover. */
export const RECOVERY_CONFIRMATIONS = 3;
/** Minimum dwell before a replacement is even considered (seconds). */
export const MIN_DWELL_SECONDS = 21600;

/** Rolling sample statistics for one chain (2-hop probe history). */
export interface ChainSampleStats {
  total: number;
  ok: number;
  /** Median delay across recent probes (ms). */
  medianDelayMs: number;
  /** p90 − median jitter (ms). */
  jitterMs: number;
  /** Node-level EWMA failure probability [0..1]. */
  ewmaFail: number;
  /** Host-level EWMA failure probability [0..1] (shared transit hostname). */
  hostEwmaFail: number;
  /** Latest probe delay (ms), 0/‑1 when unknown. */
  lastDelayMs: number;
  /** Latest success rate [0..1]. */
  successRate: number;
  /** AI-endpoint probe delay (ms), 0 when unmeasured. */
  aiDelayMs: number;
  /** Fresh measured throughput (KB/s), 0 when unmeasured. */
  kbPerSec: number;
  /** Fresh measured TLS handshake time (ms), 0 when unmeasured. */
  tlsMs: number;
}

/** Default empty stats. */
export function emptyChainStats(): ChainSampleStats {
  return {
    total: 0,
    ok: 0,
    medianDelayMs: 0,
    jitterMs: 0,
    ewmaFail: 0,
    hostEwmaFail: 0,
    lastDelayMs: 0,
    successRate: 0,
    aiDelayMs: 0,
    kbPerSec: 0,
    tlsMs: 0
  };
}

/**
 * Chain health score — LOWER IS BETTER (§3.6.1, verbatim formulas):
 * ```
 * adjusted_success = (ok + 2) / (total + 4)          // Laplace smoothing
 * sample_penalty   = max(MIN_SAMPLES - total, 0) * 30
 * fail_penalty     = (1 - adjusted_success) * 1200
 * jitter_penalty   = min(jitter, 400) * 0.6
 * ewma_penalty     = ewma_fail * 600
 * host_penalty     = host_ewma_fail * 800
 * ai_penalty       = ai_ms > 1800 ? min((ai_ms-1800)*0.2, 600) : 0
 * speed_penalty    = peer-relative, capped at 250
 * score = (median || 2000) + Σ penalties
 * ```
 *
 * @param peerBestKb best fresh peer throughput (KB/s); 0 disables the speed term
 * @param peerMinTlsMs fastest fresh peer TLS (ms); 0 disables the TLS term
 */
export function computeChainHealthScore(stats: ChainSampleStats, peerBestKb?: number,
  peerMinTlsMs?: number): number {
  const total = stats.total;
  const ok = stats.ok;
  const adjustedSuccess = (ok + 2.0) / (total + 4.0);
  const samplePenalty = Math.max(MIN_SAMPLES - total, 0) * 30;
  const failPenalty = (1.0 - adjustedSuccess) * 1200;
  const jitterPenalty = Math.min(Math.max(stats.jitterMs, 0), 400) * 0.6;
  const ewmaPenalty = stats.ewmaFail * 600;
  const hostPenalty = stats.hostEwmaFail * 800;
  const aiPenalty = stats.aiDelayMs > 1800
    ? Math.min((stats.aiDelayMs - 1800) * 0.2, 600)
    : 0;

  let speedPenalty = 0;
  const reference = peerBestKb !== undefined ? peerBestKb : 0;
  // kb/s: only penalise if materially slower than the best fresh peer.
  if (stats.kbPerSec > 0 && reference > 0) {
    const materiallySlower = stats.kbPerSec < reference * 0.65 && (reference - stats.kbPerSec) >= 10.0;
    if (materiallySlower) {
      speedPenalty += Math.max(1.0 - stats.kbPerSec / reference, 0.0) * 250;
    }
  }
  // TLS: only penalise if > 600 ms slower than the fastest fresh peer.
  const minTls = peerMinTlsMs !== undefined ? peerMinTlsMs : 0;
  if (stats.tlsMs > 0 && minTls > 0) {
    const tlsOver = stats.tlsMs - minTls - 600;
    if (tlsOver > 0) {
      speedPenalty += tlsOver * 0.2;
    }
  }
  if (speedPenalty > PEER_PENALTY_CAP) {
    speedPenalty = PEER_PENALTY_CAP;
  }

  const median = stats.medianDelayMs > 0 ? stats.medianDelayMs : 2000;
  return median + jitterPenalty + failPenalty + samplePenalty
    + ewmaPenalty + hostPenalty + aiPenalty + speedPenalty;
}

/** Viability gate (§3.6.1, `:530-538`): samples/last-delay/success/EWMA all pass. */
export function isChainViable(stats: ChainSampleStats, config: NodeFilterConfig): boolean {
  return stats.total >= config.minSamples
    && stats.lastDelayMs > 0
    && stats.successRate >= config.minSuccessRate
    && stats.ewmaFail <= config.maxEwmaFail;
}

/**
 * EWMA update (§3.6.4): node fail `0.82x + 0.18`, node ok `0.90x`;
 * host fail `0.75x + 0.25`, host ok `0.85x`.
 */
export function updateEwma(prev: number, failed: boolean, isHostLevel: boolean): number {
  if (isHostLevel) {
    return failed ? prev * 0.75 + 0.25 : prev * 0.85;
  }
  return failed ? prev * 0.82 + 0.18 : prev * 0.90;
}

/** Composite-score input: one row per scoring dimension. */
export interface CompositeScoreInput {
  /** Avg delay (ms); 99 when unknown (source convention). */
  avgDelayMs: number;
  /** Reliability in [0..1]; 0.9 default in the source. */
  reliability: number;
  /** NodePuritySnapshot-derived dimension values (already 0..100). */
  ipurePurity: number;
  ipcecePurity: number;
  ipureComplete: boolean;
  ipceceComplete: boolean;
  /** Scenario scores from IPure (0..100); 0 = unmeasured. */
  ai: number;
  social: number;
  streaming: number;
  gaming: number;
  ecommerce: number;
  email: number;
}

/** Composite-score result. */
export interface CompositeScoreResult {
  /** Final weighted score, higher is better (0..100). */
  score: number;
  /** True when any dimension was unknown → unknown ≠ clean applied. */
  estimated: boolean;
  /** Clamp helper for callers (risk band = floor((100-score)/5)). */
  riskBand: number;
}

const UNKNOWN_PURITY = 30;
const LOW_CONFIDENCE_CAP = 65;

/** Default 9 weights (sum 100) — `pw2-desktop-preferences.lua:11`. */
export function defaultScoreWeights(): ScoreWeights {
  return {
    ai: 40,
    ipure: 35,
    quality: 20,
    ipcece: 5,
    social: 0,
    streaming: 0,
    gaming: 0,
    ecommerce: 0,
    email: 0
  };
}

/** Normalize any weight set so it sums to exactly 100 (source `:36`). */
export function normalizeWeights(weights: ScoreWeights): ScoreWeights {
  const sum = weights.ai + weights.ipure + weights.quality + weights.ipcece
    + weights.social + weights.streaming + weights.gaming + weights.ecommerce + weights.email;
  const out: ScoreWeights = {
    ai: 0, ipure: 0, quality: 0, ipcece: 0, social: 0,
    streaming: 0, gaming: 0, ecommerce: 0, email: 0
  };
  if (sum <= 0) {
    return defaultScoreWeights();
  }
  out.ai = weights.ai * 100.0 / sum;
  out.ipure = weights.ipure * 100.0 / sum;
  out.quality = weights.quality * 100.0 / sum;
  out.ipcece = weights.ipcece * 100.0 / sum;
  out.social = weights.social * 100.0 / sum;
  out.streaming = weights.streaming * 100.0 / sum;
  out.gaming = weights.gaming * 100.0 / sum;
  out.ecommerce = weights.ecommerce * 100.0 / sum;
  out.email = weights.email * 100.0 / sum;
  return out;
}

function clamp100(v: number): number {
  if (v < 0) {
    return 0;
  }
  if (v > 100) {
    return 100;
  }
  return v;
}

/**
 * Composite score — HIGHER IS BETTER (§3.6.2).
 *
 * `quality = clamp(100/(1+max(0,delay)/1.5)*0.6 + clamp(reliability*100)*0.4)`.
 * Unknown purity defaults to 30 (`unknown ≠ clean`); `strictUnknownNotClean`
 * additionally caps incomplete-source purity contributions at 65 (low
 * confidence) — mirrors the older scorer's confidence rules.
 */
export function computeCompositeScore(input: CompositeScoreInput, weights: ScoreWeights,
  strictUnknownNotClean: boolean): CompositeScoreResult {
  const norm = normalizeWeights(weights);
  const delay = input.avgDelayMs > 0 ? input.avgDelayMs : 99;
  const latencyComponent = 100.0 / (1.0 + Math.max(0, delay) / 1.5);
  const reliabilityComponent = clamp100(input.reliability * 100.0);
  const quality = clamp100(latencyComponent * 0.6 + reliabilityComponent * 0.4);

  let ipure = input.ipurePurity;
  let ipcece = input.ipcecePurity;
  let estimated = false;
  if (input.ipurePurity <= 0) {
    ipure = UNKNOWN_PURITY;
    estimated = true;
  } else if (strictUnknownNotClean && !input.ipureComplete) {
    ipure = Math.min(ipure, LOW_CONFIDENCE_CAP);
    estimated = true;
  }
  if (input.ipcecePurity <= 0) {
    ipcece = UNKNOWN_PURITY;
    estimated = true;
  } else if (strictUnknownNotClean && !input.ipceceComplete) {
    ipcece = Math.min(ipcece, LOW_CONFIDENCE_CAP);
    estimated = true;
  }

  // Inline the nine weighted terms (same left-to-right accumulation order as
  // the old `weighted(values, weights)` helper) so each scored candidate no
  // longer allocates two 9-element arrays per call.
  const score = clamp100(input.ai) * norm.ai / 100.0
    + clamp100(ipure) * norm.ipure / 100.0
    + clamp100(quality) * norm.quality / 100.0
    + clamp100(ipcece) * norm.ipcece / 100.0
    + clamp100(input.social) * norm.social / 100.0
    + clamp100(input.streaming) * norm.streaming / 100.0
    + clamp100(input.gaming) * norm.gaming / 100.0
    + clamp100(input.ecommerce) * norm.ecommerce / 100.0
    + clamp100(input.email) * norm.email / 100.0;
  const riskBand = Math.floor((100.0 - score) / 5.0);
  const result: CompositeScoreResult = { score: score, estimated: estimated, riskBand: riskBand };
  return result;
}

/**
 * Incumbent hysteresis (§3.8.1, `pw2-stability.lua:96-101`): hold during the
 * minimum dwell; afterwards replace only when BOTH `best >= old + delta`
 * AND `best >= old * ratio`.
 */
export function shouldKeepIncumbent(incumbentScore: number, bestScore: number,
  selectedAtSec: number, nowSec: number, config: NodeFilterConfig): boolean {
  const dwell = config.dwellSeconds > 0 ? config.dwellSeconds : MIN_DWELL_SECONDS;
  if (nowSec - selectedAtSec < dwell) {
    return true;
  }
  const delta = config.replacePointDelta;
  const ratio = config.replaceRatio > 0 ? config.replaceRatio : 1.25;
  const beatsByPoints = bestScore >= incumbentScore + delta;
  const beatsByRatio = bestScore >= incumbentScore * ratio;
  return !(beatsByPoints && beatsByRatio);
}

/**
 * Reputation state machine (§3.7.3, `pw2-stability.lua:54-78`).
 *
 * Key properties (all unit-tested):
 * - `unknown ≠ clean`: missing evidence changes nothing;
 * - cached evidence (`evidenceKey === lastEvidenceKey`) cannot confirm;
 * - samples must be ≥ 240 s apart;
 * - a hard flag isolates immediately (`holdUntil = now + 1800`);
 * - risk needs 2 confirmations to isolate;
 * - recovery needs 3 clean confirmations and `now >= holdUntil`.
 */
export interface ReputationState {
  bad: number;
  good: number;
  isolated: boolean;
  holdUntil: number;
  lastEvidenceKey: string;
  lastSampleAt: number;
}

export interface ReputationReport {
  /** Evidence key (e.g. ip + checkedAt bucket); '' when no fresh evidence. */
  evidenceKey: string;
  /** Hard flag (tor/bogon/abuse≥50) — isolates immediately. */
  hard: boolean;
  /** Number of risk signals in this report (0 = clean). */
  risk: number;
  /** Number of passing signals (clean + complete) in this report. */
  passed: number;
  /** Sample timestamp (sec). */
  atSec: number;
}

export function emptyReputationState(nowSec: number): ReputationState {
  return {
    bad: 0,
    good: 0,
    isolated: false,
    holdUntil: 0,
    lastEvidenceKey: '',
    lastSampleAt: 0
  };
}

export function updateReputationState(prev: ReputationState, report: ReputationReport,
  nowSec: number): ReputationState {
  const state: ReputationState = {
    bad: prev.bad,
    good: prev.good,
    isolated: prev.isolated,
    holdUntil: prev.holdUntil,
    lastEvidenceKey: prev.lastEvidenceKey,
    lastSampleAt: prev.lastSampleAt
  };
  // Hard flag: isolate immediately — but never on the SAME cached evidence.
  if (report.hard && report.evidenceKey !== state.lastEvidenceKey) {
    state.isolated = true;
    state.holdUntil = Math.max(state.holdUntil, nowSec + ISOLATION_HOLD_SECONDS);
  }
  // Missing / cached / too-frequent evidence: no state change (unknown ≠ clean).
  // The spacing rule only applies once a real sample has been recorded
  // (lastEvidenceKey empty = never sampled, so the first sample is admitted).
  if (report.evidenceKey.length === 0 || report.evidenceKey === state.lastEvidenceKey
    || (state.lastEvidenceKey !== '' && nowSec - state.lastSampleAt < MIN_SAMPLE_SPACING_SECONDS)) {
    return state;
  }
  if (report.hard || report.risk > 0) {
    state.bad += 1;
    state.good = 0;
    if (report.hard || state.bad >= RISK_CONFIRMATIONS) {
      state.isolated = true;
      state.holdUntil = nowSec + ISOLATION_HOLD_SECONDS;
    }
  } else if (report.passed >= 2 && report.risk === 0) {
    state.bad = 0;
    state.good += 1;
    if (state.good >= RECOVERY_CONFIRMATIONS && nowSec >= state.holdUntil) {
      state.isolated = false;
    }
  }
  state.lastEvidenceKey = report.evidenceKey;
  state.lastSampleAt = report.atSec > 0 ? report.atSec : nowSec;
  return state;
}

/** Preferred-tier ordering helper for planning (US → JP → SG → others). */
export function tierRank(tier: RegionTier): number {
  if (tier === RegionTier.UNITED_STATES) {
    return 0;
  }
  if (tier === RegionTier.JAPAN) {
    return 1;
  }
  if (tier === RegionTier.SINGAPORE) {
    return 2;
  }
  if (tier === RegionTier.SUPPORTED) {
    return 3;
  }
  if (tier === RegionTier.UNKNOWN) {
    return 4;
  }
  return 5;
}
