/**
 * ChainValidator.ets — structural invariants for the emitted chain pool.
 *
 * Ports the OpenWrt validity invariants (analysis-openwrt.md §2.1.5) plus
 * the dangling-reference defect the source project actually had
 * (§2.1.2 warning: the template referenced a landing-upstream proxy that
 * existed nowhere — the port MUST assert reference integrity instead of
 * copying it).
 *
 * Invariants:
 * 1. Landing server non-empty, port in 1..65535, protocol HTTP/SOCKS5/VLESS/TROJAN.
 * 2. Every chain's `dialer-proxy` resolves to an emitted transit proxy.
 * 3. A transit proxy must NOT itself contain `dialer-proxy:` (depth === 2).
 * 4. Optional strict protocol gate (VLESS+Reality / VLESS+WS+TLS / Trojan / VMess+WS).
 * 5. Unique proxy names (no duplicate transit or chain names).
 */

import { LandingProtocol } from '../../contracts/ProxyContracts';
import { ChainPair, ChainValidationIssue } from './ChainModel';

/** Issue codes (stable, unit-tested). */
export const ISSUE_LANDING_INVALID = 'landing_invalid';
export const ISSUE_DANGLING_DIALER_PROXY = 'dangling_dialer_proxy';
export const ISSUE_DEPTH_3 = 'depth_3';
export const ISSUE_PROTOCOL_GATE = 'protocol_gate';
export const ISSUE_DUPLICATE_NAME = 'duplicate_name';

const SEVERITY_ERROR = 'error';

function issue(code: string, subject: string, message: string): ChainValidationIssue {
  const i: ChainValidationIssue = {
    code: code,
    severity: SEVERITY_ERROR,
    subject: subject,
    message: message
  };
  return i;
}

/**
 * Decode the body of a YAML double-quoted scalar.
 *
 * `ConfigBuilder.q()` emits `\\`, `\"`, `\n`, `\r` and `\t` escapes, so the
 * validator MUST decode them before comparing a `dialer-proxy` target with an
 * emitted proxy name. Without this, a node label containing a quote or a
 * backslash produced a false `dangling_dialer_proxy` issue.
 */
function unescapeDoubleQuoted(body: string): string {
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
    } else if (esc === 'r') {
      out += '\r';
    } else if (esc === 't') {
      out += '\t';
    } else {
      // `\\` -> `\`, `\"` -> `"`; unknown escapes decode to the escaped char
      // (identity), matching ConfigBuilder.unquoteYamlScalar().
      out += esc;
    }
    i += 2;
  }
  return out;
}

/** Extract a scalar `key: value` from YAML lines (empty when absent). */
export function yamlScalar(lines: Array<string>, key: string): string {
  for (const line of lines) {
    let trimmed = line.trim();
    // ChainBuilder transit/landing blocks are YAML list items (`- name: ...`);
    // strip the dash so the same scalar reader works for both styles.
    if (trimmed.startsWith('- ')) {
      trimmed = trimmed.substring(2).trim();
    }
    if (trimmed.startsWith(key + ':')) {
      let v = trimmed.substring(key.length + 1).trim();
      if (v.startsWith('"') && v.endsWith('"') && v.length >= 2) {
        v = unescapeDoubleQuoted(v.substring(1, v.length - 1));
      } else if (v.startsWith("'") && v.endsWith("'") && v.length >= 2) {
        // YAML single quotes escape an apostrophe by doubling it.
        v = v.substring(1, v.length - 1).replace(/''/g, "'");
      }
      return v;
    }
  }
  return '';
}

/** Does the proxy have a non-empty `dialer-proxy:`? */
export function hasDialerProxy(lines: Array<string>): boolean {
  return yamlScalar(lines, 'dialer-proxy').length > 0;
}

/**
 * Strict transit protocol gate (port of `harmony_compatible?`, §2.1.4):
 * VLESS+Reality | VLESS+WS+TLS | VLESS+TCP+TLS | Trojan (bare or WS) |
 * VMess+WS.
 *
 * VLESS over plain TCP with TLS is a first-class chain-compatible transport
 * (an empty `network` key means TCP in mihomo). Only an unencrypted VLESS
 * transport is rejected.
 */
