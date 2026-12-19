/**
 * ChainModel.ets — types + name model + landing quick-string parser for the
 * mihomo `dialer-proxy` two-hop engine.
 *
 * Ports the OpenWrt naming convention (analysis-openwrt.md §1.4):
 * `<role> | <airport> | <label>` with ` | ` as a LOAD-BEARING delimiter.
 * ArkWeb-ChatGPT carries the `{role, airport, label}` struct explicitly and
 * formats it back with the same delimiter (the report's porting note).
 *
 * §2.1.1: per source node the pool mints exactly one transit
 * (`前置 | <airport> | <label>`) and one landing chain
 * (`<landing> | <airport> | <label>`), the chain's `dialer-proxy` naming its
 * own transit — pairing is implicit and 1:1. The landing role is the user's
 * configured `landing.name`, or the bare landing SERVER (IP / hostname) when
 * the user never named the exit, so chains read
 * `203.0.113.7 | <airport> | <label>` instead of a `落地出口` filler.
 */

import { LandingProtocol, LandingExitConfig } from '../../contracts/ProxyContracts';

/**
 * One structural validation finding. `severity` is 'error' (pool must not
 * ship) or 'warning' (ship but surface). `code` is a stable identifier:
 * 'landing_invalid' | 'dangling_dialer_proxy' | 'depth_3' |
 * 'protocol_gate' | 'duplicate_name'.
 */
export interface ChainValidationIssue {
  code: string;
  severity: string;
  subject: string;
  message: string;
}

/** Transit role prefix (mihomo front hop). */
export const TRANSIT_ROLE = '前置';
/**
 * Legacy landing role prefix kept for PARSING backward compatibility only.
 *
 * New chains never mint this role (an unnamed landing uses its server IP);
 * `stripLegacyLandingPrefix` removes it from saved `landing.name` values and
 * `parseStructuredName` still recognizes it in old pools.
 */
export const DEFAULT_LANDING_NAME = '落地出口';
/** Last-resort landing role when BOTH the name and the server are empty. */
export const DEFAULT_LANDING_FALLBACK_NAME = '链式';
/** Backward-compatible alias for the default landing role prefix. */
export const LANDING_ROLE = DEFAULT_LANDING_NAME;
/** Legacy landing role prefix used by some imported chain names. */
export const LEGACY_LANDING_ROLE = '落地';
/** Load-bearing name delimiter. */
export const NAME_DELIMITER = ' | ';

/** Parsed three-field structured node name. */
export interface StructuredNodeName {
  role: 'transit' | 'landing' | 'plain';
  airport: string;
  label: string;
  raw: string;
}

/**
 * Source-node identity used when minting a chain pair: the innermost embedded
 * airport (when the source name already carried a `前置 | … | ` /
 * `<landing> | … | ` / legacy `落地 | … | ` prefix) plus the fully stripped
 * label. `structured` is false for plain subscription names.
 */
export interface SourceNodeIdentity {
  airport: string;
  label: string;
  structured: boolean;
}

/** One validated transit→chain pair ready for emission. */
export interface ChainPair {
  transitName: string;
  chainName: string;
  transitServer: string;
  transitPort: number;
  regionCode: string;
  airport: string;
  /** True when the transit label matches the near-region regex. */
  isNear: boolean;
  /** Sanitised transit YAML lines (verbatim keys, zero anchors). */
  transitYamlLines: Array<string>;
  /** Landing YAML lines (6 keys + dialer-proxy for HTTP). */
  landingYamlLines: Array<string>;
}

/** Full chain-pool build output. */
export interface ChainBuildOutput {
  pairs: Array<ChainPair>;
  /** Fallback group member order (champion first). */
  fallbackMembers: Array<string>;
  /** All emitted proxy lines (transit + landing). */
  extraProxiesYaml: Array<string>;
  /** All emitted proxy-group lines. */
  extraGroupsYaml: Array<string>;
  /** The `select` group users pick from. */
  primaryExitGroupName: string;
  /** Unique transit server hostnames (for the DIRECT bypass rules). */
  airportBypassDomains: Array<string>;
  validationIssues: Array<ChainValidationIssue>;
}

/** Parse result of a quick landing import string. */
export interface ParsedLandingInput {
  protocol: LandingProtocol;
  server: string;
  port: number;
  username: string;
  password: string;
  tls?: boolean;
}

