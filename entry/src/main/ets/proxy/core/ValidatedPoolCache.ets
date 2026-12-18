import { ProxyNode } from '../../contracts/ProxyContracts';

export const VALIDATED_POOL_TTL_MS: number = 24 * 60 * 60 * 1000;
const MAX_SAMPLES: number = 256;
export const MAX_FIELD_LENGTH: number = 512;
export const MAX_EXPORT_BYTES: number = 131072;
/** In-memory latency-sample retention after a memory-pressure trim. */
export const VALIDATED_POOL_MEMORY_SAMPLE_CAP: number = 64;
/** Reject pathological cache payloads before JSON.parse allocates them. */
export const VALIDATED_POOL_MAX_JSON_CHARS: number = 256 * 1024;

export function utf8ByteLength(value: string): number {
  let bytes: number = 0;
  for (let i = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    if (code < 0x80) { bytes++; }
    else if (code < 0x800) { bytes += 2; }
    else if (code >= 0xD800 && code <= 0xDBFF && i + 1 < value.length && value.charCodeAt(i + 1) >= 0xDC00 && value.charCodeAt(i + 1) <= 0xDFFF) { bytes += 4; i++; }
    else { bytes += 3; }
  }
  return bytes;
}

function bounded(value: string): string {
  return value.length > MAX_FIELD_LENGTH ? value.substring(0, MAX_FIELD_LENGTH) : value;
}

interface PoolSample {
  identity: string;
  nodeName: string;
  route: string;
  delayMs: number;
  testedAt: number;
  network: string;
  mode: string;
  topology: string;
}

interface PoolEnvelope {
  version: number;
  members: Array<string>;
  samples: Array<PoolSample>;
}

/** Hash configuration, including credentials, without persisting their values. */
export function poolFingerprint(value: string): string {
  let first: number = 2166136261;
  let second: number = 5381;
  for (let i = 0; i < value.length; i++) {
    first = Math.imul(first ^ value.charCodeAt(i), 16777619);
    second = Math.imul(second, 33) ^ value.charCodeAt(i);
  }
  return (first >>> 0).toString(16) + ':' + (second >>> 0).toString(16);
}

export function poolNodeIdentity(node: ProxyNode): string {
  const config: Array<string> = node.lines.filter((line: string): boolean => !/^\s*-?\s*name:/.test(line));
  return poolFingerprint(node.type + '|' + node.server + '|' + node.port.toString() + '|' +
    node.airport + '|' + config.join('\n'));
}

/** Historical samples rank candidates; they never certify a live verified exit. */
export class ValidatedPoolCache {
  private samples: Array<PoolSample> = [];
  private members: Array<string> = [];

  importJson(raw: string): void {
    this.samples = [];
    this.members = [];
    if (raw.length === 0 || raw.length > VALIDATED_POOL_MAX_JSON_CHARS) {
      return;
    }
    try {
      const envelope: PoolEnvelope = JSON.parse(raw);
      if (envelope === null || envelope.version !== 1 || !Array.isArray(envelope.samples)) { return; }
      this.samples = envelope.samples.filter((sample: PoolSample): boolean => sample !== null &&
        typeof sample.identity === 'string' && typeof sample.route === 'string' &&
        typeof sample.nodeName === 'string' && typeof sample.network === 'string' &&
        typeof sample.mode === 'string' && typeof sample.topology === 'string' &&
        sample.identity.length <= MAX_FIELD_LENGTH && sample.route.length <= MAX_FIELD_LENGTH &&
        sample.nodeName.length <= MAX_FIELD_LENGTH && sample.network.length <= MAX_FIELD_LENGTH &&
        sample.mode.length <= MAX_FIELD_LENGTH && sample.topology.length <= MAX_FIELD_LENGTH &&
        Number.isFinite(sample.testedAt) && Number.isFinite(sample.delayMs) && sample.delayMs > 0).slice(-MAX_SAMPLES);
      this.members = Array.isArray(envelope.members)
        ? envelope.members.filter((name: string): boolean => typeof name === 'string')
          .map((name: string): string => bounded(name)).slice(0, 60) : [];
    } catch (err) { this.samples = []; this.members = []; }
  }

  exportJson(): string {
    let samples: Array<PoolSample> = this.samples.slice();
    let members: Array<string> = this.members.slice();
    let result: string = JSON.stringify({ version: 1, members: members, samples: samples });
    while (utf8ByteLength(result) > MAX_EXPORT_BYTES && samples.length > 0) {
      samples = samples.slice(Math.ceil(samples.length / 2));
      result = JSON.stringify({ version: 1, members: members, samples: samples });
    }
    while (utf8ByteLength(result) > MAX_EXPORT_BYTES && members.length > 0) {
      members = members.slice(Math.ceil(members.length / 2));
      result = JSON.stringify({ version: 1, members: members, samples: samples });
    }
    return result;
  }

