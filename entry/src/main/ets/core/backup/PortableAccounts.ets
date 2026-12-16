/** The encrypted account section contains only user-selected managed profiles. */
import { CookieRecord, ProfileVaultPayload, StorageEntry, StorageSnapshot } from '../../contracts/ProfileContracts';
import { CapsuleApp, canImportAccounts } from './CapsuleAppPolicy';

export type AccountService = 'chatgpt' | 'muse' | 'gemini';

/** Display metadata only. No session is opened while choosing accounts. */
export interface BackupAccountOption {
  id: string;
  name: string;
  service: AccountService;
}

export interface PortableSession extends ProfileVaultPayload {
  additionalStorage?: Array<StorageSnapshot>;
}

export interface PortableAccount {
  service: AccountService;
  id: string;
  name: string;
  accentColor: string;
  isIncognito: boolean;
  session: PortableSession | null;
}

interface AccountSection {
  version: number;
  profiles: Array<PortableAccount>;
}

const BAD_ACCOUNT: string = '备份中的账号或会话与服务不匹配';
const MAX_ACCOUNTS: number = 1024;
const MAX_COOKIES: number = 2000;
const MAX_ENTRIES: number = 5000;

function validId(id: string): boolean {
  return typeof id === 'string' && /^[A-Za-z0-9_-]{1,180}$/.test(id);
}

function belongsTo(host: string, root: string): boolean {
  return host === root || host.endsWith('.' + root);
}

function allowedHost(service: AccountService, host: string, storage: boolean): boolean {
  if (host.length === 0 || host.length > 253) { return false; }
  for (const part of host.split('.')) {
    if (!/^[a-z0-9-]{1,63}$/.test(part) || part.startsWith('-') || part.endsWith('-')) { return false; }
  }
  if (service === 'muse') { return belongsTo(host, 'muse.ai'); }
  if (service === 'gemini') {
    return belongsTo(host, 'gemini.google.com') ||
      (!storage && (host === 'google.com' || host === 'accounts.google.com'));
  }
  return service === 'chatgpt' && (belongsTo(host, 'chatgpt.com') ||
    (!storage && (belongsTo(host, 'openai.com') || belongsTo(host, 'oaistatic.com') ||
      belongsTo(host, 'oaiusercontent.com'))));
}

function ownsCookie(service: AccountService, domain: string): boolean {
  if (typeof domain !== 'string') { return false; }
  return allowedHost(service, (domain.startsWith('.') ? domain.substring(1) : domain).toLowerCase(), false);
}

function safeHeader(value: string): boolean {
  return typeof value === 'string' && value.length <= 8192 && !/[\x00-\x1f\x7f;\u2028\u2029]/.test(value);
}

