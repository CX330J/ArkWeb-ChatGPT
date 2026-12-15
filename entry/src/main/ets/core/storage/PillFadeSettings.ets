/** User-facing values are transparency percentages. ArkUI takes opacity. */
export const PILL_FADE_KEY: string = 'ui.edge_pill.fade.v1';
export const PILL_MAX_FADE: number = 80;
export const PILL_MAX_DELAY: number = 60;

export interface PillFadeOptions {
  enabled: boolean;
  docked: number;
  idle: number;
  seconds: number;
}

function limit(value: number, min: number, max: number, fallback: number): number {
  const next: number = Number.isFinite(value) ? Math.round(value) : fallback;
  return Math.max(min, Math.min(max, next));
}

export function pillFadeOptions(enabled: boolean = true, docked: number = 25,
  idle: number = 60, seconds: number = 6): PillFadeOptions {
  const edge: number = limit(docked, 0, PILL_MAX_FADE, 25);
  return {
    enabled: enabled !== false,
    docked: edge,
    idle: limit(idle, edge, PILL_MAX_FADE, 60),
    seconds: limit(seconds, 1, PILL_MAX_DELAY, 6)
  };
}

export function readPillFade(raw: string): PillFadeOptions {
  if (raw) {
    try {
      const saved: PillFadeOptions = JSON.parse(raw) as PillFadeOptions;
      if (saved) {
        return pillFadeOptions(saved.enabled, saved.docked, saved.idle, saved.seconds);
      }
    } catch (err) {
      // A malformed appearance preference must not block the web shell.
    }
  }
  return pillFadeOptions();
}

export function pillOpacityFor(options: PillFadeOptions, active: boolean, idle: boolean): number {
  if (active || !options.enabled) { return 1; }
  return (100 - (idle ? options.idle : options.docked)) / 100;
}
