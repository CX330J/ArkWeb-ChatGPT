/**
 * SessionIsolator.ets — Phase 1B atomic capture → sanitize → restore engine
 * over ArkWeb's application-global cookie jar / storage.
 *
 * ArkWeb exposes exactly ONE persistent browser profile per app (no
 * partitions on API 26 — see _refs/analysis-arkweb-sdk26.md §0/§6), so
 * per-account isolation is built as a logical switch:
 *   capture  — fetchAllCookies(false) full dump + JS storage snapshot
 *   sanitize — [optional JS] CacheStorage + IndexedDB purge (must be confirmed
 *              on a ChatGPT document), WebStorage.getOrigins, then
 *              clearAllCookiesSync + clearSessionCookieSync +
 *              WebStorage.deleteAllData + WebDataBase.deleteHttpAuthCredentials
 *              + WebStorage.deleteOrigin per first-party origin
 *              + cache wipe + saveCookieSync. Any unconfirmed step fails closed.
 *   restore  — configCookieSync per cookie (with HttpOnly) + storage replay
 *              script injected on document start
 */

import { webview } from '@kit.ArkWeb';
import { BusinessError } from '@kit.BasicServicesKit';
import { isAllowedChatGptHost } from '../core/constants/AppConfig';
import { ILogger } from '../contracts/CoreContracts';
import { escapeJsStringLiteral } from '../fingerprint/FingerprintScriptBuilder';
import {
  CookieRecord,
  IProfileRepository,
  ISessionIsolator,
  ProfileVaultPayload,
  StorageEntry,
  StorageSnapshot
} from '../contracts/ProfileContracts';

const TAG: string = 'SessionIsolator';

/** Result of formatting one cookie for restore. */
export interface FormattedCookie {
  url: string;
  header: string;
}

/**
 * Injectable boundary over the ArkWeb calls that read/mutate the SHARED
 * application-global cookie jar and web storage.
 *
 * Iter 44B P0: the production implementation (`ArkWebSandboxOps`) is the ONLY
 * place that may reach `@kit.ArkWeb`. Unit tests (including the on-device
 * `ohosTest` suite) inject an in-memory mock so running the isolation logic
 * can NEVER clear a real user's cookies, WebStorage, IndexedDB or HTTP-auth
 * credentials — the exact hazard that wiped the logged-in session in Iter 43.
 */
export interface WebSandboxOps {
  /** Full cookie dump (API 23+), including HttpOnly/Secure/SameSite. */
  fetchAllCookies(incognito: boolean): Promise<Array<webview.WebHttpCookie>>;
  /** Restore one cookie from an RFC-compliant Set-Cookie header. */
  configCookieSync(url: string, header: string, incognito: boolean, includeHttpOnly: boolean): void;
  /** Force persisted cookies to disk. */
  saveCookieSync(): void;
  /** Delete every cookie in the (shared) jar. */
  clearAllCookiesSync(incognito: boolean): void;
  /** Delete only session cookies. */
  clearSessionCookieSync(): void;
  /** Delete all WebStorage (localStorage + sessionStorage). */
  deleteAllStorageData(incognito: boolean): void;
  /** Delete saved HTTP-auth credentials. */
  deleteHttpAuthCredentials(): void;
  /** True while any cookie remains (residual check). */
  existCookie(incognito: boolean): boolean;
  /**
   * Origins that currently hold web storage (`WebStorage.getOrigins`). An
   * empty jar resolves `[]`; any other failure rejects so the wipe can fail
   * closed.
   */
  listStorageOrigins(): Promise<Array<string>>;
  /** Delete every store ArkWeb keeps for one origin (`WebStorage.deleteOrigin`). */
  deleteOriginStorage(origin: string): void;
}

/** `WebStorage.getOrigins` rejects with this code when no origin holds storage. */
const NO_STORAGE_ORIGINS_CODE: number = 17100012;

/**
 * Production `WebSandboxOps`: forwards 1:1 to `@kit.ArkWeb`. Never used by
 * tests; a mock must be injected there so a device test can never wipe the
 * live app's jar.
 */
export class ArkWebSandboxOps implements WebSandboxOps {
  async listStorageOrigins(): Promise<Array<string>> {
    let entries: Array<webview.WebStorageOrigin> = [];
    try {
      entries = await webview.WebStorage.getOrigins();
    } catch (err) {
      if ((err as BusinessError).code === NO_STORAGE_ORIGINS_CODE) {
        return [];
      }
      throw new Error('Storage origin list unavailable');
    }
    if (!Array.isArray(entries)) {
      throw new Error('Storage origin list malformed');
    }
    const out: Array<string> = [];
    for (const entry of entries) {
      if (entry !== null && entry !== undefined && typeof entry.origin === 'string' && entry.origin.length > 0) {
        out.push(entry.origin);
      }
    }
    return out;
  }

  deleteOriginStorage(origin: string): void {
    try {
      webview.WebStorage.deleteOrigin(origin);
    } catch (err) {
      // arkts-limited-throw: rethrow a typed Error so the backstop fails closed.
      throw new Error('Origin storage delete failed');
    }
  }

  fetchAllCookies(incognito: boolean): Promise<Array<webview.WebHttpCookie>> {
    return webview.WebCookieManager.fetchAllCookies(incognito);
  }

  configCookieSync(url: string, header: string, incognito: boolean, includeHttpOnly: boolean): void {
    try {
      webview.WebCookieManager.configCookieSync(url, header, incognito, includeHttpOnly);
    } catch (err) {
      // arkts-limited-throw: rethrow a typed Error so the caller's per-cookie
      // failure accounting still sees a rejected cookie.
      throw err as Error;
    }
  }

  saveCookieSync(): void {
    webview.WebCookieManager.saveCookieSync();
  }

  clearAllCookiesSync(incognito: boolean): void {
    webview.WebCookieManager.clearAllCookiesSync(incognito);
  }

  clearSessionCookieSync(): void {
    webview.WebCookieManager.clearSessionCookieSync();
  }

  deleteAllStorageData(incognito: boolean): void {
    webview.WebStorage.deleteAllData(incognito);
  }

  deleteHttpAuthCredentials(): void {
    webview.WebDataBase.deleteHttpAuthCredentials();
  }

  existCookie(incognito: boolean): boolean {
    return webview.WebCookieManager.existCookie(incognito);
  }
}

/**
 * Cookie count at or above which a vault is treated as holding an
 * authenticated session. Below it a capture may freely rewrite the vault.
 */
export const AUTHENTICATED_VAULT_COOKIE_THRESHOLD: number = 20;

/**
 * Hard bounds on a single vault payload (Iter 51 crash hardening). A
 * corrupted or hostile vault file, or a pathological cookie jar, must never
 * be able to allocate an unbounded restore loop or blow up the JS heap while
 * an account switch is in flight. Excess entries are dropped and logged
 * numerically — never their values.
 */
