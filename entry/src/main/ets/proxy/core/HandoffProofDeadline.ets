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
  private cancels: Set<() => void> = new Set<() => void>();
  private closed: boolean = false;
  expired: boolean = false;

  constructor(started: number, withReserveMs: number, hardMs: number) {
    this.started = started;
    this.withReserveMs = Math.min(withReserveMs, hardMs);
    this.hardMs = hardMs;
  }

  attach(cancel: () => void): void {
    if (this.closed) { return; }
    this.cancels.add(cancel);
    this.arm();
  }

  detach(cancel: () => void): void {
    if (!this.cancels.delete(cancel)) { return; }
    if (this.cancels.size === 0) { this.clearTimer(); }
  }

  markReserveReady(): void {
    if (this.closed || this.reserveReady) { return; }
    this.reserveReady = true;
    this.arm();
  }

  failFast(): void {
    if (this.closed) { return; }
    this.expired = true;
    this.expire();
  }

  finish(): void {
    this.closed = true;
    this.cancels.clear();
    this.clearTimer();
  }

  remainingMs(): number {
    if (this.closed || this.expired) { return 0; }
    const budget: number = this.reserveReady ? this.withReserveMs : this.hardMs;
    const remaining: number = Math.min(budget, this.started + budget - Date.now());
    if (remaining <= 0) {
      this.expired = true;
      return 0;
    }
    return remaining;
  }

  private clearTimer(): void {
    this.revision++;
    if (this.timer !== -1) { clearTimeout(this.timer); this.timer = -1; }
  }

  private arm(): void {
    if (this.cancels.size === 0) { return; }
    this.clearTimer();
    const revision: number = this.revision;
    const remaining: number = this.remainingMs();
    if (remaining <= 0) { this.expire(); return; }
    this.timer = setTimeout((): void => {
      if (this.closed || this.revision !== revision) { return; }
      this.timer = -1;
      this.expire();
    }, remaining);
  }

  private expire(): void {
    if (this.closed || this.cancels.size === 0) { return; }
    this.expired = true;
    const pending: Array<() => void> = [];
    this.cancels.forEach((cancel: () => void): void => { pending.push(cancel); });
    this.finish();
    pending.forEach((cancel: () => void): void => { cancel(); });
  }
}