  setMembers(members: Array<string>): void {
    this.members = members.filter((name: string): boolean => typeof name === 'string')
      .map((name: string): string => bounded(name)).slice(0, 60);
  }

  /** Drops every cached latency sample and pool membership (reset/teardown). */
  clear(): void {
    this.samples = [];
    this.members = [];
  }

  /**
   * Evicts the oldest latency samples under system memory pressure, keeping
   * the newest bounded window that still ranks recent candidates.
   */
  trimForMemoryPressure(maxSamples: number = VALIDATED_POOL_MEMORY_SAMPLE_CAP): void {
    let safeMax: number = VALIDATED_POOL_MEMORY_SAMPLE_CAP;
    if (Number.isFinite(maxSamples) && maxSamples > 0) {
      safeMax = Math.min(Math.floor(maxSamples), MAX_SAMPLES);
    }
    if (this.samples.length > safeMax) {
      this.samples = this.samples.slice(-safeMax);
    }
  }

  record(node: ProxyNode, route: string, delayMs: number, network: string,
    mode: string, topology: string, nowMs: number): void {
    if (!Number.isFinite(delayMs) || delayMs <= 0 || !Number.isFinite(nowMs)) { return; }
    const identity: string = poolNodeIdentity(node);
    this.samples = this.samples.filter((sample: PoolSample): boolean =>
      !(sample.identity === identity && sample.route === route && sample.mode === mode &&
        sample.network === network && sample.topology === topology));
    const sample: PoolSample = { identity: bounded(identity), nodeName: bounded(node.name), route: bounded(route),
      delayMs: delayMs, testedAt: nowMs, network: bounded(network), mode: bounded(mode), topology: bounded(topology) };
    this.samples.push(sample);
    this.samples = this.samples.slice(-MAX_SAMPLES);
  }

  invalidate(route: string, network: string, mode: string): void {
    this.samples = this.samples.filter((sample: PoolSample): boolean =>
      !(sample.route === route && sample.network === network && sample.mode === mode));
  }

  /** Exact, recent successes on any radio can prioritize a fresh probe.
   * Do not project plain aliases or change the live pool during this read. */
  orderingSamples(nodes: Array<ProxyNode>, mode: string, topology: string,
    nowMs: number): Map<string, number> {
    if (!Number.isFinite(nowMs)) { return new Map<string, number>(); }
    const delays: Map<string, number> = new Map<string, number>();
    if (this.samples.length === 0 || nodes.length === 0) { return delays; }
    const byName: Map<string, ProxyNode> = new Map<string, ProxyNode>();
    for (const node of nodes) { byName.set(node.name, node); }
    const latest: Map<string, number> = new Map<string, number>();
    for (const sample of this.samples) {
      const age: number = nowMs - sample.testedAt;
      if (age < 0 || age >= VALIDATED_POOL_TTL_MS || sample.mode !== mode ||
        sample.topology !== topology || sample.testedAt < (latest.get(sample.route) ?? 0) ||
        (mode === 'chained') === (sample.route === sample.nodeName)) { continue; }
      const node: ProxyNode | undefined = byName.get(sample.nodeName);
      if (node === undefined || poolNodeIdentity(node) !== sample.identity) { continue; }
      latest.set(sample.route, sample.testedAt);
      delays.set(sample.route, sample.delayMs);
    }
    return delays;
  }

  restore(nodes: Array<ProxyNode>, network: string, mode: string, topology: string,
    nowMs: number): Map<string, number> {
    if (!Number.isFinite(nowMs)) { return new Map<string, number>(); }
    const identities: Map<string, ProxyNode> = new Map<string, ProxyNode>();
    for (const node of nodes) { identities.set(poolNodeIdentity(node), node); }
    // Removed, disabled and changed nodes cannot survive in the saved pool.
    this.samples = this.samples.filter((sample: PoolSample): boolean => identities.has(sample.identity));
    const delays: Map<string, number> = new Map<string, number>();
    for (const sample of this.samples) {
      const age: number = nowMs - sample.testedAt;
      if (age < 0 || age >= VALIDATED_POOL_TTL_MS || sample.network !== network ||
        sample.mode !== mode || sample.topology !== topology) { continue; }
      const node: ProxyNode | undefined = identities.get(sample.identity);
      if (node === undefined) { continue; }
      // Legacy chained entries sometimes contained a plain 1-hop mirror.
      if (mode === 'chained' && sample.route === sample.nodeName) { continue; }
      // A renamed front may change the structured route label too. Keep its
      // ranking score, but never revive the old structured route by substring.
      if (sample.route === sample.nodeName) {
        delays.set(node.name, sample.delayMs);
      } else if (node.name === sample.nodeName) {
        delays.set(sample.route, sample.delayMs);
      }
    }
    this.members = this.members.filter((name: string): boolean => delays.has(name));
    return delays;
  }
}