export const MAX_VAULT_COOKIES: number = 2000;
export const MAX_VAULT_STORAGE_ENTRIES: number = 5000;
/** Bound individual WebStorage keys/values before a restore script is built. */
export const MAX_VAULT_STORAGE_FIELD_LENGTH: number = 64 * 1024;
/** Longest cookie field kept; longer values are dropped, not truncated. */
export const MAX_COOKIE_FIELD_LENGTH: number = 8192;

/** Runtime-safe string read for JSON-parsed / native-shaped values. */
function safeString(value: string | undefined | null, fallback: string): string {
  return (typeof value === 'string') ? value : fallback;
}

/** Runtime-safe boolean read. */
function safeBoolean(value: boolean | undefined | null, fallback: boolean): boolean {
  return (typeof value === 'boolean') ? value : fallback;
}

/** Runtime-safe finite-number read. */
function safeNumber(value: number | undefined | null, fallback: number): number {
  return (typeof value === 'number' && Number.isFinite(value)) ? value : fallback;
}

/**
 * Strips every character that could break a cookie header or a native call:
 * CR, LF, NUL and other C0 controls (header injection / `17100002`). This is
 * a value-preserving filter for all legitimate cookie names and values.
 */
function stripControlChars(value: string): string {
  let out: string = '';
  for (let i = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    if (code === 0x0D || code === 0x0A || code === 0x00) {
      continue;
    }
    if (code < 0x20 && code !== 0x09) {
      continue;
    }
    out = out + value.charAt(i);
  }
  return out;
}

/**
 * Pure, total sanitizer for ONE cookie record coming from a native fetch or a
 * JSON-parsed vault. Returns `null` for an unusable record (no name, or an
 * over-long field) so callers can skip it instead of crashing on
 * `undefined.trim()` or feeding a malformed header to `configCookieSync`.
 */
export function sanitizeCookieRecord(raw: CookieRecord | null | undefined): CookieRecord | null {
  if (raw === null || raw === undefined) {
    return null;
  }
  const name: string = stripControlChars(safeString(raw.name, ''));
  if (name.length === 0 || name.length > MAX_COOKIE_FIELD_LENGTH) {
    return null;
  }
  const value: string = stripControlChars(safeString(raw.value, ''));
  if (value.length > MAX_COOKIE_FIELD_LENGTH) {
    return null;
  }
  const record: CookieRecord = {
    name: name,
    value: value,
    domain: stripControlChars(safeString(raw.domain, '')),
    path: stripControlChars(safeString(raw.path, '')),
    expiresDate: stripControlChars(safeString(raw.expiresDate, '')),
    isSessionCookie: safeBoolean(raw.isSessionCookie, true),
    isHttpOnly: safeBoolean(raw.isHttpOnly, false),
    isSecure: safeBoolean(raw.isSecure, true),
    samesitePolicy: safeNumber(raw.samesitePolicy, 1)
  };
  return record;
}

/**
 * Pure, total sanitizer for a storage snapshot (captured or restored).
 * Non-array stores become empty; non-string keys/values are dropped; the
 * entry count is bounded by `MAX_VAULT_STORAGE_ENTRIES`.
 */
export function sanitizeStorageSnapshot(raw: StorageSnapshot | null | undefined): StorageSnapshot {
  const snapshot: StorageSnapshot = {
    origin: '',
    localStorage: [],
    sessionStorage: [],
    capturedAt: Date.now()
  };
  if (raw === null || raw === undefined) {
    return snapshot;
  }
  snapshot.origin = safeString(raw.origin, '');
  snapshot.capturedAt = safeNumber(raw.capturedAt, Date.now());
  const rawLocal: Array<StorageEntry> | undefined | null = raw.localStorage;
  if (rawLocal !== undefined && rawLocal !== null && Array.isArray(rawLocal)) {
    for (let i = 0; i < rawLocal.length && i < MAX_VAULT_STORAGE_ENTRIES; i++) {
      const entry: StorageEntry | null | undefined = rawLocal[i];
      if (entry === null || entry === undefined) {
        continue;
      }
      const key: string = safeString(entry.key, '');
      const value: string = safeString(entry.value, '');
      if (key.length === 0 || key.length > MAX_VAULT_STORAGE_FIELD_LENGTH ||
        value.length > MAX_VAULT_STORAGE_FIELD_LENGTH) {
        continue;
      }
      const safeEntry: StorageEntry = { key: key, value: value };
      snapshot.localStorage.push(safeEntry);
    }
  }
  const rawSession: Array<StorageEntry> | undefined | null = raw.sessionStorage;
  if (rawSession !== undefined && rawSession !== null && Array.isArray(rawSession)) {
    for (let i = 0; i < rawSession.length && i < MAX_VAULT_STORAGE_ENTRIES; i++) {
      const entry: StorageEntry | null | undefined = rawSession[i];
      if (entry === null || entry === undefined) {
        continue;
      }
      const key: string = safeString(entry.key, '');
      const value: string = safeString(entry.value, '');
      if (key.length === 0 || key.length > MAX_VAULT_STORAGE_FIELD_LENGTH ||
        value.length > MAX_VAULT_STORAGE_FIELD_LENGTH) {
        continue;
      }
      const safeEntry: StorageEntry = { key: key, value: value };
      snapshot.sessionStorage.push(safeEntry);
    }
  }
  return snapshot;
}

/**
 * Pure, total sanitizer for a vault payload read back from disk (HUKS
 * decrypt + JSON.parse). A malformed blob (`cookies: null`, primitive
 * entries, missing `storage`) must degrade to a usable empty payload instead
 * of crashing the restore loop mid-switch.
 */
export function sanitizeVaultPayload(raw: ProfileVaultPayload | null | undefined,
  fallbackProfileId: string): ProfileVaultPayload | null {
  if (raw === null || raw === undefined) {
    return null;
  }
  const cookies: Array<CookieRecord> = [];
  const rawCookies: Array<CookieRecord> | undefined | null = raw.cookies;
  if (rawCookies !== undefined && rawCookies !== null && Array.isArray(rawCookies)) {
    for (let i = 0; i < rawCookies.length && i < MAX_VAULT_COOKIES; i++) {
      const safeCookie: CookieRecord | null = sanitizeCookieRecord(rawCookies[i]);
      if (safeCookie !== null) {
        cookies.push(safeCookie);
      }
    }
  }
  const profileId: string = safeString(raw.profileId, '');
  const payload: ProfileVaultPayload = {
    profileId: profileId.length > 0 ? profileId : fallbackProfileId,
    cookies: cookies,
    storage: sanitizeStorageSnapshot(raw.storage),
    lastUrl: safeString(raw.lastUrl, ''),
    savedAt: safeNumber(raw.savedAt, 0)
  };
  return payload;
}

