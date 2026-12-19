/**
 * ChainBuilder.ets — emits mihomo `dialer-proxy` two-hop YAML.
 *
 * Ports (analysis-openwrt.md):
 * - §2.1.3 `harmony_front` mobile normalisation: strip `ech-opts`, strip
 *   `support-x25519mlkem768` inside `reality-opts`, strip `alterId`/`cipher`/
 *   empty `flow` on VLESS, drop nil values — and NEVER emit YAML anchors
 *   (strings are built, never serialised from shared objects).
 * - §2.1.3 `harmony_chain`: the landing chain is rebuilt with exactly six
 *   keys + `dialer-proxy` (verified shape in `harmony-ai.yaml.redacted:1952`).
 * - §2.7 group topology: `ChatGPT · 链式出口` (select) → `自动容灾优选`
 *   (SELECT, disable-udp) + `邻近优选池` (select) + `远端备用池` (select).
 *   The fallback group is a plain `select` on purpose: `StickyHealthController`
 *   drives it through `PUT /proxies/自动容灾优选` (HTTP 200). A mihomo
 *   `fallback` group rejects that call with HTTP 400 `Must be a Selector`,
 *   which silently broke both auto-select and sticky failover.
 * - NO `DIRECT` member is ever emitted in `ChatGPT · 链式出口` or
 *   `自动容灾优选`: an empty pool fails closed through `REJECT` so traffic can
 *   never bypass the proxy chain.
 * - EVERY chained landing block that CAN relay UDP in mihomo (SOCKS5 / VLESS /
 *   Trojan) emits `udp: false`: the 2-hop residential exit is TCP-only, the
 *   chain groups carry `disable-udp: true` and the rule set kills UDP/QUIC, so
 *   a landing UDP relay would only burn kernel relay buffers. The HTTP
 *   outbound has no UDP relay at all, so its verified 6-key + `dialer-proxy`
 *   shape stays untouched.
 * - EVERY string scalar this builder SYNTHESIZES (renamed transit/chain
 *   names, landing server/username/password/uuid/sni/servername/dialer-proxy)
 *   and every inline group member is quoted through `ConfigBuilder.q()`:
 *   airport labels containing `, # : [ ] "` can neither corrupt the YAML nor
 *   split an inline member. Provider-owned transit lines stay verbatim
 *   (they were already valid YAML from the normalizer).
 * - §2.5: unique transit server hostnames → airportBypassDomains.
 */

import {
  ChainAdvancedConfig,
  LandingExitConfig,
  LandingProtocol,
  ProxyNode,
  TransitSelectionMode
} from '../../contracts/ProxyContracts';
import {
  ChainBuildOutput,
  ChainPair,
  ChainValidationIssue,
  decodeYamlUnicodeEscapes,
  formatLandingChainName,
  formatTransitName,
  isNearRegionLabel,
  LEGACY_LANDING_ROLE,
  normalizeLandingRoleName,
  parseStructuredName,
  resolveSourceNodeIdentity,
  SourceNodeIdentity,
  StructuredNodeName
} from './ChainModel';
import {
  composeFallbackOrder,
  FallbackRow,
  POOL_SCORE_DEAD,
  POOL_SCORE_UNPROBED,
  scoreTransitForPool
} from './FallbackComposer';
import {
  ISSUE_DANGLING_DIALER_PROXY,
  ISSUE_DEPTH_3,
  ISSUE_DUPLICATE_NAME,
  ISSUE_PROTOCOL_GATE,
  hasDialerProxy,
  passesProtocolGate,
  validateChainPool,
  yamlScalar
} from './ChainValidator';
import { filterRealProxyNodes, q } from '../config/ConfigBuilder';
import { DEFAULT_CANDIDATE_POOL_SIZE, DEFAULT_MAX_SLOTS_PER_HOST } from '../core/ProxyConstants';

/** Primary select group users pick from. */
export const GROUP_PRIMARY = 'ChatGPT · 链式出口';
/** Sticky-controller-driven disaster-recovery group (type: select). */
export const GROUP_FALLBACK = '自动容灾优选';
/** Near-region pool. */
export const GROUP_NEAR = '邻近优选池';
/** Remote backup pool. */
export const GROUP_REMOTE = '远端备用池';
/** Passive catalogue for explicit tests. Never a child of the active exit. */
export const GROUP_PROBE_ONLY = '完整链路测速';

/** Alternate landing-role prefix used by some imported chain names. */
export const CHAIN_PREFIX: string = LEGACY_LANDING_ROLE;

/** YAML scalar lines whose value is nil (`~` / `null`) are dropped. */
const YAML_NIL_VALUE_RE: RegExp = /^[A-Za-z-]+:\s*(~|null|Null|NULL)\s*$/;

/**
 * Map a landing chain name back to its 1:1 transit (front) name:
 *   `<landing> | <airport> | <label>` -> `前置 | <airport> | <label>`
 *
 * The landing role is user-configurable, so ANY role prefix other than the
 * transit role resolves here (legacy saved configs included). Returns '' when
 * the input is not a landing-chain name. The label may itself contain the
 * ` | ` delimiter, so everything after the airport slot is the label.
 */
export function resolveTransitNameForChain(chainName: string): string {
  const parsed = parseStructuredName(chainName);
  if (parsed.role === 'landing') {
    return formatTransitName(parsed.airport, parsed.label);
  }
  return '';
}

/**
 * Sanitise transit lines for the mobile core (port of `harmony_front`):
 * - rename the `name:` scalar to `newName`;
 * - strip the whole `ech-opts` block (top-level key with nested lines);
 * - strip `support-x25519mlkem768` inside `reality-opts`;
 * - for VLESS strip `alterId`, `cipher`, and empty `flow`;
 * - drop nil/empty-value lines;
 * - emit ZERO YAML anchors (also rejects incoming anchor aliases).
 */
