/**
 * SessionIsolator.ets — Phase 1B atomic capture → sanitize → restore engine
 * over ArkWeb's application-global cookie jar / storage.
 *
 * ArkWeb exposes exactly ONE persistent browser profile per app (no
 * partitions on API 26 — see _refs/analysis-arkweb-sdk26.md §0/§6), so
 * per-account isolation is built as a logical switch:
 *   capture  — fetchAllCookies(false) full dump + JS storage snapshot
 *   sanitize — [optional JS] CacheStorage + IndexedDB purge, then
 *              clearAllCookiesSync + clearSessionCookieSync +
 *              WebStorage.deleteAllData + WebDataBase.deleteHttpAuthCredentials
 *              + cache wipe + saveCookieSync
 *   restore  — configCookieSync per cookie (with HttpOnly) + storage replay
 *              script injected on document start
 */

import { webview } from '@kit.ArkWeb';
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
}

/**
 * Production `WebSandboxOps`: forwards 1:1 to `@kit.ArkWeb`. Never used by
 * tests; a mock must be injected there so a device test can never wipe the
 * live app's jar.
 */
export class ArkWebSandboxOps implements WebSandboxOps {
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
  let domain: string = c.domain.trim();
  if (domain.length === 0) {
    domain = 'localhost';
  }
  let path: string = c.path.trim();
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
  const isHostPrefixed: boolean = c.name.startsWith('__Host-');
  let header: string = c.name + '=' + c.value;
  if (domain.startsWith('.') && !isHostPrefixed) {
    header = header + '; Domain=' + domain;
  }
  header = header + '; Path=' + path;
  if (!c.isSessionCookie && c.expiresDate.length > 0) {
    header = header + '; Expires=' + c.expiresDate;
  }
  if (c.isSecure) {
    header = header + '; Secure';
  } else if (c.samesitePolicy === 0) {
    // SameSite=None is invalid without Secure; force it.
    header = header + '; Secure';
  }
  if (c.isHttpOnly) {
    header = header + '; HttpOnly';
  }
  // samesitePolicy: 0 = NONE, 1 = LAX, 2 = STRICT (WebHttpCookieSameSitePolicy)
  if (c.samesitePolicy === 0) {
    header = header + '; SameSite=None';
  } else if (c.samesitePolicy === 2) {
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
      for (let i = 0; i < parsed.localStorage.length; i++) {
        const e: StorageEntry | undefined = parsed.localStorage[i];
        if (e !== undefined && typeof e.key === 'string') {
          const safe: StorageEntry = {
            key: e.key,
            value: typeof e.value === 'string' ? e.value : ''
          };
          entriesL.push(safe);
        }
      }
    }
    if (parsed.sessionStorage) {
      for (let i = 0; i < parsed.sessionStorage.length; i++) {
        const e: StorageEntry | undefined = parsed.sessionStorage[i];
        if (e !== undefined && typeof e.key === 'string') {
          const safe: StorageEntry = {
            key: e.key,
            value: typeof e.value === 'string' ? e.value : ''
          };
          entriesS.push(safe);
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
/** Hard cap for awaiting the purge; the switch continues on timeout. */
export const PURGE_POLL_TIMEOUT_MS: number = 2500;
/**
 * Page-context watchdog for the injected purge script. It deliberately
 * exceeds `PURGE_POLL_TIMEOUT_MS` (2500 ms): the sentinel must flip to
 * `'done'` on its own BEFORE the native poll gives up, otherwise the poll
 * would report a timeout on every switch and possibly remount while a slow
 * `deleteDatabase()` is still settling. The extra 1.5 s is margin for a
 * blocked IndexedDB delete.
 */
export const PURGE_JS_WATCHDOG_MS: number = 4000;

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
 * "origin":"<location.origin>"}`. The `origin` field lets the native side
 * prove WHICH document the purge ran on (P1-4): a purge executed on a
 * non-ChatGPT / non-blank origin means the page-context half of the wipe may
 * not have covered the account's storage. A 4 s watchdog resolves with
 * partial counts if a store hangs, so an account switch can never deadlock
 * on a blocked IndexedDB delete.
 *
 * P1-APP-1: `runJavaScript` does NOT await a returned Promise, so the native
 * side cannot know when the deletes actually finished. The script publishes
 * a unique completion key (`window['__musePurge_<token>']`) that flips from
 * `'pending'` to `'done'` once `indexedDB.databases()` + `caches.keys()` have
 * settled (or the watchdog fires). `sanitizeWebSandbox()` polls that key
 * before remounting the renderer, so pending deletes are not aborted by the
 * mount-key change.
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
    + 'function finish(){'
    + 'if(DONE){return;}DONE=true;'
    + 'try{if(timer!==null){clearTimeout(timer);}}catch(e){}'
    + 'try{window[KEY]="done";}catch(e){}'
    + 'try{resolve(JSON.stringify({caches:CACHES,dbs:DBS,localStorage:LS,sessionStorage:SS,origin:ORIGIN}));}'
    + 'catch(e){resolve("{}");}'
    + '}'
    + 'var pending=1;'
    + 'function step(){pending--;if(pending<=0){finish();}}'
    + 'try{timer=setTimeout(finish,' + PURGE_JS_WATCHDOG_MS.toString() + ');}catch(e){timer=null;}'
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
    + 'try{window[KEY]="done";}catch(e2){}'
    + 'return JSON.stringify({caches:0,dbs:0,localStorage:false,sessionStorage:false,origin:""});'
    + '}'
    + '})();';
}

/** Parsed page-context purge report (P1-4). */
export interface PurgeReport {
  /** `location.origin` of the document the purge ran on ('' when unknown). */
  origin: string;
  caches: number;
  dbs: number;
}

/**
 * Pure helper: parses the JSON purge report (quoted or not) into a typed
 * PurgeReport. Malformed / empty reports degrade to `origin: ''` so the
 * caller can never be fooled into claiming a verified purge.
 */
export function parsePurgeReport(raw: string): PurgeReport {
  const empty: PurgeReport = { origin: '', caches: 0, dbs: 0 };
  if (raw === null || raw === undefined || raw.length === 0) {
    return empty;
  }
  let text: string = raw.trim();
  if (text.length >= 2 && text.charAt(0) === '"' && text.charAt(text.length - 1) === '"') {
    try {
      text = JSON.parse(text) as string;
    } catch (err) {
      return empty;
    }
  }
  if (text.length === 0 || text.charAt(0) !== '{') {
    return empty;
  }
  try {
    const parsed: PurgeReport = JSON.parse(text) as PurgeReport;
    const origin: string = typeof parsed.origin === 'string' ? parsed.origin : '';
    const caches: number = typeof parsed.caches === 'number' && parsed.caches > 0
      ? Math.floor(parsed.caches) : 0;
    const dbs: number = typeof parsed.dbs === 'number' && parsed.dbs > 0
      ? Math.floor(parsed.dbs) : 0;
    const report: PurgeReport = { origin: origin, caches: caches, dbs: dbs };
    return report;
  } catch (err) {
    return empty;
  }
}

/**
 * True when the purge ran on a document whose storage the wipe is expected to
 * cover: a ChatGPT origin, or an opaque/blank page (`about:blank` reports
 * `'null'`, a torn-down renderer reports `''`). A real third-party origin
 * means the account's IndexedDB/CacheStorage may NOT have been purged.
 */
export function isPurgeOriginCovered(origin: string): boolean {
  if (origin.length === 0 || origin === 'null' || origin === 'about:blank') {
    return true;
  }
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

  constructor(repo: IProfileRepository, logger: ILogger, ops?: WebSandboxOps) {
    this.repo = repo;
    this.logger = logger;
    this.ops = ops !== undefined ? ops : new ArkWebSandboxOps();
  }

  async captureActiveProfile(
    profileId: string,
    activeUrl: string,
    runJs: (script: string) => Promise<string>,
    hasCompletedGptLoad: boolean = false
  ): Promise<ProfileVaultPayload> {
    // 1. Full cookie dump (API 23+): includes HttpOnly/Secure/SameSite.
    let cookies: Array<CookieRecord> = [];
    try {
      const rawCookies: Array<webview.WebHttpCookie> =
        await this.ops.fetchAllCookies(false);
      cookies = SessionIsolator.mapWebCookies(rawCookies);
    } catch (err) {
      this.logger.error(TAG, 'fetchAllCookies failed: ' + JSON.stringify(err));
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
    }
    // Iter 44B P0 vault-overwrite shield: never replace a healthy stored
    // session with an empty/aborted capture. The stored payload is loaded
    // here so the count is authoritative (the index count can lag).
    let existing: ProfileVaultPayload | null = null;
    try {
      existing = await this.repo.loadVault(profileId);
    } catch (err) {
      this.logger.warn(TAG, 'vault read failed before capture guard');
    }
    const storedCount: number = existing !== null ? existing.cookies.length : 0;
    if (existing !== null
      && shouldSkipSuspiciousEmptyVaultOverwrite(storedCount, cookies.length, hasCompletedGptLoad)) {
      // Preserve the existing authenticated vault; counts only, never values.
      this.logger.warn(TAG, 'vault overwrite blocked profile=' + profileId
        + ' stored=' + storedCount.toString()
        + ' captured=' + cookies.length.toString()
        + ' gptLoaded=' + (hasCompletedGptLoad ? '1' : '0'));
      return existing;
    }
    const payload: ProfileVaultPayload = {
      profileId: profileId,
      cookies: cookies,
      storage: snapshot,
      lastUrl: activeUrl,
      savedAt: Date.now()
    };
    await this.repo.saveVault(profileId, payload);
    this.logger.info(TAG, 'captured profile ' + profileId
      + ' cookies=' + cookies.length.toString()
      + ' ls=' + snapshot.localStorage.length.toString()
      + ' ss=' + snapshot.sessionStorage.length.toString());
    return payload;
  }

  private static mapWebCookies(raw: Array<webview.WebHttpCookie>): Array<CookieRecord> {
    const out: Array<CookieRecord> = [];
    for (let i = 0; i < raw.length; i++) {
      const c: webview.WebHttpCookie = raw[i];
      const rec: CookieRecord = {
        name: c.name,
        value: c.value,
        domain: c.domain,
        path: c.path,
        expiresDate: c.expiresDate,
        isSessionCookie: c.isSessionCookie,
        isHttpOnly: c.isHttpOnly,
        isSecure: c.isSecure,
        samesitePolicy: c.samesitePolicy
      };
      out.push(rec);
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
   * (P1-APP-1). A timeout is logged and the native wipe continues.
   *
   * `onBeforeWipe` is an optional Iter 44B hook: the production coordinator
   * uses it to persist the clean-jar marker as `clean:false` the instant the
   * wipe begins, so a crash mid-wipe can never leave a "clean" marker over an
   * emptied jar.
   */
  async sanitizeWebSandbox(clearCacheFn?: () => void | boolean,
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
    if (runJs !== null && runJs !== undefined) {
      const token: string = newPurgeToken();
      try {
        const report: string = await runJs(buildIndexedDbAndCachePurgeScript(token));
        // P1-4: report WHICH origin the page-context purge ran on. The native
        // cookie / WebStorage / cache wipe below runs UNCONDITIONALLY — a
        // non-ChatGPT origin means the page half may have missed the account's
        // IndexedDB/CacheStorage, so it is logged loudly instead of being
        // silently assumed clean. about:blank / opaque origins are expected
        // when a valid account switch happens behind a closed gate.
        const parsed: PurgeReport = parsePurgeReport(report);
        if (!isPurgeOriginCovered(parsed.origin)) {
          this.logger.warn(TAG, 'storage purge ran on a non-ChatGPT origin ('
            + this.describeOrigin(parsed.origin) + '); page-context caches='
            + parsed.caches.toString() + ' dbs=' + parsed.dbs.toString());
        } else {
          this.logger.info(TAG, 'storage purge report: origin=' + this.describeOrigin(parsed.origin)
            + ' caches=' + parsed.caches.toString() + ' dbs=' + parsed.dbs.toString());
        }
        await this.awaitPurgeCompletion(runJs, token);
      } catch (err) {
        // A hostile/broken page must never block the cookie/WebStorage wipe.
        this.logger.warn(TAG, 'storage purge failed: ' + JSON.stringify(err));
      }
    }
    try {
      this.ops.clearAllCookiesSync(false);
      this.ops.clearSessionCookieSync();
      this.ops.deleteAllStorageData(false);
      this.ops.deleteHttpAuthCredentials();
      if (clearCacheFn !== null && clearCacheFn !== undefined) {
        // Fail closed: a cache wipe that reports failure (or throws) must
        // abort the switch. Otherwise cached M1 HTTP responses stay readable
        // by M2 even though cookies and WebStorage were cleared. A legacy
        // void return counts as success; only an explicit `false` fails.
        const cacheCleared: boolean = clearCacheFn() !== false;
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
    const residual: boolean = this.ops.existCookie(false);
    if (residual) {
      this.logger.warn(TAG, 'residual cookies remain after sanitize');
    }
    return !residual;
  }

  /**
   * Polls the page-context purge completion sentinel until it flips to
   * `'done'` or the timeout expires. Never throws and never blocks forever.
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
      await SessionIsolator.sleep(PURGE_POLL_INTERVAL_MS);
    }
    this.logger.warn(TAG, 'storage purge completion timed out; continuing');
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
    const payload: ProfileVaultPayload | null = await this.repo.loadVault(profileId);
    if (payload === null) {
      // CRITICAL SESSION PRESERVATION: a missing vault (first boot of the
      // default GPT 1 profile) is NEVER a reason to wipe. The live ArkWeb jar
      // already holds the user's ChatGPT login, so return null and leave
      // cookies/localStorage exactly as they are — the live session becomes
      // this profile's active session.
      this.logger.info(TAG, 'no vault for profile ' + profileId + ' (fresh session)');
      return null;
    }
    // P2-14: ONE malformed cookie (bad domain / rejected attribute) must never
    // abort restoring the rest of the account's cookies. Each config call is
    // isolated; failures are counted and logged numerically (never values).
    let failures: number = 0;
    for (let i = 0; i < payload.cookies.length; i++) {
      try {
        const item: FormattedCookie = formatCookieForRestore(payload.cookies[i]);
        // (url, header, incognito=false, includeHttpOnly=true) — API 14+ overload.
        this.ops.configCookieSync(item.url, item.header, false, true);
      } catch (err) {
        failures++;
      }
    }
    // ALWAYS persist whatever was accepted, even after per-cookie failures.
    try {
      this.ops.saveCookieSync();
    } catch (err) {
      this.logger.error(TAG, 'cookie save failed after restore');
    }
    if (failures > 0) {
      this.logger.warn(TAG, 'cookie restore: ' + failures.toString() + ' of '
        + payload.cookies.length.toString() + ' cookies rejected');
    }
    this.logger.info(TAG, 'restored profile ' + profileId
      + ' cookies=' + payload.cookies.length.toString());
    return payload;
  }

  buildStorageRestoreScript(snapshot: StorageSnapshot): string {
    return buildStorageRestoreScript(snapshot);
  }
}
