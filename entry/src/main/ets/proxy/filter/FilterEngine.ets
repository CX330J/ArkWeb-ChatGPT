/**
 * FilterEngine.ets — static node filtering + bonus name-tag parsers.
 *
 * Ports the OpenWrt static stages (analysis-openwrt.md §3.1 junk/metadata,
 * §3.2 protocol gate incl. the harmony transit compatibility check §2.1.4)
 * and adds the explicitly-new name-tag parsers (multiplier / ISP / native)
 * that the source project lacked as code (§3.10 gap list, §4.5 recommendation).
 *
 * Instant display filtering/sorting lives ONLY in
 * `NodeExplorerView.filterAndSortNodes` (the single source of truth); the
 * former FilterEngine duplicate (`filterAndSortNodesForDisplay`) was removed.
 */

import {
  NodeFilterConfig,
  ProxyNode,
  RegionTier,
  ScoreWeights
} from '../../contracts/ProxyContracts';
import {
  classifyNodeRegion,
  REGION_OTHER
} from './RegionDict';
import { parseStructuredName, StructuredNodeName } from '../chain/ChainModel';
import { defaultAutoSelectScoreWeights, normalizeAutoSelectScoreWeights } from '../core/AutoSelectScorePolicy';

/** Reason strings emitted for dropped nodes (stable, unit-tested). */
export const REASON_METADATA = 'metadata';
export const REASON_PROTOCOL = 'protocol';
export const REASON_REGION_BLOCKED = 'region_blocked';
export const REASON_REGION_AMBIGUOUS = 'region_ambiguous';
export const REASON_MULTIPLIER = 'multiplier';
export const REASON_ISP = 'isp';
export const REASON_NOT_NATIVE = 'not_native';
export const REASON_DUPLICATE = 'duplicate';

/** One dropped node and the exact reason it was dropped. */
export interface RejectedNodeEntry {
  node: ProxyNode;
  reason: string;
}

/** Result of the static filter pipeline. */
export interface StaticFilterReport {
  kept: Array<ProxyNode>;
  rejected: Array<RejectedNodeEntry>;
}

/**
 * DEFAULT node filter — the single source of truth for a fresh install.
 *
 * Relaxed by default (Iter 51): the strict advanced rules (blocked regions,
 * ambiguous-region drop, multiplier cap) are OFF and `ispFilter` is empty, so
 * a fresh install keeps the largest usable pool; multi-verify and composite
 * scoring are opt-in. `blockedRegions` / `preferredRegions` still drive
 * region CLASSIFICATION (labels / tiers), they are just not used to drop
 * nodes until `enableAdvancedRules` is switched on.
 *
 * `ispFilter` is deliberately EMPTY: only a CONCRETE ISP tag (电信 / CN2 / …)
 * may exclude nodes. The legacy placeholder values '' / 'any' / 'all' are
 * normalized to "no ISP restriction" by applyStaticFilters(), so devices that
 * persisted `ispFilter: 'any'` from an earlier build heal automatically.
 */
export function defaultFilterConfig(): NodeFilterConfig {
  const weights: ScoreWeights = {
    ai: 40, ipure: 35, quality: 20, ipcece: 5, social: 0,
    streaming: 0, gaming: 0, ecommerce: 0, email: 0
  };
  const config: NodeFilterConfig = {
    excludeMetadataNodes: true,
    allowedProtocols: ['vless', 'trojan', 'vmess', 'ss', 'socks5', 'http'],
    // HK is deliberately NOT blocked: it is a NEAR-region transit pool member
    // (lowest-latency 1st hop for the US landing exit). Only sanctioned /
    // high-risk regions stay blocked.
    blockedRegions: ['MO', 'CN', 'RU', 'IR', 'KP', 'CU', 'SY', 'BY', 'VE', 'MM', 'SD'],
    preferredRegions: ['US', 'JP', 'SG'],
    dedupeMode: 'name',
    maxMultiplier: 0,
    ispFilter: '',
    nativeOnly: false,
    requireStrictUnknownNotClean: false,
    weights: weights,
    minSamples: 6,
    minSuccessRate: 0.65,
    maxEwmaFail: 0.35,
    dwellSeconds: 21600,
    replacePointDelta: 15,
    replaceRatio: 1.25,
    autoSilentScreen: true,
    minAliveThreshold: 10,
    autoSelectWeights: defaultAutoSelectScoreWeights(),
    enableMultiVerify: false,
    enableScoring: false,
    enableAdvancedRules: false
  };
  return config;
}