export function sanitizeTransitLinesForMobile(lines: Array<string>, newName: string): Array<string> {
  const out: Array<string> = [];
  let inEchOpts = 0;
  // YAML block-scalar continuation guard: when `name:` ends with `|`, `|-`,
  // `|+`, `>`, `>-` or `>+`, every subsequent MORE-INDENTED line belongs to
  // that scalar. Emitting them would leave orphaned text under the renamed
  // key and corrupt the generated config, so they are consumed (skipped).
  let nameBlockKeyIndent = -1;
  const type = yamlScalar(lines, 'type').toLowerCase();
  const isVless = type === 'vless';
  for (const line of lines) {
    const trimmed = line.trim();
    // Reject YAML anchors/aliases outright — never propagate them.
    if (line.includes(': &') || line.includes(': *') || trimmed.startsWith('- &')
      || trimmed.startsWith('*')) {
      continue;
    }
    const indent = line.length - line.trimStart().length;
    if (nameBlockKeyIndent >= 0) {
      if (trimmed.length === 0) {
        continue;
      }
      if (indent > nameBlockKeyIndent) {
        continue;
      }
      nameBlockKeyIndent = -1; // fell back to the parent level
    }
    // ech-opts block: skip key line and any deeper-indented children.
    if (inEchOpts > 0) {
      if (trimmed.length === 0) {
        continue;
      }
      if (indent > inEchOpts) {
        continue;
      }
      inEchOpts = 0; // fell back to the parent level
    }
    if (trimmed.startsWith('ech-opts:')) {
      inEchOpts = indent;
      continue;
    }
    // VLESS mobile-hostile keys.
    if (isVless) {
      if (trimmed.startsWith('alterId:')) {
        continue;
      }
      if (trimmed.startsWith('cipher:')) {
        continue;
      }
      if (trimmed.startsWith('flow:')) {
        const flowVal = trimmed.substring('flow:'.length).trim();
        if (flowVal.length === 0 || flowVal === '""' || flowVal === "''") {
          continue;
        }
      }
    }
    // reality-opts legacy post-quantum flag.
    if (trimmed.startsWith('support-x25519mlkem768:')) {
      continue;
    }
    // Rename the name scalar (list-style `- name:` or map-style `name:`).
    // ALWAYS quoted: airport labels routinely contain `,`, `#`, `:`, `[`,
    // `]` or `"`, which would corrupt the YAML (or split an inline member)
    // if emitted bare.
    const isListItemName: boolean = trimmed.startsWith('- name:');
    if (isListItemName || trimmed.startsWith('name:')) {
      const rawValue: string = trimmed.substring((isListItemName ? '- name:' : 'name:').length).trim();
      const blockScalar: boolean = rawValue === '|' || rawValue === '|-' || rawValue === '|+' ||
        rawValue === '>' || rawValue === '>-' || rawValue === '>+';
      // The `name` KEY column: a list item's key starts after "- ".
      if (blockScalar) {
        nameBlockKeyIndent = indent + (isListItemName ? 2 : 0);
      }
      out.push(isListItemName ? '- name: ' + q(newName) : '  name: ' + q(newName));
      continue;
    }
    // Drop nil values.
    if (YAML_NIL_VALUE_RE.test(trimmed)) {
      continue;
    }
    out.push(line);
  }
  return out;
}

/**
 * Build landing proxy lines. HTTP is the EXACT 6-key + dialer-proxy shape
 * verified in `harmony-ai.yaml`; SOCKS5/VLESS/TROJAN follow mihomo schema.
 *
 * UDP RELAY: SOCKS5, VLESS and Trojan outbounds can relay UDP in mihomo, and
 * this 2-hop landing is TCP-only by policy (`disable-udp: true` chain groups +
 * the UDP/QUIC kill rules). Each of those blocks therefore emits an explicit
 * `udp: false` so the kernel never allocates a UDP relay session/buffer for
 * the residential exit. HTTP CONNECT has no UDP relay in mihomo at all, so
 * the verified 6-key + dialer-proxy HTTP shape is kept byte-identical.
 *
 * EVERY string scalar is quoted through the shared ConfigBuilder `q()`:
 * landing passwords and SNI/host values may contain `#`, `:`, `"` or spaces,
 * and an unquoted `#` would truncate the value as a YAML comment.
 */
export function buildLandingProxyLines(chainName: string, transitName: string,
  landing: LandingExitConfig, decryptedSecret: string): Array<string> {
  const lines: Array<string> = [];
  let landingServer: string = landing.server;
  let secureHttp: boolean = landing.tls === true;
  let secureSocks: boolean = landing.tls === true;
  const lowerServer: string = landingServer.toLowerCase();
  if (lowerServer.indexOf('https://') === 0) {
    secureHttp = true;
    landingServer = landingServer.substring('https://'.length);
  } else if (lowerServer.indexOf('http://') === 0) {
    landingServer = landingServer.substring('http://'.length);
  } else if (lowerServer.indexOf('socks5+tls://') === 0) {
    secureSocks = true;
    landingServer = landingServer.substring('socks5+tls://'.length);
  } else if (lowerServer.indexOf('://') >= 0) {
    return [];
  }
  if (landingServer.length === 0 || landingServer.indexOf('/') >= 0) { return []; }
  lines.push('- name: ' + q(chainName));
  if (landing.protocol === LandingProtocol.HTTP) {
    lines.push('  type: http');
    lines.push('  server: ' + q(landingServer));
    lines.push('  port: ' + landing.port);
    lines.push('  username: ' + q(landing.username));
    lines.push('  password: ' + q(decryptedSecret));
    if (secureHttp) { lines.push('  tls: true'); }
    lines.push('  dialer-proxy: ' + q(transitName));
    return lines;
  }
  if (landing.protocol === LandingProtocol.SOCKS5) {
    lines.push('  type: socks5');
    lines.push('  server: ' + q(landingServer));
    lines.push('  port: ' + landing.port);
    if (landing.username.length > 0) {
      lines.push('  username: ' + q(landing.username));
      lines.push('  password: ' + q(decryptedSecret));
    }
    // TCP-only 2-hop exit: no UDP relay buffer on the landing.
    lines.push('  udp: false');
    if (secureSocks) { lines.push('  tls: true'); }
    lines.push('  dialer-proxy: ' + q(transitName));
    return lines;
  }
  if (landing.protocol === LandingProtocol.VLESS) {
    lines.push('  type: vless');
    lines.push('  server: ' + q(landingServer));
    lines.push('  port: ' + landing.port);
    lines.push('  uuid: ' + q(decryptedSecret));
    // TCP-only 2-hop exit: `udp: true` used to allocate a landing UDP relay
    // even though the chain groups disable UDP and the rules kill UDP/QUIC.
    lines.push('  udp: false');
    lines.push('  tls: true');
    if (landing.sni.length > 0) {
      lines.push('  servername: ' + q(landing.sni));
    }
    if (landing.skipCertVerify) {
      lines.push('  skip-cert-verify: true');
    }
    lines.push('  dialer-proxy: ' + q(transitName));
    return lines;
  }
  // TROJAN.
  lines.push('  type: trojan');
  lines.push('  server: ' + q(landingServer));
  lines.push('  port: ' + landing.port);
  lines.push('  password: ' + q(decryptedSecret));
  // TCP-only 2-hop exit: no UDP relay buffer on the landing.
  lines.push('  udp: false');
  if (landing.sni.length > 0) {
    lines.push('  sni: ' + q(landing.sni));
  }
  if (landing.skipCertVerify) {
    lines.push('  skip-cert-verify: true');
  }
  lines.push('  dialer-proxy: ' + q(transitName));
  return lines;
}

