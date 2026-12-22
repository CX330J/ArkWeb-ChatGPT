/**
 * ConfigBuilder.ets — parameterized mihomo YAML generator.
 *
 * NO hardcoded ports (mixedPort / controllerPort come from BuildConfigInput),
 * NO hardcoded ChatGPT host list beyond the protected pin set — routing is
 * driven by input parameters plus the explicit ChatGPT/OpenAI domain pins.
 *
 * YAML indentation contract (the classic failure mode — read before editing):
 * node/group blocks were normalized by SubscriptionLoader to base indent 0
 * with INTERNAL relative indentation preserved. This builder re-indents every
 * line of a block with ONE prefix ("  " for list items under BOTH `proxies:`
 * and `proxy-groups:`), so "- name" sits at 2 and continuation keys land
 * aligned under it:
 *
 *   blocks: ["- name: A", "  type: vless", "  reality-opts:", "    pk: x"]
 *   + "  " ->  "  - name: A", "    type: vless", ...
 *
 * All items of one YAML sequence MUST share the same indent. Mixing 2-space
 * (our own exit group) and 4-space (subscription groups) items under the same
 * `proxy-groups:` key makes yaml.v3 fail with "did not find expected key".
 *
 * Group blocks are emitted VERBATIM (only the name field rewritten when the
 * user persisted a selection) — never rebuilt field-by-field.
 *
 * Rules pipeline (in emission order):
 *   1. airportBypassDomains DIRECT (prevents chain bootstrap loops) plus an
 *      IP-CIDR /32 bypass when a transit server is a raw IP literal
 *   2. RFC1918/LAN IP-CIDR DIRECT
 *   3. explicit ChatGPT/OpenAI domain pinning to the exit group BEFORE any
 *      subscription rule (a stale airport rule can never hijack the target
 *      site)
 *   4. UDP / WebRTC STUN / QUIC leak kill rules — AFTER the LAN bypasses:
 *      UDP/443 (when rejectOverseasQuic, also in standard mode), STUN/TURN
 *      ports 3478/5349/19302 and a catch-all NETWORK,UDP,REJECT. Zero
 *      non-LAN UDP can escape the TCP proxy directly.
 *   5. subscription rules with GEOIP/GEOSITE dropped when no geo DB exists
 *      (mihomo crashes at startup otherwise). Rules whose target is DIRECT
 *      are dropped entirely (an airport rule must never punch a hole in the
 *      anti-leak shield); every other target is re-pointed to the exit group.
 *   6. MATCH,<primaryExitGroupName> (guaranteed)
 *
 * Exit-group contract: `ChatGPT · 出口` / `ChatGPT · 链式出口` NEVER list
 * DIRECT.
 * An empty target set fails closed through REJECT. Subscription groups are
 * sanitized the same way: DIRECT (and GLOBAL / COMPATIBLE, which can resolve
 * to DIRECT) are stripped, and an empty member list falls back to REJECT.
 * Nodes/groups literally named after a mihomo builtin are never referenced.
 *
 * Quoting contract: every scalar this builder synthesizes (group names,
 * group members, secret, rule strings) goes through q() — double-quoted with
 * `\`, `"`, newline, CR and tab escapes — so airport names containing
 * `, # : [ ] "` cannot corrupt the YAML or silently reroute a member.
 */

import {
  ParsedSubscriptionData
} from '../subscription/SubscriptionLoader';
import { ProxyGroup, ProxyNode, ProxyMode } from '../../contracts/ProxyContracts';
import { decodeYamlUnicodeEscapes } from '../chain/ChainModel';
import { yamlScalar as yamlScalarOf } from '../chain/ChainValidator';

/** Chain-mode injection payload produced by Phase 1D ChainBuilder/FallbackComposer. */
export interface ChainConfigInjection {
  enabled: boolean;
  /** Pre-rendered YAML proxy blocks: transit + landing pairs. */
  extraProxiesYaml: Array<string>;
  /** Pre-rendered YAML group blocks from the FallbackComposer. */
  extraGroupsYaml: Array<string>;
  /** Primary exit group name, e.g. 'ChatGPT · 出口' or 'ChatGPT · 链式出口'. */
  primaryExitGroupName: string;
  /** Transit server domains routed DIRECT to avoid chain bootstrap loops. */
  airportBypassDomains: Array<string>;
  /** Reject overseas QUIC (UDP/443). */
  rejectOverseasQuic: boolean;
  /**
   * When false, the airport bypass rule block is omitted entirely (the user
   * disabled direct airport access). Defaults to true when absent.
   */
  bypassAirportDomains?: boolean;
  /**
   * Structural chain-validation failures. A non-empty list makes the chain
   * injection unusable (ProxyManager fails closed instead of booting a
   * partially valid chain pool).
   */
  validationErrors?: Array<string>;
}

/** Everything the builder needs. All ports/paths/selections parameterized. */
export interface BuildConfigInput {
  mixedPort: number;
  controllerPort: number;
  controllerSecret: string;
  filesDir: string;
  parsed: ParsedSubscriptionData;
  /** Persisted group selections: group name -> chosen member. */
  groupSelections: Map<string, string>;
  mode: ProxyMode;
  chainInjection?: ChainConfigInjection;
}

/** Primary exit group name in standard mode. */
export const STANDARD_EXIT_GROUP: string = 'ChatGPT · 出口';
/** Auto-select group name emitted before region groups. */
export const AUTO_GROUP: string = 'ChatGPT · 自动选择';

/**
 * QUIC/UDP-443 kill rule using the INSTANT `REJECT` action (never
 * `REJECT-DROP`): an immediate TCP RST makes Chromium fall back to
 * HTTPS-over-TCP at once, while `REJECT-DROP` would silently black-hole the
 * packet and stall the first request for seconds.
 */
const QUIC_REJECT_RULE: string = 'AND,((NETWORK,UDP),(DST-PORT,443)),REJECT';
/** WebRTC / STUN / TURN / QUIC-over-UDP kill ports (always rejected). */
const UDP_KILL_RULES: Array<string> = [
  'AND,((NETWORK,UDP),(DST-PORT,3478)),REJECT',
  'AND,((NETWORK,UDP),(DST-PORT,5349)),REJECT',
  'AND,((NETWORK,UDP),(DST-PORT,19302)),REJECT',
  'NETWORK,UDP,REJECT'
];
/**
 * ChatGPT/OpenAI target domains pinned to the exit group before any
 * subscription rule. Both the bare host and every subdomain are routed
 * through the proxy; the same set is protected from airport bypass rules.
 */
const CHATGPT_PIN_DOMAINS: Array<string> = [
  'chatgpt.com',
  'openai.com',
  'oaistatic.com',
  'oaiusercontent.com'
];

/**
 * Banner / info keywords used to drop provider-injected dummy "nodes" whose
 * names carry traffic stats, expiry notices, website/group links, etc.
 * Matching is case-insensitive (ASCII); Chinese keywords are unaffected.
 */
const INFO_JUNK_KEYWORDS: Array<string> = [
  '剩余流量', '套餐到期', '距离下次重置', '官网', '永久官网', '群', '频道',
  '失联', '公告', '提示', '说明', '客服', '续费', '流量', '到期',
  // ExampleAirport2-style dummy announcement nodes (`-若无法使用请更新节点-`,
  // `若无法使用请更新客户端`). They carry no server and only exist to nag.
  '若无法使用', '若无', '客户端', '请更新', '更新节点', '更新客户端',
  'expire', 'traffic', 'reset', 'website', 'channel', 'notice'
];

/** URL markers that only ever appear on placeholder / info entries. */
const INFO_JUNK_URL_MARKERS: Array<string> = ['tg://', 'http://', 'https://'];

/** Non-routable loopback / placeholder servers (exact match). */
const PLACEHOLDER_SERVERS: Array<string> = ['127.0.0.1', 'localhost', '0.0.0.0', '::1', 'example.com'];

/**
 * Any mihomo builtin outbound name. A subscription node or group carrying one
 * of these names would shadow / resolve to the builtin (DIRECT = real-IP
 * leak), so such names are never referenced by generated groups and never
 * emitted as group definitions.
 */
function isReservedBuiltinName(name: string): boolean {
  const upper: string = name.trim().toUpperCase();
  return upper === 'DIRECT' || upper === 'REJECT' || upper === 'REJECT-DROP' ||
    upper === 'PASS' || upper === 'COMPATIBLE' || upper === 'GLOBAL';
}

/**
 * Built-in mihomo targets that may appear in a group's member list.
 *
 * DIRECT is deliberately ABSENT: a subscription group that lists DIRECT can
 * route `chatgpt.com` around the proxy and leak the real device IP. GLOBAL and
 * COMPATIBLE are excluded too because either can resolve to DIRECT. PASS is
 * a RULE-ONLY action (it is not a proxy adapter), so listing it as a group
 * member makes mihomo reject the group. Only the fail-closed builtins survive.
 */