/**
 * Iter 44B P0 vault-overwrite guard (pure, side-effect free).
 *
 * A profile switch captures the outgoing live jar into the profile's HUKS
 * vault. If that outgoing jar was externally wiped or the profile's page was
 * never loaded, blindly persisting it would overwrite a healthy stored
 * session (observed: M1 43 cookies -> 19). Preserve the stored vault when:
 *
 *  1. it already holds an authenticated session (`storedCookieCount >= 20`);
 *  2. AND the captured jar is empty (`capturedCookieCount === 0`), or the
 *     outgoing ChatGPT page never completed a clean load and the capture is
 *     smaller than what is already stored.
 *
 * Explicit user clear / logout / delete never flows through this predicate
 * (`clearVault` / `deleteProfile` bypass capture), so intentional wipes are
 * still honoured. Invalid/negative captured counts degrade to 0 (preserve).
 */
export function shouldSkipSuspiciousEmptyVaultOverwrite(storedCookieCount: number,
  capturedCookieCount: number, hasCompletedGptLoad: boolean): boolean {
  if (!Number.isFinite(storedCookieCount) || storedCookieCount < AUTHENTICATED_VAULT_COOKIE_THRESHOLD) {
    return false;
  }
  const stored: number = Math.floor(storedCookieCount);
  const captured: number = Number.isFinite(capturedCookieCount) && capturedCookieCount > 0
    ? Math.floor(capturedCookieCount) : 0;
  if (captured === 0) {
    return true;
  }
  return !hasCompletedGptLoad && captured < stored;
}

/**
 * Pure helper: converts a captured CookieRecord into the canonical origin
 * URL + RFC-compliant Set-Cookie header pair for configCookieSync.
 *
 * URL rules: the origin URL must be a valid host URL — leading-dot domain
 * cookies (e.g. `.chatgpt.com`) are stripped to `chatgpt.com` (a literal
 * `https://.chatgpt.com/` makes configCookieSync throw 17100002), and `path`
 * always starts with `/`.
 * Header rules: `Domain=` is emitted ONLY for domain cookies (leading-dot)
 * and NEVER for `__Host-`-prefixed cookies (RFC 6265bis: browsers reject
 * `__Host-` cookies carrying a Domain attribute). `SameSite=None` always
 * carries `Secure` (browsers reject None without it).
 */
export function formatCookieForRestore(c: CookieRecord): FormattedCookie {
  const safe: CookieRecord | null = sanitizeCookieRecord(c);
  if (safe === null) {
    // Unusable record: emit an empty header so the caller's per-cookie
    // try/catch skips it instead of feeding a malformed header to native.
    const rejected: FormattedCookie = { url: '', header: '' };
    return rejected;
  }
  let domain: string = safe.domain.trim();
  if (domain.length === 0) {
    domain = 'localhost';
  }
  let path: string = safe.path.trim();
  if (path.length === 0) {
    path = '/';
  }
  if (!path.startsWith('/')) {
    path = '/' + path;
  }
  let urlHost: string = domain;
  while (urlHost.startsWith('.')) {
    urlHost = urlHost.substring(1);
  }
  if (urlHost.length === 0) {
    urlHost = 'localhost';
  }
  const url: string = 'https://' + urlHost + path;
  const isHostPrefixed: boolean = safe.name.startsWith('__Host-');
  let header: string = safe.name + '=' + safe.value;
  if (domain.startsWith('.') && !isHostPrefixed) {
    header = header + '; Domain=' + domain;
  }
  header = header + '; Path=' + path;
  if (!safe.isSessionCookie && safe.expiresDate.length > 0) {
    header = header + '; Expires=' + safe.expiresDate;
  }
  if (safe.isSecure) {
    header = header + '; Secure';
  } else if (safe.samesitePolicy === 0) {
    // SameSite=None is invalid without Secure; force it.
    header = header + '; Secure';
  }
  if (safe.isHttpOnly) {
    header = header + '; HttpOnly';
  }
  // samesitePolicy: 0 = NONE, 1 = LAX, 2 = STRICT (WebHttpCookieSameSitePolicy)
  if (safe.samesitePolicy === 0) {
    header = header + '; SameSite=None';
  } else if (safe.samesitePolicy === 2) {
    header = header + '; SameSite=Strict';
  } else {
    header = header + '; SameSite=Lax';
  }
  const out: FormattedCookie = { url: url, header: header };
  return out;
}

/** Pure helper: builds the JS snippet that dumps storage from the page. */
export function buildStorageCaptureJs(): string {
  return '(function(){'
    + 'try{'
    + 'var out={origin:window.location.origin,localStorage:[],sessionStorage:[],capturedAt:Date.now()};'
    + 'function dump(store,list){'
    + 'try{var n=store.length;for(var i=0;i<n;i++){var k=store.key(i);if(k!==null){var v="";try{v=store.getItem(k);}catch(e){v="";}list.push({key:k,value:(v===null?"":v)});}}}catch(e){}'
    + '}'
    + 'try{dump(window.localStorage,out.localStorage);}catch(e){}'
    + 'try{dump(window.sessionStorage,out.sessionStorage);}catch(e){}'
    + 'return JSON.stringify(out);'
    + '}catch(e){'
    + 'return JSON.stringify({origin:"",localStorage:[],sessionStorage:[],capturedAt:Date.now()});'
    + '}'
    + '})();';
}

/**
 * Parses the raw JSON returned by buildStorageCaptureJs into a
 * StorageSnapshot. Returns an empty snapshot on any parse problem
 * (blank pages, error pages, or hostile output).
 */
export function parseStorageCaptureJson(raw: string): StorageSnapshot {
  const emptySnapshot: StorageSnapshot = {
    origin: '',
    localStorage: [],
    sessionStorage: [],
    capturedAt: Date.now()
  };
  if (raw === null || raw === undefined || raw.length === 0) {
    return emptySnapshot;
  }
  let text: string = raw.trim();
  // runJavaScript may wrap results in quotes when the page returns a string.
  if (text.length >= 2 && text.charAt(0) === '"'
    && text.charAt(text.length - 1) === '"') {
    try {
      const inner: string = JSON.parse(text) as string;
      text = inner;
    } catch (err) {
      return emptySnapshot;
    }
  }
  if (text.length === 0 || text === 'null' || text === 'undefined') {
    return emptySnapshot;
  }
  try {
    const parsed: StorageSnapshot = JSON.parse(text) as StorageSnapshot;
    const entriesL: Array<StorageEntry> = [];
    const entriesS: Array<StorageEntry> = [];
    if (parsed.localStorage) {
      for (let i = 0; i < parsed.localStorage.length && entriesL.length < MAX_VAULT_STORAGE_ENTRIES; i++) {
        const e: StorageEntry | undefined = parsed.localStorage[i];
        if (e !== undefined && typeof e.key === 'string') {
          const safe: StorageEntry = {
            key: e.key,
            value: typeof e.value === 'string' ? e.value : ''
          };
          if (safe.key.length <= MAX_VAULT_STORAGE_FIELD_LENGTH &&
            safe.value.length <= MAX_VAULT_STORAGE_FIELD_LENGTH) {
            entriesL.push(safe);
          }
        }
      }
    }
    if (parsed.sessionStorage) {
      for (let i = 0; i < parsed.sessionStorage.length && entriesS.length < MAX_VAULT_STORAGE_ENTRIES; i++) {
        const e: StorageEntry | undefined = parsed.sessionStorage[i];
        if (e !== undefined && typeof e.key === 'string') {
          const safe: StorageEntry = {
            key: e.key,
            value: typeof e.value === 'string' ? e.value : ''
          };
          if (safe.key.length <= MAX_VAULT_STORAGE_FIELD_LENGTH &&
            safe.value.length <= MAX_VAULT_STORAGE_FIELD_LENGTH) {
            entriesS.push(safe);
          }
        }
      }
    }
    const snapshot: StorageSnapshot = {
      origin: typeof parsed.origin === 'string' ? parsed.origin : '',
      localStorage: entriesL,
      sessionStorage: entriesS,
      capturedAt: typeof parsed.capturedAt === 'number' ? parsed.capturedAt : Date.now()
    };
    return snapshot;
  } catch (err) {
    return emptySnapshot;
  }
}

