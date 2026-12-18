export const DEFAULT_AUTO_GAIN_MS: number = 30;

export function clampAutoGainMs(value: number): number {
  return Number.isFinite(value) ? Math.max(5, Math.min(500, Math.round(value))) : DEFAULT_AUTO_GAIN_MS;
}

export interface AutoSwitchGainEvaluation {
  activeMedianMs: number;
  candidateMedianMs: number;
  gainMs: number;
  minGainMs: number;
  eligible: boolean;
}

/** One gain calculation shared by every healthy automatic upgrade path. */
export class AutoSwitchPolicy {
  static evaluateGain(activeMedianMs: number, candidateMedianMs: number,
    configuredMinGainMs: number = DEFAULT_AUTO_GAIN_MS): AutoSwitchGainEvaluation {
    const gainMs: number = activeMedianMs - candidateMedianMs;
    const minGainMs: number = clampAutoGainMs(configuredMinGainMs);
    const eligible: boolean = Number.isFinite(activeMedianMs) &&
      Number.isFinite(candidateMedianMs) && activeMedianMs > 0 &&
      candidateMedianMs > 0 && gainMs >= minGainMs;
    return {
      activeMedianMs: activeMedianMs,
      candidateMedianMs: candidateMedianMs,
      gainMs: gainMs,
      minGainMs: minGainMs,
      eligible: eligible
    };
  }
}