function isBuiltinTarget(name: string): boolean {
  const upper: string = name.toUpperCase();
  return upper === 'REJECT' || upper === 'REJECT-DROP';
}

/**
 * Strip OUR OWN `[subscription] ` disambiguation annotation before keyword
 * matching. A subscription literally named "…交流群…" must not make every
 * disambiguated node look like a banner; the provider's original node name
 * after the annotation is what matters.
 */
function stripPoolAnnotation(text: string): string {
  if (!text.startsWith('[')) {
    return text;
  }
  const close: number = text.indexOf('] ');
  if (close > 0 && close + 2 <= text.length) {
    return text.substring(close + 2);
  }
  return text;
}

/**
 * Pure text test for banner/info junk (name or server scalar).
 * Deterministic: no I/O, no state.
 */
export function isInfoOrJunkText(text: string): boolean {
  const lower: string = stripPoolAnnotation(text).toLowerCase();
  for (let i = 0; i < INFO_JUNK_KEYWORDS.length; i++) {
    if (lower.indexOf(INFO_JUNK_KEYWORDS[i]) >= 0) {
      return true;
    }
  }
  for (let i = 0; i < INFO_JUNK_URL_MARKERS.length; i++) {
    if (lower.indexOf(INFO_JUNK_URL_MARKERS[i]) >= 0) {
      return true;
    }
  }
  return false;
}

/**
 * True when a parsed entry is an info/banner dummy rather than a real proxy:
 * - name/server carries a banner keyword or URL;
 * - server is empty / loopback / placeholder;
 * - port is outside the valid TCP range.
 */
export function isInfoOrJunkNode(node: ProxyNode): boolean {
  if (isInfoOrJunkText(node.name) || isInfoOrJunkText(node.server)) {
    return true;
  }
  const server: string = node.server.trim().toLowerCase();
  if (server.length === 0) {
    return true;
  }
  for (let i = 0; i < PLACEHOLDER_SERVERS.length; i++) {
    if (server === PLACEHOLDER_SERVERS[i]) {
      return true;
    }
  }
  return node.port <= 0 || node.port > 65535;
}

/**
 * Filter info/banner dummy nodes out of a candidate list.
 * Safety fallback: when EVERY node would be dropped (tiny hand-written
 * subscription), the original list is kept so the user never ends up with
 * zero proxies.
 */
export function filterRealProxyNodes(nodes: Array<ProxyNode>): Array<ProxyNode> {
  // Allocation-free fast path: when nothing is junk, return the input array
  // directly (200+ node subscriptions otherwise copy the whole list per build).
  let kept: Array<ProxyNode> | null = null;
  for (let i = 0; i < nodes.length; i++) {
    const node: ProxyNode = nodes[i];
    if (isInfoOrJunkNode(node)) {
      if (kept === null) {
        kept = [];
        for (let k = 0; k < i; k++) {
          kept.push(nodes[k]);
        }
      }
      continue;
    }
    if (kept !== null) {
      kept.push(node);
    }
  }
  if (kept === null) {
    return nodes;
  }
  if (kept.length === 0 && nodes.length > 0) {
    // Safety fallback for a tiny hand-written subscription, but ONLY for
    // entries that can still become a working proxy: a non-empty server and
    // a valid TCP port. A banner pseudo-node (empty server / port 0) must
    // never reach the kernel just because every other node looked like junk.
    const usable: Array<ProxyNode> = [];
    for (let i = 0; i < nodes.length; i++) {
      const node: ProxyNode = nodes[i];
      if (node.server.trim().length > 0 && node.port > 0 && node.port <= 65535) {
        usable.push(node);
      }
    }
    return usable;
  }
  return kept;
}

// ---------------------------------------------------------------------------
// YAML block scalars (`key: |`, `- key: >-`, `key: |2+ # note`, `- |`).
//
// Shared with SubscriptionLoader (decoding) and ChainBuilder (transit
// rewrite), like q(). Every line of a block scalar's payload is opaque text:
// blank lines are content (`|+` / `>+` keep them; they also separate folded
// paragraphs) and a payload line reading `name: x`, `cipher: auto` or
// `sni: null` is literal data, never a mapping key.
// ---------------------------------------------------------------------------

/**
 * A block-scalar header after its key: optional node properties (`&anchor`,
 * `!tag`), the literal `|` / folded `>` indicator, optional indentation
 * (1-9) and chomping (`-` / `+`) indicators in either order, and an
 * optional trailing comment.
 */
