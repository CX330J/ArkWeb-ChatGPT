/**
 * The short deadline only applies when another eligible route has a fresh
 * delay sample. Without a reserve, allow the current handshake to finish
 * within the existing hard health limit. Only the in-flight HEAD can be
 * interrupted. Selection writes and both controller readbacks stay ordered.
 */
export class HandoffProofDeadline {
  private readonly started: number;
  private readonly withReserveMs: number;
  private readonly hardMs: number;
  private timer: number = -1;
  private revision: number = 0;
  private reserveReady: boolean = false;
  private cancel: (() => void) | null = null;
  private closed: boolean = false;
  expired: boolean = false;

  constructor(started: number, withReserveMs: number, hardMs: number) {
    this.started = started;
    this.withReserveMs = Math.min(withReserveMs, hardMs);
    this.hardMs = hardMs;
  }

  attach(cancel: () => void): void {
    if (this.closed) { return; }
    this.cancel = cancel;
    this.arm();
  }

  markReserveReady(): void {
    if (this.closed || this.reserveReady) { return; }
    this.reserveReady = true;
    this.arm();
  }

  finish(): void {
    this.closed = true;
    this.cancel = null;
    this.clearTimer();
  }

  private clearTimer(): void {
    this.revision++;
    if (this.timer !== -1) { clearTimeout(this.timer); this.timer = -1; }
  }

  private arm(): void {
    if (this.cancel === null) { return; }
    this.clearTimer();
    const revision: number = this.revision;
    const budget: number = this.reserveReady ? this.withReserveMs : this.hardMs;
    const remaining: number = Math.min(budget, this.started + budget - Date.now());
    if (remaining <= 0) { this.expire(); return; }
    this.timer = setTimeout((): void => {
      if (this.closed || this.revision !== revision) { return; }
      this.timer = -1;
      this.expire();
    }, remaining);
  }

  private expire(): void {
    const cancel: (() => void) | null = this.cancel;
    if (this.closed || cancel === null) { return; }
    this.expired = true;
    this.finish();
    cancel();
  }
}
