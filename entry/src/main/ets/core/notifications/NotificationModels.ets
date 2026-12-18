/**
 * NotificationModels.ets — pure notification domain models & helpers.
 *
 * Phase A of the notification architecture: one structured payload shape for
 * every event source (Web Notification shim, WebSocket observer, title
 * fallback, local tasks), one click-routing record shared between the
 * WantAgent, EntryAbility and the page, and one throttle that keeps the
 * notification shade from being spammed.
 *
 * This module deliberately imports ONLY pure app code (AppConfig) so it can
 * be exercised by the local Hypium JSVM without NotificationKit stubs.
 */

import { isAllowedChatGptHost } from '../constants/AppConfig';

/** Notification category — drives the HarmonyOS SlotType in the service. */
export type NotificationKind = 'chat' | 'task' | 'approval' | 'system';

/** Where the event was observed. */
export type NotificationSource = 'web-notification' | 'websocket' | 'dom' | 'title' | 'local-task';

/** One normalized notification event, independent of its source. */
export interface NotificationPayload {
  eventId: string;
  source: NotificationSource;
  profileId: string;
  sessionId: string;
  messageId: string;
  title: string;
  body: string;
  url: string;
  kind: NotificationKind;
  silent: boolean;
  unreadCount: number;
  timestamp: number;
  /**
   * Real notification tag (`notify(title, body, tag)` / JSON `tag`).
   * Optional so every pre-tag payload literal stays valid.
   */
  tag?: string;
}

/**
 * Tag value the page bridge passes for a structured JSON payload
 * (`chatGptNotifyBridge.notifyPayload(json)` → `(json, '', '__payload__')`).
 * It is a transport marker, NOT a real tag: using it as a throttle key would
 * put every structured event of every session into one 1500 ms cooldown.
 */
export const NOTIFY_PAYLOAD_SENTINEL: string = '__payload__';

/**
 * Pure helper: the throttle tag for one event.
 *
 * A real `payload.tag` always wins. The structured-payload transport marker
 * resolves to '' (no per-tag cooldown; the per-session cooldown still runs),
 * while a genuine legacy callback tag is preserved verbatim.
 */
export function resolveNotificationThrottleTag(payload: NotificationPayload,
  callbackTag: string): string {
  if (payload.tag !== undefined && payload.tag.length > 0) {
    return payload.tag;
  }
  if (callbackTag === NOTIFY_PAYLOAD_SENTINEL) {
    return '';
  }
  return callbackTag;
}

/** Click-through routing record carried by the WantAgent parameters. */
export interface NotificationRoute {
  profileId: string;
  sessionId: string;
  url: string;
  notificationId: number;
  action: string;
  /**
   * Monotonic per-serialization token. Optional so every pre-nonce
   * serialized payload (and every hand-built route) stays valid; when it is
   * absent, serializeNotificationRoute() stamps a fresh one so two taps on
   * notifications that target the same chatgpt.com URL still produce different
   * JSON and always wake the AppStorage @Watch.
   */
  nonce?: number;
}

/** AppStorage key holding the serialized pending NotificationRoute. */
export const NOTIFICATION_ROUTE_KEY: string = 'chatgpt_notification_route';

/** AppStorage key published by EntryAbility.onForeground/onBackground. */
export const APP_FOREGROUND_KEY: string = 'chatgpt_app_foreground';

/** Per-tag title throttle window (aligned with the Android client). */
export const TAG_COOLDOWN_MS: number = 1500;

/** Per-session notification throttle window (aligned with the Android client). */
export const SESSION_COOLDOWN_MS: number = 5000;

/** Ignore document.title changes for this long after the page loads. */
export const TITLE_STARTUP_GRACE_MS: number = 1500;

/** eventId dedup ring size (last N ids). */
export const MAX_TRACKED_EVENT_IDS: number = 64;

/**
 * Hard cap on the per-tag / per-session cooldown maps.
 *
 * A multi-hour browsing session can mint thousands of distinct tags/session
 * ids; the cooldown maps would otherwise grow without bound. Once a map
 * exceeds this cap, entries past their cooldown window are pruned first and
 * the oldest remaining entries are then evicted FIFO, so cooldowns for
 * recently seen tags/sessions are always honoured.
 */
export const NOTIFICATION_THROTTLE_MAX_KEYS: number = 256;

/** Upper bound so ids stay in the positive signed 32-bit range. */
const MAX_NOTIFICATION_ID: number = 2147483647;

/**
 * Stable positive 32-bit hash for notification / WantAgent ids.
 * Empty input returns 0 (callers then fall back to a default id).
 */
export function notificationHash(value: string): number {
  if (value.length === 0) {
    return 0;
  }
  let hash: number = 7;
  for (let i = 0; i < value.length; i++) {
    hash = (hash * 31 + value.charCodeAt(i)) % MAX_NOTIFICATION_ID;
  }
  return hash === 0 ? 1 : hash;
}

/** Group name shared by every notification of one profile. */
export function notificationGroupName(profileId: string): string {
  return 'chatgpt:' + (profileId.length > 0 ? profileId : 'default');
}

/** Stable notification id for a (profile, session-or-kind) pair. */
export function notificationIdForSession(profileId: string, sessionIdOrKind: string): number {
  return notificationHash(profileId + ':' + sessionIdOrKind);
}

/** Stable notification id for a payload (session wins over kind). */
export function notificationIdForPayload(payload: NotificationPayload): number {
  const suffix: string = payload.sessionId.length > 0 ? payload.sessionId : payload.kind;
  return notificationIdForSession(payload.profileId, suffix);
}

// ---------------------------------------------------------------------------
// Click routing
// ---------------------------------------------------------------------------