function checkedCookie(service: AccountService, c: CookieRecord): CookieRecord {
  if (!c || !ownsCookie(service, c.domain) || !safeHeader(c.name) || !c.name ||
    /[\s(),:<>@=\\/"\[\]?{}]/.test(c.name) || !safeHeader(c.value) || !safeHeader(c.path) ||
    !c.path.startsWith('/') || /[\\?#]/.test(c.path) || !safeHeader(c.expiresDate) ||
    typeof c.isSessionCookie !== 'boolean' || typeof c.isHttpOnly !== 'boolean' ||
    typeof c.isSecure !== 'boolean' || !Number.isInteger(c.samesitePolicy) ||
    c.samesitePolicy < 0 || c.samesitePolicy > 2 ||
    ((c.name.startsWith('__Host-') || c.name.startsWith('__Secure-')) && !c.isSecure) ||
    (c.name.startsWith('__Host-') && (c.path !== '/' || c.domain.startsWith('.')))) {
    throw new Error(BAD_ACCOUNT);
  }
  return { name: c.name, value: c.value, domain: c.domain, path: c.path, expiresDate: c.expiresDate,
    isSessionCookie: c.isSessionCookie, isHttpOnly: c.isHttpOnly, isSecure: c.isSecure, samesitePolicy: c.samesitePolicy };
}

function checkedEntries(entries: Array<StorageEntry>): Array<StorageEntry> {
  if (!Array.isArray(entries) || entries.length > MAX_ENTRIES) { throw new Error(BAD_ACCOUNT); }
  const result: Array<StorageEntry> = [];
  const seen: Set<string> = new Set<string>();
  for (const entry of entries) {
    if (!entry || typeof entry.key !== 'string' || !entry.key.length || entry.key.length > 65536 ||
      typeof entry.value !== 'string' || entry.value.length > 1048576 || seen.has(entry.key)) {
      throw new Error(BAD_ACCOUNT);
    }
    seen.add(entry.key);
    result.push({ key: entry.key, value: entry.value });
  }
  return result;
}

function ownsOrigin(service: AccountService, origin: string): boolean {
  return typeof origin === 'string' && origin.startsWith('https://') &&
    allowedHost(service, origin.substring(8), true);
}

function portableSession(service: AccountService, id: string, value: PortableSession,
  exporting: boolean): PortableSession {
  if (!value || value.profileId !== id || !Array.isArray(value.cookies) || value.cookies.length > MAX_COOKIES ||
    !value.storage || !Number.isFinite(value.savedAt) ||
    (value.additionalStorage !== undefined && (!Array.isArray(value.additionalStorage) ||
      value.additionalStorage.length > 64))) { throw new Error(BAD_ACCOUNT); }
  const cookies: Array<CookieRecord> = [];
  for (const cookie of value.cookies) {
    if (exporting && cookie && !ownsCookie(service, cookie.domain)) { continue; }
    cookies.push(checkedCookie(service, cookie));
  }
  const snapshots: Array<StorageSnapshot> = [];
  const origins: Set<string> = new Set<string>();
  for (const item of [value.storage].concat(value.additionalStorage ?? [])) {
    if (!item || typeof item.origin !== 'string' || !Number.isFinite(item.capturedAt)) { throw new Error(BAD_ACCOUNT); }
    if (item.origin === '' && Array.isArray(item.localStorage) && !item.localStorage.length &&
      Array.isArray(item.sessionStorage) && !item.sessionStorage.length) { continue; }
    if (!ownsOrigin(service, item.origin)) {
      if (exporting) { continue; }
      throw new Error(BAD_ACCOUNT);
    }
    if (origins.has(item.origin)) { throw new Error(BAD_ACCOUNT); }
    origins.add(item.origin);
    snapshots.push({ origin: item.origin, localStorage: checkedEntries(item.localStorage),
      sessionStorage: checkedEntries(item.sessionStorage), capturedAt: item.capturedAt });
  }
  const blank: StorageSnapshot = { origin: '', localStorage: [], sessionStorage: [], capturedAt: 0 };
  // Never carry a saved navigation path, query or fragment into another installation.
  const storage: StorageSnapshot = snapshots.length ? snapshots[0] : blank;
  return { profileId: id, cookies: cookies, storage: storage, additionalStorage: snapshots.slice(1),
    lastUrl: storage.origin, savedAt: value.savedAt };
}

export function portableAccountKey(source: CapsuleApp, account: PortableAccount): string {
  if (!account || !validId(account.id) ||
    (account.service !== 'chatgpt' && account.service !== 'gemini' && account.service !== 'muse') ||
    (source !== 'omni' && source !== account.service)) { throw new Error(BAD_ACCOUNT); }
  return source + '/' + account.service + '/' + account.id;
}

function checkedProfiles(source: CapsuleApp, items: Array<PortableAccount>, exporting: boolean): Array<PortableAccount> {
  if (!Array.isArray(items) || !items.length || items.length > MAX_ACCOUNTS) { throw new Error(BAD_ACCOUNT); }
  const result: Array<PortableAccount> = [];
  const seen: Set<string> = new Set<string>();
  for (const item of items) {
    const key: string = portableAccountKey(source, item);
    if (seen.has(key) || item.isIncognito !== false || typeof item.name !== 'string' ||
      !item.name.trim() || item.name.length > 128 || /[\x00-\x1f\x7f]/.test(item.name) ||
      typeof item.accentColor !== 'string' || !/^#(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$/.test(item.accentColor)) {
      throw new Error(BAD_ACCOUNT);
    }
    seen.add(key);
    result.push({ service: item.service, id: item.id, name: item.name.trim(), accentColor: item.accentColor,
      isIncognito: false, session: item.session === null ? null : portableSession(item.service, item.id, item.session, exporting) });
  }
  return result;
}

export function encodePortableAccounts(source: CapsuleApp, selected: Array<PortableAccount>): string {
  const section: AccountSection = { version: 1, profiles: checkedProfiles(source, selected, true) };
  return JSON.stringify(section);
}

export function decodePortableAccounts(source: CapsuleApp, destination: CapsuleApp, raw: string): Array<PortableAccount> {
  if (!canImportAccounts(source, destination)) { return []; }
  let section: AccountSection;
  try { section = JSON.parse(raw) as AccountSection; } catch (_) { throw new Error(BAD_ACCOUNT); }
  if (!section || section.version !== 1) { throw new Error(BAD_ACCOUNT); }
  return checkedProfiles(source, section.profiles, false);
}