/**
 * One-shot guard key for the document-start storage replay.
 *
 * The restore script is installed through `runJavaScriptOnDocumentStart`,
 * which re-runs on EVERY document of the mount (reloads, hard navigations).
 * Replaying the switch-time snapshot every time would overwrite freshly
 * rotated runtime tokens with stale values (P1-APP-3). The first document
 * that hydrates storage writes this sentinel into sessionStorage (which
 * survives same-tab reloads but dies with the renderer/remount and with
 * `WebStorage.deleteAllData` on the next account switch), and every later
 * document returns early.
 */
export function buildStorageRestoreGuardKey(snapshot: StorageSnapshot): string {
  // FNV-1a over the snapshot identity: a NEW snapshot (new capture time or
  // different contents) gets a new sentinel, so a deliberate fresh mount can
  // still hydrate while reloads of the same mount are skipped.
  let hash: number = 0x811C9DC5;
  const basis: string = snapshot.origin + '|' + snapshot.capturedAt.toString()
    + '|' + snapshot.localStorage.length.toString()
    + '|' + snapshot.sessionStorage.length.toString();
  for (let i = 0; i < basis.length; i++) {
    hash = hash ^ (basis.charCodeAt(i) & 0xFF);
    hash = Math.imul(hash, 0x01000193) >>> 0;
  }
  return '__muse_storage_restored_' + (hash >>> 0).toString(16);
}

/**
 * Pure helper: builds the document-start storage replay script for a
 * snapshot. Guards `location.origin` and replays every entry inside
 * try/catch so hostile keys/values can never break the page.
 *
 * The replay is ONE-SHOT per mount: after hydrating localStorage /
 * sessionStorage the script stores a per-snapshot sentinel in sessionStorage
 * and every subsequent document (reload / navigation) returns immediately.
 */
export function buildStorageRestoreScript(snapshot: StorageSnapshot): string {
  const origin: string = escapeJsStringLiteral(snapshot.origin);
  const guardKey: string = escapeJsStringLiteral(buildStorageRestoreGuardKey(snapshot));
  let items: string = '';
  let count: number = 0;
  for (let i = 0; i < snapshot.localStorage.length; i++) {
    const e: StorageEntry = snapshot.localStorage[i];
    items = items + 'L[' + count.toString() + ']=["'
      + escapeJsStringLiteral(e.key) + '","' + escapeJsStringLiteral(e.value) + '"];';
    count++;
  }
  let scount: number = 0;
  for (let i = 0; i < snapshot.sessionStorage.length; i++) {
    const e: StorageEntry = snapshot.sessionStorage[i];
    items = items + 'S[' + scount.toString() + ']=["'
      + escapeJsStringLiteral(e.key) + '","' + escapeJsStringLiteral(e.value) + '"];';
    scount++;
  }
  return '(function(){'
    + 'try{'
    + 'var ORIGIN=\'' + origin + '\';'
    + 'if(ORIGIN!==""&&window.location.origin!==ORIGIN){return;}'
    + 'var GUARD=\'' + guardKey + '\';'
    // One-shot guard: a reload/navigation of the same mount must never
    // overwrite tokens the page refreshed after the first hydration.
    + 'try{if(window.sessionStorage&&window.sessionStorage.getItem(GUARD)==="1"){return;}}catch(_e){}'
    + 'var L=[];var S=[];'
    + items
    + 'function replay(store,list){'
    + 'try{for(var i=0;i<list.length;i++){try{store.setItem(list[i][0],list[i][1]);}catch(e){}}}catch(e){}'
    + '}'
    + 'try{replay(window.localStorage,L);}catch(e){}'
    + 'try{replay(window.sessionStorage,S);}catch(e){}'
    // Set the sentinel AFTER the replay (the snapshot may itself contain a
    // key named like the guard; ours must win).
    + 'try{if(window.sessionStorage){window.sessionStorage.setItem(GUARD,"1");}}catch(e){}'
    + '}catch(e){}'
    + '})();';
}

/** Poll cadence for the page-context purge completion flag (P1-APP-1). */
export const PURGE_POLL_INTERVAL_MS: number = 80;
/**
 * Hard cap for awaiting the purge on a ChatGPT document. P1-1: a timeout
 * fails the wipe closed (the switch is aborted); it never certifies a clean
 * jar.
 */
export const PURGE_POLL_TIMEOUT_MS: number = 2500;
/**
 * Page-context watchdog for the injected purge script. It deliberately
 * exceeds `PURGE_POLL_TIMEOUT_MS` (2500 ms) so a store that hangs is reported
 * by the native poll timing out. When the watchdog fires it publishes
 * `'timeout'`, never `'done'`, so a slow poll that only observes the
 * sentinel after 4 s still fails closed.
 */
export const PURGE_JS_WATCHDOG_MS: number = 4000;
/**
 * Cap for `WebStorage.getOrigins`, so a listing that never settles cannot
 * stall an account switch. A timeout fails the wipe closed.
 */
export const NATIVE_ORIGIN_LIST_TIMEOUT_MS: number = 2000;
/**
 * First-party origins the native backstop also deletes when
 * `WebStorage.getOrigins` does not list them. ArkWeb does not document that
 * an origin holding only IndexedDB or CacheStorage is listed, so these
 * deletions are best effort. A listed first-party origin that cannot be
 * deleted always fails the wipe closed.
 */
export const CHATGPT_STORAGE_ORIGINS: Array<string> = ['https://chatgpt.com', 'https://auth.openai.com'];