/** JSON shape written by serializeNotificationRoute (all fields present). */
interface NotificationRouteRecord {
  profileId: string;
  sessionId: string;
  url: string;
  notificationId: number;
  action: string;
  nonce: number;
}

/** Lenient parse shape: a hostile/older record may miss any field. */
interface NotificationRouteJson {
  profileId?: string;
  sessionId?: string;
  url?: string;
  notificationId?: number;
  action?: string;
  nonce?: number;
}

function readOptionalString(value: string | undefined): string {
  return value === undefined ? '' : value;
}

/** Last nonce handed out; keeps nonces strictly increasing per process. */
let lastNotificationNonce: number = 0;

/**
 * Fresh monotonic nonce (millisecond timestamp with a +1 fallback inside
 * the same millisecond). Every call is strictly larger than the previous
 * one, so serialized routes built from identical fields never collide.
 */
export function nextNotificationNonce(): number {
  const now: number = Date.now();
  if (now > lastNotificationNonce) {
    lastNotificationNonce = now;
  } else {
    lastNotificationNonce = lastNotificationNonce + 1;
  }
  return lastNotificationNonce;
}

/**
 * Strict token-free canonicalization to `https://<host><path>`.
 *
 * Query strings and fragments are REMOVED: OAuth callbacks
 * (`?code=...&state=...`), share tokens (`#access_token=...`) and other
 * sensitive parameters otherwise persist inside the WantAgent parameters and
 * AppStorage long after the notification is gone. Userinfo and port are also
 * dropped so the stored value is a clean ChatGPT origin + path.
 *
 * Kept for callers that must never persist any query/fragment at all.
 * Jump targets that need path + safe query + safe hash fidelity use
 * sanitizeNotificationTargetUrl() instead.
 *
 * Returns '' for empty or non-ChatGPT URLs. Pure string parsing (no URL class),
 * so a hostile input can never throw.
 */
export function sanitizeNotificationUrl(rawUrl: string): string {
  const trimmed: string = rawUrl.trim();
  if (trimmed.length === 0 || trimmed !== rawUrl || !isAllowedChatGptHost(rawUrl)) {
    return '';
  }
  const rest: string = trimmed.substring('https://'.length);
  let cut: number = rest.length;
  const queryIndex: number = rest.indexOf('?');
  if (queryIndex >= 0 && queryIndex < cut) {
    cut = queryIndex;
  }
  const hashIndex: number = rest.indexOf('#');
  if (hashIndex >= 0 && hashIndex < cut) {
    cut = hashIndex;
  }
  const withoutSensitiveTail: string = rest.substring(0, cut);
  const slashIndex: number = withoutSensitiveTail.indexOf('/');
  let authority: string = slashIndex >= 0
    ? withoutSensitiveTail.substring(0, slashIndex)
    : withoutSensitiveTail;
  const path: string = slashIndex >= 0 ? withoutSensitiveTail.substring(slashIndex) : '/';
  const atIndex: number = authority.lastIndexOf('@');
  if (atIndex >= 0) {
    authority = authority.substring(atIndex + 1);
  }
  const colonIndex: number = authority.indexOf(':');
  if (colonIndex >= 0) {
    authority = authority.substring(0, colonIndex);
  }
  const host: string = authority.toLowerCase();
  if (host.length === 0) {
    return '';
  }
  return 'https://' + host + path;
}

/** Query keys that carry only in-app routing identifiers (never secrets). */
const SAFE_TARGET_QUERY_KEYS: Array<string> = [
  'thread', 'thread_id',
  'session', 'session_id',
  'conversation', 'conversation_id',
  'chat', 'chat_id',
  'task', 'task_id',
  'message', 'message_id',
  'chatgpt_profile', 'chatgpt_session', 'chatgpt_task'
];

const HTTPS_PREFIX: string = 'https://';

function isAsciiDigit(code: number): boolean {
  return code >= 0x30 && code <= 0x39;
}

function isAsciiLetter(code: number): boolean {
  return (code >= 0x41 && code <= 0x5A) || (code >= 0x61 && code <= 0x7A);
}

/** Raw C0 / DEL control characters poison a URL (CR/LF header injection). */
function hasControlCharacters(value: string): boolean {
  for (let i = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    if (code < 0x20 || code === 0x7F) {
      return true;
    }
  }
  return false;
}

/** Percent-encoded C0 / DEL bytes (`%0d`, `%0a`, `%00`, …) are just as bad. */
function hasEncodedControlCharacters(value: string): boolean {
  for (let i = 0; i + 2 < value.length; i++) {
    if (value.charAt(i) !== '%') {
      continue;
    }
    const high: number = hexValue(value.charAt(i + 1));
    const low: number = hexValue(value.charAt(i + 2));
    if (high < 0 || low < 0) {
      continue;
    }
    const decoded: number = high * 16 + low;
    if (decoded < 0x20 || decoded === 0x7F) {
      return true;
    }
  }
  return false;
}

function hexValue(ch: string): number {
  const code: number = ch.charCodeAt(0);
  if (isAsciiDigit(code)) {
    return code - 0x30;
  }
  if (code >= 0x41 && code <= 0x46) {
    return code - 0x41 + 10;
  }
  if (code >= 0x61 && code <= 0x66) {
    return code - 0x61 + 10;
  }
  return -1;
}

function isSafeQueryKey(key: string): boolean {
  return SAFE_TARGET_QUERY_KEYS.indexOf(key.toLowerCase()) >= 0;
}

