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
    requireStrictUnknownNotClean: true,
    weights: weights,
    minSamples: 6,
    minSuccessRate: 0.65,
    maxEwmaFail: 0.35,
    dwellSeconds: 21600,
    replacePointDelta: 15,
    replaceRatio: 1.25
  };
  return config;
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
  let rest = name;
  // The source regex allows `[\s emoji]*` in any order before the keyword.
  let changed = true;
  while (changed) {
    changed = false;
    while (rest.length > 0 && rest.charAt(0) === ' ') {
      rest = rest.substring(1);
      changed = true;
    }
    for (const emoji of METADATA_EMOJI) {
      if (rest.startsWith(emoji)) {
        rest = rest.substring(emoji.length);
        changed = true;
      }
    }
  }
  for (const kw of METADATA_KEYWORDS) {
    if (rest.startsWith(kw)) {
      return true;
    }
  }
  return false;
}

function containsAny(name: string, keywords: Array<string>): boolean {
  for (const kw of keywords) {
    if (name.indexOf(kw) >= 0) {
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

function findLineValue(lines: Array<string>, key: string): string {
  for (const line of lines) {
    const trimmed = line.trim();
    if (trimmed.startsWith(key + ':')) {
      const value = trimmed.substring(key.length + 1).trim();
      // Strip surrounding quotes and inline comments.
      let v = value;
      if (v.startsWith('"') && v.endsWith('"') && v.length >= 2) {
        v = v.substring(1, v.length - 1);
      } else if (v.startsWith("'") && v.endsWith("'") && v.length >= 2) {
        v = v.substring(1, v.length - 1);
      }
      const hashIdx = v.indexOf(' #');
      if (hashIdx >= 0) {
        v = v.substring(0, hashIdx).trim();
      }
      return v;
    }
  }
  return '';
}

/**
 * Stage 1 (Stack A, transit compatibility): strict mihomo `dialer-proxy`
 * gate — VLESS+Reality, VLESS+WS+TLS, Trojan (bare or WS), VMess+WS.
 * Inspects the node's `lines` (verbatim YAML), port of `harmony_compatible?`.
 */
export function isHarmonyChainCompatible(node: ProxyNode): boolean {
  const type = findLineValue(node.lines, 'type').toLowerCase();
  if (type.length === 0) {
    return false;
  }
  const network = findLineValue(node.lines, 'network').toLowerCase();
  const tls = findLineValue(node.lines, 'tls').toLowerCase();
  const tlsOn = tls === 'true' || tls === 'yes';
  // reality-opts present and non-empty?
  let hasReality = false;
  for (const line of node.lines) {
    if (line.trim() === 'reality-opts:' || line.trim().startsWith('reality-opts: {')) {
      hasReality = true;
      break;
    }
  }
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

function makeNode(name: string, type: string, server: string, port: number, airport: string,
  lines: Array<string>): ProxyNode {
  return {
    name: name,
    type: type,
    server: server,
    port: port,
    lines: lines,
    airport: airport,
    regionCode: '',
    regionLabel: '',
    regionTier: RegionTier.UNKNOWN,
    isNativeTag: false,
    delayMs: 0,
    alive: false
  };
}

/**
 * Static filter pipeline: Stage 0 metadata/junk → Stage 1 protocol →
 * Stage 2 region (blocked, ambiguity) → bonus gates (multiplier/ISP/native)
 * → dedupe by name or server:port. Every dropped node carries its exact
 * reason string.
 */
export function applyStaticFilters(nodes: Array<ProxyNode>, config: NodeFilterConfig): StaticFilterReport {
  const kept: Array<ProxyNode> = [];
  const rejected: Array<RejectedNodeEntry> = [];
  const seenNames: Set<string> = new Set<string>();
  const seenEndpoints: Set<string> = new Set<string>();
  // Backward-compat healing: '' / 'any' / 'all' mean "no ISP restriction".
  // Without this, a persisted legacy `ispFilter: 'any'` would reject every
  // node that does not literally carry the tag 'any' (i.e. all of them).
  const ispFilter: string = config.ispFilter.trim();
  const ispNeutral: boolean = isNeutralIspFilter(ispFilter);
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
    if (enriched.regionTier === RegionTier.BLOCKED) {
      rejected.push({ node: enriched, reason: REASON_REGION_BLOCKED });
      continue;
    }
    if (enriched.regionCode === REGION_OTHER && enriched.regionLabel.indexOf('歧义') >= 0) {
      rejected.push({ node: enriched, reason: REASON_REGION_AMBIGUOUS });
      continue;
    }
    if (config.maxMultiplier > 0 && enriched.multiplier !== undefined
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
    // Dedupe by name, then by server:port (dedupeMode from config).
    const dupName = seenNames.has(enriched.name);
    const endpoint = enriched.server + ':' + enriched.port;
    const dupEndpoint = seenEndpoints.has(endpoint);
    const isDup = config.dedupeMode === 'server_port' ? dupEndpoint : (dupName || dupEndpoint);
    if (isDup) {
      rejected.push({ node: enriched, reason: REASON_DUPLICATE });
      continue;
    }
    seenNames.add(enriched.name);
    seenEndpoints.add(endpoint);
    kept.push(enriched);
  }
  const report: StaticFilterReport = { kept: kept, rejected: rejected };
  return report;
}