const YAML_BLOCK_SCALAR_HEADER_RE: RegExp =
  /^(?:[&!][^ \t]*[ \t]+)*([|>])(?:([1-9])([+-]?)|([+-])([1-9]?))?(?:[ \t]+#.*)?$/;

/** Where a block scalar opens and how its payload is decoded. */
interface YamlBlockScalarOpener {
  /** Column of the owning key (or `-` entry); payload lines sit deeper. */
  parentIndent: number;
  folded: boolean;
  /** Explicit indentation indicator; 0 means auto-detected. */
  indentIndicator: number;
  /** '-' strip, '+' keep, '' clip. */
  chomping: string;
}

/** A decoded block scalar plus the index of the first line after it. */
export interface YamlBlockScalarValue {
  value: string;
  nextIndex: number;
}

/** Leading-space count; YAML indentation never uses tabs. */
function yamlSpacesOf(line: string): number {
  let i: number = 0;
  while (i < line.length && line.charCodeAt(i) === 32) {
    i++;
  }
  return i;
}

/** True for a line holding only spaces / tabs (and the CR of a CRLF). */
function isBlankYamlLine(line: string): boolean {
  for (let i = 0; i < line.length; i++) {
    const code: number = line.charCodeAt(i);
    if (code !== 32 && code !== 9 && code !== 13) {
      return false;
    }
  }
  return true;
}

/** Index of the `:` that ends a simple mapping key, or -1. */
function yamlKeyColonOf(rest: string): number {
  for (let i = 0; i < rest.length; i++) {
    if (rest.charAt(i) !== ':') {
      continue;
    }
    if (i + 1 === rest.length || rest.charAt(i + 1) === ' ' || rest.charAt(i + 1) === '\t') {
      return i;
    }
  }
  return -1;
}

/** Parse the block scalar a structural line opens, or null when it opens none. */
function parseBlockScalarOpener(line: string): YamlBlockScalarOpener | null {
  // Every header carries `|` or `>`; most lines are rejected here.
  if (line.indexOf('|') < 0 && line.indexOf('>') < 0) {
    return null;
  }
  let i: number = yamlSpacesOf(line);
  let dashColumn: number = -1;
  // Block sequence entries (`- `, `- - `): a scalar right after the dash
  // belongs to the entry at the dash column; a key after it starts a
  // mapping at the key column.
  while (i < line.length && line.charAt(i) === '-' &&
    (i + 1 === line.length || line.charAt(i + 1) === ' ' || line.charAt(i + 1) === '\t')) {
    dashColumn = i;
    i++;
    while (i < line.length && (line.charAt(i) === ' ' || line.charAt(i) === '\t')) {
      i++;
    }
  }
  const rest: string = line.substring(i);
  if (rest.length === 0 || rest.charAt(0) === '#' || rest.charAt(0) === '{' ||
    rest.charAt(0) === '[') {
    return null;
  }
  let parentIndent: number = i;
  let match: RegExpMatchArray | null = dashColumn >= 0
    ? rest.trim().match(YAML_BLOCK_SCALAR_HEADER_RE) : null;
  if (match !== null) {
    parentIndent = dashColumn;
  } else {
    const colon: number = yamlKeyColonOf(rest);
    if (colon < 0) {
      return null;
    }
    match = rest.substring(colon + 1).trim().match(YAML_BLOCK_SCALAR_HEADER_RE);
    if (match === null) {
      return null;
    }
  }
  const indentText: string = match[2] !== undefined ? match[2]
    : (match[5] !== undefined ? match[5] : '');
  const chomping: string = match[3] !== undefined && match[3].length > 0 ? match[3]
    : (match[4] !== undefined ? match[4] : '');
  const opener: YamlBlockScalarOpener = {
    parentIndent: parentIndent,
    folded: match[1] === '>',
    indentIndicator: indentText.length > 0 ? parseInt(indentText, 10) : 0,
    chomping: chomping
  };
  return opener;
}

export function isYamlBlockScalarHeader(line: string): boolean {
  return parseBlockScalarOpener(line) !== null;
}

/**
 * Line-by-line block-scalar classifier for verbatim YAML rewriting. Feed
 * EVERY line in order: `isPayload` is true for a line belonging to the block
 * scalar an earlier key line opened (blank, or deeper than that key). Any
 * other line is structural; it closes the open scalar and may open a new one.
 */
export class YamlBlockScalarTracker {
  private parentIndent: number = -1;

  isPayload(line: string): boolean {
    if (this.parentIndent >= 0 &&
      (isBlankYamlLine(line) || yamlSpacesOf(line) > this.parentIndent)) {
      return true;
    }
    const opener: YamlBlockScalarOpener | null = parseBlockScalarOpener(line);
    this.parentIndent = opener !== null ? opener.parentIndent : -1;
    return false;
  }
}

function withoutTrailingCr(line: string): string {
  return line.endsWith('\r') ? line.substring(0, line.length - 1) : line;
}

/**
 * Decode the block scalar opened on `lines[index]` the way the kernel's YAML
 * parser does: literal / folded style, explicit or auto-detected content
 * indentation, strip / clip / keep chomping. Null when that line opens no
 * block scalar.
 */
export function decodeYamlBlockScalar(lines: Array<string>,
  index: number): YamlBlockScalarValue | null {
  const opener: YamlBlockScalarOpener | null = parseBlockScalarOpener(lines[index]);
  if (opener === null) {
    return null;
  }
  let contentIndent: number = opener.parentIndent + 1;
  if (opener.indentIndicator > 0) {
    contentIndent = opener.parentIndent + opener.indentIndicator;
  } else {
    // Auto-detect from the first non-empty content line.
    for (let i = index + 1; i < lines.length; i++) {
      const line: string = withoutTrailingCr(lines[i]);
      const spaces: number = yamlSpacesOf(line);
      if (spaces === line.length) {
        continue;
      }
      if (spaces > contentIndent) {
        contentIndent = spaces;
      }
      break;
    }
  }
  let value: string = '';
  let hasText: boolean = false;
  let previousMoreIndented: boolean = false;
  let breaks: number = 0;
  let next: number = index + 1;
  for (; next < lines.length; next++) {
    const line: string = withoutTrailingCr(lines[next]);
    const spaces: number = yamlSpacesOf(line);
    if (isBlankYamlLine(line)) {
      breaks++;
      continue;
    }
    if (spaces < contentIndent) {
      break;
    }
    const text: string = line.substring(contentIndent);
    const moreIndented: boolean = text.charAt(0) === ' ' || text.charAt(0) === '\t';
    if (!hasText) {
      value += '\n'.repeat(breaks);
    } else if (opener.folded && !previousMoreIndented && !moreIndented) {
      // Folding: one line break becomes a space; N empty lines keep N breaks.
      value += breaks === 0 ? ' ' : '\n'.repeat(breaks);
    } else {
      value += '\n'.repeat(breaks + 1);
    }
    value += text;
    hasText = true;
    previousMoreIndented = moreIndented;
    breaks = 0;
  }
  if (opener.chomping === '+') {
    let trailingBreaks: number = breaks;
    if (hasText && next < lines.length) {
      trailingBreaks++;
    } else if (!hasText && next >= lines.length && trailingBreaks > 0) {
      trailingBreaks--;
    }
    value += '\n'.repeat(trailingBreaks);
  } else if (opener.chomping === '' && hasText) {
    value += '\n';
  }
  const decoded: YamlBlockScalarValue = { value: value, nextIndex: next };
  return decoded;
}

/**
 * The decoded value of a node block's block-scalar `name:` (`name: |-` plus
 * deeper lines), or null when that name is a plain / quoted scalar. Uses the
 * same first-`name:`-line rule as `yamlScalar(lines, 'name')`.
 */
export function blockScalarNameOf(lines: Array<string>): string | null {
  const scalar: YamlBlockScalarTracker = new YamlBlockScalarTracker();
  for (let i = 0; i < lines.length; i++) {
    if (scalar.isPayload(lines[i])) {
      continue;
    }
    let trimmed: string = lines[i].trim();
    if (trimmed.startsWith('- ')) {
      trimmed = trimmed.substring(2).trim();
    }
    if (trimmed.startsWith('name:')) {
      const scalar: YamlBlockScalarValue | null = decodeYamlBlockScalar(lines, i);
      return scalar !== null ? scalar.value : null;
    }
  }
  return null;
}

/**
 * The exact kernel-visible proxy name a preserved node block emits.
 *
 * Read from the node's OWN `name:` scalar (that is what this builder emits
 * verbatim), falling back to the parsed model when a caller supplies
 * line-less fixtures. YAML/JSON Unicode escapes are decoded because the
 * kernel decodes them too: `"\U0001F1ED\U0001F1F0 HK"` and `"🇭🇰 HK"` render
 * the same name and mihomo rejects the second one as a duplicate.
 *
 * A block-scalar name (`name: |-` + deeper lines, e.g. from a parsed cache
 * written before SubscriptionLoader quoted such names) is decoded exactly:
 * the header token `|-` is never a kernel-visible name.
 */
function emittedProxyNameOf(node: ProxyNode): string {
  const blockName: string | null = blockScalarNameOf(node.lines);
  if (blockName !== null) {
    return blockName;
  }
  const fromLines: string = yamlScalarOf(node.lines, 'name');
  const base: string = fromLines.length > 0 ? fromLines : node.name;
  return decodeYamlUnicodeEscapes(base);
}

/**
 * Every proxy name already rendered by the chain composer. A plain pool node
 * (or a subscription group) reusing one of these names would collide in the
 * kernel and make it reject the whole config, so they are treated as taken.
 */
function collectPreRenderedProxyNames(entries: Array<string>): Set<string> {
  const names: Set<string> = new Set<string>();
  for (let i = 0; i < entries.length; i++) {
    const raw: string = entries[i];
    if (raw.indexOf('\n') < 0) {
      const trimmed: string = raw.trim();
      if (trimmed.startsWith('- name:')) {
        const value: string = yamlScalarOf([trimmed], 'name');
        if (value.length > 0) {
          names.add(decodeYamlUnicodeEscapes(value));
        }
      }
      continue;
    }
    const lines: Array<string> = raw.split('\n');
    for (let k = 0; k < lines.length; k++) {
      const trimmed: string = lines[k].trim();
      if (!trimmed.startsWith('- name:')) {
        continue;
      }
      const value: string = yamlScalarOf([lines[k]], 'name');
      if (value.length > 0) {
        names.add(decodeYamlUnicodeEscapes(value));
      }
    }
  }
  return names;
}

/**
 * Drop `dialer-proxy:` lines whose target does not exist in the emitted
 * config. mihomo refuses to boot when a proxy names an unknown dialer, and a
 * pool rename (duplicate disambiguation), a junk-node filter or a dropped
 * group member can legitimately strand such a reference. A still-resolvable
 * dialer-proxy (the subscription's own working chain) is preserved.
 */
function sanitizeDanglingDialerProxy(lines: Array<string>,
  validTargets: Set<string>): Array<string> {
  // Allocation-free fast path: most nodes have no dialer-proxy line at all.
  // Only materialize a new array after the first dropped reference.
  let out: Array<string> | null = null;
  const scalar: YamlBlockScalarTracker = new YamlBlockScalarTracker();
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    const isScalarPayload: boolean = scalar.isPayload(line);
    if (!isScalarPayload && line.indexOf('dialer-proxy:') >= 0) {
      let trimmed: string = line.trim();
      if (trimmed.startsWith('- ')) {
        trimmed = trimmed.substring(2).trim();
      }
      if (trimmed.startsWith('dialer-proxy:')) {
        const target: string = yamlScalarOf([line], 'dialer-proxy');
        if (target.length > 0 && !validTargets.has(target)) {
          if (out === null) {
            out = [];
            for (let k = 0; k < i; k++) {
              out.push(lines[k]);
            }
          }
          continue;
        }
      }
    }
    if (out !== null) {
      out.push(line);
    }
  }
  return out !== null ? out : lines;
}

/** mihomo proxy-group types this builder is allowed to emit. */
const SAFE_GROUP_TYPES: Array<string> = ['select', 'url-test', 'fallback', 'load-balance'];

const SUPPORTED_PROXY_TYPES: Array<string> = [
  'ss', 'ssr', 'vmess', 'vless', 'trojan', 'hysteria', 'hysteria2', 'tuic',
  'wireguard', 'anytls', 'snell', 'mieru', 'socks5', 'http', 'ssh'
];

function isSupportedProxyType(type: string): boolean {
  return SUPPORTED_PROXY_TYPES.indexOf(type.trim().toLowerCase()) >= 0;
}

function hasGeodataRuleToken(raw: string): boolean {
  const tokens: Array<string> = raw.split(/[,()]/);
  const blocked: Array<string> = [
    'GEOIP', 'GEOIP6', 'GEOSITE', 'SRC-GEOIP', 'IP-ASN', 'SRC-IP-ASN'
  ];
  for (let tokenIndex = 0; tokenIndex < tokens.length; tokenIndex++) {
    if (blocked.indexOf(tokens[tokenIndex].trim().toUpperCase()) >= 0) {
      return true;
    }
  }
  return false;
}

/**
 * Clamp a subscription-provided group type to a mihomo-supported one.
 * An unknown type (`type: smart`, a localized value, junk) is a fatal
 * config-parse error in mihomo, so it degrades to a plain selector rather
 * than taking the whole kernel down.
 */
function normalizeGroupType(type: string): string {
  const lower: string = type.trim().toLowerCase();
  return SAFE_GROUP_TYPES.indexOf(lower) >= 0 ? lower : 'select';
}