/** Route ids are unreserved URL characters only; anything else is dropped. */
function isSafeQueryValue(value: string): boolean {
  if (value.length === 0) {
    return false;
  }
  for (let i = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    if (isAsciiDigit(code) || isAsciiLetter(code)) {
      continue;
    }
    const ch: string = value.charAt(i);
    if (ch === '-' || ch === '_' || ch === '.' || ch === '~' || ch === '%') {
      continue;
    }
    return false;
  }
  return true;
}

/**
 * Hash routing (`#/chat/<id>`, `#/thread/<id>/message/<id>`, …) is pure
 * client-side state. Accept only `#/` followed by unreserved path chars so
 * `#access_token=...` style secrets can never ride along.
 */
function isSafeHashFragment(fragment: string): boolean {
  if (fragment.length < 3 || fragment.charAt(0) !== '#' || fragment.charAt(1) !== '/') {
    return false;
  }
  for (let i = 2; i < fragment.length; i++) {
    const code: number = fragment.charCodeAt(i);
    if (isAsciiDigit(code) || isAsciiLetter(code)) {
      continue;
    }
    const ch: string = fragment.charAt(i);
    if (ch === '-' || ch === '_' || ch === '.' || ch === '~' || ch === '/') {
      continue;
    }
    return false;
  }
  return true;
}

/** Keeps only whitelisted, value-safe query pairs (order preserved). */
function sanitizeTargetQuery(rawQuery: string): string {
  const pairs: Array<string> = rawQuery.split('&');
  const kept: Array<string> = [];
  for (let i = 0; i < pairs.length; i++) {
    const pair: string = pairs[i];
    if (pair.length === 0) {
      continue;
    }
    const equalsIndex: number = pair.indexOf('=');
    const key: string = equalsIndex >= 0 ? pair.substring(0, equalsIndex) : pair;
    const value: string = equalsIndex >= 0 ? pair.substring(equalsIndex + 1) : '';
    if (!isSafeQueryKey(key) || !isSafeQueryValue(value)) {
      continue;
    }
    kept.push(key + '=' + value);
  }
  if (kept.length === 0) {
    return '';
  }
  return '?' + kept.join('&');
}

/**
 * Canonicalizes a notification click-through TARGET URL while keeping the
 * thread/page locator intact:
 *
 *   https://chatgpt.com/thread/123?thread=123#/chat/123
 *
 * survives, whereas the old sanitizeNotificationUrl() reduced it to
 * `https://chatgpt.com/thread/123` and often landed on home. Fidelity is still
 * fenced by an allowlist:
 *  - only `https://chatgpt.com` / `https://*.chatgpt.com` (http, javascript:, data:,
 *    file: and suffix tricks like chatgpt.com.evil.com are rejected);
 *  - query pairs only for route-ish keys (thread/session/conversation/chat/
 *    task/message ids); OAuth and token parameters never survive;
 *  - fragments only for `#/` hash-routing paths;
 *  - credentials/userinfo, non-443 ports, raw control characters and
 *    percent-encoded control bytes reject the whole URL.
 *
 * Returns '' for anything unsafe. Pure string parsing (no URL class), so a
 * hostile input can never throw.
 */
export function sanitizeNotificationTargetUrl(rawUrl: string): string {
  const trimmed: string = rawUrl.trim();
  if (trimmed.length === 0 || trimmed !== rawUrl || hasControlCharacters(trimmed)
    || hasEncodedControlCharacters(trimmed)) {
    return '';
  }
  // Scheme + host allowlist (also rejects chatgpt.com.evil.com suffix tricks).
  if (!isAllowedChatGptHost(rawUrl)) {
    return '';
  }
  const rest: string = trimmed.substring(HTTPS_PREFIX.length);
  let authorityEnd: number = rest.length;
  const slashIndex: number = rest.indexOf('/');
  if (slashIndex >= 0 && slashIndex < authorityEnd) {
    authorityEnd = slashIndex;
  }
  const queryIndex: number = rest.indexOf('?');
  if (queryIndex >= 0 && queryIndex < authorityEnd) {
    authorityEnd = queryIndex;
  }
  const hashIndex: number = rest.indexOf('#');
  if (hashIndex >= 0 && hashIndex < authorityEnd) {
    authorityEnd = hashIndex;
  }
  let authority: string = rest.substring(0, authorityEnd);
  // Credentials / userinfo are never part of a notification target.
  if (authority.indexOf('@') >= 0) {
    return '';
  }
  // Only the canonical https port is tolerated (and dropped).
  const colonIndex: number = authority.indexOf(':');
  if (colonIndex >= 0) {
    if (authority.substring(colonIndex + 1) !== '443') {
      return '';
    }
    authority = authority.substring(0, colonIndex);
  }
  const host: string = authority.toLowerCase();
  if (host.length === 0) {
    return '';
  }
  const tail: string = rest.substring(authorityEnd);
  let pathEnd: number = tail.length;
  const tailQueryIndex: number = tail.indexOf('?');
  if (tailQueryIndex >= 0 && tailQueryIndex < pathEnd) {
    pathEnd = tailQueryIndex;
  }
  const tailHashIndex: number = tail.indexOf('#');
  if (tailHashIndex >= 0 && tailHashIndex < pathEnd) {
    pathEnd = tailHashIndex;
  }
  let path: string = tail.substring(0, pathEnd);
  if (path.length === 0) {
    path = '/';
  }
  let query: string = '';
  if (tailQueryIndex >= 0) {
    let queryEnd: number = tail.length;
    if (tailHashIndex > tailQueryIndex && tailHashIndex < queryEnd) {
      queryEnd = tailHashIndex;
    }
    query = sanitizeTargetQuery(tail.substring(tailQueryIndex + 1, queryEnd));
  }
  let hashFragment: string = '';
  if (tailHashIndex >= 0) {
    const rawFragment: string = tail.substring(tailHashIndex);
    if (isSafeHashFragment(rawFragment)) {
      hashFragment = rawFragment;
    }
  }
  return HTTPS_PREFIX + host + path + query + hashFragment;
}

