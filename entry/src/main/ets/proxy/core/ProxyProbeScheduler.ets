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

type ProbeExecutor = (remainingMs: number) => Promise<number>;

class ScheduledProbe {
  readonly key: string;
  readonly node: string;
  readonly url: string;
  readonly networkEpoch: number;
  readonly generation: number;
  readonly deadlineAt: number;
  readonly priority: ProbePriority;
  readonly execute: ProbeExecutor;
  readonly current: () => boolean;
  readonly resolve: (value: number) => void;
  timerId: number = -1;
  settled: boolean = false;
  occupiesSlot: boolean = false;

  constructor(key: string, node: string, url: string, networkEpoch: number,
    generation: number, deadlineAt: number, priority: ProbePriority,
    execute: ProbeExecutor, current: () => boolean, resolve: (value: number) => void) {
    this.key = key;
    this.node = node;
    this.url = url;
    this.networkEpoch = networkEpoch;
    this.generation = generation;
    this.deadlineAt = deadlineAt;
    this.priority = priority;
    this.execute = execute;
    this.current = current;
    this.resolve = resolve;
  }
}

interface ProbeFlight {
  generation: number;
  promise: Promise<number>;
  job: ScheduledProbe;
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
  private readonly inFlight: Map<string, ProbeFlight> = new Map<string, ProbeFlight>();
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
      this.inFlight.forEach((flight: ProbeFlight): void => { stale.push(flight.job); });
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
    this.inFlight.forEach((flight: ProbeFlight): void => {
      if (flight.job.priority <= ProbePriority.RESERVE) { reserves.push(flight.job); }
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
    this.inFlight.forEach((flight: ProbeFlight): void => { flights.push(flight.job); });
    for (const job of flights) {
      this.settle(job, STICKY_PROBE_OFFLINE);
    }
    this.queue = [];
    this.inFlight.clear();
    this.dispatch();
  }

  probe(node: string, url: string, networkEpoch: number, timeoutMs: number,
    priority: ProbePriority, execute: ProbeExecutor, current: () => boolean,
    ownerCurrent?: () => boolean): Promise<number> {
    const isCurrent = (): boolean => current() && (ownerCurrent === undefined || ownerCurrent());
    if (!node || !url || networkEpoch !== this.networkEpoch || !isCurrent()) {
      return Promise.resolve(STICKY_PROBE_OFFLINE);
    }
    const budgetClass: number = Math.max(1, Math.floor(timeoutMs / 250));
    const key: string = node + '\u0000' + url + '\u0000' + networkEpoch.toString() +
      '\u0000' + priority.toString() + '\u0000' + budgetClass.toString();
    const shared: ProbeFlight | undefined = this.inFlight.get(key);
    if (shared !== undefined && shared.generation === this.generation) {
      return shared.promise;
    }
    if (priority === ProbePriority.USER) {
      this.cancelBackgroundReserves();
    }
    if (this.queue.length >= 256) {
      return Promise.resolve(PROBE_BUSY);
    }
    const budget: number = Math.max(1, Math.floor(timeoutMs));
    let resolveResult: (value: number) => void = (_value: number): void => {};
    const result: Promise<number> = new Promise<number>((resolve: (value: number) => void): void => {
      resolveResult = resolve;
    });
    const job: ScheduledProbe = new ScheduledProbe(key, node, url, networkEpoch,
      this.generation, Date.now() + budget, priority, execute, isCurrent, resolveResult);
    this.inFlight.set(key, { generation: this.generation, promise: result, job: job });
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

  private dispatch(): void {
    const limit: number = this.concurrency();
    while (this.running < limit && this.queue.length > 0) {
      const job: ScheduledProbe | undefined = this.queue.shift();
      if (job === undefined || job.settled) {
        continue;
      }
      const remaining: number = job.deadlineAt - Date.now();
      if (job.generation !== this.generation || job.networkEpoch !== this.networkEpoch ||
        !job.current() || remaining <= 0) {
        this.settle(job, STICKY_PROBE_OFFLINE);
        continue;
      }
      this.running++;
      job.occupiesSlot = true;
      const startedAt: number = Date.now();
      job.execute(remaining).then((delay: number): void => {
        if (job.settled) { return; }
        const current: boolean = job.generation === this.generation &&
          job.networkEpoch === this.networkEpoch && job.current();
        const result: number = current && Date.now() <= job.deadlineAt
          ? delay : STICKY_PROBE_OFFLINE;
        this.observe(Date.now() - startedAt, result > 0);
        this.settle(job, result);
        this.dispatch();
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
    const flight: ProbeFlight | undefined = this.inFlight.get(job.key);
    if (flight !== undefined && flight.job === job) {
      this.inFlight.delete(job.key);
    }
    if (job.occupiesSlot) {
      job.occupiesSlot = false;
      this.running = Math.max(0, this.running - 1);
    }
    job.resolve(result);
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