/**
 * True only when the caller EXPLICITLY enabled the strict advanced rules.
 *
 * `false` is the resolved default for any config that omits the optional
 * field, so UI toggles / new callers can treat `undefined` as "off".
 */
export function isAdvancedRulesEnabled(config: NodeFilterConfig): boolean {
  return config.enableAdvancedRules === true;
}

/**
 * Backward-compatible strict-rule gate used by `applyStaticFilters`.
 *
 * A config that PREDATES the toggle (field absent) keeps the historical
 * strict behavior — existing persisted configs and the older unit-test
 * fixtures construct `NodeFilterConfig` literals without the field and rely
 * on blocked-region / multiplier / ambiguity rejection. Only an explicit
 * `false` (what `defaultFilterConfig()` ships) relaxes those rules.
 */
function strictRulesActive(config: NodeFilterConfig): boolean {
  return config.enableAdvancedRules !== false;
}

/**
 * True for already-built chained candidates (`<role> | <airport> | <label>`,
 * e.g. `落地出口 | 机场 | 🇺🇸 US 01`). Their 3-segment names deliberately
 * combine the transit airport with the landing label, so region
 * classification can read two countries from one name; and every chain built
 * on the same front node shares its server:port. Neither may be treated as a
 * genuine ambiguity / duplicate.
 */
function isStructuredChainedName(name: string): boolean {
  const parsed: StructuredNodeName = parseStructuredName(name);
  return parsed.role !== 'plain';
}

/**
 * True when an ISP filter value means "no restriction": the empty string and
 * the legacy placeholders 'any' / 'all' (case-insensitive, trimmed).
 */
function isNeutralIspFilter(value: string): boolean {
  const normalized: string = value.trim().toLowerCase();
  return normalized.length === 0 || normalized === 'any' || normalized === 'all';
}

/**
 * Stack A METADATA regex (anchored junk-name filter, `webshare-pool-sync.v2.rb:8`).
 * Leading whitespace + decorative emoji allowed, then an info keyword.
 */
const METADATA_KEYWORDS: Array<string> = [
  '剩余流量', '距离下次重置', '套餐到期', '订阅到期', '到期时间', '下次重置',
  '官网', '最新网址', '更新订阅', '节点总数', '重置时间', '使用流量', '流量剩余'
];
const METADATA_EMOJI: Array<string> = ['📢', '🎉', 'ℹ️', '💡', '⚠️'];

/**
 * Stack B non-anchored keyword exclusion (`pw2-country-policy.lua:300-301`)
 * plus the `^群\s` prefix rule.
 */
const JUNK_KEYWORDS: Array<string> = [
  '余额', '分割线', '充值后可解锁', '失联', '邮件至', '交流群'
];

/** ISP tag detection list (NEW — absent in the source project). */
const ISP_TAGS: Array<string> = ['电信', '联通', '移动', 'CN2', 'GIA', 'CMI', '9929', 'BGP', 'IPLC', 'IEPL'];

/** Native/residential tag detection list (NEW — absent in the source project). */
const NATIVE_TAGS: Array<string> = ['家宽', '住宅', '原生', 'ISP', 'Residential', 'Static', 'Native'];

/** Strip leading whitespace + decorative emoji (interleaved), then test info keywords. */
function matchesMetadataName(name: string): boolean {
  // Index-based scan: the previous implementation allocated a fresh substring
  // for every stripped space/emoji character.
  let start: number = 0;
  let changed: boolean = true;
  while (changed) {
    changed = false;
    while (start < name.length && name.charCodeAt(start) === 32) {
      start++;
      changed = true;
    }
    for (let i = 0; i < METADATA_EMOJI.length; i++) {
      const emoji: string = METADATA_EMOJI[i];
      if (name.indexOf(emoji, start) === start) {
        start += emoji.length;
        changed = true;
      }
    }
  }
  for (let i = 0; i < METADATA_KEYWORDS.length; i++) {
    const kw: string = METADATA_KEYWORDS[i];
    if (name.indexOf(kw, start) === start) {
      return true;
    }
  }
  return false;
}

