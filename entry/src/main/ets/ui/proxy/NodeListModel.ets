/**
 * NodeListModel.ets — pure node-list projection helpers (no ArkUI imports).
 *
 * Extracted from NodeExplorerView so the same logic can be unit-tested in
 * BOTH the local `entry/src/test` and the on-device `entry/src/ohosTest`
 * suites (the view file pulls the full @Component graph).
 *
 * Semantics (Iteration 9):
 *   - three delay states: `> 0` alive, `< 0` never tested, `=== 0` timed out;
 *   - region filter/search always uses a REAL effective region code (the
 *     raw `regionCode` is frequently empty on subscription nodes);
 *   - search accepts every CN / EN / IATA / city alias of the region;
 *   - timed-out rows are partitioned out of the primary list so the view can
 *     collapse them into a footer drawer.
 */

import { ProxyNode } from '../../contracts/ProxyContracts';
import {
  classifyNodeRegion,
  REGION_OTHER,
  regionLabelOf,
  regionSearchAliases
} from '../../proxy/filter/RegionDict';
import {
  formatDelayText,
  nodeRegionBadge,
  NodeRegionBadge,
  nodeSubTagText,
  regionBadgeText,
  stripInvisibleTwFlag
} from './ProxyUiModels';

/**
 * Codes that are NOT part of the `其他` bucket. Every code with a dedicated
 * pill (core six + GB/DE) is excluded so `其他` never double-counts them.
 */
const OTHER_EXCLUDED_CODES: Array<string> = ['US', 'JP', 'SG', 'TW', 'HK', 'KR', 'GB', 'DE'];

/**
 * Every bucket the explorer tallies, in pill order: `全部` plus the eight
 * dedicated region pills and the catch-all `其他`.
 */
export const NODE_BUCKET_KEYS: Array<string> = [
  'all', 'HK', 'TW', 'JP', 'SG', 'US', 'GB', 'DE', 'KR', 'other'
];

/** Upper bound on the effective-region memo (name+server → ISO-2 code). */
export const NODE_REGION_MEMO_CAP: number = 512;

/** NUL separator so `name + server` memo keys can never collide. */
const REGION_MEMO_SEP: string = String.fromCharCode(0);

/** Delimiter between structured chain-name fields (`role | airport | label`). */
const ACTIVE_NAME_DELIMITER: string = '|';

/**
 * Every row name that the active exit label can represent.
 *
 * P2-17: ChainBuilder stamps chains as `role | airport | <label>` and a node
 * LABEL may itself contain the ` | ` delimiter (e.g.
 * `落地出口 | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended`). Splitting on `|` and
 * comparing single segments therefore missed the live row whenever the plain
 * row name was multi-segment. The accepted keys are:
 *
 *   1. the FULL active label (exact match);
 *   2. every ` | `-boundary suffix (the trailing label may be multi-segment);
 *   3. the FULL remainder after stripping the `role | airport | ` header;
 *   4. every individual field (legacy per-field match, preserved for hosts
 *      that pass a bare role/airport/label fragment).
 *
 * Every key is compared by EXACT string equality — never a substring test —
 * so `AWS日本1` can never match `AWS-JP10`.
 */
export function activeNodeMatchKeys(activeNodeName: string): Array<string> {
  const active: string = activeNodeName.trim();
  const keys: Array<string> = [];
  if (active.length === 0) {
    return keys;
  }
  keys.push(active);
  const segments: Array<string> = active.split(ACTIVE_NAME_DELIMITER);
  // (2) ` | `-boundary suffixes: join from each boundary and trim the padding
  // so `A | B | C` also yields `B | C` (a multi-segment trailing label).
  for (let i = 1; i < segments.length; i++) {
    const suffix: string = segments.slice(i).join(ACTIVE_NAME_DELIMITER).trim();
    if (suffix.length > 0 && keys.indexOf(suffix) < 0) {
      keys.push(suffix);
    }
  }
  // (3) structured `role | airport | <fullLabel>`: the label is the FULL
  // remainder after the first two fields — never a single split segment.
  if (segments.length >= 3) {
    const fullLabel: string = segments.slice(2).join(ACTIVE_NAME_DELIMITER).trim();
    if (fullLabel.length > 0 && keys.indexOf(fullLabel) < 0) {
      keys.push(fullLabel);
    }
  }
  // (4) individual fields (exact equality only).
  for (let i = 0; i < segments.length; i++) {
    const field: string = segments[i].trim();
    if (field.length > 0 && keys.indexOf(field) < 0) {
      keys.push(field);
    }
  }
  return keys;
}