/** Join group members as a quoted inline YAML flow list body. */
function quotedMembers(members: Array<string>): string {
  const quoted: Array<string> = [];
  for (let i = 0; i < members.length; i++) {
    quoted.push(q(members[i]));
  }
  return quoted.join(', ');
}

/**
 * Protected target domains (the ChatGPT/OpenAI surface plus the
 * identity/telemetry endpoints the WebView depends on). A DIRECT bypass rule
 * for one of these — or for any PARENT suffix such as `com` — would hand a
 * protected destination a real-IP route, so those hosts are never accepted
 * as bypass domains.
 */
const PROTECTED_BYPASS_DOMAINS: Array<string> = [
  'chatgpt.com', 'openai.com', 'oaistatic.com', 'oaiusercontent.com',
  'google.com', 'googleapis.com', 'gstatic.com',
  'apple.com', 'cloudflare.com'
];

function isIpv4Literal(value: string): boolean {
  const parts: Array<string> = value.split('.');
  if (parts.length !== 4) {
    return false;
  }
  for (let i = 0; i < parts.length; i++) {
    const part: string = parts[i];
    if (part.length === 0 || part.length > 3) {
      return false;
    }
    for (let k = 0; k < part.length; k++) {
      const c: number = part.charCodeAt(k);
      if (c < 48 || c > 57) {
        return false;
      }
    }
    if (parseInt(part, 10) > 255) {
      return false;
    }
  }
  return true;
}

function isIpv6Literal(value: string): boolean {
  if (value.indexOf(':') < 0 || value.length > 45) {
    return false;
  }
  // Hex digits, colons and (IPv4-mapped) dots only; no whitespace/slashes.
  if (!/^[0-9a-f:.]+$/.test(value)) {
    return false;
  }
  const doubleColon: number = value.indexOf('::');
  if (doubleColon >= 0 && value.indexOf('::', doubleColon + 1) >= 0) {
    return false;
  }
  return true;
}

/** RFC-1123 hostname: 2+ labels, each 1..63 chars of [a-z0-9-], no edge '-'. */
function isValidHostname(value: string): boolean {
  if (value.length === 0 || value.length > 253) {
    return false;
  }
  const labels: Array<string> = value.split('.');
  if (labels.length < 2) {
    return false;
  }
  for (let i = 0; i < labels.length; i++) {
    const label: string = labels[i];
    if (label.length === 0 || label.length > 63) {
      return false;
    }
    if (label.charAt(0) === '-' || label.charAt(label.length - 1) === '-') {
      return false;
    }
    for (let k = 0; k < label.length; k++) {
      const ch: string = label.charAt(k);
      const c: number = ch.charCodeAt(0);
      const alnum: boolean = (c >= 48 && c <= 57) || (c >= 97 && c <= 122);
      if (!alnum && ch !== '-') {
        return false;
      }
    }
  }
  return true;
}

/**
 * Validate a candidate `airportBypassDomains` entry.
 *
 * Accepts ONLY valid RFC-1123 hostnames with at least TWO dot-separated
 * labels (rejects single-label hosts such as `ai`, `com`, `localhost`) or
 * valid IPv4/IPv6 literals. Rejects any host equal to — or a parent suffix
 * of — a protected target domain (`com` would match `chatgpt.com`, `ai`
 * would match every `.ai` destination).
 */
export function isValidBypassHost(host: string): boolean {
  const lower: string = host.trim().toLowerCase();
  if (lower.length === 0) {
    return false;
  }
  const normalized: string = lower.endsWith('.')
    ? lower.substring(0, lower.length - 1) : lower;
  if (normalized.length === 0) {
    return false;
  }
  if (isIpv4Literal(normalized)) {
    const parts: Array<string> = normalized.split('.');
    const first: number = parseInt(parts[0], 10);
    const second: number = parseInt(parts[1], 10);
    return first !== 10 && first !== 127 && !(first === 169 && second === 254) &&
      !(first === 172 && second >= 16 && second <= 31) && !(first === 192 && second === 168);
  }
  if (isIpv6Literal(normalized)) {
    const compact: string = normalized.replace(/^\[|\]$/g, '');
    const lowerCompact: string = compact.toLowerCase();
    // Airport bypass is an explicit direct-egress exception. Only global
    // unicast (2000::/3) is eligible; link-local, ULA, loopback, mapped and
    // reserved/special-use ranges stay on the REJECT guard above.
    const firstField: string = lowerCompact.split(':')[0];
    if (firstField.length !== 4 || (firstField.charAt(0) !== '2' && firstField.charAt(0) !== '3')) {
      return false;
    }
    if (lowerCompact.indexOf('2001:db8:') === 0 || lowerCompact.indexOf('2001:0:') === 0 ||
      lowerCompact.indexOf('2001:20:') === 0 || lowerCompact.indexOf('3fff:') === 0) {
      return false;
    }
    return true;
  }
  if (!isIpv4Literal(normalized) && !isIpv6Literal(normalized) &&
    !isValidHostname(normalized)) {
    return false;
  }
  for (let i = 0; i < PROTECTED_BYPASS_DOMAINS.length; i++) {
    const protectedDomain: string = PROTECTED_BYPASS_DOMAINS[i];
    if (normalized === protectedDomain || protectedDomain.endsWith('.' + normalized)) {
      return false;
    }
  }
  return true;
}