function containsAny(name: string, keywords: Array<string>): boolean {
  for (let i = 0; i < keywords.length; i++) {
    if (name.indexOf(keywords[i]) >= 0) {
      return true;
    }
  }
  return false;
}

/** Stage 0: junk / metadata / info-node exclusion. */
export function isMetadataNode(name: string): boolean {
  if (matchesMetadataName(name)) {
    return true;
  }
  if (containsAny(name, JUNK_KEYWORDS)) {
    return true;
  }
  // `^群\s` prefix rule from Stack B.
  if (name.startsWith('群 ') || name.startsWith('群\t') || name.startsWith('群　')) {
    return true;
  }
  return false;
}

/** Stage 1 (Stack B): node type must be in the allowed protocol list. */
export function isProtocolAllowed(nodeType: string, allowedProtocols: Array<string>): boolean {
  return allowedProtocols.indexOf(nodeType) >= 0;
}

/** Parse the value of an already-trimmed `key: value` line. */
function parseLineValue(trimmedLine: string, key: string): string {
  const value: string = trimmedLine.substring(key.length + 1).trim();
  // Strip surrounding quotes and inline comments.
  let v: string = value;
  if (v.length >= 2) {
    if (v.startsWith('"') && v.endsWith('"')) {
      v = v.substring(1, v.length - 1);
    } else if (v.startsWith("'") && v.endsWith("'")) {
      v = v.substring(1, v.length - 1);
    }
  }
  const hashIdx: number = v.indexOf(' #');
  if (hashIdx >= 0) {
    v = v.substring(0, hashIdx).trim();
  }
  return v;
}

/**
 * Stage 1 (Stack A, transit compatibility): strict mihomo `dialer-proxy`
 * gate — VLESS+Reality, VLESS+WS+TLS, Trojan (bare or WS), VMess+WS.
 * Inspects the node's `lines` (verbatim YAML), port of `harmony_compatible?`.
 * Single pass over the lines (previously scanned the block four times).
 */
export function isHarmonyChainCompatible(node: ProxyNode): boolean {
  let type: string = '';
  let network: string = '';
  let tls: string = '';
  let foundType: boolean = false;
  let foundNetwork: boolean = false;
  let foundTls: boolean = false;
  let hasReality: boolean = false;
  for (let i = 0; i < node.lines.length; i++) {
    const trimmed: string = node.lines[i].trim();
    if (!foundType && trimmed.startsWith('type:')) {
      type = parseLineValue(trimmed, 'type').toLowerCase();
      foundType = true;
    } else if (!foundNetwork && trimmed.startsWith('network:')) {
      network = parseLineValue(trimmed, 'network').toLowerCase();
      foundNetwork = true;
    } else if (!foundTls && trimmed.startsWith('tls:')) {
      tls = parseLineValue(trimmed, 'tls').toLowerCase();
      foundTls = true;
    }
    if (!hasReality &&
      (trimmed === 'reality-opts:' || trimmed.startsWith('reality-opts: {'))) {
      hasReality = true;
    }
  }
  if (type.length === 0) {
    return false;
  }
  const tlsOn: boolean = tls === 'true' || tls === 'yes';
  if (type === 'vless') {
    if (hasReality) {
      return true;
    }
    if (!tlsOn) {
      return false;
    }
    // Empty network = TCP (mihomo default); WS is the other supported shape.
    return network.length === 0 || network === 'tcp' || network === 'ws';
  }
  if (type === 'trojan') {
    return network.length === 0 || network === 'ws';
  }
  if (type === 'vmess') {
    return network === 'ws';
  }
  return false;
}

/**
 * Bonus parser (NEW): multiplier from names like `0.1倍`, `0.5x`, `2.0X`,
 * `x0.2`, `×1.5`, `倍率0.5`. Returns the numeric multiplier, or undefined.
 */
