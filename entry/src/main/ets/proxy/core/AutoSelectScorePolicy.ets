import { AutoSelectScoreWeights } from '../../contracts/ProxyContracts';

/** 100% preserves the shipped scoring formula term-for-term. */
export function defaultAutoSelectScoreWeights(): AutoSelectScoreWeights {
  return {
    latency: 100,
    success: 100,
    jitter: 100,
    nodeFailure: 100,
    hostFailure: 100,
    sampleConfidence: 100
  };
}

export function normalizeAutoSelectWeight(value: number | undefined): number {
  if (typeof value !== 'number' || !Number.isFinite(value)) {
    return 100;
  }
  return Math.max(0, Math.min(300, Math.round(value)));
}

export function hasAutoSelectScoreWeight(weights: AutoSelectScoreWeights): boolean {
  return weights.latency + weights.success + weights.jitter + weights.nodeFailure +
    weights.hostFailure + weights.sampleConfidence > 0;
}

export function equalAutoSelectScoreWeights(a: AutoSelectScoreWeights, b: AutoSelectScoreWeights): boolean {
  return a.latency === b.latency && a.success === b.success && a.jitter === b.jitter &&
    a.nodeFailure === b.nodeFailure && a.hostFailure === b.hostFailure &&
    a.sampleConfidence === b.sampleConfidence;
}

/** Normalize legacy/malformed records without sharing a mutable default object. */
export function normalizeAutoSelectScoreWeights(
  value: AutoSelectScoreWeights | undefined): AutoSelectScoreWeights {
  if (value === undefined || value === null || typeof value !== 'object') {
    return defaultAutoSelectScoreWeights();
  }
  const result: AutoSelectScoreWeights = {
    latency: normalizeAutoSelectWeight(value.latency),
    success: normalizeAutoSelectWeight(value.success),
    jitter: normalizeAutoSelectWeight(value.jitter),
    nodeFailure: normalizeAutoSelectWeight(value.nodeFailure),
    hostFailure: normalizeAutoSelectWeight(value.hostFailure),
    sampleConfidence: normalizeAutoSelectWeight(value.sampleConfidence)
  };
  return hasAutoSelectScoreWeight(result) ? result : defaultAutoSelectScoreWeights();
}

export function latencyPreferredAutoSelectScoreWeights(): AutoSelectScoreWeights {
  return {
    latency: 200,
    success: 100,
    jitter: 50,
    nodeFailure: 50,
    hostFailure: 50,
    sampleConfidence: 50
  };
}