/** Read the `name` field out of a pre-rendered group block's lines. */
function groupNameOfLines(lines: Array<string>): string {
  for (let i = 0; i < lines.length; i++) {
    const trimmed: string = lines[i].trim();
    let value: string = '';
    if (trimmed.startsWith('- name:')) {
      value = trimmed.substring('- name:'.length).trim();
    } else if (trimmed.startsWith('name:')) {
      value = trimmed.substring('name:'.length).trim();
    } else {
      continue;
    }
    if (value.startsWith('"') && value.endsWith('"') && value.length >= 2) {
      return unquoteYamlScalar(value);
    }
    if (value.startsWith("'") && value.endsWith("'") && value.length >= 2) {
      return unquoteYamlScalar(value);
    }
    return value;
  }
  return '';
}

/**
 * Quote a YAML scalar with double quotes.
 *
 * SINGLE escaping implementation, shared with ChainBuilder (exported): `\`
 * and `"` are backslash-escaped and line breaks / tabs become `\n`, `\r`,
 * `\t`. A node name or landing password containing `, # : [ ] " \` can then
 * never corrupt the generated YAML or silently reroute a member.
 *
 * Remaining C0 control characters (a percent-decoded `%00` in a URI fragment
 * reaches a node name as a raw NUL) are not legal unescaped inside a YAML
 * scalar and make the kernel reject the WHOLE document, so they are emitted
 * as YAML `\xXX` escapes.
 */
export function q(s: string): string {
  // Fast path: most scalars contain no byte that needs escaping. Scanning once
  // avoids building a char-by-char rope for every node name / group member /
  // rule on the config-build hot path.
  let needsEscape: boolean = false;
  for (let i = 0; i < s.length; i++) {
    const code: number = s.charCodeAt(i);
    if (code === 92 || code === 34 || code < 0x20 || code === 0x7F || code === 0x85 ||
      code === 0x2028 || code === 0x2029) {
      needsEscape = true;
      break;
    }
  }
  if (!needsEscape) {
    return '"' + s + '"';
  }
  let out: string = '';
  for (let i = 0; i < s.length; i++) {
    const ch: string = s.charAt(i);
    if (ch === '\\') {
      out += '\\\\';
    } else if (ch === '"') {
      out += '\\"';
    } else if (ch === '\n') {
      out += '\\n';
    } else if (ch === '\r') {
      out += '\\r';
    } else if (ch === '\t') {
      out += '\\t';
    } else {
      const code: number = s.charCodeAt(i);
      if (code < 0x20 || code === 0x7F || code === 0x85 || code === 0x2028 || code === 0x2029) {
        let hex: string = code.toString(16);
        while (hex.length < 2) {
          hex = '0' + hex;
        }
        if (code === 0x85 || code === 0x2028 || code === 0x2029) {
          while (hex.length < 4) { hex = '0' + hex; }
          out += '\\u' + hex;
        } else {
          out += '\\x' + hex;
        }
      } else {
        out += ch;
      }
    }
  }
  return '"' + out + '"';
}

/** Decode a surrounding YAML quote pair (single or double), honouring escapes. */
function unquoteYamlScalar(value: string): string {
  const v: string = value.trim();
  if (v.length < 2) {
    return v;
  }
  const first: string = v.charAt(0);
  const last: string = v.charAt(v.length - 1);
  if (first === "'" && last === "'") {
    const body: string = v.substring(1, v.length - 1);
    if (body.indexOf("''") < 0) {
      return body;
    }
    let out: string = '';
    for (let i = 0; i < body.length; i++) {
      const ch: string = body.charAt(i);
      out += ch;
      if (ch === "'" && i + 1 < body.length && body.charAt(i + 1) === "'") {
        i++;
      }
    }
    return out;
  }
  if (first !== '"' || last !== '"') {
    return v;
  }
  const body: string = v.substring(1, v.length - 1);
  let out: string = '';
  let i: number = 0;
  while (i < body.length) {
    const ch: string = body.charAt(i);
    if (ch !== '\\' || i + 1 >= body.length) {
      out += ch;
      i++;
      continue;
    }
    const esc: string = body.charAt(i + 1);
    if (esc === 'n') {
      out += '\n';
      i += 2;
      continue;
    }
    if (esc === 'r') {
      out += '\r';
      i += 2;
      continue;
    }
    if (esc === 't') {
      out += '\t';
      i += 2;
      continue;
    }
    if (esc === 'x' && i + 4 <= body.length && isHexPair(body.substring(i + 2, i + 4))) {
      out += String.fromCharCode(parseInt(body.substring(i + 2, i + 4), 16));
      i += 4;
      continue;
    }
    // Covers `\\`, `\"` and unknown escapes (identity).
    out += esc;
    i += 2;
  }
  return out;
}

function isHexPair(text: string): boolean {
  if (text.length !== 2) {
    return false;
  }
  for (let i = 0; i < 2; i++) {
    const c: number = text.charCodeAt(i);
    const digit: boolean = (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102);
    if (!digit) {
      return false;
    }
  }
  return true;
}

/** True for the ECMAScript `\s` code points (matches `/^\s+/`). */
function isWhitespaceCode(code: number): boolean {
  if (code === 32 || (code >= 9 && code <= 13)) {
    return true;
  }
  if (code === 0xA0 || code === 0x1680 || code === 0x2028 || code === 0x2029 ||
    code === 0x202F || code === 0x205F || code === 0x3000 || code === 0xFEFF) {
    return true;
  }
  return code >= 0x2000 && code <= 0x200A;
}

/** Count the leading spaces of a line (YAML indent). */
function leadingSpacesOf(line: string): number {
  let i: number = 0;
  while (i < line.length && isWhitespaceCode(line.charCodeAt(i))) {
    i++;
  }
  return i;
}

/** True when the string contains any ECMAScript whitespace code point. */
function containsWhitespace(text: string): boolean {
  for (let i = 0; i < text.length; i++) {
    if (isWhitespaceCode(text.charCodeAt(i))) {
      return true;
    }
  }
  return false;
}

/** True for a dotted-quad IPv4 literal (same shape as `/^\d{1,3}(\.\d{1,3}){3}$/`). */
function isIpv4Literal(value: string): boolean {
  let partDigits: number = 0;
  let parts: number = 1;
  for (let i = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    if (code >= 48 && code <= 57) {
      partDigits++;
      if (partDigits > 3) {
        return false;
      }
    } else if (code === 46) {
      if (partDigits === 0) {
        return false;
      }
      parts++;
      partDigits = 0;
    } else {
      return false;
    }
  }
  return parts === 4 && partDigits > 0;
}

/**
 * True when a transit server is a raw IP literal rather than a hostname.
 * IPv4 gets an `IP-CIDR,<ip>/32` bypass; IPv6 gets `IP-CIDR6,<ip>/128`.
 */
function isIpLiteral(server: string): boolean {
  const value: string = server.trim();
  if (isIpv4Literal(value)) {
    return true;
  }
  // Hostnames cannot contain ':', so any colon means an IPv6 literal.
  return value.indexOf(':') >= 0;
}

/** True when the value is an IPv6 literal (colon present). */
function isIpv6Literal(server: string): boolean {
  return server.trim().indexOf(':') >= 0;
}

/** Append one parsed inline member (quotes stripped, escapes decoded). */
function pushInlineMember(out: Array<string>, raw: string): void {
  const name: string = unquoteYamlScalar(raw);
  if (name.length > 0) {
    out.push(name);
  }
}

/**
 * Split an inline YAML flow list body (`a, b, "c, d"`) into scalar names.
 *
 * QUOTE-AWARE: a comma inside a double- or single-quoted scalar is DATA, not
 * a separator — airport names routinely look like
 * `"落地出口 | ExampleAirport | US, Los Angeles"`. A naive `body.split(',')` would cut
 * that member in half and silently misroute the group.
 */
function splitInlineMembers(body: string): Array<string> {
  const out: Array<string> = [];
  let current: string = '';
  let inDouble: boolean = false;
  let inSingle: boolean = false;
  let i: number = 0;
  while (i < body.length) {
    const ch: string = body.charAt(i);
    if (inDouble) {
      if (ch === '\\' && i + 1 < body.length) {
        current += ch + body.charAt(i + 1);
        i += 2;
        continue;
      }
      if (ch === '"') {
        inDouble = false;
      }
      current += ch;
      i++;
      continue;
    }
    if (inSingle) {
      if (ch === "'") {
        inSingle = false;
      }
      current += ch;
      i++;
      continue;
    }
    // A quote only OPENS a scalar at the start of a member; an apostrophe or
    // quote in the middle of a bare name (`Node's`) is plain data.
    if (ch === '"' && current.trim().length === 0) {
      inDouble = true;
      current += ch;
      i++;
      continue;
    }
    if (ch === "'" && current.trim().length === 0) {
      inSingle = true;
      current += ch;
      i++;
      continue;
    }
    if (ch === ',') {
      pushInlineMember(out, current);
      current = '';
      i++;
      continue;
    }
    current += ch;
    i++;
  }
  pushInlineMember(out, current);
  return out;
}