interface CandidateRow {
  node: ProxyNode;
  transitName: string;
  chainName: string;
  healthScore: number;
  degraded: boolean;
  /** Near-region label, computed once per candidate row. */
  isNear: boolean;
  /** Provider slot minted into the pair (innermost airport / subscription). */
  airport: string;
  /** Fully stripped, Unicode-decoded label the pair was minted from. */
  label: string;
  /** Exact plain `name:` scalar ConfigBuilder emits for the source node. */
  plainName: string;
}

/** True for validation findings that can be fixed by dropping ONE pair. */
function isPairLevelIssue(code: string): boolean {
  return code === ISSUE_DANGLING_DIALER_PROXY || code === ISSUE_DEPTH_3 ||
    code === ISSUE_PROTOCOL_GATE || code === ISSUE_DUPLICATE_NAME;
}

/**
 * Every proxy name that reaches the final `proxies:` list: the plain pool
 * nodes emitted verbatim by ConfigBuilder followed by the minted transit and
 * landing-chain names. Duplicates across this ENTIRE set are what mihomo
 * rejects at boot, so validation must see the whole set — not just the pairs.
 *
 * The plain name is read from the node's OWN YAML `name:` scalar (that is what
 * ConfigBuilder emits), falling back to the parsed model name when a caller
 * supplies line-less fixtures. Only candidates that actually minted a row are
 * included: an exact-duplicate source name was already dropped above.
 */
function collectEmittedProxyNames(pairs: Array<ChainPair>,
  rows: Array<CandidateRow>): Array<string> {
  const names: Array<string> = [];
  for (let i = 0; i < rows.length; i++) {
    // The plain scalar was resolved ONCE at mint time; validation runs after
    // every pass (and again after pruning) so re-scanning each node's lines
    // here used to be pure duplicate work.
    names.push(rows[i].plainName);
  }
  for (let i = 0; i < pairs.length; i++) {
    names.push(pairs[i].transitName);
    names.push(pairs[i].chainName);
  }
  return names;
}

/** The exact `name:` scalar ConfigBuilder will emit for a plain pool node. */
function emittedPlainNameOf(node: ProxyNode): string {
  const fromLines: string = yamlScalar(node.lines, 'name');
  return fromLines.length > 0 ? fromLines : node.name;
}

/**
 * Drop every pair implicated in a pair-level `severity === 'error'` issue.
 * Duplicate names keep their FIRST occurrence; dangling/depth/protocol pairs
 * are removed outright. Callers re-validate the surviving pairs once.
 */
function pruneOffendingPairs(pairs: Array<ChainPair>,
  issues: Array<ChainValidationIssue>): Array<ChainPair> {
  const badSubjects: Set<string> = new Set<string>();
  const duplicateSubjects: Set<string> = new Set<string>();
  for (let i = 0; i < issues.length; i++) {
    const issue: ChainValidationIssue = issues[i];
    if (issue.severity !== 'error' || !isPairLevelIssue(issue.code)) {
      continue;
    }
    if (issue.code === ISSUE_DUPLICATE_NAME) {
      duplicateSubjects.add(issue.subject);
    } else {
      badSubjects.add(issue.subject);
    }
  }
  if (badSubjects.size === 0 && duplicateSubjects.size === 0) {
    return pairs;
  }
  const kept: Array<ChainPair> = [];
  const keptNames: Set<string> = new Set<string>();
  for (let i = 0; i < pairs.length; i++) {
    const pair: ChainPair = pairs[i];
    if (badSubjects.has(pair.transitName) || badSubjects.has(pair.chainName)) {
      continue;
    }
    if (duplicateSubjects.has(pair.transitName) || duplicateSubjects.has(pair.chainName)) {
      if (keptNames.has(pair.transitName) || keptNames.has(pair.chainName)) {
        continue;
      }
    }
    kept.push(pair);
    keptNames.add(pair.transitName);
    keptNames.add(pair.chainName);
  }
  return kept;
}

/**
 * Resolve the provider slot + fully stripped label a source node mints into,
 * in ONE `resolveSourceNodeIdentity()` pass:
 *  - airport: the innermost airport embedded in a pre-existing
 *    `前置 | … | ` / `<landing> | … | ` / `落地 | … | ` name, else the
 *    subscription tag (`airport` placeholder when untagged);
 *  - label: pre-existing role prefixes removed and Unicode escapes decoded, so
 *    `前置 | ExampleAirport2 | 台湾1` becomes `台湾1` instead of minting a second
 *    `前置 | …` layer.
 *
 * The result is cached on the CandidateRow so the composer, pin matching,
 * emission and validation passes never re-parse the same name (180+ nodes
 * across several passes during cold boot).
 */
function mintedIdentityOf(node: ProxyNode): SourceNodeIdentity {
  const identity: SourceNodeIdentity = resolveSourceNodeIdentity(node.name);
  const airport: string = identity.structured && identity.airport.length > 0
    ? identity.airport
    : (node.airport.length > 0 ? node.airport : 'airport');
  const decoded: string = decodeYamlUnicodeEscapes(identity.label).trim();
  let label: string = decoded;
  if (label.length === 0) {
    const fallback: string = decodeYamlUnicodeEscapes(node.name).trim();
    label = fallback.length > 0 ? fallback : 'node';
  }
  const out: SourceNodeIdentity = {
    airport: airport,
    label: label,
    structured: identity.structured
  };
  return out;
}