/** True when a row name exactly equals one pre-computed active-match key. */
export function nodeMatchesActiveKeys(nodeName: string, activeKeys: Array<string>): boolean {
  const node: string = nodeName.trim();
  return node.length > 0 && activeKeys.indexOf(node) >= 0;
}

/**
 * True when a node row represents the live exit — including chained display
 * names such as `落地出口 | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended`.
 *
 * Delegates to {@link activeNodeMatchKeys} so the active-row highlight and the
 * `当前` sort agree with the view's cached key set by construction.
 */
export function isNodeMatchingActive(nodeName: string, activeNodeName: string): boolean {
  return nodeMatchesActiveKeys(nodeName, activeNodeMatchKeys(activeNodeName));
}

/** Classifier fallback used when the raw `regionCode` is not a real ISO-2. */
function classifyEffectiveRegion(node: ProxyNode): string {
  const match = classifyNodeRegion(node.name, node.server);
  if (match.code !== REGION_OTHER && match.code.length === 2) {
    return match.code;
  }
  return REGION_OTHER;
}

/**
 * Effective ISO-2 region code for a node. Raw subscription nodes carry an
 * empty `regionCode`, so fall back to the shared classifier (name first,
 * server hostname second). Ambiguous / unknown names map to `OTHER` — never
 * an empty string, so the explorer can always bucket the row.
 */
export function effectiveRegionCode(node: ProxyNode,
  regionMemo?: Map<string, string>): string {
  return effectiveRegionCodeWithMemo(node, regionMemo);
}

/**
 * `effectiveRegionCode` with an optional bounded memo. The raw ISO-2
 * short-circuit stays free; only names that actually need the classifier are
 * memoised, keyed by `name + server`. That key is deterministic, so a stale
 * entry can never change a result — the memo is bounded-memory hygiene only
 * (it is never written past `NODE_REGION_MEMO_CAP`).
 */
function effectiveRegionCodeWithMemo(node: ProxyNode,
  regionMemo?: Map<string, string>): string {
  const raw: string = node.regionCode.trim().toUpperCase();
  if (raw.length === 2) {
    return raw;
  }
  if (regionMemo === undefined) {
    return classifyEffectiveRegion(node);
  }
  const memoKey: string = node.name + REGION_MEMO_SEP + node.server;
  const cached: string | undefined = regionMemo.get(memoKey);
  if (cached !== undefined) {
    return cached;
  }
  const code: string = classifyEffectiveRegion(node);
  if (regionMemo.size < NODE_REGION_MEMO_CAP) {
    regionMemo.set(memoKey, code);
  }
  return code;
}

/** Haystack for an ALREADY-RESOLVED region code (avoids a second classify). */
function searchHaystackForCode(node: ProxyNode, code: string): string {
  return (node.name + ' ' + node.regionLabel + ' ' + node.type + ' ' + node.server
    + ' ' + regionLabelOf(code) + ' ' + regionSearchAliases(code)).toLowerCase();
}

/**
 * Lowercased search haystack: name / region label / protocol / server plus
 * every alias of the effective region (CN, Traditional CN, EN, IATA, city).
 */
export function nodeSearchHaystack(node: ProxyNode): string {
  return searchHaystackForCode(node, effectiveRegionCode(node));
}

/** True when the node survives the region + availability + search filter. */
export function nodeMatchesListFilter(node: ProxyNode, countryKey: string,
  searchText: string, availableOnly: boolean): boolean {
  // 3-state semantics: only a real measured delay (> 0) is 可用. Never-tested
  // (< 0) and timed-out (=== 0) rows are both hidden by 仅看可用.
  if (availableOnly && node.delayMs <= 0) {
    return false;
  }
  if (countryKey !== 'all') {
    const code: string = effectiveRegionCode(node);
    if (countryKey === 'other') {
      if (OTHER_EXCLUDED_CODES.indexOf(code) >= 0) {
        return false;
      }
    } else if (code !== countryKey) {
      return false;
    }
  }
  const search: string = searchText.trim().toLowerCase();
  if (search.length > 0) {
    if (nodeSearchHaystack(node).indexOf(search) < 0) {
      return false;
    }
  }
  return true;
}