/** Join members as a quoted inline YAML flow list body: `"a", "b"`. */
function quoteMembers(members: Array<string>): string {
  let out: string = '';
  for (let i = 0; i < members.length; i++) {
    if (i > 0) {
      out += ', ';
    }
    out += q(members[i]);
  }
  return out;
}

/**
 * Strip one leading and/or trailing quote character (mirrors the legacy
 * `/^["']|["']$/g` normalization without compiling a regex per rule line).
 */
function stripEdgeQuotes(text: string): string {
  let start: number = 0;
  let end: number = text.length;
  if (end > 0) {
    const first: string = text.charAt(0);
    if (first === '"' || first === "'") {
      start = 1;
    }
  }
  if (end > start) {
    const last: string = text.charAt(end - 1);
    if (last === '"' || last === "'") {
      end -= 1;
    }
  }
  return text.substring(start, end);
}

/**
 * Split pre-rendered chain group lines into one block per `- name:` entry.
 *
 * `ChainBuilder` emits `extraGroupsYaml` as a FLAT array of single lines
 * (tests/legacy callers may pass one multi-line block per entry), so both
 * shapes are normalized to line arrays here. A new block starts at every
 * top-level `- name:` line; all following lines belong to that group.
 */
function splitChainGroupBlocks(entries: Array<string>): Array<Array<string>> {
  const blocks: Array<Array<string>> = [];
  let current: Array<string> | null = null;
  for (let i = 0; i < entries.length; i++) {
    const raw: string = entries[i];
    if (raw.trim().length === 0) {
      continue;
    }
    const lines: Array<string> = raw.indexOf('\n') >= 0 ? raw.split('\n') : [raw];
    for (let j = 0; j < lines.length; j++) {
      const line: string = lines[j];
      const trimmedLine: string = line.trim();
      if (trimmedLine.length === 0) {
        continue;
      }
      if (trimmedLine.startsWith('- name:')) {
        if (current !== null) {
          blocks.push(current);
        }
        current = [line];
      } else if (current !== null) {
        current.push(line);
      }
    }
  }
  if (current !== null) {
    blocks.push(current);
  }
  return blocks;
}

/**
 * Rewrite one pre-rendered chain group block so a persisted
 * `groupSelections` choice keeps working after deduplication.
 *
 * The chain composer emits `proxies: [...]` inline; a block list is also
 * handled. DIRECT is stripped (the chained exit must never bypass the
 * proxy) and the selected member is hoisted to the head.
 *
 * The legacy auto-select alias is never appended: the chained exit group must only ever route through the
 * 2-hop landing chains. Indentation is preserved exactly, so the rewritten
 * block still sits on the uniform 2-space grid.
 */
function rewriteChainGroupBlock(block: Array<string>, selection: string): Array<string> {
  let listIndex: number = -1;
  let inline: boolean = false;
  for (let i = 0; i < block.length; i++) {
    const t: string = block[i].trim();
    if (t.startsWith('proxies:')) {
      listIndex = i;
      inline = t.substring('proxies:'.length).trim().startsWith('[');
      break;
    }
  }
  const members: Array<string> = [];
  if (listIndex >= 0) {
    if (inline) {
      const line: string = block[listIndex];
      const open: number = line.indexOf('[');
      const close: number = line.lastIndexOf(']');
      const body: string = close > open ? line.substring(open + 1, close) : '';
      const parsed: Array<string> = splitInlineMembers(body);
      for (let i = 0; i < parsed.length; i++) {
        members.push(parsed[i]);
      }
    } else {
      let j: number = listIndex + 1;
      while (j < block.length && block[j].trim().startsWith('- ')) {
        members.push(unquoteYamlScalar(block[j].trim().substring(2)));
        j++;
      }
    }
  }
  // Never preserve a DIRECT member: the chained exit group must not be able
  // to bypass the proxy chain (an old persisted block may still carry one).
  // Single pass: filter DIRECT and hoist a persisted selection at the same time.
  const hasSelection: boolean = selection.length > 0 && members.indexOf(selection) >= 0 &&
    selection.trim().toUpperCase() !== 'DIRECT';
  const ordered: Array<string> = [];
  if (hasSelection) {
    ordered.push(selection);
  }
  for (let i = 0; i < members.length; i++) {
    const m: string = members[i];
    if (m.trim().toUpperCase() === 'DIRECT') {
      continue;
    }
    if (hasSelection && m === selection) {
      continue;
    }
    ordered.push(m);
  }
  if (ordered.length === 0) {
    // Fail closed instead of silently routing direct.
    ordered.push('REJECT');
  }
  if (listIndex < 0) {
    // No proxies list at all: append one on the 2-space grid.
    const out: Array<string> = [];
    for (let i = 0; i < block.length; i++) {
      out.push(block[i]);
    }
    out.push('  proxies: [' + quoteMembers(ordered) + ']');
    return out;
  }
  const keyIndent: number = leadingSpacesOf(block[listIndex]);
  const rebuilt: Array<string> = [];
  for (let i = 0; i < listIndex; i++) {
    rebuilt.push(block[i]);
  }
  if (inline) {
    rebuilt.push(' '.repeat(keyIndent) + 'proxies: [' + quoteMembers(ordered) + ']');
    for (let i = listIndex + 1; i < block.length; i++) {
      rebuilt.push(block[i]);
    }
    return rebuilt;
  }
  let end: number = listIndex + 1;
  while (end < block.length && block[end].trim().startsWith('- ')) {
    end++;
  }
  rebuilt.push(block[listIndex]);
  for (let i = 0; i < ordered.length; i++) {
    rebuilt.push(' '.repeat(keyIndent + 2) + '- ' + q(ordered[i]));
  }
  for (let i = end; i < block.length; i++) {
    rebuilt.push(block[i]);
  }
  return rebuilt;
}

/**
 * Emit one normalized block with a uniform prefix (relative indents kept).
 * Blank lines are dropped as layout, except inside a block scalar, where
 * they are content.
 */
function emitBlock(block: Array<string>, prefix: string, out: Array<string>): void {
  const scalar: YamlBlockScalarTracker = new YamlBlockScalarTracker();
  for (let i = 0; i < block.length; i++) {
    const line: string = block[i];
    if (!scalar.isPayload(line) && line.trim().length === 0) {
      continue;
    }
    out.push(prefix + line);
  }
}

/**
 * Emit a pre-rendered YAML chunk at the given base indent.
 *
 * ChainBuilder hands us EITHER one line per array entry (production: the
 * entry already carries its relative indent, e.g. "  type: vless") OR a
 * multi-line block whose base indent is arbitrary (tests/other callers).
 * Single-line entries are prefixed as-is so their relative indent survives;
 * multi-line blocks are shifted to base 0 first, then prefixed.
 *
 * `scalar` spans ALL chunks of one section: a blank line is layout and
 * dropped, except as payload of a block scalar opened by an earlier entry
 * (a transit's multi-line credential), where it is content.
 */
function emitPreRendered(chunk: string, prefix: string, out: Array<string>,
  scalar: YamlBlockScalarTracker): void {
  if (chunk.indexOf('\n') < 0) {
    if (scalar.isPayload(chunk) || chunk.trim().length > 0) {
      out.push(prefix + chunk);
    }
    return;
  }
  const lines: Array<string> = chunk.split('\n');
  let base: number = -1;
  for (let i = 0; i < lines.length; i++) {
    const ln: string = lines[i];
    if (ln.trim().length === 0) {
      continue;
    }
    const ind: number = leadingSpacesOf(ln);
    if (base < 0 || ind < base) {
      base = ind;
    }
  }
  if (base < 0) {
    base = 0;
  }
  for (let i = 0; i < lines.length; i++) {
    const ln: string = lines[i];
    const shifted: string = ln.length > base ? ln.substring(base) : ln.trim();
    if (!scalar.isPayload(shifted) && shifted.trim().length === 0) {
      continue;
    }
    out.push(prefix + shifted);
  }
}

/** ASCII letter-only boundary test (digits/punctuation are token breaks). */
function hasAsciiWordToken(text: string, token: string): boolean {
  let from: number = 0;
  while (from <= text.length - token.length) {
    const idx: number = text.indexOf(token, from);
    if (idx < 0) {
      return false;
    }
    const beforeCode: number = idx > 0 ? text.charCodeAt(idx - 1) : 0;
    const beforeLetter: boolean = (beforeCode >= 65 && beforeCode <= 90) ||
      (beforeCode >= 97 && beforeCode <= 122);
    const end: number = idx + token.length;
    const afterCode: number = end < text.length ? text.charCodeAt(end) : 0;
    const afterLetter: boolean = (afterCode >= 65 && afterCode <= 90) ||
      (afterCode >= 97 && afterCode <= 122);
    if (!beforeLetter && !afterLetter) {
      return true;
    }
    from = idx + 1;
  }
  return false;
}