/**
 * Match a pinned name against one minted candidate identity: exact node name,
 * exact chain name, exact transit name, or a structured
 * `role | airport | label` match. The role is user-configurable, so any
 * structured name (transit or landing) resolves by airport + label.
 */
function matchesCandidateIdentity(nodeName: string, chainName: string, transitName: string,
  airport: string, label: string, pinned: string, parsedPinned: StructuredNodeName): boolean {
  if (nodeName === pinned || chainName === pinned || transitName === pinned) {
    return true;
  }
  if (parsedPinned.role !== 'plain') {
    return parsedPinned.airport === airport && parsedPinned.label === label;
  }
  // Bare structured label (`US 01`) also identifies the row.
  return pinned === label;
}

/** Match `pinnedTransitNode` against a minted row. */
function matchesPinnedTransit(row: CandidateRow, pinned: string, parsedPinned: StructuredNodeName): boolean {
  return matchesCandidateIdentity(row.node.name, row.chainName, row.transitName,
    row.airport, row.label, pinned, parsedPinned);
}

/**
 * Pool score pinned onto the currently HEALTHY active chain: strictly better
 * than any real measured delay, so a dead-slot replenishment rebuild can
 * never evict the route the user is actually using.
 */
export const ACTIVE_CHAIN_POOL_SCORE: number = -1;

/**
 * Measured delay for one minted candidate. The CHAIN name is the real 2-hop
 * route the runtime probes, so it wins; the plain transit name (a separately
 * probed front hop) and the plain pool-node name are fallbacks. `undefined`
 * means never probed and maps to the unprobed pool tier.
 */
function measuredDelayForCandidate(chainName: string, transitName: string,
  plainName: string, measuredDelays: Map<string, number> | undefined): number | undefined {
  if (measuredDelays === undefined) {
    return undefined;
  }
  const chainDelay: number | undefined = measuredDelays.get(chainName);
  if (chainDelay !== undefined) {
    return chainDelay;
  }
  const transitDelay: number | undefined = measuredDelays.get(transitName);
  if (transitDelay !== undefined) {
    return transitDelay;
  }
  return measuredDelays.get(plainName);
}

/**
 * Build the validated chained pool.
 *
 * @param candidates admissible transit nodes (already static-filtered)
 * @param chainConfig chained-mode advanced config
 * @param decryptedLandingSecret plaintext secret (decrypted via ISecureVault
 *        by the caller; never persisted, never logged)
 * @param healthScores node name → chain health score (lower is better)
 * @param degradedHosts hostnames currently degraded (demoted to tail)
 * @param championName the live active chain to pin at #1
 * @param preferredNodeName user-tapped node that MUST be built into the pool
 *        even when it sits outside the normal `fallbackPoolSize` slice (a
 *        chained-mode tap on one of the ~120 non-pool rows). The emitted
 *        member is always the 2-hop landing chain, never the plain 1-hop node.
 * @param measuredDelays optional RAW probe samples (chain / transit / plain
 *        node name -> delay, `0` = confirmed timeout). When supplied it takes
 *        precedence over `healthScores`; when omitted, `healthScores` is
 *        treated as the raw sample map (backward compatible). Every value is
 *        folded through `scoreTransitForPool`, so confirmed-dead slots are
 *        demoted behind all alive AND unprobed candidates and the composer
 *        refills the pool from the remaining airports.
 */
