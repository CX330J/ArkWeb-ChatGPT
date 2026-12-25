import { STICKY_PROBE_FAIL, STICKY_PROBE_OFFLINE } from '../chain/StickyHealthController';

/** Caller was deferred or preempted; this is not controller-offline (-2). */
export const PROBE_BUSY: number = -3;

export enum ProbePriority {
  RESERVE = 0,
  BACKGROUND = 1,
  NORMAL = 2,
  ACTIVE = 3,
  USER = 4
}

type ProbeExecutor = (remainingMs: number, pending: Set<() => void>) => Promise<number>;

interface ProbeWaiter {
  current: () => boolean;
  resolve: (value: number) => void;
  pending?: Set<() => void>;
  cancel: () => void;
  onSuccess?: (value: number) => void;
}

class ScheduledProbe {
  readonly key: string;
  readonly node: string;
  readonly url: string;
  readonly networkEpoch: number;
  readonly generation: number;
  readonly deadlineAt: number;
  readonly priority: ProbePriority;
  readonly execute: ProbeExecutor;
  readonly waiters: Set<ProbeWaiter> = new Set<ProbeWaiter>();
  readonly pending: Set<() => void> = new Set<() => void>();
  timerId: number = -1;
  settled: boolean = false;
  occupiesSlot: boolean = false;

  constructor(key: string, node: string, url: string, networkEpoch: number,
    generation: number, deadlineAt: number, priority: ProbePriority,
    execute: ProbeExecutor) {
    this.key = key;
    this.node = node;
    this.url = url;
    this.networkEpoch = networkEpoch;
    this.generation = generation;
    this.deadlineAt = deadlineAt;
    this.priority = priority;
    this.execute = execute;
  }

  hasCurrentWaiter(): boolean {
    for (const waiter of this.waiters) {
      if (waiter.current()) { return true; }
    }
    return false;
  }
}

interface ProbeObservation {
  wallMs: number;
  succeeded: boolean;
}

/** Process-local single flight and priority admission for Mihomo delay probes. */
export class ProxyProbeScheduler {
  private generation: number = -1;
  private networkEpoch: number = -1;
  private twoHop: boolean = false;
  private foreground: boolean = true;
  private adaptiveOneHopConcurrency: number = 8;
  private running: number = 0;
  private queue: Array<ScheduledProbe> = [];
  private readonly inFlight: Map<string, ScheduledProbe> = new Map<string, ScheduledProbe>();
  private observations: Array<ProbeObservation> = [];

  configure(generation: number, networkEpoch: number, twoHop: boolean, foreground: boolean): void {
    const changed: boolean = this.generation !== generation || this.networkEpoch !== networkEpoch;
    this.generation = generation;
    this.networkEpoch = networkEpoch;
    this.twoHop = twoHop;
    this.foreground = foreground;
    if (changed) {
      this.cancelQueued();
      const stale: Array<ScheduledProbe> = [];
      this.inFlight.forEach((flight: ScheduledProbe): void => { stale.push(flight); });
      for (const job of stale) {
        this.settle(job, STICKY_PROBE_OFFLINE);
      }
      this.inFlight.clear();
    }
    this.dispatch();
  }

  concurrency(): number {
    if (!this.foreground) {
      return Math.min(2, this.twoHop ? 4 : this.adaptiveOneHopConcurrency);
    }
    return this.twoHop ? 4 : this.adaptiveOneHopConcurrency;
  }

  cancelBackgroundReserves(): number {
    let cancelled: number = 0;
    const reserves: Array<ScheduledProbe> = [];
    this.inFlight.forEach((flight: ScheduledProbe): void => {
      if (flight.priority <= ProbePriority.RESERVE) { reserves.push(flight); }
    });
    for (const job of reserves) {
      this.settle(job, PROBE_BUSY);
      cancelled++;
    }
    this.queue = this.queue.filter((job: ScheduledProbe): boolean => !job.settled);
    this.dispatch();
    return cancelled;
  }

  cancelQueued(): void {
    const queued: Array<ScheduledProbe> = this.queue;
    this.queue = [];
    for (const job of queued) {
      this.settle(job, PROBE_BUSY);
    }
    this.dispatch();
  }

  invalidateFlights(): void {
    const flights: Array<ScheduledProbe> = [];
    this.inFlight.forEach((flight: ScheduledProbe): void => { flights.push(flight); });
    for (const job of flights) {
      this.settle(job, STICKY_PROBE_OFFLINE);
    }
    this.queue = [];
    this.inFlight.clear();
    this.dispatch();
  }

  probe(node: string, url: string, networkEpoch: number, timeoutMs: number,
    priority: ProbePriority, execute: ProbeExecutor, current: () => boolean,
    ownerCurrent?: () => boolean, pending?: Set<() => void>,
    onSuccess?: (value: number) => void): Promise<number> {
    const isCurrent = (): boolean => current() && (ownerCurrent === undefined || ownerCurrent());
    if (!node || !url || networkEpoch !== this.networkEpoch || !isCurrent()) {
      return Promise.resolve(STICKY_PROBE_OFFLINE);
    }
    const budgetClass: number = Math.max(1, Math.floor(timeoutMs / 250));
    const key: string = node + '\u0000' + url + '\u0000' + networkEpoch.toString() +
      '\u0000' + priority.toString() + '\u0000' + budgetClass.toString();
    const shared: ScheduledProbe | undefined = this.inFlight.get(key);
    if (shared !== undefined && shared.generation === this.generation) {
      return this.join(shared, isCurrent, pending, onSuccess);
    }
    if (priority === ProbePriority.USER) {
      this.cancelBackgroundReserves();
    }
    if (this.queue.length >= 256) {
      return Promise.resolve(PROBE_BUSY);
    }
    const budget: number = Math.max(1, Math.floor(timeoutMs));
    const job: ScheduledProbe = new ScheduledProbe(key, node, url, networkEpoch,
      this.generation, Date.now() + budget, priority, execute);
    const result: Promise<number> = this.join(job, isCurrent, pending, onSuccess);
    this.inFlight.set(key, job);
    this.queue.push(job);
    this.queue.sort((left: ScheduledProbe, right: ScheduledProbe): number => {
      if (left.priority !== right.priority) {
        return right.priority - left.priority;
      }
      return left.deadlineAt - right.deadlineAt;
    });
    job.timerId = setTimeout((): void => {
      const index: number = this.queue.indexOf(job);
      if (index >= 0) {
        this.queue.splice(index, 1);
      }
      this.settle(job, STICKY_PROBE_OFFLINE);
      this.dispatch();
    }, budget);
    this.dispatch();
    return result;
  }