export function parseMultiplier(name: string): number | undefined {
  // 倍率0.5 / 倍率：0.5 / 倍率: 0.5
  const rateIdx = name.indexOf('倍率');
  if (rateIdx >= 0) {
    const rest = name.substring(rateIdx + 2);
    const m = extractLeadingNumber(rest.replace('：', ':').replace(':', ''));
    if (m !== undefined) {
      return m;
    }
  }
  // <num>倍  (e.g. 0.1倍, 2倍)
  const beiMatch = matchBefore(name, '倍');
  if (beiMatch !== undefined) {
    return beiMatch;
  }
  // <num>x / <num>X / ×<num>  (e.g. 0.5x, 2.0X)
  const xMatch = matchAroundX(name);
  if (xMatch !== undefined) {
    return xMatch;
  }
  return undefined;
}

/** Extract a leading decimal number from a string, or undefined. */
function extractLeadingNumber(s: string): number | undefined {
  let num = '';
  let started = false;
  for (let i = 0; i < s.length; i++) {
    const ch = s.charAt(i);
    if (ch >= '0' && ch <= '9') {
      num += ch;
      started = true;
    } else if (ch === '.' && started) {
      num += ch;
    } else if (started) {
      break;
    } else if (ch !== ' ' && ch !== ':' && ch !== '：') {
      break;
    }
  }
  if (!started) {
    return undefined;
  }
  const v = parseFloat(num);
  if (isNaN(v)) {
    return undefined;
  }
  return v;
}

/** Number immediately before a suffix token. */
function matchBefore(name: string, suffix: string): number | undefined {
  const idx = name.indexOf(suffix);
  if (idx <= 0) {
    return undefined;
  }
  // Walk backwards over digits and dots.
  let start = idx;
  while (start > 0) {
    const ch = name.charAt(start - 1);
    if ((ch >= '0' && ch <= '9') || ch === '.') {
      start--;
    } else {
      break;
    }
  }
  if (start >= idx) {
    return undefined;
  }
  const v = parseFloat(name.substring(start, idx));
  if (isNaN(v)) {
    return undefined;
  }
  return v;
}

/** `x<digit>` / `×<digit>` (prefix form) or `<digit>x` (suffix form), case-insensitive. */
function matchAroundX(name: string): number | undefined {
  for (let i = 0; i < name.length; i++) {
    const ch = name.charAt(i);
    if (ch !== 'x' && ch !== 'X' && ch !== '×') {
      continue;
    }
    // Prefix form: x0.2 / ×1.5 — number must directly follow.
    const after = extractLeadingNumber(name.substring(i + 1));
    if (after !== undefined && (ch === '×' || name.charAt(i + 1) !== ' ')) {
      return after;
    }
    // Suffix form: 0.5x / 2.0X — number must directly precede.
    if (i > 0) {
      let start = i;
      while (start > 0) {
        const c = name.charAt(start - 1);
        if ((c >= '0' && c <= '9') || c === '.') {
          start--;
        } else {
          break;
        }
      }
      if (start < i) {
        const v = parseFloat(name.substring(start, i));
        if (!isNaN(v)) {
          return v;
        }
      }
    }
  }
  return undefined;
}

/**
 * Bonus parser (NEW): first matching ISP tag (`电信`/`联通`/`移动`/`CN2`/
 * `GIA`/`CMI`/`9929`/`BGP`/`IPLC`/`IEPL`), or undefined.
 */
export function parseIspTag(name: string): string | undefined {
  for (const tag of ISP_TAGS) {
    if (name.indexOf(tag) >= 0) {
      return tag;
    }
  }
  return undefined;
}

/**
 * Bonus parser (NEW): native/residential marker (`家宽`/`住宅`/`原生`/`ISP`/
 * `Residential`/`Static`/`Native`).
 */
export function isNativeOrResidentialTag(name: string): boolean {
  return containsAny(name, NATIVE_TAGS);
}