function readOptionalId(value: number | undefined): number {
  return value !== undefined && value > 0 ? value : 0;
}

function readOptionalNonce(value: number | undefined): number | undefined {
  if (value === undefined || value <= 0 || value > Number.MAX_SAFE_INTEGER) {
    return undefined;
  }
  return Math.floor(value);
}

/**
 * Serializes a route for AppStorage. An unsafe URL is dropped (never
 * forwarded to the Web host); the rest of the route is still usable.
 *
 * A fresh monotonic nonce is stamped on every serialization unless the
 * caller supplied one. Two taps on notifications that target the same
 * chatgpt.com URL therefore produce different JSON, so EntryAbility.onNewWant's
 * "previous route !== new route" guard can never swallow the second tap.
 */
export function serializeNotificationRoute(route: NotificationRoute): string {
  // Safe routing ids/query/hash survive; tokens and fragments never do.
  const safeUrl: string = sanitizeNotificationTargetUrl(route.url);
  const nonce: number = route.nonce !== undefined && route.nonce > 0
    ? Math.floor(route.nonce)
    : nextNotificationNonce();
  const record: NotificationRouteRecord = {
    profileId: route.profileId,
    sessionId: route.sessionId,
    url: safeUrl,
    notificationId: route.notificationId,
    action: route.action,
    nonce: nonce
  };
  return JSON.stringify(record);
}

/**
 * Parses a serialized route. Returns null for malformed JSON, for routes
 * with no usable fields, and for a non-empty URL that is not a safe
 * `https://chatgpt.com` / `https://*.chatgpt.com` URL.
 */
export function parseNotificationRoute(raw: string): NotificationRoute | null {
  const text: string = raw.trim();
  if (text.length === 0) {
    return null;
  }
  let parsed: NotificationRouteJson | null = null;
  try {
    parsed = JSON.parse(text) as NotificationRouteJson;
  } catch (err) {
    return null;
  }
  if (parsed === null) {
    return null;
  }
  const profileId: string = readOptionalString(parsed.profileId);
  const sessionId: string = readOptionalString(parsed.sessionId);
  const decodedUrl: string = readOptionalString(parsed.url);
  // A non-empty but unsafe URL poisons the route: never navigate off-ChatGPT.
  if (decodedUrl.length > 0 && !isAllowedChatGptHost(decodedUrl)) {
    return null;
  }
  const rawUrl: string = sanitizeNotificationTargetUrl(decodedUrl);
  if (profileId.length === 0 && sessionId.length === 0 && rawUrl.length === 0) {
    return null;
  }
  const route: NotificationRoute = {
    profileId: profileId,
    sessionId: sessionId,
    url: rawUrl,
    notificationId: readOptionalId(parsed.notificationId),
    action: readOptionalString(parsed.action)
  };
  const nonce: number | undefined = readOptionalNonce(parsed.nonce);
  if (nonce !== undefined) {
    route.nonce = nonce;
  }
  return route;
}

/** Outcome of a gate-aware deferred notification navigation decision. */
export interface PendingNotificationResolution {
  /** URL the caller may load right now ('' while the gate is closed). */
  navigateUrl: string;
  /** URL the caller must keep pending ('' once released or invalid). */
  remainingPendingUrl: string;
}

/**
 * Pure gate-aware deferred jump helper.
 *
 * A cold-start notification tap can arrive long before the residential
 * proxy gate is verified. Loading then would be aborted by ChatGptWebHost's
 * onLoadIntercept and the target would be lost. This helper holds the
 * sanitized target while `proxyGateReady === false` and releases it the
 * instant the gate opens. Unsafe targets are dropped outright (never kept
 * in a retry loop).
 */
export function resolvePendingNotificationUrl(pendingUrl: string,
  proxyGateReady: boolean): PendingNotificationResolution {
  const safeUrl: string = sanitizeNotificationTargetUrl(pendingUrl);
  if (safeUrl.length === 0) {
    const dropped: PendingNotificationResolution = {
      navigateUrl: '',
      remainingPendingUrl: ''
    };
    return dropped;
  }
  if (!proxyGateReady) {
    const held: PendingNotificationResolution = {
      navigateUrl: '',
      remainingPendingUrl: safeUrl
    };
    return held;
  }
  const released: PendingNotificationResolution = {
    navigateUrl: safeUrl,
    remainingPendingUrl: ''
  };
  return released;
}

// ---------------------------------------------------------------------------
// Bridge payload parsing (structured JSON + legacy title/body/tag)
// ---------------------------------------------------------------------------

/** Shape the upgraded JS shim sends through `notifyPayload(JSON)`. */
interface BridgePayloadJson {
  eventId?: string;
  source?: string;
  profileId?: string;
  sessionId?: string;
  messageId?: string;
  title?: string;
  body?: string;
  url?: string;
  kind?: string;
  silent?: boolean;
  unreadCount?: number;
  timestamp?: number;
  tag?: string;
}

function normalizeKind(raw: string): NotificationKind {
  if (raw === 'task') {
    return 'task';
  }
  if (raw === 'approval') {
    return 'approval';
  }
  if (raw === 'system') {
    return 'system';
  }
  return 'chat';
}

function normalizeSource(raw: string): NotificationSource {
  if (raw === 'websocket') {
    return 'websocket';
  }
  if (raw === 'dom') {
    return 'dom';
  }
  if (raw === 'title') {
    return 'title';
  }
  if (raw === 'local-task') {
    return 'local-task';
  }
  return 'web-notification';
}

