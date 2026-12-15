/**
 * PurityClient.ets — dual IP-reputation/purity sampling & caching engine.
 *
 * Ports the OpenWrt two-source purity engine (analysis-openwrt.md §3.7.2,
 * `stability-v5/pw2-purity-sources.lua`):
 * - IPure.dev: rejects stale (>3h report age) / low-confidence samples for
 *   RANKING while preserving the display value; hard-vetoes
 *   isTor / isBogon / abuse score ≥ 50.
 * - IPCECE: recomputes the site's visible "score ring" (`page_ring_v1`)
 *   instead of trusting the API risk field; completeness is strict — an
 *   empty `flags.type` or any unavailable blocklist source ⇒ incomplete ⇒
 *   score marked estimated.
 * - Per-IP cache: 30 min fresh, max 128 IPs, 429 → 3600 s backoff,
 *   semantic failure → 60 s retry, other failures → 1800 s backoff.
 */

import { PuritySourceSample } from '../../contracts/ProxyContracts';

/** IPure report freshness ceiling (3 h). */
export const IPURE_MAX_REPORT_AGE_SEC = 10800;
/** IPCECE report freshness ceiling (24 h). */
export const IPCECE_MAX_REPORT_AGE_SEC = 86400;
/** Max cached IPs (LRU eviction). */
export const CACHE_MAX_IPS = 128;
/** Backoff: HTTP 429. */
export const BACKOFF_RATE_LIMIT_SEC = 3600;
/** Backoff: semantic failure (stale_or_unverified_report). */
export const BACKOFF_SEMANTIC_SEC = 60;
/** Backoff: any other failure. */
export const BACKOFF_OTHER_SEC = 1800;
/** Hard abuse score veto threshold. */
export const ABUSE_HARD_VETO = 50;
/**
 * Maximum response body accepted by the purity parsers (chars).
 *
 * Both sources return a small JSON document; capping before JSON.parse keeps
 * a hostile / misbehaving endpoint from forcing unbounded parse work or
 * retaining a multi-megabyte body in the cache path.
 */
export const PURITY_MAX_BODY_CHARS = 64 * 1024;
/** Parser reject reason: response body exceeds PURITY_MAX_BODY_CHARS. */
export const REASON_PURITY_BODY_TOO_LARGE = 'body_too_large';
/** Parser reject reason: response body is not a JSON object. */
export const REASON_PURITY_INVALID_JSON = 'invalid_json';

/** Parser outcome for one source sample. */
export interface PurityParseOutcome {
  sample: PuritySourceSample;
  /** Sample accepted for ranking (IP matched, fresh, complete-enough). */
  usableForRanking: boolean;
  /** Rejection detail (empty when usable). */
  rejectReason: string;
}

interface PurityJson {
  ip?: string;
  status?: string;
  purity?: number;
  confidence?: string;
  isTor?: boolean;
  isBogon?: boolean;
  isAbuser?: boolean;
  abuseConfidenceScore?: number;
  usage_type?: string;
  native_type?: string;
  generated_at?: number;
  checked_at?: number;
  flags?: PurityFlags;
  blacklist_checked?: number;
  blacklist_listed?: number;
}

interface PurityFlags {
  type?: string;
  hosting?: boolean;
  proxy?: boolean;
  vpn?: boolean;
  tor?: boolean;
  abuser?: boolean;
  bogon?: boolean;
}

/** Minimal shape-tolerant reader: pick an object field from parsed JSON. */
function asPurityJson(v: Object | null): PurityJson {
  return v as PurityJson;
}

/**
 * Field accessors over the optional-typed PurityJson. The optional members
 * read as `undefined` when the wire JSON omitted them, which is exactly the
 * "key absent" semantics the parsers need. Direct property access only —
 * `in` / `hasOwnProperty` / index access are all restricted under ArkTS.
 */
function numOr(v: number | undefined, fallback: number): number {
  return typeof v === 'number' ? v : fallback;
}

function strOr(v: string | undefined, fallback: string): string {
  return typeof v === 'string' ? v : fallback;
}

function boolOr(v: boolean | undefined): boolean {
  return v === true;
}

function getFlags(v: PurityJson): PurityFlags {
  const flags = v.flags;
  if (flags === undefined || flags === null) {
    const empty: PurityFlags = {};
    return empty;
  }
  return flags;
}

function buildSample(source: string, ip: string, purity: number, complete: boolean, estimated: boolean,
  hardVeto: boolean, riskFlag: boolean, aiScore: number, checkedAt: number): PuritySourceSample {
  const s: PuritySourceSample = {
    source: source,
    ip: ip,
    purity: purity,
    complete: complete,
    estimated: estimated,
    hardVeto: hardVeto,
    riskFlag: riskFlag,
    aiScore: aiScore,
    checkedAt: checkedAt
  };
  return s;
}

