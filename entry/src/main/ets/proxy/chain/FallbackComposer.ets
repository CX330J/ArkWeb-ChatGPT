/**
 * FallbackComposer.ets — OpenWrt v3.1 4-pass host-aware fallback composer.
 *
 * Ports `webshare-subscription-v3.1.rb:353-488` (analysis-openwrt.md §2.6.2):
 * - the healthy champion is pinned #1 (unless its host is degraded);
 * - Pass 1: independent single-host servers first, alternating airports;
 * - Pass 2: Trojan protocol diversity guarantee (if any Trojan exists);
 * - Pass 3: shared-host round-robin, cap 4 healthy / 2 degraded slots per
 *   shared host, distinct (port, regionCode) per shared host, at most
 *   3 near + 1 remote per shared host;
 * - Pass 4: fill remaining up to poolSize, demoting degraded hosts to tail.
 *
 * Near-only policy (OpenWrt `webshare-health-v3.1.rb` parity): the landing
 * exit is already a US static residential IP, so the 1st-hop transit must be
 * as close as possible. The 4 passes therefore run on the NEAR block
 * (`HK/TW/JP/KR/SG`) FIRST and on the FAR block SECOND: every admitted NEAR
 * node sits strictly before every FAR node, and index #0 is always a healthy
 * NEAR node whenever one exists. FAR rows only fill the tail as emergency
 * backups (never more than ~20% of the pool).
 *
 * Result guarantees (default mobile pool: up to 60 members / 60 distinct
 * (server, port) / every imported airport represented / at most 4 slots on
 * any shared host).
 *
 * DEAD-SLOT REPLENISHMENT (iter31d): `healthScore` follows the three-tier
 * `scoreTransitForPool` contract (alive delay < POOL_SCORE_UNPROBED <
 * POOL_SCORE_DEAD). Confirmed dead/timed-out rows are excluded from the
 * near/far passes entirely and only fill the absolute tail once every alive
 * and unprobed candidate from every enabled airport has been exhausted, so a
 * depleted 60-slot pool refills itself from the remaining multi-airport nodes.
 */

import { DEFAULT_CANDIDATE_POOL_SIZE, DEFAULT_MAX_SLOTS_PER_HOST } from '../core/ProxyConstants';

/** One candidate row fed to the composer. */
export interface FallbackRow {
  /** Chain (landing) name — the fallback group member. */
  name: string;
  /** Transit server hostname (the shared-host key). */
  server: string;
  port: number;
  /** Region code used as the per-host country-diversity key. */
  country: string;
  /** Near-region node (HK/TW/JP/KR/SG). */
  isNear: boolean;
  /** Trojan transit (protocol diversity pass). */
  isTrojan: boolean;
  /** Chain health score (lower is better). */
  healthScore: number;
  /** Host currently degraded. */
  degraded: boolean;
  /** Airport (subscription source) for the alternation. */
  airport: string;
}

/** Default pool size (deep 60-slot multi-airport rotation). */
export const DEFAULT_POOL_SIZE = DEFAULT_CANDIDATE_POOL_SIZE;
/** Default shared-host cap (healthy). */
export const DEFAULT_MAX_SLOTS_PER_SHARED_HOST = DEFAULT_MAX_SLOTS_PER_HOST;
/** Shared-host cap when the host is degraded. */
export const DEFAULT_MAX_SLOTS_DEGRADED_HOST = 2;
/** Max near slots per shared host (then one remote slot). */
export const MAX_NEAR_PER_SHARED_HOST = 3;

/**
 * Pool score for a candidate that has NEVER been probed (or whose last sample
 * was invalid). A fresh spare node ranks BELOW every confirmed-alive node but
 * strictly ABOVE every confirmed-dead one, so replenishment always prefers an
 * unknown node from ANY enabled airport over a timed-out slot.
 */
export const POOL_SCORE_UNPROBED: number = 20000;
/**
 * Pool score for a CONFIRMED dead / timed-out candidate (`delay === 0`).
 * Worst possible score: such a row is admitted only after every alive and
 * unprobed candidate across every enabled airport has been exhausted.
 */
export const POOL_SCORE_DEAD: number = 100000;

/**
 * Three-tier pool score for one transit candidate (`FallbackRow.healthScore`):
 *
 *  - `delayMs > 0`            -> the real measured latency (confirmed alive);
 *  - `undefined` / `< 0`      -> {@link POOL_SCORE_UNPROBED} (never probed);
 *  - `0` (probe timeout/fail) -> {@link POOL_SCORE_DEAD}.
 *
 * The composer sorts ascending on `healthScore`, so the resulting priority is
 * confirmed-alive < unprobed < confirmed-dead. This is what lets a 60-slot
 * pool evict timed-out slots and refill them from the remaining airports.
 */