function readStringOr(value: string | undefined, fallback: string): string {
  return value === undefined ? fallback : value;
}

function readUnreadCount(value: number | undefined): number {
  if (value === undefined || value <= 0) {
    return 0;
  }
  return Math.floor(value);
}

/**
 * Normalizes both event formats into one NotificationPayload:
 *  - a structured JSON string produced by the upgraded JS shim /
 *    WebSocket observer (`notifyPayload`);
 *  - the legacy `notify(title, body, tag)` triple still emitted by
 *    ChatGptWebHost until its sibling worker lands.
 *
 * Never throws: malformed JSON degrades to the legacy interpretation.
 */
export function parseBridgePayload(rawOrTitle: string, fallbackBody: string,
  fallbackTag: string, profileId: string): NotificationPayload {
  const raw: string = rawOrTitle.trim();
  if (raw.startsWith('{')) {
    try {
      const parsed: BridgePayloadJson | null = JSON.parse(raw) as BridgePayloadJson;
      if (parsed !== null) {
        const urlRaw: string = readStringOr(parsed.url, '');
        // Unsafe URLs drop to ''; safe routing ids/hashes survive while
        // OAuth codes, tokens and other secrets are still stripped.
        const url: string = sanitizeNotificationTargetUrl(urlRaw);
        const parsedProfile: string = readStringOr(parsed.profileId, '');
        const parsedTitle: string = readStringOr(parsed.title, '').trim();
        const payload: NotificationPayload = {
          eventId: readStringOr(parsed.eventId, ''),
          source: normalizeSource(readStringOr(parsed.source, '')),
          profileId: parsedProfile.length > 0 ? parsedProfile : profileId,
          sessionId: readStringOr(parsed.sessionId, ''),
          messageId: readStringOr(parsed.messageId, ''),
          title: parsedTitle.length > 0 ? parsedTitle : 'ChatGPT',
          body: readStringOr(parsed.body, ''),
          url: url,
          kind: normalizeKind(readStringOr(parsed.kind, '')),
          silent: parsed.silent === true,
          unreadCount: readUnreadCount(parsed.unreadCount),
          timestamp: parsed.timestamp !== undefined && parsed.timestamp > 0
            ? parsed.timestamp : Date.now(),
          // The shim may carry a REAL tag alongside the structured payload;
          // preserving it keeps the per-tag throttle scoped to that thread.
          tag: readStringOr(parsed.tag, '')
        };
        if (payload.eventId.length > 0) {
          return payload;
        }
        // Structured object without an id: synthesize one from its content.
        payload.eventId = 'bridge:' + payload.sessionId + ':' + payload.messageId + ':'
          + payload.timestamp.toString();
        return payload;
      }
    } catch (err) {
      // Fall through to the legacy (title, body, tag) interpretation.
    }
  }
  const now: number = Date.now();
  const legacyTitle: string = raw.length > 0 ? raw : 'ChatGPT';
  const payload: NotificationPayload = {
    eventId: 'legacy:' + fallbackTag + ':' + now.toString(),
    source: 'web-notification',
    profileId: profileId,
    sessionId: fallbackTag,
    messageId: fallbackTag,
    title: legacyTitle,
    body: fallbackBody,
    url: '',
    kind: 'chat',
    silent: false,
    unreadCount: 0,
    timestamp: now,
    // The legacy triple's tag is a real tag: keep it on the payload so the
    // throttle key survives even when the callback is replayed elsewhere.
    tag: fallbackTag
  };
  return payload;
}

// ---------------------------------------------------------------------------
// Throttle / dedup / title filtering
// ---------------------------------------------------------------------------

/** Leading count marker: "(3) ChatGPT" → "(3)", "[3] ChatGPT" → "[3]", "3 ChatGPT" → "3". */
function leadingCountMarker(title: string): string {
  let index: number = 0;
  let open: string = '';
  if (title.charAt(0) === '(') {
    open = '(';
    index = 1;
  } else if (title.charAt(0) === '[') {
    open = '[';
    index = 1;
  }
  let digits: string = '';
  while (index < title.length) {
    const ch: string = title.charAt(index);
    if (ch < '0' || ch > '9') {
      break;
    }
    digits += ch;
    index++;
  }
  if (digits.length === 0) {
    return '';
  }
  if (open.length > 0) {
    const close: string = open === '(' ? ')' : ']';
    if (index < title.length && title.charAt(index) === close) {
      return open + digits + close;
    }
    return '';
  }
  if (index < title.length) {
    const separator: string = title.charAt(index);
    if (separator === ' ' || separator === '·' || separator === '-' || separator === '|') {
      return digits;
    }
  }
  return '';
}

/** Trailing count marker: "ChatGPT (2)" → "(2)", "ChatGPT [2]" → "[2]". */
function trailingCountMarker(title: string): string {
  const close: string = title.charAt(title.length - 1);
  if (close !== ')' && close !== ']') {
    return '';
  }
  const open: string = close === ')' ? '(' : '[';
  let index: number = title.length - 2;
  let digits: string = '';
  while (index >= 0) {
    const ch: string = title.charAt(index);
    if (ch < '0' || ch > '9') {
      break;
    }
    digits = ch + digits;
    index--;
  }
  if (digits.length === 0) {
    return '';
  }
  if (index >= 0 && title.charAt(index) === open) {
    return open + digits + close;
  }
  return '';
}

/**
 * Returns the unread marker carried by a document title:
 *   "(3) ChatGPT" → "(3)", "[3] ChatGPT" → "[3]", "3 ChatGPT" → "3",
 *   "ChatGPT (2)" → "(2)", "• 新消息" → "•", "ChatGPT 新消息" → "新消息", else ''.
 * Pure string scanning (no regex) so it behaves identically in every VM.
 */
