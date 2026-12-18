/** Small fresh-probe shortlist and confirmation rules for a user-triggered race. */
export const FAST_AUTO_SELECT_WARM_LIMIT: number = 12;
export const FAST_AUTO_SELECT_COLD_LIMIT: number = 8;
export const FAST_AUTO_SELECT_CONFIRM_ROUNDS: number = 3;

export interface AutoSelectConfirmRound {
  activeMs: number;
  candidateMs: number;
}

export function buildFastAutoSelectShortlist(candidates: Array<string>, incumbent: string): Array<string> {
  const unique: Array<string> = [];
  for (const name of candidates) {
    if (name.length > 0 && unique.indexOf(name) < 0) {
      unique.push(name);
    }
  }
  const warm: boolean = incumbent.length > 0 && unique.indexOf(incumbent) >= 0;
  const selected: Array<string> = [];
  if (warm) {
    selected.push(incumbent);
  }
  const limit: number = warm ? FAST_AUTO_SELECT_WARM_LIMIT : FAST_AUTO_SELECT_COLD_LIMIT;
  for (const name of unique) {
    if (name !== incumbent && selected.length < limit) {
      selected.push(name);
    }
  }
  return selected;
}

export function confirmedAutoSelectUpgrade(rounds: Array<AutoSelectConfirmRound>,
  minGainMs: number): boolean {
  if (rounds.length !== FAST_AUTO_SELECT_CONFIRM_ROUNDS) {
    return false;
  }
  let betterRounds: number = 0;
  for (const round of rounds) {
    const gain: number = round.activeMs - round.candidateMs;
    if (Number.isFinite(round.activeMs) && Number.isFinite(round.candidateMs) &&
      round.activeMs > 0 && round.candidateMs > 0 && gain >= minGainMs) {
      betterRounds++;
    }
  }
  return betterRounds >= 2;
}