/** Fail-closed outcome for a malformed / oversized remote body. */
function rejectedPurityOutcome(source: string, reason: string, nowSec: number): PurityParseOutcome {
  const sample = buildSample(source, '', 0, false, true, false, false, 0, nowSec);
  const outcome: PurityParseOutcome = {
    sample: sample,
    usableForRanking: false,
    rejectReason: reason
  };
  return outcome;
}

/** Parse one remote JSON object with a hard size cap; null on any failure. */
function parsePurityJson(jsonText: string): PurityJson | null {
  if (jsonText.length === 0 || jsonText.length > PURITY_MAX_BODY_CHARS) {
    return null;
  }
  let raw: Object | null = null;
  try {
    raw = JSON.parse(jsonText);
  } catch (err) {
    return null;
  }
  if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) {
    return null;
  }
  return asPurityJson(raw);
}

/**
 * Parse an IPure.dev report.
 *
 * Ranking acceptance requires: reported IP == expected IP, report age
 * ≤ 3 h (fresh), and confidence not "low". When ranking rejects an aged
 * sample the `purity` display value is PRESERVED (`estimated` marks it).
 * Hard veto: `isTor` / `isBogon` / abuse confidence ≥ 50.
 */
export function parseIPureResponse(jsonText: string, expectedIp: string, nowSec: number): PurityParseOutcome {
  if (jsonText.length > PURITY_MAX_BODY_CHARS) {
    return rejectedPurityOutcome('ipure', REASON_PURITY_BODY_TOO_LARGE, nowSec);
  }
  const parsed: PurityJson | null = parsePurityJson(jsonText);
  if (parsed === null) {
    return rejectedPurityOutcome('ipure', REASON_PURITY_INVALID_JSON, nowSec);
  }
  const ip = strOr(parsed.ip, '');
  const purity = numOr(parsed.purity, 0);
  const checkedAt = numOr(parsed.checked_at, 0);
  const generatedAt = numOr(parsed.generated_at, 0);
  const confidence = strOr(parsed.confidence, '');
  const abuse = numOr(parsed.abuseConfidenceScore, 0);
  const hardVeto = boolOr(parsed.isTor) || boolOr(parsed.isBogon) || abuse >= ABUSE_HARD_VETO;
  const riskFlag = abuse > 0 && abuse < ABUSE_HARD_VETO;

  // Negative timestamps are legal in tests/JSON; any non-zero generated_at wins.
  const reportAge = generatedAt !== 0 ? nowSec - generatedAt : nowSec - checkedAt;
  const stale = reportAge > IPURE_MAX_REPORT_AGE_SEC;
  const lowConfidence = confidence === 'low';
  const ipMismatch = ip !== expectedIp;
  const sample = buildSample('ipure', ip, purity, !ipMismatch && !stale, stale || lowConfidence || ipMismatch,
    hardVeto, riskFlag, purity, checkedAt > 0 ? checkedAt : nowSec);
  const outcome: PurityParseOutcome = { sample: sample, usableForRanking: false, rejectReason: '' };
  if (ipMismatch) {
    outcome.rejectReason = 'ip_mismatch';
    return outcome;
  }
  if (stale) {
    outcome.rejectReason = 'stale_report';
    return outcome;
  }
  if (lowConfidence) {
    outcome.rejectReason = 'low_confidence';
    return outcome;
  }
  outcome.usableForRanking = true;
  return outcome;
}

/**
 * Parse an IPCECE report and recompute the visible score ring
 * (`page_ring_v1`, exact formula):
 * ```
 * page_risk = 10 + hosting(25) + proxy(20) + vpn(20) + tor(30)
 *           + abuser(15) + bogon(5) + blacklist(15)
 * purity    = 100 - min(100, page_risk)
 * ```
 * Completeness is strict: empty `flags.type` or any unavailable blocklist
 * source (`blacklist_checked` reports fewer sources than available) marks
 * the sample incomplete ⇒ `estimated = true`.
 */