export function titleUnreadMarker(title: string): string {
  const trimmed: string = title.trim();
  if (trimmed.length === 0) {
    return '';
  }
  const leading: string = leadingCountMarker(trimmed);
  if (leading.length > 0) {
    return leading;
  }
  // Count changes beat a static bullet prefix ("• ChatGPT (1)" → "• ChatGPT (2)").
  const trailing: string = trailingCountMarker(trimmed);
  if (trailing.length > 0) {
    return trailing;
  }
  // A leading bullet is itself the marker ("• 新消息" → "•"); keyword
  // markers only apply when the title has no bullet/count marker.
  const first: string = trimmed.charAt(0);
  if (first === '•' || first === '●' || first === '·' || first === '*') {
    return first;
  }
  const lower: string = trimmed.toLowerCase();
  if (lower.indexOf('unread') >= 0) {
    return 'unread';
  }
  if (trimmed.indexOf('新消息') >= 0) {
    return '新消息';
  }
  if (lower.indexOf('new message') >= 0) {
    return 'new message';
  }
  return '';
}

/**
 * Keep a cooldown map bounded at NOTIFICATION_THROTTLE_MAX_KEYS entries.
 *
 * Only runs once the map is over the cap: cooldown entries that can no longer
 * block anything (`nowMs - lastAt >= windowMs`) are pruned FIRST, and only
 * then are the oldest remaining entries evicted FIFO until the cap holds.
 * A `Map` iterates in insertion order, so the entries walked first are the
 * oldest (least recently (re)inserted) and the newest stay enforced.
 */
function boundCooldownMap(map: Map<string, number>, nowMs: number, windowMs: number): void {
  if (map.size <= NOTIFICATION_THROTTLE_MAX_KEYS) {
    return;
  }
  const expired: Array<string> = [];
  map.forEach((lastAt: number, key: string): void => {
    if (nowMs - lastAt >= windowMs) {
      expired.push(key);
    }
  });
  for (let i = 0; i < expired.length; i++) {
    map.delete(expired[i]);
  }
  if (map.size <= NOTIFICATION_THROTTLE_MAX_KEYS) {
    return;
  }
  const insertionOrder: Array<string> = [];
  map.forEach((_lastAt: number, key: string): void => {
    insertionOrder.push(key);
  });
  let excess: number = map.size - NOTIFICATION_THROTTLE_MAX_KEYS;
  for (let i = 0; i < insertionOrder.length && excess > 0; i++) {
    map.delete(insertionOrder[i]);
    excess--;
  }
}

/**
 * Stateful notification gate:
 *  - eventId dedup over the last 64 ids (replays are dropped);
 *  - per-tag 1500 ms cooldown;
 *  - per-session 5000 ms cooldown;
 *  - per-tag / per-session maps bounded to NOTIFICATION_THROTTLE_MAX_KEYS.
 * Timestamps are supplied by the caller so tests are deterministic.
 */
export class NotificationThrottle {
  private readonly tagLastAt: Map<string, number> = new Map<string, number>();
  private readonly sessionLastAt: Map<string, number> = new Map<string, number>();
  private readonly eventIds: Array<string> = [];

  /** True when the event may be published; records it for dedup. */
  allow(tag: string, sessionId: string, eventId: string, nowMs: number): boolean {
    const id: string = eventId.trim();
    // P2-7: a replayed eventId is a hard duplicate…
    if (id.length > 0 && this.eventIds.indexOf(id) >= 0) {
      return false;
    }
    const tagKey: string = tag.trim();
    if (tagKey.length > 0) {
      const last: number | undefined = this.tagLastAt.get(tagKey);
      if (last !== undefined && nowMs - last < TAG_COOLDOWN_MS) {
        return false;
      }
    }
    const sessionKey: string = sessionId.trim();
    if (sessionKey.length > 0) {
      const last: number | undefined = this.sessionLastAt.get(sessionKey);
      if (last !== undefined && nowMs - last < SESSION_COOLDOWN_MS) {
        return false;
      }
    }
    // …but a cooldown rejection must NEVER poison the dedup ring: the id was
    // not published, so it has to stay eligible once the cooldown expires.
    // Only an ACCEPTED event is recorded, right before the true return.
    if (id.length > 0) {
      this.eventIds.push(id);
      if (this.eventIds.length > MAX_TRACKED_EVENT_IDS) {
        this.eventIds.shift();
      }
    }
    if (tagKey.length > 0) {
      this.tagLastAt.set(tagKey, nowMs);
      boundCooldownMap(this.tagLastAt, nowMs, TAG_COOLDOWN_MS);
    }
    if (sessionKey.length > 0) {
      this.sessionLastAt.set(sessionKey, nowMs);
      boundCooldownMap(this.sessionLastAt, nowMs, SESSION_COOLDOWN_MS);
    }
    return true;
  }

  /** Diagnostics/tests: current number of tracked tag cooldown keys. */
  trackedTagCount(): number {
    return this.tagLastAt.size;
  }

  /** Diagnostics/tests: current number of tracked session cooldown keys. */
  trackedSessionCount(): number {
    return this.sessionLastAt.size;
  }

  /** Clears every cooldown / dedup record (profile switch, page remount). */
  reset(): void {
    this.tagLastAt.clear();
    this.sessionLastAt.clear();
    this.eventIds.splice(0, this.eventIds.length);
  }