/** Live count for one region bucket under the current search/availability. */
export function countNodesForBucket(nodes: Array<ProxyNode>, bucketKey: string,
  searchText: string, availableOnly: boolean): number {
  let count: number = 0;
  for (let i = 0; i < nodes.length; i++) {
    if (nodeMatchesListFilter(nodes[i], bucketKey, searchText, availableOnly)) {
      count++;
    }
  }
  return count;
}

/** Safe `counts[key]++` for a Map (missing keys can never yield undefined). */
function incrementBucketCount(counts: Map<string, number>, key: string): void {
  const current: number | undefined = counts.get(key);
  counts.set(key, current === undefined ? 1 : current + 1);
}

/**
 * Tally EVERY region bucket in ONE O(N) pass.
 *
 * The previous `rebuildBuckets` walked the whole pool ten times (one
 * `countNodesForBucket` per pill). This helper resolves the effective region
 * code ONCE per node (memoised when raw `regionCode` is empty/OTHER), reuses
 * it for the search haystack, then increments the availability/search-passing
 * node's `all` count plus exactly one region bucket. Semantics are identical
 * to ten `countNodesForBucket` calls: counts honour the current search +
 * 仅看可用 state but ignore the selected country (every pill previews what
 * tapping it would yield).
 */
export function computeBucketCountsSinglePass(nodes: Array<ProxyNode>, searchText: string,
  availableOnly: boolean, regionMemo?: Map<string, string>): Map<string, number> {
  const counts: Map<string, number> = new Map<string, number>();
  for (let i = 0; i < NODE_BUCKET_KEYS.length; i++) {
    counts.set(NODE_BUCKET_KEYS[i], 0);
  }
  const search: string = searchText.trim().toLowerCase();
  for (let i = 0; i < nodes.length; i++) {
    const node: ProxyNode = nodes[i];
    // 3-state semantics: only a real measured delay (> 0) is 可用.
    if (availableOnly && node.delayMs <= 0) {
      continue;
    }
    const code: string = effectiveRegionCodeWithMemo(node, regionMemo);
    if (search.length > 0 && searchHaystackForCode(node, code).indexOf(search) < 0) {
      continue;
    }
    incrementBucketCount(counts, 'all');
    if (OTHER_EXCLUDED_CODES.indexOf(code) >= 0) {
      incrementBucketCount(counts, code);
    } else {
      incrementBucketCount(counts, 'other');
    }
  }
  return counts;
}

/**
 * Deterministic codepoint ordering for row names. Replaces
 * `String.localeCompare`, which runs a full ICU collation per comparison
 * (~1,800 calls per rebuild on a 250-row pool). The old ordering was
 * case-insensitive-ish and locale-dependent; rows are now stably ordered by
 * raw UTF-16 code unit, which is what the tie-breakers only ever needed.
 */
export function compareNodeNames(a: string, b: string): number {
  if (a < b) {
    return -1;
  }
  if (a > b) {
    return 1;
  }
  return 0;
}

/** Publication fingerprint only; never use as a ForEach identity. */
export function buildNodeRowSnapshotKey(nodeName: string, delayMs: number, alive: boolean,
  isActive: boolean, isPinging: boolean, purityScore: number, poolMark: string,
  regionCode: string = '', type: string = '', multiplier: number = 0,
  ispTag: string = '', isNativeTag: boolean = false): string {
  return nodeName + '_' + delayMs.toString()
    + '_' + (alive ? '1' : '0')
    + '_' + (isActive ? 'a' : 'i')
    + '_' + (isPinging ? 'p' : 'i')
    + '_' + purityScore.toString()
    + '_' + poolMark
    // These fields feed the mounted row's region badge and subtitle. Include
    // them in the publication key so an in-place subscription refresh cannot
    // leave stale metadata on a row whose identity and latency stayed equal.
    + '_' + regionCode + '_' + type + '_' + multiplier.toString() + '_' + ispTag
    + '_' + (isNativeTag ? '1' : '0');
}

/**
 * Leading flag badge for a node row. Returns '' when the node name already
 * contains the flag itself (e.g. `🇯🇵AWS日本09`), so the row never renders
 * the same flag twice.
 */
export function nodeBadgePrefix(nodeName: string): string {
  const badge: string = regionBadgeText(nodeName);
  if (badge.length === 0 || nodeName.indexOf(badge) >= 0) {
    return '';
  }
  return badge;
}