export function scoreTransitForPool(delayMs: number | undefined): number {
  if (delayMs === undefined || !Number.isFinite(delayMs) || delayMs < 0) {
    return POOL_SCORE_UNPROBED;
  }
  if (delayMs === 0) {
    return POOL_SCORE_DEAD;
  }
  return delayMs;
}

/** Sanitised score: non-finite (NaN) rows sort deterministically to the tail. */
function rowScore(row: FallbackRow): number {
  return Number.isFinite(row.healthScore) ? row.healthScore : POOL_SCORE_DEAD;
}

/** True when a row carries the confirmed-dead tier (absolute last resort). */
function isConfirmedDeadRow(row: FallbackRow): boolean {
  return rowScore(row) >= POOL_SCORE_DEAD;
}

/** Deterministic row order: sanitised score, then name as the tie-break. */
function compareRows(a: FallbackRow, b: FallbackRow): number {
  const sa: number = rowScore(a);
  const sb: number = rowScore(b);
  if (sa !== sb) {
    return sa < sb ? -1 : 1;
  }
  if (a.name === b.name) {
    return 0;
  }
  return a.name < b.name ? -1 : 1;
}

/**
 * Interleave equally unmeasured regions inside a subscription. Keep the
 * latency order of measured rows, including failed and pinned priorities.
 * Compact the active buckets each round so skewed regions stay linear.
 */
function sortProbeRows(rows: Array<FallbackRow>): void {
  rows.sort(compareRows);
  if (rows.length < 2) { return; }
  const byCountry: Map<string, Array<FallbackRow>> = new Map<string, Array<FallbackRow>>();
  const buckets: Array<Array<FallbackRow>> = [];
  let first: number = -1;
  for (let i = 0; i < rows.length; i++) {
    const row: FallbackRow = rows[i];
    if (rowScore(row) !== POOL_SCORE_UNPROBED) {
      if (first >= 0) { break; }
      continue;
    }
    if (first < 0) { first = i; }
    let bucket: Array<FallbackRow> | undefined = byCountry.get(row.country);
    if (bucket === undefined) {
      bucket = [];
      byCountry.set(row.country, bucket);
      buckets.push(bucket);
    }
    bucket.push(row);
  }
  if (buckets.length < 2) { return; }
  let cursor: number = first;
  let active: number = buckets.length;
  for (let round = 0; active > 0; round++) {
    let next: number = 0;
    for (let i = 0; i < active; i++) {
      const bucket: Array<FallbackRow> = buckets[i];
      rows[cursor++] = bucket[round];
      if (round + 1 < bucket.length) { buckets[next++] = bucket; }
    }
    active = next;
  }
}

interface ComposerState {
  chosen: Array<FallbackRow>;
  chosenNames: Set<string>;
  serverSlots: Map<string, number>;
  serverPorts: Map<string, Set<number>>;
  serverCountries: Map<string, Set<string>>;
  serverNear: Map<string, number>;
  serverRemote: Map<string, number>;
}

function newState(): ComposerState {
  return {
    chosen: [],
    chosenNames: new Set<string>(),
    serverSlots: new Map<string, number>(),
    serverPorts: new Map<string, Set<number>>(),
    serverCountries: new Map<string, Set<string>>(),
    serverNear: new Map<string, number>(),
    serverRemote: new Map<string, number>()
  };
}

/**
 * Admission lambda (port of `add_row`): dedup, slot cap, distinct
 * (port, country) per shared host, and the ≤3 near + 1 remote shape.
 */
function tryAdmit(state: ComposerState, row: FallbackRow, maxSlots: number): boolean {
  if (state.chosenNames.has(row.name)) {
    return false;
  }
  const slots: number = state.serverSlots.get(row.server) ?? 0;
  if (slots >= maxSlots) {
    return false;
  }
  let ports = state.serverPorts.get(row.server);
  if (ports !== undefined && ports.has(row.port)) {
    return false;
  }
  let countries = state.serverCountries.get(row.server);
  if (countries !== undefined && countries.has(row.country)) {
    return false;
  }
  // At most 3 near + 1 remote per shared host.
  const nearCount: number = state.serverNear.get(row.server) ?? 0;
  const remoteCount: number = state.serverRemote.get(row.server) ?? 0;
  if (row.isNear && nearCount >= MAX_NEAR_PER_SHARED_HOST) {
    return false;
  }
  if (!row.isNear && remoteCount >= 1) {
    return false;
  }
  state.chosen.push(row);
  state.chosenNames.add(row.name);
  state.serverSlots.set(row.server, slots + 1);
  if (ports === undefined) {
    ports = new Set<number>();
    state.serverPorts.set(row.server, ports);
  }
  ports.add(row.port);
  if (countries === undefined) {
    countries = new Set<string>();
    state.serverCountries.set(row.server, countries);
  }
  countries.add(row.country);
  if (row.isNear) {
    state.serverNear.set(row.server, nearCount + 1);
  } else {
    state.serverRemote.set(row.server, remoteCount + 1);
  }
  return true;
}