export function buildChainedPool(candidates: Array<ProxyNode>, chainConfig: ChainAdvancedConfig,
  decryptedLandingSecret: string, healthScores: Map<string, number>, degradedHosts: Set<string>,
  championName: string, preferredNodeName: string = '',
  measuredDelays?: Map<string, number>, historicalCosts?: Map<string, number>): ChainBuildOutput {
  const issues: Array<ChainValidationIssue> = [];

  const poolSize: number = Number.isFinite(chainConfig.fallbackPoolSize) &&
    chainConfig.fallbackPoolSize > 0
    ? Math.max(1, Math.floor(chainConfig.fallbackPoolSize)) : DEFAULT_CANDIDATE_POOL_SIZE;
  const maxShared: number = Number.isFinite(chainConfig.maxSlotsPerSharedHost) &&
    chainConfig.maxSlotsPerSharedHost > 0
    ? Math.max(1, Math.floor(chainConfig.maxSlotsPerSharedHost)) : DEFAULT_MAX_SLOTS_PER_HOST;

  // 0. Automatic info/banner filtering: dummy nodes must never become a
  //    transit hop (a "剩余流量" pseudo-node in the relay pool would blackhole
  //    the whole chain). The helper keeps the original list when every node
  //    would be dropped, so a tiny hand-written pool still works.
  const realCandidates: Array<ProxyNode> = filterRealProxyNodes(candidates);

  // 1. Mint one transit+chain pair per candidate (implicit 1:1 pairing).
  //    Every node carries its airport (subscription) tag, so the composer can
  //    alternate ALL imported providers for true multi-provider failover.
  //
  //    FINAL-RENDERED-NAME UNIQUENESS: ConfigBuilder emits EVERY pooled node
  //    verbatim into `proxies:` and then appends the minted transit/landing
  //    blocks, so a minted name must be unique across BOTH groups. A source
  //    node literally named `前置 | ExampleAirport2 | 台湾1` used to collide with the
  //    transit minted from its plain `台湾1` sibling, and escaped/raw-emoji
  //    sibling names collided the same way — both surfaced as mihomo
  //    `duplicate name` boot failures. Pre-existing role prefixes are stripped
  //    and any residual collision gets a deterministic ` #2`, ` #3` … label
  //    suffix (transitName and chainName stay 1:1 paired).
  const rows: Array<CandidateRow> = [];
  const nameToRow: Map<string, CandidateRow> = new Map<string, CandidateRow>();
  // Landing role stamped into every chain name: the user's own
  // `landing.name` (never a hardcoded personal brand). A blank or legacy
  // auto-generated `落地出口` name resolves to the landing SERVER (IP), so
  // chains read `203.0.113.7 | <airport> | <label>` instead of the noisy
  // `落地出口 203.0.113.7 | …`.
  const landingRole: string = normalizeLandingRoleName(chainConfig.landing.name,
    chainConfig.landing.server);
  const usedRenderedNames: Set<string> = new Set<string>();
  // Raw delay samples drive the three-tier pool score below. `measuredDelays`
  // wins when the caller has a dedicated sample map; otherwise the legacy
  // `healthScores` map (what ProxyManager.getMeasuredDelays() returns today)
  // is treated as the raw samples.
  const delaySource: Map<string, number> =
    measuredDelays !== undefined ? measuredDelays : healthScores;
  // One `name:` line-scan per candidate; the scalar is reused for collision
  // detection here AND cached on the row for validation below.
  const plainNames: Array<string> = [];
  for (let i = 0; i < realCandidates.length; i++) {
    // Every plain pool emission claims its name(s) before any minting.
    const emitted: string = emittedPlainNameOf(realCandidates[i]);
    plainNames.push(emitted);
    usedRenderedNames.add(emitted);
    usedRenderedNames.add(decodeYamlUnicodeEscapes(emitted));
  }
  const fixed: boolean = chainConfig.transitMode === TransitSelectionMode.SINGLE_NODE;
  const seenSourceNames: Set<string> = new Set<string>();
  const parsedChampion: StructuredNodeName = parseStructuredName(championName);
  for (let i = 0; i < realCandidates.length; i++) {
    const node: ProxyNode = realCandidates[i];
    // EXACT duplicate source names can never coexist in mihomo: keep the
    // first candidate only (preserves the duplicate-name pruning contract).
    if (seenSourceNames.has(node.name)) {
      continue;
    }
    seenSourceNames.add(node.name);
    const identity: SourceNodeIdentity = mintedIdentityOf(node);
    const airport: string = identity.airport;
    const label: string = identity.label;
    let transitName = formatTransitName(airport, label);
    let chainName = formatLandingChainName(airport, label, landingRole);
    let suffix: number = 2;
    // `usedRenderedNames` already holds every plain emission AND every minted
    // name, so the former per-role sets were strict subsets of it — dropping
    // them removes two O(N) Set allocations with zero output change.
    while (usedRenderedNames.has(transitName) || usedRenderedNames.has(chainName)) {
      const suffixed: string = label + ' #' + suffix.toString();
      transitName = formatTransitName(airport, suffixed);
      chainName = formatLandingChainName(airport, suffixed, landingRole);
      suffix++;
    }
    usedRenderedNames.add(transitName);
    usedRenderedNames.add(chainName);
    // Exclude invalid front hops before they can consume a limited slot.
    // Keep the original pin path so an invalid pin never selects a substitute.
    if (!fixed && (hasDialerProxy(node.lines) ||
      (chainConfig.strictProtocolGate && !passesProtocolGate(node.lines)))) { continue; }
    // THREE-TIER POOL SCORE (iter31d): confirmed-alive keeps its real delay,
    // never-probed ranks in the middle, confirmed-dead/timed-out (`0`) sinks
    // behind every fresh spare so a 60-slot pool can refill itself.
    const measured: number | undefined = measuredDelayForCandidate(chainName,
      transitName, node.name, delaySource);
    let hs: number = scoreTransitForPool(measured);
    // A prior success outranks an untested reserve but never pins the active
    // chain or masks a current failure. Costs are normalized to 0..100.
    const prior: number | undefined = historicalCosts?.get(chainName);
    if (measured === undefined && prior !== undefined && Number.isFinite(prior)) {
      hs = POOL_SCORE_UNPROBED - 101 + Math.max(0, Math.min(100, prior));
    }
    // ACTIVE-ROUTE PIN: the currently HEALTHY active chain keeps the best
    // possible score, so replenishment never evicts the route in use. A dead
    // active chain is deliberately NOT pinned (it is the slot to replace).
    if (measured !== undefined && measured > 0 && measured < POOL_SCORE_DEAD &&
      championName.length > 0 && matchesCandidateIdentity(node.name, chainName,
        transitName, airport, label, championName, parsedChampion)) {
      hs = ACTIVE_CHAIN_POOL_SCORE;
    }
    const row: CandidateRow = {
      node: node,
      transitName: transitName,
      chainName: chainName,
      healthScore: hs,
      degraded: degradedHosts.has(node.server),
      isNear: isNearRegionLabel(label) || isNearRegionLabel(node.regionCode),
      airport: airport,
      label: label,
      plainName: plainNames[i]
    };
    rows.push(row);
    nameToRow.set(row.chainName, row);
  }

  // 2. Fallback order via the 4-pass host-aware composer. SINGLE_NODE
  //    (指定节点) pins exactly ONE user-chosen transit; a missing pinned node
  //    fails closed with a clear validation error instead of silently using
  //    a different route.
  const composerRows: Array<FallbackRow> = [];
  const fallbackByName: Map<string, FallbackRow> = new Map<string, FallbackRow>();
  for (let i = 0; i < rows.length; i++) {
    const r: CandidateRow = rows[i];
    const fr: FallbackRow = {
      name: r.chainName,
      server: r.node.server,
      port: r.node.port,
      country: r.node.regionCode.length > 0 ? r.node.regionCode : 'ZZ',
      isNear: r.isNear,
      isTrojan: r.node.type === 'trojan',
      healthScore: r.healthScore,
      degraded: r.degraded,
      airport: r.node.airport
    };
    composerRows.push(fr);
    fallbackByName.set(fr.name, fr);
  }
  let ordered: Array<FallbackRow> = [];
  const pinnedTransit: string = chainConfig.pinnedTransitNode.trim();
  const parsedPreferred: StructuredNodeName = parseStructuredName(preferredNodeName);
  const parsedPinnedTransit: StructuredNodeName = parseStructuredName(pinnedTransit);
  // A manual tap on a node outside the normal pool is a temporary preferred
  // transit: it must be part of the emitted 2-hop pool even when the composer
  // would otherwise truncate it. Resolve it ONCE here.
  let preferredRow: CandidateRow | null = null;
  if (!fixed && preferredNodeName.length > 0) {
    for (let i = 0; i < rows.length; i++) {
      if (matchesPinnedTransit(rows[i], preferredNodeName, parsedPreferred)) {
        preferredRow = rows[i];
        break;
      }
    }
  }
  if (fixed) {
    // A durable pin outranks one-shot preferences and the current champion.
    // Accept a legacy rendered name only when it identifies exactly one row.
    let pinnedRow: CandidateRow | null = null;
    let alias: CandidateRow | null = null;
    let aliases: number = 0;
    for (let i = 0; i < rows.length && pinnedTransit.length > 0; i++) {
      if (rows[i].node.name === pinnedTransit) {
        pinnedRow = rows[i];
        break;
      }
      if (matchesPinnedTransit(rows[i], pinnedTransit, parsedPinnedTransit)) {
        alias = rows[i];
        aliases++;
      }
    }
    if (pinnedRow === null && aliases === 1) { pinnedRow = alias; }
    if (pinnedRow === null) {
      const missing: ChainValidationIssue = {
        code: 'pinned_transit_missing',
        severity: 'error',
        subject: pinnedTransit,
        message: pinnedTransit.length === 0 ? '请选择固定中转节点' :
          (aliases > 1 ? '固定中转有重名，请重新选择' : '固定中转不在当前可用订阅中')
      };
      issues.push(missing);
      // FAIL CLOSED: no pair is emitted, so ProxyManager refuses to boot a
      // chained config (isUsableChainInjection => false).
      const empty: ChainBuildOutput = {
        pairs: [],
        fallbackMembers: [],
        extraProxiesYaml: [],
        extraGroupsYaml: [],
        primaryExitGroupName: GROUP_PRIMARY,
        airportBypassDomains: [],
        validationIssues: issues
      };
      return empty;
    }
    const pinnedFallback: FallbackRow | undefined = fallbackByName.get(pinnedRow.chainName);
    if (pinnedFallback !== undefined) {
      ordered.push(pinnedFallback);
    }
  } else {
    // A preferred tapped chain is championed so the composer keeps it even
    // before the hard inclusion step below.
    const championChainName: string = preferredRow !== null
      ? preferredRow.chainName
      : (championName.length > 0 ? championName : '');
    ordered = composeFallbackOrder(composerRows, poolSize, maxShared, championChainName);
  }
  // HARD INCLUSION (chained tap outside the 60-slot pool): guarantee the
  // preferred user node is emitted as a real 2-hop landing chain. The member
  // is the minted `<landing> | <airport> | <label>` name — NEVER the plain
  // 1-hop subscription node.
  if (preferredRow !== null) {
    const preferredName: string = preferredRow.chainName;
    const matchedFallback: FallbackRow | undefined = fallbackByName.get(preferredName);
    const preferredFallback: FallbackRow | null =
      matchedFallback !== undefined ? matchedFallback : null;
    let existingAt: number = -1;
    for (let i = 0; i < ordered.length; i++) {
      if (ordered[i].name === preferredName) {
        existingAt = i;
        break;
      }
    }
    if (preferredFallback !== null) {
      if (existingAt > 0) {
        // Pin it first (the extra member count is already respected).
        ordered.splice(existingAt, 1);
        ordered.unshift(preferredFallback);
      } else if (existingAt < 0) {
        ordered.unshift(preferredFallback);
        // Keep the pool cap exact: the least-priority tail member makes room.
        if (ordered.length > poolSize) {
          ordered = ordered.slice(0, poolSize);
        }
      }
    }
  }

  // 3. Emit only the ordered subset as pairs (keeps output minimal).
  // Generate the other eligible two-hop paths once. Naming them in a passive
  // selector lets the controller probe them without a restart or a route write.
  // Only the selected subset may enter the live groups or add bypass domains.
  const selected: Set<string> = new Set<string>();
  const rendered: Array<FallbackRow> = ordered.slice();
  for (const row of ordered) { selected.add(row.name); }
  if (!fixed && selected.size > 0) {
    for (const row of composerRows) {
      if (!selected.has(row.name)) { rendered.push(row); }
    }
  }
  let pairs: Array<ChainPair> = [];
  for (let i = 0; i < rendered.length; i++) {
    const src: CandidateRow | undefined = nameToRow.get(rendered[i].name);
    if (src === undefined) {
      continue;
    }
    const pair: ChainPair = {
      transitName: src.transitName,
      chainName: src.chainName,
      transitServer: src.node.server,
      transitPort: src.node.port,
      regionCode: src.node.regionCode,
      airport: src.node.airport,
      isNear: src.isNear,
      transitYamlLines: sanitizeTransitLinesForMobile(src.node.lines, src.transitName),
      landingYamlLines: buildLandingProxyLines(src.chainName, src.transitName,
        chainConfig.landing, decryptedLandingSecret)
    };
    pairs.push(pair);
  }

  // 4. Structural validation. Any pair-level error (dangling dialer-proxy,
  //    depth-3, duplicate name, protocol gate) prunes the offending pair(s)
  //    ONCE; the survivors are re-validated and any remaining error is
  //    surfaced so the runtime can fail closed.
  //
  //    The emitted-name set is the WHOLE `proxies:` list: every plain pool
  //    node (ConfigBuilder emits them verbatim) plus every minted pair. A
  //    duplicate here is exactly what mihomo rejects at boot.
  const emittedNames: Array<string> = collectEmittedProxyNames(pairs, rows);
  let validationIssues: Array<ChainValidationIssue> = validateChainPool({
    pairs: pairs,
    landingProtocol: chainConfig.landing.protocol,
    landingServer: chainConfig.landing.server,
    landingPort: chainConfig.landing.port,
    strictProtocolGate: chainConfig.strictProtocolGate,
    emittedProxyNames: emittedNames
  });
  const pruned: Array<ChainPair> = pruneOffendingPairs(pairs, validationIssues);
  if (pruned.length !== pairs.length) {
    pairs = pruned;
    validationIssues = validateChainPool({
      pairs: pairs,
      landingProtocol: chainConfig.landing.protocol,
      landingServer: chainConfig.landing.server,
      landingPort: chainConfig.landing.port,
      strictProtocolGate: chainConfig.strictProtocolGate,
      emittedProxyNames: collectEmittedProxyNames(pairs, rows)
    });
  }
  for (let i = 0; i < validationIssues.length; i++) {
    if (validationIssues[i].severity === 'error') {
      issues.push(validationIssues[i]);
    }
  }

  // 5. Group membership: fallback members, near pool, remote pool.
  const activePairs: Array<ChainPair> = [];
  const probeMembers: Array<string> = [];
  const fallbackMembers: Array<string> = [];
  const nearMembers: Array<string> = [];
  const remoteMembers: Array<string> = [];
  for (let i = 0; i < pairs.length; i++) {
    const pair: ChainPair = pairs[i];
    if (!selected.has(pair.chainName)) {
      probeMembers.push(pair.chainName);
      continue;
    }
    activePairs.push(pair);
    fallbackMembers.push(pair.chainName);
    if (pair.isNear) {
      nearMembers.push(pair.chainName);
    } else {
      remoteMembers.push(pair.chainName);
    }
  }

  // 6. Airport bypass domains: ONLY servers in the active groups, and
  //    only when the user has not disabled the bypass. Invalid hosts (single
  //    label, protected-domain suffixes) are dropped instead of emitting a
  //    real-IP DIRECT hole.
  const airportBypass: Array<string> = [];
  if (chainConfig.bypassAirportDomains !== false) {
    const bypassSeen: Set<string> = new Set<string>();
    for (let i = 0; i < activePairs.length; i++) {
      const server: string = activePairs[i].transitServer;
      if (bypassSeen.has(server) || !isValidBypassHost(server)) {
        continue;
      }
      bypassSeen.add(server);
      airportBypass.push(server);
    }
  }

  // 7. YAML emission — proxies then groups (strings, zero anchors).
  const extraProxiesYaml: Array<string> = [];
  for (let i = 0; i < pairs.length; i++) {
    const pair: ChainPair = pairs[i];
    for (let k = 0; k < pair.transitYamlLines.length; k++) {
      extraProxiesYaml.push(pair.transitYamlLines[k]);
    }
    for (let k = 0; k < pair.landingYamlLines.length; k++) {
      extraProxiesYaml.push(pair.landingYamlLines[k]);
    }
  }

  const extraGroupsYaml: Array<string> = [];
  // NO `DIRECT` member: a leaked direct route would expose the raw device IP.
  // Every group name and every inline member is double-quoted: chain names
  // carry the ` | ` delimiter plus arbitrary airport labels (commas, `#`,
  // `[`, `]`, quotes), so bare emission would corrupt the YAML or split a
  // member inside `ConfigBuilder`'s inline-list parser.
  extraGroupsYaml.push('- name: ' + q(GROUP_PRIMARY));
  extraGroupsYaml.push('  type: select');
  extraGroupsYaml.push('  proxies: [' +
    quotedMembers([GROUP_FALLBACK, GROUP_NEAR, GROUP_REMOTE]) + ']');
  // `type: select` (NOT `fallback`): StickyHealthController switches this
  // group through `PUT /proxies/自动容灾优选`; mihomo rejects that REST call
  // on a fallback group with HTTP 400 `Must be a Selector`.
  extraGroupsYaml.push('- name: ' + q(GROUP_FALLBACK));
  extraGroupsYaml.push('  type: select');
  extraGroupsYaml.push('  disable-udp: true');
  if (fallbackMembers.length > 0) {
    extraGroupsYaml.push('  proxies: [' + quotedMembers(fallbackMembers) + ']');
  } else {
    // Fail closed — never silently fall back to DIRECT.
    extraGroupsYaml.push('  proxies: [' + q('REJECT') + ']');
  }
  extraGroupsYaml.push('- name: ' + q(GROUP_NEAR));
  extraGroupsYaml.push('  type: select');
  extraGroupsYaml.push('  disable-udp: true');
  if (nearMembers.length > 0) {
    extraGroupsYaml.push('  proxies: [' + quotedMembers(nearMembers) + ']');
  } else {
    extraGroupsYaml.push('  proxies: [' + q(GROUP_FALLBACK) + ']');
  }
  extraGroupsYaml.push('- name: ' + q(GROUP_REMOTE));
  extraGroupsYaml.push('  type: select');
  extraGroupsYaml.push('  disable-udp: true');
  if (remoteMembers.length > 0) {
    extraGroupsYaml.push('  proxies: [' + quotedMembers(remoteMembers) + ']');
  } else {
    extraGroupsYaml.push('  proxies: [' + q(GROUP_FALLBACK) + ']');
  }

  if (!fixed && activePairs.length > 0) {
    // Always reserve the catalogue name, even when all eligible chains fit.
    // A user-supplied group must not stand in for a missing catalogue.
    extraGroupsYaml.push('- name: ' + q(GROUP_PROBE_ONLY));
    extraGroupsYaml.push('  type: select');
    extraGroupsYaml.push('  disable-udp: true');
    extraGroupsYaml.push('  proxies: [' +
      (probeMembers.length > 0 ? quotedMembers(probeMembers) : q('REJECT')) + ']');
  }

  const output: ChainBuildOutput = {
    pairs: activePairs,
    fallbackMembers: fallbackMembers,
    extraProxiesYaml: extraProxiesYaml,
    extraGroupsYaml: extraGroupsYaml,
    primaryExitGroupName: GROUP_PRIMARY,
    airportBypassDomains: airportBypass,
    validationIssues: issues
  };
  return output;
}
