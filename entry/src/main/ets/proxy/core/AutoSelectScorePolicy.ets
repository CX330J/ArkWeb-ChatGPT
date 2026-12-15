import { AutoSelectScoreWeights } from '../../contracts/ProxyContracts';

/** Each field is a point budget. Together the six criteria are worth 100. */
export function defaultAutoSelectScoreWeights(): AutoSelectScoreWeights {
  return { latency: 42, success: 28, jitter: 5, nodeFailure: 18, hostFailure: 4, sampleConfidence: 3 };
}

export function latencyPreferredAutoSelectScoreWeights(): AutoSelectScoreWeights {
  return { latency: 65, success: 18, jitter: 3, nodeFailure: 10, hostFailure: 2, sampleConfidence: 2 };
}

export function normalizeAutoSelectWeight(value: number | undefined): number {
  if (typeof value !== 'number' || !Number.isFinite(value)) { return 0; }
  return Math.max(0, Math.min(100, Math.round(value)));
}

export function autoSelectWeightTotal(w: AutoSelectScoreWeights): number {
  return w.latency + w.success + w.jitter + w.nodeFailure + w.hostFailure + w.sampleConfidence;
}

export function hasAutoSelectScoreWeight(weights: AutoSelectScoreWeights): boolean {
  return autoSelectWeightTotal(weights) > 0;
}

export function equalAutoSelectScoreWeights(a: AutoSelectScoreWeights, b: AutoSelectScoreWeights): boolean {
  return a.latency === b.latency && a.success === b.success && a.jitter === b.jitter &&
    a.nodeFailure === b.nodeFailure && a.hostFailure === b.hostFailure &&
    a.sampleConfidence === b.sampleConfidence;
}

/** Preserve old custom ratios (0..300). The previous untouched six 100s become the new defaults. */
export function normalizeAutoSelectScoreWeights(value: AutoSelectScoreWeights | undefined): AutoSelectScoreWeights {
  if (!value || typeof value !== 'object') { return defaultAutoSelectScoreWeights(); }
  const input: Array<number> = [value.latency, value.success, value.jitter, value.nodeFailure,
    value.hostFailure, value.sampleConfidence];
  if (input.every((v: number): boolean => v === 100)) { return defaultAutoSelectScoreWeights(); }
  const raw: Array<number> = input.map((v: number): number =>
    typeof v === 'number' && Number.isFinite(v) ? Math.max(0, Math.min(300, Math.round(v))) : 0);
  const sum: number = raw.reduce((total: number, n: number): number => total + n, 0);
  if (!sum) { return defaultAutoSelectScoreWeights(); }
  const points: Array<number> = raw.map((v: number): number => Math.floor(v * 100 / sum));
  const remainder: Array<number> = raw.map((v: number): number => v * 100 % sum);
  let missing: number = 100 - points.reduce((total: number, n: number): number => total + n, 0);
  while (missing > 0) {
    let best: number = 0;
    for (let i: number = 1; i < remainder.length; i++) {
      if (remainder[i] > remainder[best]) { best = i; }
    }
    points[best]++;
    remainder[best] = -1;
    missing--;
  }
  return { latency: points[0], success: points[1], jitter: points[2], nodeFailure: points[3],
    hostFailure: points[4], sampleConfidence: points[5] };
}

export interface RouteScoreBreakdown {
  latencyPenalty: number;
  failPenalty: number;
  jitterPenalty: number;
  ewmaPenalty: number;
  hostPenalty: number;
  samplePenalty: number;
  cost: number;
  quality: number;
}

function unit(value: number): number {
  return Number.isFinite(value) ? Math.max(0, Math.min(1, value)) : 1;
}

/** Use live end-to-end milliseconds for the race and the median for historical ordering. */
export function evaluateRouteScore(weights: AutoSelectScoreWeights, delay: number, success: number,
  jitter: number, failure: number, hostFailure: number, samples: number, minSamples: number = 4): RouteScoreBreakdown {
  const latencyPenalty: number = weights.latency *
    (Number.isFinite(delay) && delay > 0 ? delay / (delay + 250) : 1);
  const failPenalty: number = weights.success * unit(1 - success);
  const jitterPenalty: number = weights.jitter * unit(jitter / 200);
  const ewmaPenalty: number = weights.nodeFailure * unit(failure * 2.5);
  const hostPenalty: number = weights.hostFailure * unit(hostFailure * 2);
  const samplePenalty: number = weights.sampleConfidence * unit(1 - samples / Math.max(1, minSamples));
  const cost: number = Math.min(100, Math.max(0, latencyPenalty + failPenalty + jitterPenalty +
    ewmaPenalty + hostPenalty + samplePenalty));
  return { latencyPenalty: latencyPenalty, failPenalty: failPenalty, jitterPenalty: jitterPenalty,
    ewmaPenalty: ewmaPenalty, hostPenalty: hostPenalty, samplePenalty: samplePenalty, cost: cost,
    quality: 100 - cost };
}