function slotsOf(state: ComposerState, server: string): number {
  return state.serverSlots.get(server) ?? 0;
}

/** Append a row to one per-server bucket, creating the bucket lazily. */
function appendServerRow(map: Map<string, Array<FallbackRow>>, server: string,
  row: FallbackRow): void {
  let bucket: Array<FallbackRow> | undefined = map.get(server);
  if (bucket === undefined) {
    bucket = [];
    map.set(server, bucket);
  }
  bucket.push(row);
}

/**
 * Shared-host set in O(N): count occurrences once, then mark every server
 * seen more than once. (The previous per-row scan made composition O(N²).)
 */
function computeSharedHosts(rows: Array<FallbackRow>): Set<string> {
  const counts: Map<string, number> = new Map<string, number>();
  for (const r of rows) {
    const held: number = counts.get(r.server) ?? 0;
    counts.set(r.server, held + 1);
  }
  const shared: Set<string> = new Set<string>();
  counts.forEach((count: number, server: string): void => {
    if (count > 1) {
      shared.add(server);
    }
  });
  return shared;
}

/** Host slot cap: 4 healthy / 2 degraded (v3.1 semantics). */
function maxSlotsFor(row: FallbackRow): number {
  return row.degraded ? DEFAULT_MAX_SLOTS_DEGRADED_HOST : DEFAULT_MAX_SLOTS_PER_SHARED_HOST;
}

/**
 * Run the OpenWrt v3.1 4-pass composer over one tier block (`nearRows` or
 * `farRows`), admitting up to `limit` total members.
 *
 * `sharedHosts` is computed over the FULL row set so a host shared between a
 * near and a far row still obeys the per-host caps.
 */