export function passesProtocolGate(lines: Array<string>): boolean {
  const type = yamlScalar(lines, 'type').toLowerCase();
  if (type.length === 0) {
    return false;
  }
  let hasReality = false;
  for (const line of lines) {
    const t = line.trim();
    if (t === 'reality-opts:' || t.startsWith('reality-opts: {')) {
      hasReality = true;
      break;
    }
  }
  const network = yamlScalar(lines, 'network').toLowerCase();
  const tls = yamlScalar(lines, 'tls').toLowerCase();
  const tlsOn = tls === 'true' || tls === 'yes';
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

export interface ChainValidationContext {
  pairs: Array<ChainPair>;
  /** Landing protocol/server/port to validate (once per pool). */
  landingProtocol: LandingProtocol;
  landingServer: string;
  landingPort: number;
  /** When true, run the strict transit protocol gate. */
  strictProtocolGate: boolean;
  /** All emitted proxy names (transit + chain + any extras). */
  emittedProxyNames: Array<string>;
}

/**
 * Validate the whole build output. Returns all issues; an empty array means
 * the pool is structurally shippable.
 */
export function validateChainPool(ctx: ChainValidationContext): Array<ChainValidationIssue> {
  const issues: Array<ChainValidationIssue> = [];

  // 1. Landing endpoint sanity (once per pool).
  if (ctx.landingServer.length === 0) {
    issues.push(issue(ISSUE_LANDING_INVALID, 'landing', 'landing server is empty'));
  }
  if (ctx.landingPort < 1 || ctx.landingPort > 65535) {
    issues.push(issue(ISSUE_LANDING_INVALID, 'landing', 'landing port out of range 1..65535'));
  }
  if (ctx.landingProtocol === LandingProtocol.HTTP || ctx.landingProtocol === LandingProtocol.SOCKS5
    || ctx.landingProtocol === LandingProtocol.VLESS || ctx.landingProtocol === LandingProtocol.TROJAN) {
    // allowed
  } else {
    issues.push(issue(ISSUE_LANDING_INVALID, 'landing', 'unsupported landing protocol'));
  }

  // 5. Unique proxy names across the whole emission set.
  const seen: Map<string, string> = new Map<string, string>();
  for (const name of ctx.emittedProxyNames) {
    if (seen.has(name)) {
      issues.push(issue(ISSUE_DUPLICATE_NAME, name, 'duplicate proxy name in output'));
    } else {
      seen.set(name, name);
    }
  }

  // Transit name index for reference resolution.
  const transitNames: Set<string> = new Set<string>();
  for (const pair of ctx.pairs) {
    transitNames.add(pair.transitName);
  }

  for (const pair of ctx.pairs) {
    // 2. dialer-proxy resolves to an emitted transit (dangling-ref check).
    const target = yamlScalar(pair.landingYamlLines, 'dialer-proxy');
    if (target.length === 0) {
      issues.push(issue(ISSUE_DANGLING_DIALER_PROXY, pair.chainName, 'chain is missing dialer-proxy'));
    } else if (!transitNames.has(target)) {
      issues.push(issue(ISSUE_DANGLING_DIALER_PROXY, pair.chainName,
        'dialer-proxy target not defined: ' + target));
    }
    // 3. Depth === 2: the transit must not itself be chained.
    if (hasDialerProxy(pair.transitYamlLines)) {
      issues.push(issue(ISSUE_DEPTH_3, pair.transitName, 'transit proxy is itself chained'));
    }
    // 4. Optional strict protocol gate.
    if (ctx.strictProtocolGate && !passesProtocolGate(pair.transitYamlLines)) {
      issues.push(issue(ISSUE_PROTOCOL_GATE, pair.transitName, 'transit protocol not chain-compatible'));
    }
  }
  return issues;
}