/** Enrich one node's metadata: region verdict + bonus name tags. */
export function enrichNodeMetadata(node: ProxyNode, config: NodeFilterConfig): ProxyNode {
  const enriched: ProxyNode = node;
  const match = classifyNodeRegion(node.name, node.server, config.blockedRegions, config.preferredRegions);
  enriched.regionCode = match.code;
  enriched.regionLabel = match.label;
  enriched.regionTier = match.tier;
  enriched.multiplier = parseMultiplier(node.name);
  const isp = parseIspTag(node.name);
  if (isp !== undefined) {
    enriched.ispTag = isp;
  }
  enriched.isNativeTag = isNativeOrResidentialTag(node.name);
  return enriched;
}

/**
 * Static filter pipeline: Stage 0 metadata/junk → Stage 1 protocol →
 * Stage 2 region (blocked, ambiguity) → bonus gates (multiplier/ISP/native)
 * → dedupe by name or server:port. Every dropped node carries its exact
 * reason string.
 *
 * Basic hygiene ALWAYS runs: metadata exclusion, protocol allow-list,
 * metadata enrichment, `nativeOnly` (when explicitly true) and dedupe.
 * The strict bonus rules — blocked regions, ambiguous-region drop and the
 * multiplier cap — are gated by `enableAdvancedRules`:
 * - explicit `true`  → strict rules run;
 * - explicit `false` → relaxed (the shipped default);
 * - field ABSENT     → legacy strict behavior (backward compatibility for
 *   configs persisted before the toggle existed).
 * A CONCRETE ISP filter is an explicit user constraint and always applies;
 * only its legacy '' / 'any' / 'all' placeholders mean "no restriction".
 *
 * Structured chained candidates (`<role> | <airport> | <label>`) are exempt
 * from endpoint dedupe and the ambiguous-region drop: they intentionally
 * share their front node's server:port and mix airport + landing region words
 * in one name, so those two checks would falsely reject real chains.
 */
export function applyStaticFilters(nodes: Array<ProxyNode>, config: NodeFilterConfig): StaticFilterReport {
  const kept: Array<ProxyNode> = [];
  const rejected: Array<RejectedNodeEntry> = [];
  const seenNames: Set<string> = new Set<string>();
  const seenEndpoints: Set<string> = new Set<string>();
  const strict: boolean = strictRulesActive(config);
  // Backward-compat healing: '' / 'any' / 'all' mean "no ISP restriction".
  // Without this, a persisted legacy `ispFilter: 'any'` would reject every
  // node that does not literally carry the tag 'any' (i.e. all of them).
  // A CONCRETE ISP filter is an explicit user constraint, not a silent strict
  // bonus rule, so it keeps applying even when advanced rules are off (older
  // callers rely on it: `defaultFilterConfig()` + `ispFilter: 'CN2'` must
  // still exclude untagged nodes).
  const ispFilter: string = config.ispFilter.trim();
  const ispNeutral: boolean = isNeutralIspFilter(ispFilter);
  const dedupeByEndpoint: boolean = config.dedupeMode === 'server_port';
  for (const node of nodes) {
    if (config.excludeMetadataNodes && isMetadataNode(node.name)) {
      rejected.push({ node: node, reason: REASON_METADATA });
      continue;
    }
    if (!isProtocolAllowed(node.type, config.allowedProtocols)) {
      rejected.push({ node: node, reason: REASON_PROTOCOL });
      continue;
    }
    const enriched = enrichNodeMetadata(node, config);
    const structured: boolean = isStructuredChainedName(enriched.name);
    if (strict && enriched.regionTier === RegionTier.BLOCKED) {
      rejected.push({ node: enriched, reason: REASON_REGION_BLOCKED });
      continue;
    }
    if (strict && !structured
      && enriched.regionCode === REGION_OTHER && enriched.regionLabel.indexOf('歧义') >= 0) {
      rejected.push({ node: enriched, reason: REASON_REGION_AMBIGUOUS });
      continue;
    }
    if (strict && config.maxMultiplier > 0 && enriched.multiplier !== undefined
      && enriched.multiplier > config.maxMultiplier) {
      rejected.push({ node: enriched, reason: REASON_MULTIPLIER });
      continue;
    }
    if (!ispNeutral
      && (enriched.ispTag === undefined || enriched.ispTag !== ispFilter)) {
      rejected.push({ node: enriched, reason: REASON_ISP });
      continue;
    }
    if (config.nativeOnly && !enriched.isNativeTag) {
      rejected.push({ node: enriched, reason: REASON_NOT_NATIVE });
      continue;
    }
    // Shared gateways can serve distinct accounts and routes. Respect the selected key.
    // Chained candidates only dedupe by their (unique) structured name: many
    // landing chains legitimately share one front node's server:port.
    if (structured) {
      if (seenNames.has(enriched.name)) {
        rejected.push({ node: enriched, reason: REASON_DUPLICATE });
        continue;
      }
      seenNames.add(enriched.name);
      kept.push(enriched);
      continue;
    }
    if (dedupeByEndpoint) {
      const endpoint: string = enriched.server + ':' + enriched.port;
      if (seenEndpoints.has(endpoint)) {
        rejected.push({ node: enriched, reason: REASON_DUPLICATE });
        continue;
      }
      seenEndpoints.add(endpoint);
    } else if (seenNames.has(enriched.name)) {
      rejected.push({ node: enriched, reason: REASON_DUPLICATE });
      continue;
    }
    seenNames.add(enriched.name);
    kept.push(enriched);
  }
  const report: StaticFilterReport = { kept: kept, rejected: rejected };
  return report;
}