  // Only the flight owns the HTTP abort handle. Each caller may detach independently.
  private join(job: ScheduledProbe, current: () => boolean, pending?: Set<() => void>,
    onSuccess?: (value: number) => void): Promise<number> {
    return new Promise<number>((resolve): void => {
      const waiter: ProbeWaiter = { current: current, resolve: resolve, pending: pending,
        onSuccess: onSuccess, cancel: (): void => {} };
      waiter.cancel = (): void => {
        if (!job.waiters.delete(waiter)) { return; }
        pending?.delete(waiter.cancel);
        resolve(STICKY_PROBE_OFFLINE);
        if (job.hasCurrentWaiter()) { return; }
        const index: number = this.queue.indexOf(job);
        if (index >= 0) { this.queue.splice(index, 1); }
        this.settle(job, STICKY_PROBE_OFFLINE);
        // Finish draining the owner's cancellation set before starting queued work.
        Promise.resolve().then((): void => this.dispatch());
      };
      job.waiters.add(waiter);
      pending?.add(waiter.cancel);
    });
  }

  private dispatch(): void {
    const limit: number = this.concurrency();
    while (this.running < limit && this.queue.length > 0) {
      const job: ScheduledProbe | undefined = this.queue.shift();
      if (job === undefined || job.settled) {
        continue;
      }
      const remaining: number = job.deadlineAt - Date.now();
      if (job.generation !== this.generation || job.networkEpoch !== this.networkEpoch ||
        !job.hasCurrentWaiter() || remaining <= 0) {
        this.settle(job, STICKY_PROBE_OFFLINE);
        continue;
      }
      this.running++;
      job.occupiesSlot = true;
      const startedAt: number = Date.now();
      job.execute(remaining, job.pending).then((delay: number): void => {
        if (job.settled) { return; }
        const current: boolean = job.generation === this.generation &&
          job.networkEpoch === this.networkEpoch && job.hasCurrentWaiter();
        const result: number = current && Date.now() <= job.deadlineAt
          ? delay : STICKY_PROBE_OFFLINE;
        this.observe(Date.now() - startedAt, result > 0);
        try { this.settle(job, result); } finally { this.dispatch(); }
      }).catch((_err: Error): void => {
        if (job.settled) { return; }
        this.observe(Date.now() - startedAt, false);
        this.settle(job, STICKY_PROBE_FAIL);
        this.dispatch();
      });
    }
  }

  private settle(job: ScheduledProbe, result: number): void {
    if (job.settled) {
      return;
    }
    job.settled = true;
    if (job.timerId !== -1) {
      clearTimeout(job.timerId);
      job.timerId = -1;
    }
    if (this.inFlight.get(job.key) === job) {
      this.inFlight.delete(job.key);
    }
    if (job.occupiesSlot) {
      job.occupiesSlot = false;
      this.running = Math.max(0, this.running - 1);
    }
    job.pending.forEach((cancel: () => void): void => cancel());
    job.pending.clear();
    let publish: ((value: number) => void) | undefined = undefined;
    for (const waiter of job.waiters) {
      waiter.pending?.delete(waiter.cancel);
      const value: number = result === PROBE_BUSY || result === STICKY_PROBE_OFFLINE || waiter.current()
        ? result : STICKY_PROBE_OFFLINE;
      if (value > 0 && publish === undefined) { publish = waiter.onSuccess; }
      waiter.resolve(value);
    }
    job.waiters.clear();
    // Cache a shared measurement once, and only on behalf of a live caller.
    if (publish !== undefined) { publish(result); }
  }

  private observe(wallMs: number, succeeded: boolean): void {
    if (this.twoHop) {
      return;
    }
    this.observations.push({ wallMs: wallMs, succeeded: succeeded });
    if (this.observations.length < 30) {
      return;
    }
    let successCount: number = 0;
    const walls: Array<number> = [];
    for (const row of this.observations) {
      if (row.succeeded) {
        successCount++;
      }
      walls.push(row.wallMs);
    }
    walls.sort((left: number, right: number): number => left - right);
    const p95: number = walls[Math.min(walls.length - 1, Math.floor(walls.length * 0.95))];
    const successRate: number = successCount / this.observations.length;
    if (successRate >= 0.9 && p95 <= 1200) {
      this.adaptiveOneHopConcurrency = Math.min(12, this.adaptiveOneHopConcurrency + 2);
    } else if (successRate < 0.7 || p95 > 1800) {
      this.adaptiveOneHopConcurrency = Math.max(4, this.adaptiveOneHopConcurrency - 2);
    }
    this.observations = [];
  }
}