/** Default token source when the caller does not supply one. */
function newPurgeToken(): string {
  return 'p' + Date.now().toString(36) + '-' + Math.floor(Math.random() * 1679616).toString(36);
}

/**
 * Pure helper: builds the async purge script for the two browser stores that
 * `WebStorage.deleteAllData` / cookie clearing do NOT touch — CacheStorage
 * (`caches`) and IndexedDB.
 *
 * The script resolves (never rejects, never throws) with a small JSON count
 * report: `{"caches":N,"dbs":N,"localStorage":bool,"sessionStorage":bool,
 * "origin":"<location.origin>"}`. ArkWeb's `runJavaScript` does not await
 * that Promise (it can hand back `'{}'`), so the native side never trusts the
 * report. The document origin is checked synchronously by
 * `buildGuardedPurgeScript` instead.
 *
 * P1-APP-1: the script publishes a unique completion key
 * (`window['__musePurge_<token>']`) that starts as `'pending'` and flips to
 * `'done'` once `indexedDB.databases()` + `caches.keys()` have settled.
 * `sanitizeWebSandbox()` polls that key before remounting the renderer, so
 * pending deletes are not aborted by the mount-key change.
 *
 * P1-1: a 4 s watchdog settles the Promise if a store hangs, but publishes
 * `'timeout'`, and a script that cannot start publishes `'failed'`. Neither
 * state is `'done'`, so an incomplete purge always fails the wipe closed.
 *
 * Note: `indexedDB.databases()` is Chromium-only (ArkWeb is Chromium based);
 * when unavailable the database enumeration is skipped and reported as 0.
 */
export function buildIndexedDbAndCachePurgeScript(token?: string): string {
  const rawToken: string = (token !== undefined && token.length > 0) ? token : newPurgeToken();
  const safeToken: string = escapeJsStringLiteral(rawToken);
  return '(function(){'
    + 'var KEY="__musePurge_' + safeToken + '";'
    + 'try{window[KEY]="pending";}catch(e){}'
    + 'try{'
    + 'return new Promise(function(resolve){'
    + 'var DONE=false,CACHES=0,DBS=0,LS=false,SS=false;'
    // P1-4: capture the document origin this purge actually ran on. Wrapped
    // in its own try/catch so an opaque origin can never break the wipe.
    + 'var ORIGIN="";try{ORIGIN=String(window.location.origin||"");}catch(e){ORIGIN="";}'
    + 'var timer=null;'
    + 'function finish(timedOut){'
    + 'if(DONE){return;}DONE=true;'
    + 'try{if(timer!==null){clearTimeout(timer);}}catch(e){}'
    // P1-1: only a fully settled purge may report "done".
    + 'try{window[KEY]=timedOut?"timeout":"done";}catch(e){}'
    + 'try{resolve(JSON.stringify({caches:CACHES,dbs:DBS,localStorage:LS,sessionStorage:SS,origin:ORIGIN}));}'
    + 'catch(e){resolve("{}");}'
    + '}'
    + 'var pending=1;'
    + 'function step(){pending--;if(pending<=0){finish(false);}}'
    + 'try{timer=setTimeout(function(){finish(true);},' + PURGE_JS_WATCHDOG_MS.toString() + ');}catch(e){timer=null;}'
    // CacheStorage: delete every named cache.
    + 'try{'
    + 'if(window.caches&&typeof window.caches.keys==="function"){'
    + 'pending++;'
    + 'window.caches.keys().then(function(keys){'
    + 'keys=keys||[];var waits=[];'
    + 'for(var i=0;i<keys.length;i++){(function(k){'
    + 'waits.push(window.caches.delete(k).then(function(ok){if(ok){CACHES++;}},function(){}));'
    + '})(keys[i]);}'
    + 'if(waits.length===0){step();}else{Promise.all(waits).then(step,step);}'
    + '},step);'
    + '}'
    + '}catch(e){}'
    // IndexedDB: enumerate databases (Chromium) and delete each one.
    + 'try{'
    + 'if(window.indexedDB&&typeof window.indexedDB.databases==="function"){'
    + 'pending++;'
    + 'window.indexedDB.databases().then(function(dbs){'
    + 'dbs=dbs||[];var waits=[];'
    + 'for(var i=0;i<dbs.length;i++){(function(name){'
    + 'if(!name){return;}'
    + 'waits.push(new Promise(function(res){'
    + 'try{var req=window.indexedDB.deleteDatabase(name);'
    + 'if(!req){res();return;}'
    + 'req.onsuccess=function(){DBS++;res();};'
    + 'req.onerror=function(){res();};'
    + 'req.onblocked=function(){res();};'
    + '}catch(e){res();}'
    + '}));'
    + '})(dbs[i]&&dbs[i].name);}'
    + 'if(waits.length===0){step();}else{Promise.all(waits).then(step,step);}'
    + '},step);'
    + '}'
    + '}catch(e){}'
    // Defensive WebStorage wipe (WebStorage.deleteAllData is authoritative,
    // but a page can repopulate between calls).
    + 'try{window.localStorage.clear();LS=true;}catch(e){}'
    + 'try{window.sessionStorage.clear();SS=true;}catch(e){}'
    + 'step();'
    + '});'
    + '}catch(e){'
    + 'try{window[KEY]="failed";}catch(e2){}'
    + 'return JSON.stringify({caches:0,dbs:0,localStorage:false,sessionStorage:false,origin:""});'
    + '}'
    + '})();';
}

/**
 * Pure helper: synchronous probe of the current document's
 * `location.origin`. Unlike the purge Promise, a plain string result is
 * returned reliably by `runJavaScript`.
 */
export function buildDocumentOriginProbeScript(): string {
  return '(function(){try{return String(window.location.origin||"");}catch(e){return "";}})();';
}

/**
 * Pure helper: starts the purge only if the document is still on `origin`.
 * The check and the purge start run in the same JS task, so a navigation
 * between the origin probe and this script cannot redirect the purge to
 * another document. Returns `"started"` or `"wrong-origin"` synchronously.
 */
export function buildGuardedPurgeScript(origin: string, token: string): string {
  return '(function(){'
    + 'try{if(String(window.location.origin)!==' + JSON.stringify(origin) + '){return "wrong-origin";}}'
    + 'catch(e){return "wrong-origin";};'
    + buildIndexedDbAndCachePurgeScript(token)
    + 'return "started";'
    + '})();';
}

/**
 * True only when the purge runs on a ChatGPT document, the only place where
 * page JS can reach the account's IndexedDB/CacheStorage. P1-1: about:blank
 * (`'null'`), a torn-down renderer or a missing controller (`''`), and
 * third-party origins are NOT covered, and the wipe fails closed.
 */
export function isPurgeOriginCovered(origin: string): boolean {
  return isAllowedChatGptHost(origin);
}

/**
 * Pure helper: reads the purge completion sentinel published by
 * `buildIndexedDbAndCachePurgeScript(token)`. Returns `'pending'`, `'done'`
 * or `''` (page gone / key never created).
 */