/**
 * Parse a structured name. Anything that is not
 * `前置 | airport | label` / `<landing> | airport | label` (with the label
 * itself allowed to contain ` | `) is `plain`.
 *
 * The landing role is USER CONFIGURABLE (`landing.name`; the bare landing
 * server IP when the user set no name), so EVERY first segment except `前置`
 * is treated as a landing role. That makes chain detection work for any
 * custom name (`美国家宽 | …`, `自建落地 | …`), for an IP role
 * (`203.0.113.7 | …`) and stays backward-compatible with saved configs that
 * used a legacy personal prefix.
 *
 * Real airport labels carry their own qualifier segments
 * (`<landing> | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended`), so everything after
 * the airport slot is the label — never a 3-way-only split.
 */
export function parseStructuredName(raw: string): StructuredNodeName {
  const parts = raw.split(NAME_DELIMITER);
  if (parts.length >= 3) {
    const role = parts[0];
    const airport = parts[1];
    const label = parts.slice(2).join(NAME_DELIMITER);
    if (role.length > 0 && airport.length > 0) {
      if (role === TRANSIT_ROLE) {
        return { role: 'transit', airport: airport, label: label, raw: raw };
      }
      // Any other role prefix is a user-configurable landing chain.
      return { role: 'landing', airport: airport, label: label, raw: raw };
    }
  }
  return { role: 'plain', airport: '', label: raw, raw: raw };
}

/**
 * Resolve a SOURCE node name into the identity a minted chain pair must use.
 *
 * Imported pools can already contain our own generated names — either from a
 * previous chained config re-imported as a subscription, or because the
 * airport itself ships `前置 | …` / `<landing> | …` names. Minting a second
 * `前置 | …` / `<landing> | …` layer on top of such a name is what produced
 * the live `duplicate name` boot failure, so every pre-existing role prefix is
 * stripped REPEATEDLY (`前置 | A | 落地出口 | B | label` -> `label`), and the
 * innermost embedded airport is kept as the provider slot.
 *
 * Plain names keep their raw text as the label and return `structured: false`.
 */
export function resolveSourceNodeIdentity(raw: string): SourceNodeIdentity {
  let current: string = raw;
  let airport: string = '';
  let structured: boolean = false;
  let guard: number = 0;
  while (guard < 8) {
    const parsed: StructuredNodeName = parseStructuredName(current);
    if (parsed.role === 'plain') {
      break;
    }
    structured = true;
    // The innermost airport wins: it is the provider closest to the label.
    if (parsed.airport.length > 0) {
      airport = parsed.airport;
    }
    current = parsed.label;
    guard++;
  }
  const identity: SourceNodeIdentity = {
    airport: airport,
    label: current,
    structured: structured
  };
  return identity;
}

// ---------------------------------------------------------------------------
// YAML Unicode-escape normalization (pure)
// ---------------------------------------------------------------------------