/**
 * Replace a group block's `proxies:` list contents (other fields untouched);
 * when the block has no proxies list, append one at keyIndent.
 */
function setGroupProxies(block: Array<string>, keyIndent: number,
  names: Array<string>): Array<string> {
  const out: Array<string> = [];
  let i: number = 0;
  let replaced: boolean = false;
  while (i < block.length) {
    const ln: string = block[i];
    const t: string = ln.trim();
    const ind: number = leadingSpacesOf(ln);
    if (t.startsWith('proxies:')) {
      out.push(' '.repeat(ind) + 'proxies:');
      let j: number = i + 1;
      while (j < block.length) {
        const l2: string = block[j];
        const t2: string = l2.trim();
        const ind2: number = leadingSpacesOf(l2);
        if (t2.length === 0) {
          j++;
          continue;
        }
        // Skip every existing list item, INCLUDING yaml.v3's zero-indent
        // style where items sit at the same indent as `proxies:` itself
        // ("  proxies:\n  - NodeA"). A non-list line (next key) ends the list.
        if ((t2.startsWith('- ') || t2 === '-') && ind2 >= ind) {
          j++;
          continue;
        }
        break;
      }
      const itemIndent: string = ' '.repeat(ind + 2);
      for (let k = 0; k < names.length; k++) {
        out.push(itemIndent + '- ' + q(names[k]));
      }
      replaced = true;
      i = j;
      continue;
    }
    out.push(ln);
    i++;
  }
  if (!replaced) {
    out.push(' '.repeat(keyIndent) + 'proxies:');
    const itemIndent: string = ' '.repeat(keyIndent + 2);
    for (let k = 0; k < names.length; k++) {
      out.push(itemIndent + '- ' + q(names[k]));
    }
  }
  return out;
}

/** One `rule-providers:` entry (name + normalized lines + declared type). */
interface RuleProviderBlock {
  name: string;
  lines: Array<string>;
  type: string;
}

/** Result of the remote-provider strip pass. */
interface RuleProviderFilterResult {
  lines: Array<string>;
  /** Provider names that survived (RULE-SET rules may reference these). */
  keptNames: Set<string>;
}

/**
 * Split normalized `rule-providers:` lines into per-provider blocks.
 * A top-level (indent 0) `name:` line starts a new block; everything more
 * indented belongs to it.
 */
function splitRuleProviderBlocks(lines: Array<string>): Array<RuleProviderBlock> {
  const blocks: Array<RuleProviderBlock> = [];
  let current: RuleProviderBlock | null = null;
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    if (line.trim().length === 0) {
      continue;
    }
    const indent: number = leadingSpacesOf(line);
    const trimmed: string = line.trim();
    const isTopLevel: boolean = indent === 0 && !trimmed.startsWith('- ') &&
      trimmed.endsWith(':');
    if (isTopLevel) {
      const name: string = trimmed.substring(0, trimmed.length - 1).trim();
      current = { name: name, lines: [line], type: '' };
      blocks.push(current);
      continue;
    }
    if (current === null) {
      current = { name: '', lines: [], type: '' };
      blocks.push(current);
    }
    current.lines.push(line);
    if (current.type.length === 0 && trimmed.startsWith('type:')) {
      current.type = unquoteYamlScalar(trimmed.substring('type:'.length).trim()).toLowerCase();
    }
  }
  return blocks;
}

/** Rule-provider types that never touch the network at kernel boot. */
const LOCAL_PROVIDER_TYPES: Array<string> = ['file', 'inline'];

/**
 * Drop REMOTE `type: http` rule-providers and every provider whose type is
 * missing / unknown (P2-PROXY-12).
 *
 * A remote provider makes the kernel fetch a rule set over plain HTTP at
 * startup — an unbounded, unauthenticated network fetch that can hang boot
 * and leaks the request pattern outside the proxy. An empty/unknown type is
 * an outright config-parse error in mihomo, so only local/file/inline
 * providers survive. Providers that are kept are returned verbatim.
 */
function filterRemoteHttpRuleProviders(lines: Array<string>): RuleProviderFilterResult {
  const result: RuleProviderFilterResult = {
    lines: [],
    keptNames: new Set<string>()
  };
  const blocks: Array<RuleProviderBlock> = splitRuleProviderBlocks(lines);
  for (let i = 0; i < blocks.length; i++) {
    const block: RuleProviderBlock = blocks[i];
    if (LOCAL_PROVIDER_TYPES.indexOf(block.type) < 0) {
      continue;
    }
    if (block.name.length > 0) {
      result.keptNames.add(block.name);
    }
    for (let k = 0; k < block.lines.length; k++) {
      result.lines.push(block.lines[k]);
    }
  }
  return result;
}

/**
 * Chained exit-group members that are actual 2-hop chain pools.
 *
 * These names are canonically owned by ChainBuilder (GROUP_FALLBACK /
 * GROUP_NEAR / GROUP_REMOTE), but ChainBuilder imports this module's `q()` /
 * `filterRealProxyNodes()`, so importing it back here would create a cycle.
 * Keep these literals in lock-step with those exports.
 */
const CHAIN_EXIT_MEMBERS: Array<string> = ['自动容灾优选', '邻近优选池', '远端备用池'];

/**
 * P2-18: hoist a persisted exit-group selection to the head of `targets`.
 *
 * A node row tapped while the proxy was IDLE is persisted under the exit
 * group; the synthetic exit group is a `select` group and mihomo boots every
 * `select` group on its FIRST member (`profile.store-selected: false`), so
 * without this hoist the tap was silently ignored on the next boot. A stale
 * selection that is not a real target is ignored (fail closed: `targets`
 * order is untouched).
 */
function hoistPersistedSelection(targets: Array<string>, selection: string): Array<string> {
  if (selection.length === 0 || targets.length === 0) {
    return targets;
  }
  const at: number = targets.indexOf(selection);
  if (at <= 0) {
    return targets;
  }
  const out: Array<string> = [selection];
  for (let i = 0; i < targets.length; i++) {
    if (targets[i] !== selection) {
      out.push(targets[i]);
    }
  }
  return out;
}

