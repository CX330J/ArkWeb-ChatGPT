/**
 * SafeLogger.ets — redacting logger facade over hilog.
 *
 * Implements `ILogger` from the locked Phase 0 contracts. Every message is
 * passed through `redactSensitiveText` BEFORE it reaches hilog, so tokens,
 * passwords, cookies and credential-bearing URLs never land in the
 * system log even when callers leak them into log strings.
 *
 * `redactSensitiveText` is exported as a pure function so the local Hypium
 * suite can verify all pattern classes without touching hilog.
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ILogger } from '../../contracts/CoreContracts';
import { APP_LOG_DOMAIN } from '../constants/AppConfig';

const REDACTED: string = '<REDACTED>';

/**
 * Long random-looking token (query/subscription style): 16+ chars from a
 * URL-safe alphabet. Guarded by the preceding `?[a-z_]*=` so ordinary words
 * are never eaten.
 */
const TOKEN_PATTERN: RegExp = /[?&][a-z_]+=(?:mgst_)?[A-Za-z0-9_-]{16,}/g;

/**
 * Bearer authorization tokens: "Bearer <token>".
 */
const BEARER_PATTERN: RegExp = /[Bb]earer\s+[A-Za-z0-9._~+/=-]+/g;

/**
 * Marker for URL query values. Lowercase on purpose: this rule is scoped to
 * query-string secrets, while the other pattern classes keep `<REDACTED>`.
 */
const QUERY_REDACTED: string = '<redacted>';

/**
 * Known query secrets are scrubbed early; the final query pass removes every
 * remaining query/fragment value, including short values and PII.
 */