function isHexDigit(ch: string): boolean {
  return (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F');
}

function isHexRun(text: string): boolean {
  for (let i = 0; i < text.length; i++) {
    if (!isHexDigit(text.charAt(i))) {
      return false;
    }
  }
  return true;
}

/**
 * Decode YAML/JSON Unicode escapes in a node name (`\U0001F1F9\U0001F1FC` ->
 * flag emoji, 4-hex surrogate-pair escapes -> the same flag, `\x41` -> `A`).
 *
 * Airports ship the same node twice — once with a raw flag emoji and once with
 * 8-hex `\UXXXXXXXX` escapes — and the two spellings collided only AFTER the
 * generated YAML was parsed by the kernel, which surfaced as a
 * `duplicate name` boot failure. Normalizing at merge time makes the two
 * spellings identical strings so the pool disambiguates them up front.
 *
 * Unknown/incomplete escapes are preserved verbatim (never throws), so a
 * literal backslash in a real node name survives unchanged.
 */
export function decodeYamlUnicodeEscapes(raw: string): string {
  if (raw.indexOf('\\') < 0) {
    return raw;
  }
  let out: string = '';
  let i: number = 0;
  while (i < raw.length) {
    const ch: string = raw.charAt(i);
    if (ch !== '\\' || i + 1 >= raw.length) {
      out += ch;
      i++;
      continue;
    }
    const esc: string = raw.charAt(i + 1);
    if (esc === 'U' && i + 10 <= raw.length) {
      const hex: string = raw.substring(i + 2, i + 10);
      if (isHexRun(hex)) {
        const codePoint: number = parseInt(hex, 16);
        if (codePoint >= 0 && codePoint <= 0x10FFFF) {
          out += String.fromCodePoint(codePoint);
          i += 10;
          continue;
        }
      }
    }
    if (esc === 'u' && i + 6 <= raw.length) {
      const hex: string = raw.substring(i + 2, i + 6);
      if (isHexRun(hex)) {
        // Two consecutive \uD83C-style escapes form one emoji: emitting the
        // two UTF-16 units back-to-back reconstructs the surrogate pair.
        out += String.fromCharCode(parseInt(hex, 16));
        i += 6;
        continue;
      }
    }
    if (esc === 'x' && i + 4 <= raw.length) {
      const hex: string = raw.substring(i + 2, i + 4);
      if (isHexRun(hex)) {
        out += String.fromCharCode(parseInt(hex, 16));
        i += 4;
        continue;
      }
    }
    // Unknown / truncated escape: keep it verbatim.
    out += ch;
    i++;
  }
  return out;
}

/**
 * Sanitize the AIRPORT slot of a minted chain/transit name (P2-16).
 *
 * ` | ` is the load-bearing delimiter: `parseStructuredName` reads exactly
 * `role | airport | <rest-of-label>`. A provider tag that itself contains
 * ` | ` (`A | B`) used to be emitted verbatim, so the reverse parser read
 * airport `A` and label `B | <label>`; the `airport + NUL + label` lookup in
 * `buildNodeLookupIndexes` then never matched the loaded node and the label
 * fallback missed too, so the row silently lost its `链式池` badge / latency
 * mirror.
 *
 * Replacing `|` with the full-width `｜` — the exact rule
 * `normalizeLandingRoleName` already applies to the landing role — keeps the
 * name 3-segment parseable, so `parseStructuredName` recovers the REAL label
 * and `resolveFrontNodeForCandidate`'s label fallback finds the source node.
 * Only `|` is touched: surrounding whitespace is preserved so an airport tag
 * that already round-trips byte-for-byte keeps its exact-key match.
 *
 * The LABEL is deliberately NOT delimiter-sanitized: real airport labels
 * carry their own ` | ` qualifier segments
 * (`<landing> | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended`), which the parser
 * keeps as one remainder.
 */
export function sanitizeChainAirport(raw: string): string {
  let safe: string = '';
  for (let i = 0; i < raw.length; i++) {
    const ch: string = raw.charAt(i);
    safe += ch === '|' ? '｜' : ch;
  }
  return safe;
}

/** Format a transit name: `前置 | <airport> | <label>`. */
export function formatTransitName(airport: string, label: string): string {
  return TRANSIT_ROLE + NAME_DELIMITER + sanitizeChainAirport(airport)
    + NAME_DELIMITER + label;
}

/**
 * Strip a legacy auto-generated landing prefix from a saved name.
 *
 * Older builds stamped `落地出口 <server>` (and, before that, the bare
 * `落地出口`) into `landing.name` when the user never typed a name. Those are
 * NOT real custom names, so they must resolve to the bare server IP instead of
 * re-appearing in every generated chain (`落地出口 203.0.113.7 | …`).
 *
 * Returns the remaining genuine custom name (`''` when nothing is left).
 */
export function stripLegacyLandingPrefix(rawName: string): string {
  const trimmed: string = rawName.trim();
  if (trimmed.length === 0) {
    return '';
  }
  if (trimmed === DEFAULT_LANDING_NAME) {
    return '';
  }
  const prefix: string = DEFAULT_LANDING_NAME + ' ';
  if (trimmed.startsWith(prefix)) {
    return trimmed.substring(prefix.length).trim();
  }
  return trimmed;
}

/**
 * Normalize a user-configured landing name into a chain role prefix.
 *
 * Resolution order:
 *  1. a legacy auto-generated `落地出口` / `落地出口 <server>` prefix is
 *     stripped first (it was never a user choice);
 *  2. a genuine custom name (`Webshare`, `美国家宽`, …) is used verbatim;
 *  3. otherwise the landing SERVER (IP / hostname) is the name — the user
 *     asked for the bare IP instead of the noisy `落地出口` prefix;
 *  4. only when both are empty does the neutral `链式` fall back.
 *
 * The load-bearing `|` delimiter is replaced with its full-width form so a
 * landing name can never split its own chain into extra segments, and `前置`
 * (the transit role) is reserved.
 */
export function normalizeLandingRoleName(raw: string, serverIp?: string): string {
  const custom: string = stripLegacyLandingPrefix(raw);
  let safe: string = '';
  if (custom.length > 0) {
    for (let i = 0; i < custom.length; i++) {
      const ch: string = custom.charAt(i);
      safe += ch === '|' ? '｜' : ch;
    }
    if (safe === TRANSIT_ROLE) {
      safe = '';
    }
  }
  if (safe.length > 0) {
    return safe;
  }
  const server: string = serverIp !== undefined ? serverIp.trim() : '';
  if (server.length > 0) {
    return server;
  }
  return DEFAULT_LANDING_FALLBACK_NAME;
}

/**
 * Format a landing chain name: `<landingName> | <airport> | <label>`.
 *
 * `landingName` is the user's configured `landing.name` and `serverIp` the
 * landing server it belongs to (both optional for backward compatibility):
 * a blank/legacy name resolves to the server IP, so the generated mihomo
 * config never carries the old `落地出口` filler unless the user typed it
 * themselves.
 *
 * P2-16: the airport slot is sanitized (`|` -> `｜`) so a provider tag that
 * contains the load-bearing delimiter can never split the emitted name into
 * an extra segment — which would make the reverse `chain -> plain` lookup
 * miss the source node.
 */
export function formatLandingChainName(airport: string, label: string,
  landingName?: string, serverIp?: string): string {
  const role: string = normalizeLandingRoleName(landingName !== undefined ? landingName : '',
    serverIp);
  return role + NAME_DELIMITER + sanitizeChainAirport(airport)
    + NAME_DELIMITER + label;
}

/**
 * NEAR-region regex port (`webshare-pool-sync.v2.rb:10`): HK/TW/JP/KR/SG in
 * their name variants. Used for the 邻近优选池 / 远端备用池 split.
 */
const NEAR_TOKENS: Array<string> = [
  '香港', '🇭🇰', 'hong kong', 'hongkong', 'hk', 'hkg',
  '台灣', '台湾', '台北', '🇹🇼', 'taiwan', 'taipei', 'tw', 'tpe',
  '日本', '東京', '东京', '大阪', '🇯🇵', 'japan', 'tokyo', 'osaka', 'jp',
  'nrt', 'kix',
  '韩国', '韓國', '首尔', '首爾', '🇰🇷', 'korea', 'seoul', 'kr', 'icn',
  '新加坡', '狮城', '獅城', '🇸🇬', 'singapore', 'sg', 'sgp', 'khh'
];

/**
 * Word-boundary aware near-region test on the node LABEL (not full name).
 *
 * ASCII 2- and 3-letter tokens (ISO-2 codes like `HK`/`JP`, IATA codes like
 * `HKG`/`NRT`) use a LETTER-ONLY boundary so `HK01`, `JP2` and `HK_03` all
 * match while `shop`/`skip`/`RUS` cannot. Digits and punctuation terminate a
 * token: an airport suffix (`HK01`) is still the Hong Kong node.
 */
export function isNearRegionLabel(label: string): boolean {
  const lower = label.toLowerCase();
  for (const token of NEAR_TOKENS) {
    if ((token.length === 2 || token.length === 3) && isAsciiWord(token)) {
      if (containsAsciiWord(lower, token)) {
        return true;
      }
    } else if (lower.indexOf(token) >= 0) {
      return true;
    }
  }
  return false;
}

function isAsciiWord(token: string): boolean {
  for (let i = 0; i < token.length; i++) {
    const c = token.charCodeAt(i);
    if (c < 97 || c > 122) {
      return false;
    }
  }
  return true;
}

/**
 * Letter-only boundary test.
 *
 * A token may be followed/preceded by DIGITS or punctuation (`HK01`, `JP2`,
 * `HK_03`, `hk-01`) — those are airport naming suffixes, not part of a
 * different word. Only an adjacent ASCII LETTER invalidates the match, so
 * `shop`/`skip`/`RUS` never masquerade as a near-region code.
 */
function containsAsciiWord(text: string, word: string): boolean {
  let from = 0;
  while (from <= text.length - word.length) {
    const idx = text.indexOf(word, from);
    if (idx < 0) {
      return false;
    }
    const beforeOk = idx === 0 || !isAsciiLetter(text.charAt(idx - 1));
    const end = idx + word.length;
    const afterOk = end >= text.length || !isAsciiLetter(text.charAt(end));
    if (beforeOk && afterOk) {
      return true;
    }
    from = idx + 1;
  }
  return false;
}

function isAsciiLetter(ch: string): boolean {
  const c = ch.charCodeAt(0);
  return (c >= 65 && c <= 90) || (c >= 97 && c <= 122);
}

/** Quick-import scheme split (case-insensitive, scheme already stripped). */
interface QuickSchemeSplit {
  hasScheme: boolean;
  protocol: LandingProtocol;
  rest: string;
  tls?: boolean;
}

/** Case-insensitive scheme detection for the landing quick-import grammar. */
function splitQuickScheme(input: string): QuickSchemeSplit {
  const lower: string = input.toLowerCase();
  if (lower.indexOf('https://') === 0) {
    const httpsSplit: QuickSchemeSplit = {
      hasScheme: true,
      protocol: LandingProtocol.HTTP,
      rest: input.substring('https://'.length),
      tls: true
    };
    return httpsSplit;
  }
  if (lower.indexOf('http://') === 0) {
    const httpSplit: QuickSchemeSplit = {
      hasScheme: true,
      protocol: LandingProtocol.HTTP,
      rest: input.substring('http://'.length)
    };
    return httpSplit;
  }
  if (lower.indexOf('socks5h://') === 0) {
    const socks5hSplit: QuickSchemeSplit = {
      hasScheme: true,
      protocol: LandingProtocol.SOCKS5,
      rest: input.substring('socks5h://'.length)
    };
    return socks5hSplit;
  }
  if (lower.indexOf('socks5+tls://') === 0) {
    const socks5TlsSplit: QuickSchemeSplit = {
      hasScheme: true,
      protocol: LandingProtocol.SOCKS5,
      rest: input.substring('socks5+tls://'.length),
      tls: true
    };
    return socks5TlsSplit;
  }
  if (lower.indexOf('socks5://') === 0) {
    const socks5Split: QuickSchemeSplit = {
      hasScheme: true,
      protocol: LandingProtocol.SOCKS5,
      rest: input.substring('socks5://'.length)
    };
    return socks5Split;
  }
  if (lower.indexOf('socks://') === 0) {
    const socksSplit: QuickSchemeSplit = {
      hasScheme: true,
      protocol: LandingProtocol.SOCKS5,
      rest: input.substring('socks://'.length)
    };
    return socksSplit;
  }
  const plain: QuickSchemeSplit = {
    hasScheme: false,
    protocol: LandingProtocol.HTTP,
    rest: input
  };
  return plain;
}

/** Cut a URL authority at its first `/`, `?` or `#` (scheme forms only). */
function stripUrlTail(rest: string): string {
  for (let i = 0; i < rest.length; i++) {
    const ch: string = rest.charAt(i);
    if (ch === '/' || ch === '?' || ch === '#') {
      return rest.substring(0, i);
    }
  }
  return rest;
}

/** Parse a numeric port (1..65535) or -1 when invalid. */
function parseQuickPort(text: string): number {
  const trimmed: string = text.trim();
  if (trimmed.length === 0) {
    return -1;
  }
  const portNum: number = parseInt(trimmed, 10);
  if (isNaN(portNum) || portNum < 1 || portNum > 65535) {
    return -1;
  }
  return portNum;
}

/**
 * Parse `[userinfo@]host:port[:user[:pass…]]`.
 *
 * `allowExtraAuthFields` accepts the bare `host:port:user:pass` shape in the
 * host segment (some users paste `http://host:port:user:pass`), while the
 * scheme authority form rejects stray fields. Passwords may contain `:`
 * (everything after the third field is rejoined) and `@` (the LAST `@`
 * separates userinfo from the host).
 */
function parseQuickAuthority(rest: string, protocol: LandingProtocol,
  allowExtraAuthFields: boolean): ParsedLandingInput | null {
  const at: number = rest.lastIndexOf('@');
  let userinfo: string = '';
  let hostport: string = rest;
  if (at >= 0) {
    userinfo = rest.substring(0, at);
    hostport = rest.substring(at + 1);
  }
  const parts: Array<string> = hostport.split(':');
  if (parts.length < 2) {
    return null;
  }
  let allowExtras: boolean = allowExtraAuthFields;
  if (parts.length > 2 && !allowExtras && userinfo.length === 0) {
    // `http://host:port:user:pass` — tolerated, the extras are credentials.
    allowExtras = true;
  }
  if (parts.length > 2 && !allowExtras) {
    return null;
  }
  const server: string = parts[0].trim();
  const portNum: number = parseQuickPort(parts[1]);
  if (server.length === 0 || portNum < 0) {
    return null;
  }
  let username: string = '';
  let password: string = '';
  if (userinfo.length > 0) {
    const uColon: number = userinfo.indexOf(':');
    if (uColon >= 0) {
      username = userinfo.substring(0, uColon).trim();
      // The password keeps every remaining colon (and any `@` already kept
      // by the LAST-@ split above).
      password = userinfo.substring(uColon + 1).trim();
    } else {
      username = userinfo.trim();
    }
  }
  if (parts.length >= 3 && username.length === 0) {
    username = parts[2].trim();
  }
  if (parts.length >= 4 && password.length === 0) {
    password = parts.slice(3).join(':').trim();
  }
  const out: ParsedLandingInput = {
    protocol: protocol,
    server: server,
    port: portNum,
    username: username,
    password: password
  };
  return out;
}

/**
 * Parse the bare `host:port[:user[:pass…]]` form.
 *
 * Unlike the authority form this NEVER splits at `@`: in a bare paste an `@`
 * is password data (`host:port:user:p@ss`), not a userinfo separator.
 */
function parseHostColonForm(s: string): ParsedLandingInput | null {
  const parts: Array<string> = s.split(':');
  if (parts.length < 2) {
    return null;
  }
  const server: string = parts[0].trim();
  const portNum: number = parseQuickPort(parts[1]);
  if (server.length === 0 || portNum < 0) {
    return null;
  }
  const username: string = parts.length >= 3 ? parts[2].trim() : '';
  // Everything after the third field is the password (colons rejoin).
  const password: string = parts.length >= 4 ? parts.slice(3).join(':').trim() : '';
  const out: ParsedLandingInput = {
    protocol: LandingProtocol.HTTP,
    server: server,
    port: portNum,
    username: username,
    password: password
  };
  return out;
}

/**
 * Parse a landing quick-import string (quick UX path):
 * - `host:port:user:pass` → HTTP (password may itself contain `:`/`@`)
 * - `user:pass@host:port` → HTTP
 * - `http://host:port` / `https://host:port` → HTTP
 * - `http://user:pass@host:port` → HTTP
 * - `socks5://user:pass@host:port` → SOCKS5 (`socks://` / `socks5h://` too)
 * Leading/trailing whitespace is ignored and scheme matching is
 * case-insensitive. Returns null on malformed input (never throws).
 */
export function parseLandingQuickString(raw: string): ParsedLandingInput | null {
  const trimmed: string = raw.trim();
  if (trimmed.length === 0) {
    return null;
  }
  const scheme: QuickSchemeSplit = splitQuickScheme(trimmed);
  if (scheme.hasScheme) {
    const authority: string = stripUrlTail(scheme.rest);
    if (authority.length === 0) {
      return null;
    }
    const parsed: ParsedLandingInput | null = parseQuickAuthority(authority, scheme.protocol, false);
    if (parsed !== null) {
      parsed.tls = scheme.tls === true;
    }
    return parsed;
  }
  // Bare form. A userinfo `@` routes through the authority parser so
  // `user:pass@host:port` (and passwords containing `@`) work; when that
  // fails, `@` was password data inside `host:port:user:pass`.
  if (trimmed.indexOf('@') >= 0) {
    const authority: ParsedLandingInput | null =
      parseQuickAuthority(trimmed, LandingProtocol.HTTP, false);
    if (authority !== null) {
      return authority;
    }
  }
  return parseHostColonForm(trimmed);
}

/**
 * Convert a parsed quick input to a LandingExitConfig skeleton (secrets
 * arrive as already-encrypted payloads via ISecureVault).
 */
export function landingConfigFromQuick(parsed: ParsedLandingInput, name: string,
  passwordEncrypted: string): LandingExitConfig {
  const cfg: LandingExitConfig = {
    enabled: true,
    name: name,
    protocol: parsed.protocol,
    server: parsed.server,
    port: parsed.port,
    username: parsed.username,
    passwordEncrypted: passwordEncrypted,
    uuidOrSecretEncrypted: '',
    sni: '',
    skipCertVerify: false,
    tls: parsed.tls === true
  };
  return cfg;
}