function runComposerPasses(state: ComposerState, subset: Array<FallbackRow>,
  sharedHosts: Set<string>, limit: number, maxSlotsPerSharedHost?: number): void {
  if (state.chosen.length >= limit || subset.length === 0) { return; }
  const configuredCap: number =
    maxSlotsPerSharedHost !== undefined && Number.isFinite(maxSlotsPerSharedHost) &&
      maxSlotsPerSharedHost > 0
      ? Math.floor(maxSlotsPerSharedHost) : DEFAULT_MAX_SLOTS_PER_SHARED_HOST;
  // ---- Pass 1: independent single-host servers first, alternating airports.
  const independent = subset.filter((r: FallbackRow): boolean => !sharedHosts.has(r.server));
  // Alternate airports: bucket by airport, round-robin.
  const byAirport: Map<string, Array<FallbackRow>> = new Map<string, Array<FallbackRow>>();
  for (const r of independent) {
    let bucket = byAirport.get(r.airport);
    if (bucket === undefined) {
      bucket = [];
      byAirport.set(r.airport, bucket);
    }
    bucket.push(r);
  }
  const airportNames: Array<string> = [];
  byAirport.forEach((bucket: Array<FallbackRow>, airport: string): void => {
    airportNames.push(airport);
  });
  // Health-order within each airport bucket.
  for (const airport of airportNames) {
    const bucket = byAirport.get(airport);
    if (bucket !== undefined) {
      sortProbeRows(bucket);
    }
  }
  // Alternate airports by healthScore: the healthiest airport's best node
  // leads, so index #0 is the fastest healthy independent candidate.
  airportNames.sort((a: string, b: string): number => {
    const bucketA = byAirport.get(a);
    const bucketB = byAirport.get(b);
    const ha: number = bucketA !== undefined && bucketA.length > 0
      ? rowScore(bucketA[0]) : Number.MAX_SAFE_INTEGER;
    const hb: number = bucketB !== undefined && bucketB.length > 0
      ? rowScore(bucketB[0]) : Number.MAX_SAFE_INTEGER;
    if (ha !== hb) {
      return ha < hb ? -1 : 1;
    }
    return a < b ? -1 : (a > b ? 1 : 0);
  });
  const bucketCursors: Array<number> = [];
  for (let i = 0; i < airportNames.length; i++) {
    bucketCursors.push(0);
  }
  let airportCursor = 0;
  let progress = true;
  while (state.chosen.length < limit && progress) {
    progress = false;
    for (let attempt = 0; attempt < airportNames.length && state.chosen.length < limit; attempt++) {
      const slot: number = (airportCursor + attempt) % airportNames.length;
      const airport = airportNames[slot];
      const bucket = byAirport.get(airport);
      if (bucket === undefined) {
        continue;
      }
      // Admission rejections are permanent (every tryAdmit condition is
      // monotonic), so each sorted bucket row is visited at most once.
      let cursor: number = bucketCursors[slot];
      while (cursor < bucket.length) {
        const r: FallbackRow = bucket[cursor];
        cursor++;
        if (tryAdmit(state, r, maxSlotsFor(r))) {
          progress = true;
          break;
        }
      }
      bucketCursors[slot] = cursor;
    }
    airportCursor++;
  }
  if (state.chosen.length >= limit) { return; }

  // ---- Pass 2: Trojan protocol diversity guarantee (inside this block).
  const trojans: Array<FallbackRow> =
    subset.filter((r: FallbackRow): boolean => r.isTrojan);
  if (trojans.length > 0) {
    sortProbeRows(trojans);
    for (const r of trojans) {
      if (state.chosen.length >= limit) {
        break;
      }
      tryAdmit(state, r, Math.min(configuredCap, maxSlotsFor(r)));
    }
  }

  // ---- Pass 3: shared-host round-robin (cap 4 healthy / 2 degraded,
  // distinct (port, country), ≤3 near + 1 remote per host).
  //
  // Pre-group and pre-sort each shared host's rows ONCE. The old code
  // re-filtered/re-sorted the full subset for every shared server on every
  // round (O(N² log N)); admission rejections are permanent, so each row is
  // now considered at most once and the overall pass is O(N log N).
  if (state.chosen.length >= limit) { return; }
  const healthyNearByServer: Map<string, Array<FallbackRow>> =
    new Map<string, Array<FallbackRow>>();
  const healthyRemoteByServer: Map<string, Array<FallbackRow>> =
    new Map<string, Array<FallbackRow>>();
  const degradedByServer: Map<string, Array<FallbackRow>> =
    new Map<string, Array<FallbackRow>>();
  const presentShared: Set<string> = new Set<string>();
  for (const r of subset) {
    if (!sharedHosts.has(r.server)) {
      continue;
    }
    presentShared.add(r.server);
    if (r.degraded) {
      appendServerRow(degradedByServer, r.server, r);
    } else if (r.isNear) {
      appendServerRow(healthyNearByServer, r.server, r);
    } else {
      appendServerRow(healthyRemoteByServer, r.server, r);
    }
  }
  healthyNearByServer.forEach((list: Array<FallbackRow>): void => {
    list.sort(compareRows);
  });
  healthyRemoteByServer.forEach((list: Array<FallbackRow>): void => {
    list.sort(compareRows);
  });
  degradedByServer.forEach((list: Array<FallbackRow>): void => {
    list.sort(compareRows);
  });
  const sharedServers: Array<string> = [];
  presentShared.forEach((server: string): void => {
    sharedServers.push(server);
  });
  sharedServers.sort();
  for (const server of sharedServers) {
    if (state.chosen.length >= limit) {
      break;
    }
    const nearHealthy: Array<FallbackRow> | undefined = healthyNearByServer.get(server);
    if (nearHealthy !== undefined) {
      for (const r of nearHealthy) {
        if (state.chosen.length >= limit) {
          break;
        }
        const rowCap = Math.min(configuredCap, maxSlotsFor(r));
        if (slotsOf(state, server) >= rowCap) {
          break;
        }
        tryAdmit(state, r, rowCap);
      }
    }
    const remoteHealthy: Array<FallbackRow> | undefined = healthyRemoteByServer.get(server);
    if (remoteHealthy !== undefined) {
      for (const r of remoteHealthy) {
        if (state.chosen.length >= limit) {
          break;
        }
        const rowCap = Math.min(configuredCap, maxSlotsFor(r));
        if (slotsOf(state, server) >= rowCap) {
          break;
        }
        tryAdmit(state, r, rowCap);
      }
    }
    const degraded: Array<FallbackRow> | undefined = degradedByServer.get(server);
    if (degraded !== undefined) {
      for (const r of degraded) {
        if (state.chosen.length >= limit) {
          break;
        }
        const rowCap = Math.min(configuredCap, maxSlotsFor(r));
        if (slotsOf(state, server) >= rowCap) {
          break;
        }
        tryAdmit(state, r, rowCap);
      }
    }
  }

  // ---- Pass 4: fill remaining up to the block limit, degraded to the tail.
  if (state.chosen.length >= limit) { return; }
  const remaining = subset.slice()
    .sort((a: FallbackRow, b: FallbackRow): number => {
      if (a.degraded !== b.degraded) {
        return a.degraded ? 1 : -1;
      }
      return compareRows(a, b);
    });
  for (const r of remaining) {
    if (state.chosen.length >= limit) {
      break;
    }
    tryAdmit(state, r, Math.min(configuredCap, maxSlotsFor(r)));
  }
}