export class ConfigBuilder {
  /**
   * Build the complete mihomo config YAML.
   * Pure function over the input; writes nothing to disk (the caller
   * persists the returned string).
   */
  static buildMihomoConfig(input: BuildConfigInput): string {
    const L: Array<string> = [];
    // Automatic info/banner filtering: provider dummy "nodes" (traffic stats,
    // expiry notices, website/group links, loopback placeholders) must never
    // reach the kernel or the exit-group candidate list.
    const realNodes: Array<ProxyNode> = filterRealProxyNodes(input.parsed.proxies);
    const groups: Array<ProxyGroup> = input.parsed.groups;
    const chain: ChainConfigInjection | undefined = input.chainInjection;
    const chainActive: boolean = chain !== undefined && chain.enabled &&
      chain.extraProxiesYaml.length > 0;
    const exitGroup: string = chainActive && chain !== undefined
      ? chain.primaryExitGroupName : STANDARD_EXIT_GROUP;

    // ---------- emitted proxy inventory (resolved BEFORE emission) ----------
    // mihomo rejects the WHOLE config on ONE duplicate proxy name, one empty
    // group or one dangling `dialer-proxy:`, so every emitted name is
    // resolved against this final inventory first.
    //
    // ChainBuilder already de-duplicates against the candidate set it sees,
    // but this builder is also a public pure API (and STANDARD mode feeds it
    // a single unmerged subscription), so the same kernel contract is
    // enforced here: the FIRST occurrence of a kernel-visible name wins and
    // later duplicates (including escaped/raw spellings that decode to the
    // same name) are dropped instead of poisoning the whole boot.
    const chainProxyNames: Set<string> = chainActive && chain !== undefined
      ? collectPreRenderedProxyNames(chain.extraProxiesYaml) : new Set<string>();
    const nodes: Array<ProxyNode> = [];
    const nodeNames: Set<string> = new Set<string>();
    // Real nodes come FIRST in the exit-group target order; build the list in
    // the same pass as de-duplication instead of re-reading every node block.
    const allTargets: Array<string> = [];
    // Every name a `dialer-proxy:` may legally reference. A reference outside
    // this set (renamed node, filtered junk node, dropped group) is stripped
    // from the plain node block by sanitizeDanglingDialerProxy below.
    const dialerTargets: Set<string> = new Set<string>();
    for (let i = 0; i < realNodes.length; i++) {
      const node: ProxyNode = realNodes[i];
      if (!isSupportedProxyType(node.type)) {
        continue;
      }
      // A node named after a mihomo builtin would shadow that outbound
      // (DIRECT = real-IP leak) and collide with the kernel's own proxy.
      if (isReservedBuiltinName(node.name)) {
        continue;
      }
      const emittedName: string = emittedProxyNameOf(node);
      if (emittedName.length === 0) {
        continue;
      }
      if (nodeNames.has(emittedName) || chainProxyNames.has(emittedName)) {
        continue;
      }
      nodeNames.add(emittedName);
      allTargets.push(emittedName);
      dialerTargets.add(emittedName);
      nodes.push(node);
    }

    // ---------- header ----------
    L.push('# Generated by ArkWeb-ChatGPT ConfigBuilder; regenerated on every start.');
    L.push('mixed-port: ' + input.mixedPort.toString());
    L.push('allow-lan: false');
    L.push('bind-address: 127.0.0.1');
    L.push('mode: rule');
    L.push('log-level: info');
    // Iteration 16B: ArkWeb traffic reaches the kernel through
    // 127.0.0.1:<mixedPort> and no rule uses PROCESS-NAME, so per-connection
    // /proc process lookups are pure syscall overhead on the first-request
    // path. Disabling them trims cold-boot and per-flow cost.
    L.push('find-process-mode: off');
    L.push('ipv6: false');
    L.push('unified-delay: true');
    // Iteration 12C transport tuning: concurrent TCP racing plus explicit
    // keep-alive (seconds) so the many small icon/SVG/JS/font requests
    // multiplexed over the 2-hop chain reuse warm sockets instead of paying
    // a fresh handshake per asset. `tcp-concurrent` alone already races
    // dual-stack connects; the keep-alive pair keeps idle tunnels alive
    // between page navigations without pinning them for minutes.
    L.push('tcp-concurrent: true');
    L.push('keep-alive-idle: 60');
    L.push('keep-alive-interval: 15');
    L.push('external-controller: 127.0.0.1:' + input.controllerPort.toString());
    L.push('secret: ' + q(input.controllerSecret));
    L.push('profile:');
    L.push('  store-selected: false');
    L.push('');
    L.push('tun:');
    L.push('  enable: false');
    L.push('');
    L.push('dns:');
    L.push('  enable: true');
    L.push('  proxy-server-nameserver:');
    L.push('    - 223.5.5.5');
    L.push('    - 119.29.29.29');
    L.push('');

    // ---------- group topology (resolved before emission) ----------
    // Sanitise subscription groups BEFORE they enter any target list: a group
    // whose name collides with a generated group / node / chain proxy would
    // make mihomo reject the config ("proxy already exists"), and dangling
    // members (filtered info nodes, unknown names) make group references
    // invalid.
    // The chain composer already emits a `ChatGPT · 链式出口` select group; the
    // synthetic block below must be skipped in that case or the same group
    // name is defined twice and mihomo keeps only the LAST definition (which
    // silently drops the injected members / user selection).
    const chainGroupBlocks: Array<Array<string>> = chainActive && chain !== undefined
      ? splitChainGroupBlocks(chain.extraGroupsYaml) : [];
    // Precompute each pre-rendered group's name once; the previous code joined
    // and re-split every chain block on each of the four lookup passes.
    const chainGroupNames: Array<string> = [];
    let chainDefinesExitGroup: boolean = false;
    for (let i = 0; i < chainGroupBlocks.length; i++) {
      const chainGroupName: string = groupNameOfLines(chainGroupBlocks[i]);
      chainGroupNames.push(chainGroupName);
      if (chainGroupName === exitGroup) {
        chainDefinesExitGroup = true;
      }
    }
    const reservedGroupNames: Set<string> = new Set<string>();
    reservedGroupNames.add(exitGroup);
    if (chainActive) {
      reservedGroupNames.add(AUTO_GROUP);
      for (let i = 0; i < chainGroupNames.length; i++) {
        if (chainGroupNames[i].length > 0) {
          reservedGroupNames.add(chainGroupNames[i]);
        }
      }
    }
    const emittedGroups: Array<ProxyGroup> = [];
    const emittedGroupNames: Set<string> = new Set<string>();
    for (let i = 0; i < groups.length; i++) {
      const g: ProxyGroup = groups[i];
      if (nodeNames.has(g.name) || reservedGroupNames.has(g.name) ||
        emittedGroupNames.has(g.name) || chainProxyNames.has(g.name) ||
        isReservedBuiltinName(g.name)) {
        continue;
      }
      emittedGroupNames.add(g.name);
      allTargets.push(g.name);
      dialerTargets.add(g.name);
      emittedGroups.push(g);
    }
    // Subscription groups are appended to the target list AFTER the concrete
    // nodes above (real nodes first keeps the default pick on a real proxy).
    chainProxyNames.forEach((name: string): void => {
      dialerTargets.add(name);
    });
    for (let i = 0; i < chainGroupNames.length; i++) {
      if (chainGroupNames[i].length > 0) {
        dialerTargets.add(chainGroupNames[i]);
      }
    }
    dialerTargets.add(exitGroup);
    dialerTargets.add(AUTO_GROUP);
    // Builtin outbounds are always resolvable dialer targets.
    dialerTargets.add('DIRECT');
    dialerTargets.add('REJECT');
    dialerTargets.add('REJECT-DROP');
    dialerTargets.add('PASS');
    dialerTargets.add('GLOBAL');
    dialerTargets.add('COMPATIBLE');

    // ---------- proxies ----------
    L.push('proxies:');
    for (let i = 0; i < nodes.length; i++) {
      emitBlock(sanitizeDanglingDialerProxy(nodes[i].lines, dialerTargets), '  ', L);
    }
    // Chained mode: transit + landing blocks come pre-rendered from Phase 1D.
    if (chainActive && chain !== undefined) {
      const chainScalar: YamlBlockScalarTracker = new YamlBlockScalarTracker();
      for (let i = 0; i < chain.extraProxiesYaml.length; i++) {
        emitPreRendered(chain.extraProxiesYaml[i], '  ', L, chainScalar);
      }
    }
    L.push('');
    L.push('proxy-groups:');
    // Skip the synthetic exit group when the chain composer owns that name.
    // The composer block (emitted below at the same 2-space indent) already
    // carries the fallback/near/remote pool wiring and any persisted
    // `groupSelections` are applied to composer groups through their members.
    if (!chainDefinesExitGroup) {
      L.push('  - name: ' + q(exitGroup));
      L.push('    type: select');
      L.push('    proxies:');
      if (allTargets.length === 0 || chainActive) {
        // Fail closed. An empty target set must never DIRECT, and in CHAINED
        // mode a synthetic exit group (the composer failed to define one)
        // must never list plain 1-hop airport nodes — that would expose the
        // airport IP instead of the 2-hop landing chain.
        L.push('      - ' + q('REJECT'));
      } else {
        // P2-18: honour a node the user tapped while the proxy was IDLE.
        // The selection is only a plain pool name here (STANDARD mode); the
        // chained exit is never touched because `chainActive` took the
        // REJECT branch above.
        const persisted: string | undefined = input.groupSelections.get(exitGroup);
        const orderedTargets: Array<string> = hoistPersistedSelection(allTargets,
          persisted !== undefined ? persisted : '');
        for (let i = 0; i < orderedTargets.length; i++) {
          L.push('      - ' + q(orderedTargets[i]));
        }
      }
    }

    // A lazy url-test selector still probes every plain front hop when
    // Mihomo starts. Keep the legacy alias passive and delegate exclusively
    // to the verified chain exit, including its fail-closed empty state.
    if (chainActive && exitGroup !== AUTO_GROUP) {
      L.push('  - name: ' + q(AUTO_GROUP));
      L.push('    type: select');
      L.push('    proxies:');
      L.push('      - ' + q(exitGroup));
    }

    // ---------- subscription groups (rebuilt from models, selection applied) ----------
    for (let i = 0; i < emittedGroups.length; i++) {
      const g: ProxyGroup = emittedGroups[i];
      const block: Array<string> = gLines(g, chainActive);
      // Keep only references that resolve in the emitted config.
      const sanitized: Array<string> = [];
      const sanitizedSet: Set<string> = new Set<string>();
      for (let k = 0; k < g.members.length; k++) {
        const member: string = g.members[k];
        // A group listing ITSELF is a topology loop mihomo refuses; a
        // reference to a dropped node/group is equally fatal.
        if (member !== g.name && (nodeNames.has(member) || emittedGroupNames.has(member) ||
          isBuiltinTarget(member))) {
          if (!sanitizedSet.has(member)) {
            sanitizedSet.add(member);
            sanitized.push(member);
          }
        }
      }
      let members: Array<string> = sanitized;
      const selection: string | undefined = input.groupSelections.get(g.name);
      if (selection !== undefined && selection.length > 0 && sanitizedSet.has(selection)) {
        // Persisted user choice moves to the head so the kernel boots on it.
        const hoisted: Array<string> = [selection];
        for (let k = 0; k < members.length; k++) {
          if (members[k] !== selection) {
            hoisted.push(members[k]);
          }
        }
        members = hoisted;
      }
      if (members.length === 0) {
        // Fail closed: an empty subscription group must never route DIRECT
        // (real-IP leak) — REJECT keeps the traffic inside the shield.
        members = ['REJECT'];
      }
      const rewritten: Array<string> = setGroupProxies(block, 2, members);
      // Same 2-space prefix as the exit/auto groups above: one sequence MUST
      // not mix indentation levels under `proxy-groups:`.
      emitBlock(rewritten, '  ', L);
    }
    // Chained-mode groups from the FallbackComposer arrive pre-rendered.
    // The block that defines the exit group is deduplicated above (the
    // synthetic select group is skipped), so apply the persisted selection
    // and the fast auto-select member HERE instead: otherwise dropping the
    // synthetic block would silently lose both behaviours.
    for (let i = 0; i < chainGroupBlocks.length; i++) {
      let block: Array<string> = chainGroupBlocks[i];
      const chunkName: string = chainGroupNames[i];
      if (chainDefinesExitGroup && chunkName === exitGroup) {
        const selection: string | undefined = input.groupSelections.get(exitGroup);
        // A persisted selection is honoured ONLY when it names one of the
        // real chain pools: a stale plain-node / auto-select selection must
        // never reintroduce a 1-hop route into the chained exit.
        const selectedName: string = selection !== undefined &&
          CHAIN_EXIT_MEMBERS.indexOf(selection) >= 0 ? selection : '';
        block = rewriteChainGroupBlock(block, selectedName);
      }
      emitBlock(block, '  ', L);
    }
    L.push('');

    // ---------- rule-providers (must precede rules; only when rules reference them) ----------
    // REMOTE `type: http` providers are dropped: the kernel must never issue
    // unbounded direct HTTP fetches at startup (P2-PROXY-12). Rules that
    // referenced a dropped provider are skipped below so the config stays
    // self-consistent.
    const providerFilter: RuleProviderFilterResult =
      filterRemoteHttpRuleProviders(input.parsed.ruleProviders);
    const providers: Array<string> = providerFilter.lines;
    if (providers.length > 0) {
      L.push('rule-providers:');
      for (let i = 0; i < providers.length; i++) {
        let ln: string = providers[i];
        // Rewrite relative provider paths to the app-private rules dir.
        const relIdx: number = ln.indexOf('path');
        if (relIdx >= 0 && ln.indexOf('./') >= 0) {
          ln = ln.replace('./', input.filesDir + '/rules/');
        }
        L.push('  ' + ln);
      }
      L.push('');
    }

    // ---------- rules ----------
    L.push('rules:');
    // 1. RFC1918 / LAN direct (no geo DB needed). These MUST stay above the
    //    UDP kill switch so local/LAN UDP keeps working. They also sit ABOVE
    //    the airport bypass rules (defense in depth: a bogus bypass can never
    //    override loopback/LAN handling).
    L.push('  - IP-CIDR,127.0.0.0/8,REJECT,no-resolve');
    L.push('  - IP-CIDR,192.168.0.0/16,REJECT,no-resolve');
    L.push('  - IP-CIDR,10.0.0.0/8,REJECT,no-resolve');
    L.push('  - IP-CIDR,172.16.0.0/12,REJECT,no-resolve');
    L.push('  - IP-CIDR,169.254.0.0/16,REJECT,no-resolve');
    // 2. Explicit ChatGPT/OpenAI pinning BEFORE any airport/subscription
    //    rule: no stale airport rule (DIRECT, REJECT or a dead group) can
    //    hijack the target site, and the pin outranks the airport bypass
    //    block below. Both the bare host and every subdomain are pinned.
    for (let i = 0; i < CHATGPT_PIN_DOMAINS.length; i++) {
      const domain: string = CHATGPT_PIN_DOMAINS[i];
      L.push('  - ' + q('DOMAIN-SUFFIX,' + domain + ',' + exitGroup));
      L.push('  - ' + q('DOMAIN,' + domain + ',' + exitGroup));
    }
    // 3. Airport bypass: transit/landing endpoints must never loop back
    //    through the proxy itself. Emitted ONLY as an exact `DOMAIN,<host>`
    //    (a DOMAIN-SUFFIX rule for `ai`/`com` would hand protected target
    //    domains a real-IP route). IP literals keep their CIDR form. The
    //    whole block is skipped when the user disabled airport bypasses.
    const bypassEnabled: boolean = chain !== undefined &&
      chain.bypassAirportDomains !== false;
    if (chainActive && chain !== undefined && bypassEnabled) {
      for (let i = 0; i < chain.airportBypassDomains.length; i++) {
        const domain: string = chain.airportBypassDomains[i].trim();
        if (domain.length === 0 || domain.indexOf(',') >= 0 ||
          domain.indexOf('#') >= 0 || containsWhitespace(domain)) {
          continue;
        }
        if (isIpLiteral(domain)) {
          if (isIpv6Literal(domain)) {
            L.push('  - IP-CIDR6,' + domain + '/128,REJECT,no-resolve');
          } else {
            L.push('  - IP-CIDR,' + domain + '/32,REJECT,no-resolve');
          }
        }
      }
    }
    // 4. UDP / WebRTC STUN / QUIC leak kill rules, AFTER the LAN bypasses so
    //    zero non-LAN UDP (STUN 3478, TURN 5349, Google STUN 19302, QUIC 443)
    //    can ever escape outside the TCP proxy. rejectOverseasQuic defaults
    //    to TRUE and applies to standard mode as well.
    const wantQuicReject: boolean = chain !== undefined ? chain.rejectOverseasQuic : true;
    if (wantQuicReject) {
      L.push('  - ' + q(QUIC_REJECT_RULE));
    }
    for (let i = 0; i < UDP_KILL_RULES.length; i++) {
      L.push('  - ' + q(UDP_KILL_RULES[i]));
    }
    // 5. Subscription rules: GEOIP/GEOSITE dropped (no local geo DB — mihomo
    //    would crash fetching MMDB). DIRECT-target rules are dropped whole:
    //    a third-party airport rule must never punch a hole in the shield.
    //    MATCH and PASS rules are ALWAYS dropped: a provider MATCH would end
    //    the rule list before our own MATCH, and PASS would hand the flow to
    //    the next rule set (possibly a DIRECT builtin). RULE-SET rules that
    //    reference a dropped remote provider are skipped too. Every remaining
    //    target is re-pointed to the exit group.
    for (let i = 0; i < input.parsed.rules.length; i++) {
      const raw: string = input.parsed.rules[i];
      const parts: Array<string> = raw.split(',');
      const head: string = parts[0].trim().toUpperCase();
      if (head === 'MATCH' || hasGeodataRuleToken(raw)) {
        continue;
      }
      // A payload rule needs at least TYPE,PAYLOAD,POLICY. A truncated line
      // (`DOMAIN,foo.example.com`) is a fatal parse error in mihomo, so it is
      // dropped instead of poisoning the whole rule list. MATCH/FINAL is the
      // only legal two-field rule and is dropped above.
      if (parts.length < 3) {
        continue;
      }
      if (head === 'RULE-SET') {
        const providerName: string = stripEdgeQuotes(parts[1].trim());
        if (!providerFilter.keptNames.has(providerName)) {
          continue;
        }
      }
      let targetIndex: number = parts.length - 1;
      if (parts[targetIndex].trim().toLowerCase() === 'no-resolve') {
        targetIndex--;
      }
      let modified: boolean = false;
      if (targetIndex >= 0 && parts.length > 1) {
        const target: string = stripEdgeQuotes(parts[targetIndex].trim());
        const targetUpper: string = target.toUpperCase();
        if (targetUpper === 'DIRECT' || targetUpper === 'PASS') {
          continue;
        }
        if (targetUpper !== 'REJECT' && targetUpper !== 'REJECT-DROP' &&
          target !== exitGroup) {
          parts[targetIndex] = exitGroup;
          modified = true;
        }
      }
      L.push('  - ' + q(modified ? parts.join(',') : raw));
    }
    // 6. Guaranteed MATCH fallback — ALWAYS emitted (subscription MATCH/PASS
    //    rules can never short-circuit it).
    L.push('  - ' + q('MATCH,' + exitGroup));
    L.push('');
    return L.join('\n');
  }
}

/**
 * These subscription group types can run independent kernel health checks.
 * Chained profiles must disable them even when the subscription is lazy.
 */
function isProbeGroupType(type: string): boolean {
  const lower: string = type.trim().toLowerCase();
  return lower === 'url-test' || lower === 'fallback' || lower === 'load-balance';
}

/**
 * Build a group block skeleton from the strict model. Members are filled in
 * by `setGroupProxies` after sanitization, so they are NOT materialized here
 * (the previous version quoted every member twice and discarded the copy).
 */
function gLines(g: ProxyGroup, chained: boolean): Array<string> {
  const lines: Array<string> = [];
  const type: string = normalizeGroupType(g.type);
  const groupType: string = chained && isProbeGroupType(type) ? 'select' : type;
  lines.push('- name: ' + q(g.name));
  lines.push('  type: ' + groupType);
  // Standard subscription groups retain their declared policy. In chain
  // mode the app schedules probes against complete routes only.
  if (isProbeGroupType(groupType)) {
    lines.push('  lazy: true');
  }
  lines.push('  proxies:');
  return lines;
}