/**
 * Precomputed presentation values for one node row. The row `@Builder` used
 * to re-run the active matcher, purity lookup, pool membership scan, badge
 * derivation and text formatting several times per row; computing them once
 * here keeps every ArkUI rebuild allocation/recomputation bounded.
 */
export interface NodeRowVisual {
  badge: NodeRegionBadge;
  flagPrefix: string;
  displayName: string;
  subTag: string;
  delayText: string;
  active: boolean;
  purity: number;
  poolMark: string;
  showPoolBadges: boolean;
  eligible: boolean;
}

/** Builds the immutable per-row visual snapshot consumed by `nodeRow`. */
export function buildNodeRowVisual(node: ProxyNode, active: boolean, purityScore: number,
  poolMark: string, badge: NodeRegionBadge): NodeRowVisual {
  const visual: NodeRowVisual = {
    badge: badge,
    flagPrefix: nodeBadgePrefix(node.name),
    displayName: stripInvisibleTwFlag(node.name),
    subTag: nodeSubTagText(node.type, node.multiplier === undefined ? 0 : node.multiplier,
      node.ispTag === undefined ? '' : node.ispTag, node.isNativeTag),
    delayText: formatDelayText(node.delayMs),
    active: active,
    purity: purityScore,
    poolMark: poolMark,
    showPoolBadges: poolMark !== '-',
    eligible: poolMark === 'e'
  };
  return visual;
}

/**
 * Resolves the region badge + visual snapshot for a row in one pass. Kept
 * pure so the explorer and unit tests share the exact same derivation.
 */
export function buildNodeRowVisualFor(node: ProxyNode, active: boolean, purityScore: number,
  poolMark: string, regionCode: string): NodeRowVisual {
  return buildNodeRowVisual(node, active, purityScore, poolMark,
    nodeRegionBadge(regionCode, node.name));
}

/**
 * One-line mode summary shared by the proxy hero card and the node explorer
 * header so both surfaces can never disagree:
 *   - STANDARD → `普通模式 · 单跳直连节点`
 *   - CHAINED  → `链式代理 · 双跳落地出口`
 *
 * Pure copy (no ArkUI imports) so it is unit-testable and safe to import from
 * both views without a circular dependency.
 */
export function proxyModeSummaryLabel(isChainedMode: boolean): string {
  return isChainedMode ? '链式代理 · 双跳落地出口' : '普通模式 · 单跳直连节点';
}

/** Primary rows vs the collapsed timed-out footer. */
export interface NodeRowPartition {
  /** Alive rows (ascending delay), then never-tested rows. */
  primaryRows: Array<ProxyNode>;
  /** Timed-out rows (`delayMs === 0`) rendered only when expanded. */
  timedOutRows: Array<ProxyNode>;
}

/**
 * Splits filtered rows into the visible primary list and the timed-out
 * drawer. Alive nodes always sort first by ascending delay (the active node
 * is highlighted by the row, never hoisted above faster alive nodes), then
 * never-tested rows when 仅看可用 is off. Timed-out rows are returned
 * separately so the default view stays calm and short.
 */
export function partitionNodeRows(rows: Array<ProxyNode>,
  availableOnly: boolean): NodeRowPartition {
  const alive: Array<ProxyNode> = [];
  const untested: Array<ProxyNode> = [];
  const timedOut: Array<ProxyNode> = [];
  for (let i = 0; i < rows.length; i++) {
    const node: ProxyNode = rows[i];
    if (node.delayMs > 0) {
      alive.push(node);
    } else if (node.delayMs === 0) {
      if (!availableOnly) {
        timedOut.push(node);
      }
    } else if (!availableOnly) {
      untested.push(node);
    }
  }
  alive.sort((a: ProxyNode, b: ProxyNode): number => {
    if (a.delayMs !== b.delayMs) {
      return a.delayMs - b.delayMs;
    }
    return compareNodeNames(a.name, b.name);
  });
  untested.sort((a: ProxyNode, b: ProxyNode): number => compareNodeNames(a.name, b.name));
  const primary: Array<ProxyNode> = [];
  for (let i = 0; i < alive.length; i++) {
    primary.push(alive[i]);
  }
  for (let i = 0; i < untested.length; i++) {
    primary.push(untested[i]);
  }
  const partition: NodeRowPartition = {
    primaryRows: primary,
    timedOutRows: timedOut
  };
  return partition;
}