export function buildPurgeCompletionPollScript(token: string): string {
  const safeToken: string = escapeJsStringLiteral(token);
  return '(function(){try{return String(window["__musePurge_' + safeToken + '"]||"");}'
    + 'catch(e){return "";}})();';
}

/**
 * Session isolation engine. One ArkWeb profile per app means accounts take
 * turns: capture the outgoing session, wipe the sandbox, restore the
 * incoming session.
 */
export class SessionIsolator implements ISessionIsolator {
  private repo: IProfileRepository;
  private logger: ILogger;
  /**
   * Iter 44B: the ONLY path to ArkWeb cookie/storage APIs. Production uses the
   * real `ArkWebSandboxOps`; tests inject an in-memory mock so an on-device
   * test run can never mutate the live user's real jar.
   */
  private ops: WebSandboxOps;
  /**
   * Iter 51: a second concurrent wipe is never legitimate — two overlapping
   * capture → wipe → restore pipelines would interleave cookie mutations on
   * the single shared jar. A re-entrant call fails closed instead.
   */
  private sanitizeInFlight: boolean = false;
  private restoreHealthy: boolean = false;

  /** Partial/decryption failures must never certify a crash-safe clean jar. */
  isLastRestoreHealthy(): boolean {
    return this.restoreHealthy;
  }

  constructor(repo: IProfileRepository, logger: ILogger, ops?: WebSandboxOps) {
    this.repo = repo;
    this.logger = logger;
    this.ops = ops !== undefined ? ops : new ArkWebSandboxOps();
  }

  async captureActiveProfile(
    profileId: string,
    activeUrl: string,
    runJs: (script: string) => Promise<string>,
    hasCompletedGptLoad: boolean = false,
    requireDurable: boolean = false
  ): Promise<ProfileVaultPayload> {
    // 1. Full cookie dump (API 23+): includes HttpOnly/Secure/SameSite.
    let cookies: Array<CookieRecord> = [];
    try {
      const rawCookies: Array<webview.WebHttpCookie> =
        await this.ops.fetchAllCookies(false);
      cookies = SessionIsolator.mapWebCookies(rawCookies);
    } catch (err) {
      this.logger.error(TAG, 'fetchAllCookies failed: ' + JSON.stringify(err));
      if (requireDurable) { throw new Error('无法完整保存所选账号的会话'); }
    }
    // 2. Storage snapshot via injected JS (graceful on blank/error pages).
    let snapshot: StorageSnapshot = {
      origin: '',
      localStorage: [],
      sessionStorage: [],
      capturedAt: Date.now()
    };
    try {
      const raw: string = await runJs(buildStorageCaptureJs());
      snapshot = parseStorageCaptureJson(raw);
    } catch (err) {
      this.logger.warn(TAG, 'storage capture failed: ' + JSON.stringify(err));
      if (requireDurable) { throw new Error('无法完整保存所选账号的会话'); }
    }
    if (requireDurable && hasCompletedGptLoad && !isAllowedChatGptHost(snapshot.origin)) {
      throw new Error('当前网页会话尚未可靠保存');
    }
    // Iter 44B P0 vault-overwrite shield: never replace a healthy stored
    // session with an empty/aborted capture. The stored payload is loaded
    // here so the count is authoritative (the index count can lag).
    let existing: ProfileVaultPayload | null = null;
    let vaultReadFailed: boolean = false;
    try {
      existing = await this.repo.loadVault(profileId);
    } catch (err) {
      vaultReadFailed = true;
      this.logger.warn(TAG, 'vault read failed before capture guard');
    }
    const payload: ProfileVaultPayload = {
      profileId: profileId,
      cookies: cookies,
      storage: sanitizeStorageSnapshot(snapshot),
      lastUrl: activeUrl,
      savedAt: Date.now()
    };
    if (vaultReadFailed && (!hasCompletedGptLoad || cookies.length < AUTHENTICATED_VAULT_COOKIE_THRESHOLD)) {
      this.logger.warn(TAG, 'vault overwrite blocked after read failure profile=' + profileId
        + ' captured=' + cookies.length.toString()
        + ' gptLoaded=' + (hasCompletedGptLoad ? '1' : '0'));
      if (requireDurable) { throw new Error('无法完整保存所选账号的会话'); }
      return payload;
    }
    // Runtime-shape guard: a corrupt vault must never crash the count read.
    const storedCount: number = (existing !== null && Array.isArray(existing.cookies))
      ? existing.cookies.length : 0;
    if (existing !== null
      && shouldSkipSuspiciousEmptyVaultOverwrite(storedCount, cookies.length, hasCompletedGptLoad)) {
      // Preserve the existing authenticated vault; counts only, never values.
      this.logger.warn(TAG, 'vault overwrite blocked profile=' + profileId
        + ' stored=' + storedCount.toString()
        + ' captured=' + cookies.length.toString()
        + ' gptLoaded=' + (hasCompletedGptLoad ? '1' : '0'));
      return existing;
    }
    // Iter 51: persisting the vault is best-effort at the CAPTURE boundary.
    // A HUKS / disk failure here must never abort an account switch with an
    // uncaught rejection — the sandbox wipe that follows is still correct.
    try {
      await this.repo.saveVault(profileId, payload);
    } catch (err) {
      this.logger.error(TAG, 'saveVault failed during capture: ' + JSON.stringify(err));
      if (requireDurable) { throw new Error('无法完整保存所选账号的会话'); }
    }
    this.logger.info(TAG, 'captured profile ' + profileId
      + ' cookies=' + cookies.length.toString()
      + ' ls=' + payload.storage.localStorage.length.toString()
      + ' ss=' + payload.storage.sessionStorage.length.toString());
    return payload;
  }

  private static mapWebCookies(raw: Array<webview.WebHttpCookie>): Array<CookieRecord> {
    const out: Array<CookieRecord> = [];
    if (raw === null || raw === undefined || !Array.isArray(raw)) {
      return out;
    }
    for (let i = 0; i < raw.length && i < MAX_VAULT_COOKIES; i++) {
      const c: webview.WebHttpCookie = raw[i];
      if (c === null || c === undefined) {
        continue;
      }
      // Runtime-shape defensiveness: a native field can be missing on older
      // engines, and `formatCookieForRestore` must never see undefined.
      const rec: CookieRecord = {
        name: safeString(c.name, ''),
        value: safeString(c.value, ''),
        domain: safeString(c.domain, ''),
        path: safeString(c.path, ''),
        expiresDate: safeString(c.expiresDate, ''),
        isSessionCookie: safeBoolean(c.isSessionCookie, true),
        isHttpOnly: safeBoolean(c.isHttpOnly, false),
        isSecure: safeBoolean(c.isSecure, true),
        samesitePolicy: safeNumber(c.samesitePolicy, 1)
      };
      const sanitized: CookieRecord | null = sanitizeCookieRecord(rec);
      if (sanitized !== null) {
        out.push(sanitized);
      }
    }
    return out;
  }