/**
 * Compose the ordered fallback member list.
 *
 * NEAR rows are composed first (strict OpenWrt v3.1 `near-only` parity) and
 * FAR rows only fill the remaining tail slots as emergency backups.
 *
 * @param rows all admissible chain candidates (one per minted chain)
 * @param poolSize final member cap (default 60)
 * @param maxSlotsPerSharedHost configured shared-host cap (default 4)
 * @param championName chain to pin first (only when healthy AND near, or when
 *   no healthy near node exists at all)
 */
export function composeFallbackOrder(rows: Array<FallbackRow>, poolSize?: number,
  maxSlotsPerSharedHost?: number, championName?: string): Array<FallbackRow> {
  const size: number = poolSize !== undefined && Number.isFinite(poolSize) && poolSize > 0
    ? Math.max(1, Math.floor(poolSize)) : DEFAULT_POOL_SIZE;
  const state = newState();

  // CONFIRMED-DEAD DEMOTION: timed-out rows are held OUT of the normal
  // near/far passes and only fill the absolute tail once every alive and
  // unprobed candidate from every enabled airport has been considered. A dead
  // NEAR slot therefore never occupies a pool seat while a fresh FAR spare
  // exists (the iter31d "30 dead / 121 spare" case).
  const liveRows: Array<FallbackRow> =
    rows.filter((r: FallbackRow): boolean => !isConfirmedDeadRow(r));
  const deadRows: Array<FallbackRow> =
    rows.filter((r: FallbackRow): boolean => isConfirmedDeadRow(r));

  const hasAnyHealthyNear: boolean =
    liveRows.some((r: FallbackRow): boolean => r.isNear && !r.degraded);

  // Champion pinning: a healthy NEAR champion always leads. A FAR champion is
  // only pinned when NO healthy NEAR node exists (total near outage), so a
  // stale US champion can never sit ahead of a healthy HK/JP/SG node. A
  // confirmed-dead champion is never pinned: it is exactly the slot
  // replenishment must be able to evict.
  if (championName !== undefined && championName.length > 0) {
    for (const r of liveRows) {
      if (r.name === championName) {
        if (!r.degraded && (r.isNear || !hasAnyHealthyNear)) {
          tryAdmit(state, r, maxSlotsFor(r));
        }
        break;
      }
    }
  }

  // Classify shared vs independent hosts over the FULL row set (O(N)) so the
  // per-host caps keep their exact meaning for dead rows too.
  const sharedHosts: Set<string> = computeSharedHosts(rows);

  const nearRows: Array<FallbackRow> =
    liveRows.filter((r: FallbackRow): boolean => r.isNear);
  const farRows: Array<FallbackRow> =
    liveRows.filter((r: FallbackRow): boolean => !r.isNear);

  // NEAR budget: keep the front 80% of the pool (at least size - 12) for
  // diverse NEAR nodes while still reserving tail room for FAR emergency
  // backups. With 60 slots that is 48-55 NEAR + 5-12 FAR.
  const nearBudget: number = farRows.length > 0 && size >= 12
    ? Math.max(size - Math.min(12, Math.floor(size * 0.2)), size - farRows.length)
    : size;

  runComposerPasses(state, nearRows, sharedHosts, nearBudget, maxSlotsPerSharedHost);
  runComposerPasses(state, farRows, sharedHosts, size, maxSlotsPerSharedHost);

  // ---- Dead tail (absolute last resort): only reachable when fewer than
  // `size` alive/unprobed rows were admissible. The same 4-pass host-aware
  // alternation + shared-host caps apply, near dead rows before far dead
  // rows, so the tail stays deterministic.
  if (state.chosen.length < size && deadRows.length > 0) {
    const deadNear: Array<FallbackRow> =
      deadRows.filter((r: FallbackRow): boolean => r.isNear);
    const deadFar: Array<FallbackRow> =
      deadRows.filter((r: FallbackRow): boolean => !r.isNear);
    runComposerPasses(state, deadNear, sharedHosts, size, maxSlotsPerSharedHost);
    runComposerPasses(state, deadFar, sharedHosts, size, maxSlotsPerSharedHost);
  }

  return state.chosen;
}