  /**
   * Title fallback filter:
   *  - ignore changes inside the 1500 ms startup grace;
   *  - ignore empty / identical titles;
   *  - only report changes to an unread marker ("(1) ChatGPT", "• 新消息",
   *    count changes, marker cleared). Plain page-to-page navigation
   *    ("ChatGPT" → "Chats") is ignored as noise.
   */
  isMeaningfulTitleChange(prev: string, next: string, sincePageLoadMs: number): boolean {
    if (sincePageLoadMs < TITLE_STARTUP_GRACE_MS) {
      return false;
    }
    const before: string = prev.trim();
    const after: string = next.trim();
    if (after.length === 0 || before === after) {
      return false;
    }
    return titleUnreadMarker(before) !== titleUnreadMarker(after);
  }
}

// ---------------------------------------------------------------------------
// Display formatting (rich notification content)
// ---------------------------------------------------------------------------

/** Marker substituted for tokens found inside notification display text. */
const REDACTED_MARKER: string = '[REDACTED]';

/** Upper bound for unread counts parsed out of a title marker. */
const MAX_TITLE_UNREAD_COUNT: number = 999;

/** Sanitized title cap (also the expandedTitle cap). */
const MAX_DISPLAY_TITLE_LEN: number = 64;

/** Sanitized body / longText cap. */
const MAX_DISPLAY_BODY_LEN: number = 300;

/** Collapsed single-line summary cap. */
const MAX_DISPLAY_TEXT_LEN: number = 80;

/** Lock-screen / summary briefText cap. */
const MAX_DISPLAY_BRIEF_LEN: number = 48;

/** Bodies longer than this (or multiline) render as expandable long text. */
const LONG_TEXT_THRESHOLD: number = 32;

/** Longest profile id that still fits the additionalText badge. */
const MAX_ADDITIONAL_PROFILE_LEN: number = 12;

/**
 * Everything the native service needs to publish one rich notification.
 * `suppress === true` means the event carried no information at all (bare
 * "ChatGPT" title fallback with empty body and no unread marker) and must not
 * reach the shade.
 */
export interface FormattedNotificationContent {
  useLongText: boolean;
  title: string;
  text: string;
  longText: string;
  briefText: string;
  expandedTitle: string;
  additionalText: string;
  suppress: boolean;
}

function isDisplayWhitespace(code: number): boolean {
  return code === 0x20 || code === 0x09 || code === 0x0A || code === 0x0D;
}

function isTokenChar(code: number): boolean {
  return isAsciiDigit(code) || isAsciiLetter(code) || code === 0x2D || code === 0x5F;
}

function isNonSpaceChar(code: number): boolean {
  return !isDisplayWhitespace(code);
}

/** Case-insensitive ASCII prefix compare (no regex, VM-independent). */
function matchesAsciiIgnoreCase(value: string, at: number, lower: string): boolean {
  if (at < 0 || at + lower.length > value.length) {
    return false;
  }
  return value.substring(at, at + lower.length).toLowerCase() === lower;
}

/**
 * Replaces CR/LF/tabs/control chars with separators and collapses every
 * whitespace run to one space, trimming both ends. Keeps the text a single
 * display line while preserving word boundaries.
 */
function normalizeDisplayWhitespace(raw: string): string {
  let out: string = '';
  let pendingSpace: boolean = false;
  for (let i = 0; i < raw.length; i++) {
    const code: number = raw.charCodeAt(i);
    if (code < 0x20 || code === 0x7F) {
      pendingSpace = out.length > 0;
      continue;
    }
    if (code === 0x20) {
      if (out.length > 0) {
        pendingSpace = true;
      }
      continue;
    }
    if (pendingSpace) {
      out += ' ';
      pendingSpace = false;
    }
    out += raw.charAt(i);
  }
  return out;
}

/**
 * Redacts obvious credential patterns from already-normalized text:
 * `mgst_*` tokens, `Bearer <token>` and `access_token=<token>`.
 */
function redactDisplaySecrets(value: string): string {
  let out: string = '';
  let i: number = 0;
  while (i < value.length) {
    if (matchesAsciiIgnoreCase(value, i, 'mgst_')) {
      let end: number = i + 5;
      while (end < value.length && isTokenChar(value.charCodeAt(end))) {
        end++;
      }
      if (end > i + 5) {
        out += REDACTED_MARKER;
        i = end;
        continue;
      }
    }
    if (matchesAsciiIgnoreCase(value, i, 'bearer')) {
      let tokenStart: number = i + 6;
      while (tokenStart < value.length && isDisplayWhitespace(value.charCodeAt(tokenStart))) {
        tokenStart++;
      }
      if (tokenStart > i + 6) {
        let end: number = tokenStart;
        while (end < value.length && isNonSpaceChar(value.charCodeAt(end))) {
          end++;
        }
        if (end > tokenStart) {
          out += REDACTED_MARKER;
          i = end;
          continue;
        }
      }
    }
    if (matchesAsciiIgnoreCase(value, i, 'access_token=')) {
      let end: number = i + 13;
      while (end < value.length && isNonSpaceChar(value.charCodeAt(end))) {
        end++;
      }
      if (end > i + 13) {
        out += REDACTED_MARKER;
        i = end;
        continue;
      }
    }
    out += value.charAt(i);
    i++;
  }
  return out;
}

/** Clamps to maxLen, appending '…' and never splitting a surrogate pair. */
function clampDisplayText(value: string, maxLen: number): string {
  if (maxLen <= 0) {
    return '';
  }
  if (value.length <= maxLen) {
    return value;
  }
  let cut: number = maxLen - 1;
  if (cut > 0) {
    const code: number = value.charCodeAt(cut - 1);
    if (code >= 0xD800 && code <= 0xDBFF) {
      cut--;
    }
  }
  return value.substring(0, cut) + '…';
}

/**
 * Sanitizes arbitrary web/task text for the notification shade:
 * control characters become separators, whitespace collapses, obvious
 * tokens are redacted and the result is clamped cleanly to maxLen.
 */