  /**
   * Wipes the single ArkWeb browser profile before switching accounts.
   *
   * `runJs` is optional only for backward compatibility: when provided (the
   * Pass 4 wiring injects the live WebviewController), the async IndexedDB /
   * CacheStorage purge runs FIRST while the old page is still alive. Because
   * `runJavaScript` does not await the returned Promise, the purge publishes
   * a completion sentinel that is polled here (80 ms cadence, 2.5 s cap) so
   * the remount that follows cannot abort deletes that are still pending
   * (P1-APP-1).
   *
   * P1-1 fail closed: with `runJs`, the purge must start on a ChatGPT
   * document and report `'done'`. about:blank, an opaque or third-party
   * origin, a missing page, a start failure or a timeout returns `false`
   * BEFORE any cookie is touched, so the outgoing account keeps its session
   * and the switch is aborted. The native backstop
   * (`WebStorage.deleteOrigin` for first-party origins) then runs on every
   * path, and a failure there also returns `false`.
   *
   * `onBeforeWipe` is an optional Iter 44B hook: the production coordinator
   * uses it to persist the clean-jar marker as `clean:false` the instant the
   * wipe begins, so a crash mid-wipe can never leave a "clean" marker over an
   * emptied jar.
   */
  async sanitizeWebSandbox(clearCacheFn?: () => void | boolean,
    runJs?: (script: string) => Promise<string>,
    onBeforeWipe?: () => void): Promise<boolean> {
    // Iter 51: overlapping wipes on the ONE shared jar must never interleave.
    // The second caller fails closed (the first wipe's result is the truth).
    if (this.sanitizeInFlight) {
      this.logger.warn(TAG, 'sanitizeWebSandbox re-entered; refusing concurrent wipe');
      return false;
    }
    this.sanitizeInFlight = true;
    try {
      return await this.sanitizeWebSandboxInner(clearCacheFn, runJs, onBeforeWipe);
    } finally {
      this.sanitizeInFlight = false;
    }
  }

  private async sanitizeWebSandboxInner(clearCacheFn?: () => void | boolean,
    runJs?: (script: string) => Promise<string>,
    onBeforeWipe?: () => void): Promise<boolean> {
    // Iter 44B P0: mark the jar dirty BEFORE touching it. The callback is
    // best-effort (a persistence throw must not block the wipe) and carries
    // no cookie data.
    if (onBeforeWipe !== null && onBeforeWipe !== undefined) {
      try {
        onBeforeWipe();
      } catch (err) {
        this.logger.warn(TAG, 'pre-wipe dirty callback failed');
      }
    }
    if (runJs !== null && runJs !== undefined && !await this.purgePageStorage(runJs)) {
      return false;
    }
    // P1-1 native backstop: list the origins before any deletion so a listed
    // first-party origin can be verified, then delete them ahead of
    // deleteAllData (which could otherwise remove the entry first).
    const storedOrigins: Array<string> | null = await this.listStorageOriginsBounded();
    if (storedOrigins === null) {
      this.logger.error(TAG, 'sanitize rejected stage=native_origin_list reason=unavailable');
      return false;
    }
    try {
      if (!this.deleteFirstPartyOrigins(storedOrigins)) {
        return false;
      }
      this.ops.clearAllCookiesSync(false);
      this.ops.clearSessionCookieSync();
      this.ops.deleteAllStorageData(false);
      this.ops.deleteHttpAuthCredentials();
      if (clearCacheFn !== null && clearCacheFn !== undefined) {
        // Fail closed: a cache wipe that reports failure (or throws) must
        // abort the switch. Otherwise cached M1 HTTP responses stay readable
        // by M2 even though cookies and WebStorage were cleared. A legacy
        // void return counts as success; only an explicit `false` fails.
        // Iter 51: a THROWING clearCacheFn is caught by this outer catch and
        // returns false, exactly like an explicit `false` report.
        let cacheCleared: boolean = true;
        try {
          cacheCleared = clearCacheFn() !== false;
        } catch (cacheErr) {
          this.logger.error(TAG, 'cache wipe threw; aborting sanitize');
          return false;
        }
        if (cacheCleared === false) {
          this.logger.error(TAG, 'cache wipe reported failure; aborting sanitize');
          return false;
        }
      }
      this.ops.saveCookieSync();
    } catch (err) {
      this.logger.error(TAG, 'sanitizeWebSandbox failed: ' + JSON.stringify(err));
      return false;
    }
    const residual: boolean = this.hasResidualCookies();
    if (residual) {
      this.logger.warn(TAG, 'residual cookies remain after sanitize');
    }
    return !residual;
  }

  /**
   * Iter 51: the residual-cookie probe is itself a native cookie-jar call.
   * A throw there (engine busy / jar torn down by an incognito transition)
   * must never escape `sanitizeWebSandbox` as an uncaught exception; it is
   * treated as "residual" so the switch fails closed.
   */
  private hasResidualCookies(): boolean {
    try {
      return this.ops.existCookie(false);
    } catch (err) {
      this.logger.warn(TAG, 'residual cookie probe failed');
      return true;
    }
  }

  /**
   * P1-1: runs the IndexedDB/CacheStorage purge on the live document and
   * returns true only when it started on a ChatGPT origin and reported
   * `'done'`. Never throws; every other outcome returns false.
   */
  private async purgePageStorage(runJs: (script: string) => Promise<string>): Promise<boolean> {
    try {
      const origin: string = SessionIsolator.normalizePollResult(
        await runJs(buildDocumentOriginProbeScript()));
      if (!isPurgeOriginCovered(origin)) {
        this.logger.warn(TAG, 'sanitize rejected stage=page_context_purge reason=uncovered_origin origin='
          + this.describeOrigin(origin));
        return false;
      }
      const token: string = newPurgeToken();
      const started: string = SessionIsolator.normalizePollResult(
        await runJs(buildGuardedPurgeScript(origin, token)));
      if (started !== 'started') {
        this.logger.warn(TAG, 'sanitize rejected stage=page_context_purge reason=not_started');
        return false;
      }
      if (!await this.awaitPurgeCompletion(runJs, token)) {
        this.logger.warn(TAG, 'sanitize rejected stage=page_context_purge_completion reason=not_confirmed');
        return false;
      }
      this.logger.info(TAG, 'storage purge confirmed origin=' + this.describeOrigin(origin));
      return true;
    } catch (err) {
      this.logger.warn(TAG, 'sanitize rejected stage=page_context_purge reason=script_failed');
      return false;
    }
  }