/**
 * Copy of `config` with every strict bonus rule relaxed while basic hygiene
 * (metadata exclusion, protocol allow-list, name dedupe) stays intact.
 */
function relaxedFilterConfig(config: NodeFilterConfig): NodeFilterConfig {
  const relaxed: NodeFilterConfig = {
    excludeMetadataNodes: true,
    allowedProtocols: config.allowedProtocols,
    blockedRegions: [],
    preferredRegions: config.preferredRegions,
    dedupeMode: config.dedupeMode,
    maxMultiplier: 0,
    ispFilter: '',
    nativeOnly: false,
    requireStrictUnknownNotClean: false,
    weights: config.weights,
    minSamples: config.minSamples,
    minSuccessRate: config.minSuccessRate,
    maxEwmaFail: config.maxEwmaFail,
    dwellSeconds: config.dwellSeconds,
    replacePointDelta: config.replacePointDelta,
    replaceRatio: config.replaceRatio,
    autoSilentScreen: config.autoSilentScreen,
    minAliveThreshold: config.minAliveThreshold,
    autoSelectWeights: normalizeAutoSelectScoreWeights(config.autoSelectWeights),
    enableMultiVerify: config.enableMultiVerify,
    enableScoring: config.enableScoring,
    enableAdvancedRules: false
  };
  return relaxed;
}

/**
 * Never-empty static filter: `applyStaticFilters` first; if every node was
 * dropped and the input pool was non-empty, re-run with the strict bonus
 * rules relaxed (`enableAdvancedRules: false`, `nativeOnly: false`,
 * `ispFilter: ''`, `maxMultiplier: 0`) while STILL excluding metadata/junk
 * nodes. If even that keeps nothing (e.g. every node carries an unlisted
 * protocol), the non-metadata nodes are returned verbatim so the candidate
 * pool never collapses to zero.
 */
export function applyStaticFiltersNeverEmpty(nodes: Array<ProxyNode>,
  config: NodeFilterConfig): StaticFilterReport {
  const report: StaticFilterReport = applyStaticFilters(nodes, config);
  if (report.kept.length > 0 || nodes.length === 0) {
    return report;
  }
  const relaxedConfig: NodeFilterConfig = relaxedFilterConfig(config);
  const relaxedReport: StaticFilterReport = applyStaticFilters(nodes, relaxedConfig);
  if (relaxedReport.kept.length > 0) {
    return relaxedReport;
  }
  // Last resort: keep every non-metadata node regardless of protocol so the
  // pool never collapses to zero.
  const kept: Array<ProxyNode> = [];
  const rejected: Array<RejectedNodeEntry> = [];
  for (const node of nodes) {
    if (isMetadataNode(node.name)) {
      rejected.push({ node: node, reason: REASON_METADATA });
      continue;
    }
    enrichNodeMetadata(node, relaxedConfig);
    kept.push(node);
  }
  const out: StaticFilterReport = { kept: kept, rejected: rejected };
  return out;
}