export function sanitizeNotificationDisplayText(raw: string, maxLen: number): string {
  const collapsed: string = normalizeDisplayWhitespace(raw);
  const redacted: string = redactDisplaySecrets(collapsed);
  return clampDisplayText(redacted, maxLen);
}

/** True for the bare brand placeholders ("ChatGPT", "ChatGPT Web", any case). */
function isBrandPlaceholderTitle(title: string): boolean {
  const lower: string = title.trim().toLowerCase();
  return lower === 'chatgpt' || lower === 'chatgpt web';
}

/**
 * Extracts the unread count carried by a title marker ("(3) ChatGPT" → 3).
 * Returns 0 for markers without digits ("•", "新消息", "unread").
 */
function unreadCountFromTitleMarker(title: string): number {
  const marker: string = titleUnreadMarker(title);
  let count: number = 0;
  for (let i = 0; i < marker.length; i++) {
    const code: number = marker.charCodeAt(i);
    if (!isAsciiDigit(code)) {
      continue;
    }
    if (count >= MAX_TITLE_UNREAD_COUNT) {
      return MAX_TITLE_UNREAD_COUNT;
    }
    count = count * 10 + (code - 0x30);
    if (count > MAX_TITLE_UNREAD_COUNT) {
      return MAX_TITLE_UNREAD_COUNT;
    }
  }
  return count;
}

/**
 * A title-fallback event that carries nothing but the brand: no body, no
 * unread marker and no unread count. Publishing it would only paint a bare
 * "ChatGPT" row in the shade (the exact user-reported spam).
 */
export function isBrandOnlyEmptyTitle(title: string, body: string, unreadCount: number,
  source: NotificationSource): boolean {
  if (source !== 'title') {
    return false;
  }
  if (body.trim().length > 0) {
    return false;
  }
  if (unreadCount > 0) {
    return false;
  }
  return titleUnreadMarker(title).length === 0;
}

/** Kind-aware title used when the payload only carries the brand. */
function fallbackDisplayTitle(kind: NotificationKind, unreadCount: number): string {
  if (kind === 'approval') {
    return 'ChatGPT · 需要确认';
  }
  if (kind === 'task') {
    return 'ChatGPT · 任务更新';
  }
  if (kind === 'chat') {
    return unreadCount > 1
      ? 'ChatGPT · ' + unreadCount.toString() + ' 条未读消息'
      : 'ChatGPT · 新回复';
  }
  return 'ChatGPT';
}

/** Kind-aware body used when the payload has no usable preview text. */
function fallbackDisplayBody(kind: NotificationKind, unreadCount: number): string {
  if (unreadCount > 0) {
    return '收到 ' + unreadCount.toString() + ' 条新消息，点击查看详情';
  }
  if (kind === 'approval') {
    return '有一项操作等待你的确认，点击查看详情';
  }
  if (kind === 'task') {
    return '后台任务状态已更新，点击查看结果';
  }
  if (kind === 'chat') {
    return '收到一条新回复，点击进入会话查看';
  }
  return '点击查看最新状态';
}

/** Short, clean additionalText badge (never the old 'ChatGPT Web' filler). */
function additionalTextForProfile(profileId: string): string {
  const trimmed: string = profileId.trim();
  if (trimmed.length === 0 || trimmed.length > MAX_ADDITIONAL_PROFILE_LEN) {
    return 'ChatGPT';
  }
  const clean: string = sanitizeNotificationDisplayText(trimmed, MAX_ADDITIONAL_PROFILE_LEN);
  return clean.length > 0 ? clean : 'ChatGPT';
}

/**
 * Builds the rich display projection for one payload:
 *  - suppresses brand-only title-fallback noise;
 *  - upgrades bare "ChatGPT" titles by kind and always provides a useful body;
 *  - selects NOTIFICATION_CONTENT_LONG_TEXT for real previews / multiline;
 *  - redacts tokens and control characters before anything is published.
 */
export function formatNotificationDisplay(payload: NotificationPayload): FormattedNotificationContent {
  const cleanTitle: string = sanitizeNotificationDisplayText(payload.title, MAX_DISPLAY_TITLE_LEN);
  const cleanBody: string = sanitizeNotificationDisplayText(payload.body, MAX_DISPLAY_BODY_LEN);
  // A title marker ("(3) ChatGPT") is itself an unread signal even when the
  // payload did not carry an explicit count.
  const unreadCount: number = payload.unreadCount > 0
    ? payload.unreadCount
    : unreadCountFromTitleMarker(payload.title);
  const title: string = cleanTitle.length === 0 || isBrandPlaceholderTitle(cleanTitle)
    ? fallbackDisplayTitle(payload.kind, unreadCount)
    : cleanTitle;
  const body: string = cleanBody.length > 0
    ? cleanBody
    : fallbackDisplayBody(payload.kind, unreadCount);
  const useLongText: boolean = cleanBody.length > LONG_TEXT_THRESHOLD
    || payload.body.indexOf('\n') >= 0 || payload.body.indexOf('\r') >= 0;
  const formatted: FormattedNotificationContent = {
    useLongText: useLongText,
    title: title,
    text: clampDisplayText(body, MAX_DISPLAY_TEXT_LEN),
    longText: clampDisplayText(body, MAX_DISPLAY_BODY_LEN),
    briefText: clampDisplayText(body, MAX_DISPLAY_BRIEF_LEN),
    expandedTitle: clampDisplayText(title, MAX_DISPLAY_TITLE_LEN),
    additionalText: additionalTextForProfile(payload.profileId),
    suppress: isBrandOnlyEmptyTitle(payload.title, payload.body, payload.unreadCount, payload.source)
  };
  return formatted;
}