  /**
   * `WebStorage.getOrigins` bounded by `NATIVE_ORIGIN_LIST_TIMEOUT_MS`.
   * Returns null on failure or timeout so the caller fails closed.
   */
  private async listStorageOriginsBounded(): Promise<Array<string> | null> {
    let timer: number = -1;
    const timeout: Promise<Array<string> | null> = new Promise<Array<string> | null>(
      (resolve: (value: Array<string> | null) => void): void => {
        timer = setTimeout((): void => {
          resolve(null);
        }, NATIVE_ORIGIN_LIST_TIMEOUT_MS);
      });
    try {
      const listing: Promise<Array<string> | null> = this.ops.listStorageOrigins();
      const racers: Array<Promise<Array<string> | null>> = [listing, timeout];
      const listed: Array<string> | null = await Promise.race(racers);
      return Array.isArray(listed) ? listed : null;
    } catch (err) {
      return null;
    } finally {
      clearTimeout(timer);
    }
  }

  /**
   * Deletes every listed first-party origin; any failure returns false. The
   * known ChatGPT origins that are not listed are deleted best effort,
   * because an origin with nothing stored may be rejected as invalid.
   */
  private deleteFirstPartyOrigins(listed: Array<string>): boolean {
    const deleted: Array<string> = [];
    for (const origin of listed) {
      if (typeof origin !== 'string' || !isAllowedChatGptHost(origin) || deleted.indexOf(origin) >= 0) {
        continue;
      }
      try {
        this.ops.deleteOriginStorage(origin);
      } catch (err) {
        this.logger.error(TAG, 'sanitize rejected stage=native_origin_delete reason=delete_failed origin='
          + this.describeOrigin(origin));
        return false;
      }
      deleted.push(origin);
    }
    for (const known of CHATGPT_STORAGE_ORIGINS) {
      if (deleted.indexOf(known) >= 0 || deleted.indexOf(known + '/') >= 0) {
        continue;
      }
      try {
        this.ops.deleteOriginStorage(known);
      } catch (err) {
        // Unlisted origin: nothing stored there, or ArkWeb rejects it as invalid.
      }
    }
    return true;
  }

  /**
   * Polls the page-context purge completion sentinel until it flips to
   * `'done'` or the timeout expires. A `'timeout'` or `'failed'` sentinel
   * returns false at once. Never throws and never blocks forever.
   */
  private async awaitPurgeCompletion(runJs: (script: string) => Promise<string>,
    token: string): Promise<boolean> {
    const pollScript: string = buildPurgeCompletionPollScript(token);
    const deadlineMs: number = Date.now() + PURGE_POLL_TIMEOUT_MS;
    while (Date.now() < deadlineMs) {
      let state: string = '';
      try {
        state = await runJs(pollScript);
      } catch (err) {
        return false;
      }
      const normalized: string = SessionIsolator.normalizePollResult(state);
      if (normalized === 'done') {
        return true;
      }
      if (normalized === 'timeout' || normalized === 'failed') {
        return false;
      }
      await SessionIsolator.sleep(PURGE_POLL_INTERVAL_MS);
    }
    this.logger.warn(TAG, 'storage purge completion timed out; aborting sanitize');
    return false;
  }

  /** Strips the quotes runJavaScript may wrap around a string result. */
  private static normalizePollResult(raw: string): string {
    if (raw === null || raw === undefined) {
      return '';
    }
    let text: string = raw.trim();
    if (text.length >= 2 && text.charAt(0) === '"'
      && text.charAt(text.length - 1) === '"') {
      try {
        text = JSON.parse(text) as string;
      } catch (err) {
        // Keep the raw text when it is not a JSON string literal.
      }
    }
    return text;
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, ms);
    });
  }

  /**
   * Host-only description of a purge origin for logs: never the full URL,
   * query or credentials. Opaque/blank origins are named literally.
   */
  private describeOrigin(origin: string): string {
    if (origin.length === 0) {
      return '<unknown>';
    }
    if (origin === 'null') {
      return '<opaque>';
    }
    if (origin === 'about:blank') {
      return 'about:blank';
    }
    if (!isAllowedChatGptHost(origin)) {
      return '<non-chatgpt>';
    }
    const rest: string = origin.substring('https://'.length);
    const slash: number = rest.indexOf('/');
    return slash >= 0 ? rest.substring(0, slash) : rest;
  }

  async restoreProfileSession(profileId: string): Promise<ProfileVaultPayload | null> {
    this.restoreHealthy = false;
    let loaded: ProfileVaultPayload | null = null;
    try {
      loaded = await this.repo.loadVault(profileId);
    } catch (err) {
      // A HUKS decrypt / IO failure must degrade to a fresh session, never
      // throw into the account-switch flow (which would abort mid-restore).
      this.logger.error(TAG, 'vault load failed during restore: ' + JSON.stringify(err));
      return null;
    }
    const payload: ProfileVaultPayload | null = sanitizeVaultPayload(loaded, profileId);
    if (payload === null) {
      // CRITICAL SESSION PRESERVATION: a missing vault (first boot of the
      // default GPT 1 profile) is NEVER a reason to wipe. The live ArkWeb jar
      // already holds the user's ChatGPT login, so return null and leave
      // cookies/localStorage exactly as they are — the live session becomes
      // this profile's active session.
      this.restoreHealthy = loaded === null;
      this.logger.info(TAG, 'no vault for profile ' + profileId + ' (fresh session)');
      return null;
    }
    // P2-14: ONE malformed cookie (bad domain / rejected attribute) must never
    // abort restoring the rest of the account's cookies. Each config call is
    // isolated; failures are counted and logged numerically (never values).
    let failures: number = 0;
    let skipped: number = 0;
    for (let i = 0; i < payload.cookies.length; i++) {
      const item: FormattedCookie = formatCookieForRestore(payload.cookies[i]);
      if (item.header.length === 0 || item.url.length === 0) {
        // sanitizeCookieRecord rejected the record before it reached native.
        skipped++;
        continue;
      }
      try {
        // (url, header, incognito=false, includeHttpOnly=true) — API 14+ overload.
        this.ops.configCookieSync(item.url, item.header, false, true);
      } catch (err) {
        failures++;
      }
    }
    // ALWAYS persist whatever was accepted, even after per-cookie failures.
    let persisted: boolean = false;
    try {
      this.ops.saveCookieSync();
      persisted = true;
    } catch (err) {
      this.logger.error(TAG, 'cookie save failed after restore');
    }
    if (failures > 0 || skipped > 0) {
      this.logger.warn(TAG, 'cookie restore: ' + failures.toString() + ' rejected, '
        + skipped.toString() + ' malformed of '
        + payload.cookies.length.toString() + ' cookies');
    }
    this.logger.info(TAG, 'restored profile ' + profileId
      + ' cookies=' + payload.cookies.length.toString());
    this.restoreHealthy = persisted && failures === 0 && skipped === 0;
    return payload;
  }

  buildStorageRestoreScript(snapshot: StorageSnapshot): string {
    return buildStorageRestoreScript(snapshot);
  }
}