export function parseIpceceResponse(jsonText: string, expectedIp: string, nowSec: number): PurityParseOutcome {
  if (jsonText.length > PURITY_MAX_BODY_CHARS) {
    return rejectedPurityOutcome('ipcece', REASON_PURITY_BODY_TOO_LARGE, nowSec);
  }
  const parsed: PurityJson | null = parsePurityJson(jsonText);
  if (parsed === null) {
    return rejectedPurityOutcome('ipcece', REASON_PURITY_INVALID_JSON, nowSec);
  }
  const ip = strOr(parsed.ip, '');
  const checkedAt = numOr(parsed.checked_at, 0);
  const flags = getFlags(parsed);
  const flagType = strOr(flags.type, '');

  let pageRisk = 10;
  if (boolOr(flags.hosting)) {
    pageRisk += 25;
  }
  if (boolOr(flags.proxy)) {
    pageRisk += 20;
  }
  if (boolOr(flags.vpn)) {
    pageRisk += 20;
  }
  if (boolOr(flags.tor)) {
    pageRisk += 30;
  }
  if (boolOr(flags.abuser)) {
    pageRisk += 15;
  }
  if (boolOr(flags.bogon)) {
    pageRisk += 5;
  }
  const blacklistChecked = numOr(parsed.blacklist_checked, 0);
  const blacklistListed = numOr(parsed.blacklist_listed, 0);
  if (blacklistChecked > 0 && blacklistListed > 0) {
    pageRisk += 15;
  }
  const purity = 100 - Math.min(100, pageRisk);

  // Strict completeness: empty flags.type ⇒ incomplete; a blocklist source
  // being unavailable (checked == 0) ⇒ incomplete.
  const blocklistAvailable = blacklistChecked > 0;
  const complete = flagType.length > 0 && blocklistAvailable;

  const reportAge = nowSec - checkedAt;
  const stale = reportAge > IPCECE_MAX_REPORT_AGE_SEC;
  const ipMismatch = ip !== expectedIp;
  const hardVeto = boolOr(flags.tor) || boolOr(flags.bogon);
  const riskFlag = boolOr(flags.proxy) || boolOr(flags.vpn) || boolOr(flags.abuser);

  const sample = buildSample('ipcece', ip, purity, complete, !complete || stale || ipMismatch,
    hardVeto, riskFlag, purity, checkedAt > 0 ? checkedAt : nowSec);
  const outcome: PurityParseOutcome = { sample: sample, usableForRanking: false, rejectReason: '' };
  if (ipMismatch) {
    outcome.rejectReason = 'ip_mismatch';
    return outcome;
  }
  if (stale) {
    outcome.rejectReason = 'stale_report';
    return outcome;
  }
  outcome.usableForRanking = complete;
  if (!complete) {
    outcome.rejectReason = 'incomplete_scan';
  }
  return outcome;
}

/** One cached per-IP entry (both sources + backoff bookkeeping). */
export interface PurityCacheEntry {
  ip: string;
  ipure?: PuritySourceSample;
  ipcece?: PuritySourceSample;
  cachedAtSec: number;
  /** Earliest next allowed query (unix sec) — backoff state. */
  notBeforeSec: number;
  /** Last semantic error ('' = none). */
  lastError: string;
}

/** Per-IP LRU cache + backoff registry (pure logic; fetch is injectable). */
export class PurityCache {
  private entries: Map<string, PurityCacheEntry> = new Map<string, PurityCacheEntry>();

  get(ip: string, nowSec: number): PurityCacheEntry | undefined {
    const entry = this.entries.get(ip);
    if (entry === undefined) {
      return undefined;
    }
    this.touch(ip);
    return entry;
  }

  put(entry: PurityCacheEntry, nowSec: number): void {
    this.entries.set(entry.ip, entry);
    this.touch(entry.ip);
    this.evictIfNeeded();
  }

  /** Backoff helper: mark an IP as unqueryable for `backoffSec`. */
  backoff(ip: string, nowSec: number, backoffSec: number, error: string): void {
    const existing = this.entries.get(ip);
    if (existing !== undefined) {
      existing.notBeforeSec = nowSec + backoffSec;
      existing.lastError = error;
    } else {
      const entry: PurityCacheEntry = {
        ip: ip,
        cachedAtSec: nowSec,
        notBeforeSec: nowSec + backoffSec,
        lastError: error
      };
      this.entries.set(ip, entry);
      this.evictIfNeeded();
    }
  }

  /** True when the IP may be queried again at `nowSec`. */
  queryable(ip: string, nowSec: number): boolean {
    const entry = this.entries.get(ip);
    if (entry === undefined) {
      return true;
    }
    return nowSec >= entry.notBeforeSec;
  }

  size(): number {
    return this.entries.size;
  }

  private touch(ip: string): void {
    const entry: PurityCacheEntry | undefined = this.entries.get(ip);
    if (entry !== undefined) {
      this.entries.delete(ip);
      this.entries.set(ip, entry);
    }
  }

  private evictIfNeeded(): void {
    while (this.entries.size > CACHE_MAX_IPS) {
      const oldest: string | undefined = this.entries.keys().next().value;
      if (oldest !== undefined) {
        this.entries.delete(oldest);
      }
    }
  }
}

/** Classification of a failed fetch, driving the backoff choice. */
export function classifyFetchFailure(statusCode: number, bodyText: string): number {
  if (statusCode === 429) {
    return BACKOFF_RATE_LIMIT_SEC;
  }
  if (bodyText.indexOf('stale_or_unverified_report') >= 0) {
    return BACKOFF_SEMANTIC_SEC;
  }
  return BACKOFF_OTHER_SEC;
}