const URL_QUERY_SECRET_PATTERN: RegExp =
  /([?&](?:access_?token|refresh_?token|id_?token|api_?key|authorization|password|passwd|session_?id|sessionid|signature|session|credential|ticket|secret|token|pwd|pass|auth|sig|code|key)[^=&#\s]*=)([^&#\s"'()\[\]{}]+)/gi;

/**
 * Password-style key/value pairs in query strings, bodies and JSON:
 * password=..., pwd=..., "password":"...".
 */
const PASSWORD_PATTERN: RegExp =
  /([?&"]?(?:password|passwd|pwd|pass|secret|api_?key|access_?token|refresh_?token)"?\s*[:=]\s*)(?:"[^"]{1,256}"|[^&\s,}"']{1,256})/gi;

/**
 * Cookie (and set-cookie) header values: "Cookie: ..." through the END OF
 * THE LINE. Stopping at `;` would leave every cookie after the first one
 * (`Cookie: a=1; b=2` → `b=2`) in cleartext (P2-APP-10).
 */
const COOKIE_PATTERN: RegExp = /((?:set-)?cookie["']?\s*[:=]\s*)[^\r\n]*/gi;

const EMAIL_PATTERN: RegExp = /[A-Z0-9.!#$%&'*+/=?^_`{|}~-]+(?:@|%40)[A-Z0-9-]+(?:\.[A-Z0-9-]+)+/gi;
const PRIVATE_VALUE_PATTERN: RegExp =
  /((?:["']?)(?:authorization|id_?token|token|session|phone|email|user_?name|full_?name|user_?id|account_?id)["']?\s*[:=]\s*)(?:"[^"]*"|'[^']*'|[^\s,;}]+)/gi;
const QUERY_VALUE_PATTERN: RegExp = /([?&#][^\s?&#="'<>]+\s*=)(?:<REDACTED>|[^&#\s"'<>]+)/gi;
const JWT_PATTERN: RegExp = /\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/g;

/**
 * HTTP Basic authorization credentials: "Authorization: Basic <base64>".
 */
const AUTHORIZATION_BASIC_PATTERN: RegExp = /([Aa]uthorization\s*:\s*[Bb]asic\s+)\S+/g;

/**
 * UUIDs assigned to credential-bearing keys: uuid=..., session=...,
 * session_id=..., client_id=..., account_id=... .
 */
const CREDENTIAL_UUID_PATTERN: RegExp =
  /((?:uuid|session|sessionid|session_id|client_?id|account_?id)\s*[=:]\s*)[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/g;

/**
 * Basic-auth credentials in URLs: https://user:pass@host →
 * https://<REDACTED>@host.
 */
const BASIC_AUTH_URL_PATTERN: RegExp = /(https?):\/\/([^\s/:@?#[\]]+):([^\s/:@?#[\]]+)@/g;

/**
 * Bare OpenAI/ChatGPT credentials, always sensitive regardless of key
 * context: legacy `sk-` API keys and `sess-` session tokens.
 */
const OPENAI_KEY_PATTERN: RegExp = /(?:sk|sess)-[A-Za-z0-9_-]{16,}/g;

/** Characters that end a URL span inside free-form log text. */
function isUrlEndChar(c: string): boolean {
  if (c === ' ' || c === '\t' || c === '\n' || c === '\r') {
    return true;
  }
  if (c === '"' || c === '\'' || c === '<' || c === '>' ||
    c === ')' || c === ']' || c === '}' || c === ',' || c === ';') {
    return true;
  }
  return c.charCodeAt(0) > 126;
}

/** Redact runs of >= 16 alphanumerics (path/signed-image tokens). */
function redactLongPathTokens(path: string): string {
  return path.replace(/[A-Za-z0-9_-]{16,}/g, REDACTED);
}

/**
 * Redact token-shaped path segments of every http(s) URL in the text.
 *
 * Subscription URLs (`/sub/<32-hex>`) and signed image URLs
 * (`/img/<long-token>.png`) carry credentials in the PATH, where the
 * query/bearer rules above cannot see them. Scheme, host and short path
 * segments survive so logs stay diagnosable.
 */
function redactUrlPathTokens(text: string): string {
  const lower: string = text.toLowerCase();
  let out: string = '';
  let cursor: number = 0;
  while (cursor < text.length) {
    const plain: number = lower.indexOf('http://', cursor);
    const secure: number = lower.indexOf('https://', cursor);
    let start: number = -1;
    if (plain < 0) {
      start = secure;
    } else if (secure < 0) {
      start = plain;
    } else {
      start = plain < secure ? plain : secure;
    }
    if (start < 0) {
      out += text.substring(cursor);
      break;
    }
    out += text.substring(cursor, start);
    let end: number = start;
    while (end < text.length && !isUrlEndChar(text.charAt(end))) {
      end++;
    }
    const span: string = text.substring(start, end);
    const schemeEnd: number = span.indexOf('://') + 3;
    let pathStart: number = schemeEnd;
    while (pathStart < span.length) {
      const c: string = span.charAt(pathStart);
      if (c === '/' || c === '?' || c === '#') {
        break;
      }
      pathStart++;
    }
    out += span.substring(0, pathStart) + redactLongPathTokens(span.substring(pathStart));
    cursor = end;
  }
  return out;
}

/**
 * Replaces the secret tail of a `key=token` style match with REDACTED,
 * keeping the key prefix (and, for JSON form, the surrounding quotes).
 */
function redactTokenMatch(match: string): string {
  const eqIndex: number = match.indexOf('=');
  if (eqIndex < 0) {
    return REDACTED;
  }
  return match.substring(0, eqIndex + 1) + REDACTED;
}

/**
 * Redacts sensitive material from a log fragment.
 *
 * Order matters: URL path tokens first (long alphanumerics inside the path,
 * which no key=value rule can see), then URL basic-auth (so the userinfo
 * colon does not get consumed by the token rule), then bearer/basic
 * authorization headers, then key/value secrets, cookies, credential UUIDs,
 * short URL query secrets (any length), and finally bare mgst_ tokens.
 */
export function redactSensitiveText(input: string): string {
  if (input.length === 0) {
    return input;
  }
  let out: string = input;
  out = redactUrlPathTokens(out);
  out = out.replace(BASIC_AUTH_URL_PATTERN, '$1://<REDACTED>@');
  out = out.replace(BEARER_PATTERN, 'Bearer ' + REDACTED);
  out = out.replace(AUTHORIZATION_BASIC_PATTERN, '$1' + REDACTED);
  out = out.replace(PASSWORD_PATTERN, '$1' + REDACTED);
  out = out.replace(COOKIE_PATTERN, '$1' + REDACTED);
  out = out.replace(CREDENTIAL_UUID_PATTERN, '$1' + REDACTED);
  out = out.replace(URL_QUERY_SECRET_PATTERN, '$1' + QUERY_REDACTED);
  out = out.replace(OPENAI_KEY_PATTERN, REDACTED);
  out = out.replace(TOKEN_PATTERN, redactTokenMatch);
  out = out.replace(EMAIL_PATTERN, REDACTED);
  out = out.replace(PRIVATE_VALUE_PATTERN, '$1' + REDACTED);
  out = out.replace(JWT_PATTERN, REDACTED);
  out = out.replace(QUERY_VALUE_PATTERN, '$1' + QUERY_REDACTED);
  return out;
}

/** Internal redaction for error objects without touching their shape. */
function describeError(err: Object): string {
  let text: string = '';
  try {
    text = JSON.stringify(err);
  } catch (e) {
    // JSON.stringify can throw on cyclic error objects; fall back to a
    // generic marker rather than crashing the logger.
    text = '[unserializable error]';
  }
  if (text === undefined || text === null) {
    text = '[unserializable error]';
  }
  return redactSensitiveText(text);
}

/**
 * hilog-backed logger. Messages are size-guarded and redacted; the error
 * object variant is serialized defensively (cyclic errors included).
 */
export class SafeLogger implements ILogger {
  private readonly domain: number;
  private readonly maxLen: number;

  constructor(domain: number, maxLen: number) {
    this.domain = domain;
    this.maxLen = maxLen;
  }

  debug(tag: string, msg: string): void {
    hilog.debug(this.domain, this.clip(redactSensitiveText(tag)), '%{public}s', this.clip(redactSensitiveText(msg)));
  }

  info(tag: string, msg: string): void {
    hilog.info(this.domain, this.clip(redactSensitiveText(tag)), '%{public}s', this.clip(redactSensitiveText(msg)));
  }

  warn(tag: string, msg: string): void {
    hilog.warn(this.domain, this.clip(redactSensitiveText(tag)), '%{public}s', this.clip(redactSensitiveText(msg)));
  }

  error(tag: string, msg: string): void {
    hilog.error(this.domain, this.clip(redactSensitiveText(tag)), '%{public}s', this.clip(redactSensitiveText(msg)));
  }

  /** Logs a serialized, redacted exception object at error level. */
  errorObject(tag: string, msg: string, err: Object): void {
    hilog.error(this.domain, this.clip(redactSensitiveText(tag)), '%{public}s %{public}s', this.clip(redactSensitiveText(msg)),
      this.clip(describeError(err)));
  }

  private clip(msg: string): string {
    if (msg.length <= this.maxLen) {
      return msg;
    }
    return msg.substring(0, this.maxLen) + '…(' + msg.length.toString() + ')';
  }
}

/** App-wide default logger instance (shared domain, 4 KiB per line). */
export const appLogger: SafeLogger = new SafeLogger(APP_LOG_DOMAIN, 4096);
