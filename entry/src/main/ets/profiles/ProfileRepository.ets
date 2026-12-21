import { CapsuleApp } from '../core/backup/CapsuleAppPolicy';
import {
  PortableAccount, PortableSession, encodePortableAccounts, decodePortableAccounts, portableAccountKey
} from '../core/backup/PortableAccounts';
/**
 * ProfileRepository.ets — Phase 1B per-account profile persistence.
 *
 * Layout under `<filesDir>`:
 *   profiles/index.json                    — profile directory metadata
 *   profiles/<profileId>/vault.enc         — encrypted ProfileVaultPayload
 *
 * Writes are atomic: temp file + rename. Vault payloads are encrypted via
 * the injected ISecureVault (HUKS-backed implementation lives in core/*).
 * The repository enforces the Mobile-US-Chrome-only invariant on every
 * write path: `isMobile` is ALWAYS coerced back to true.
 */

import { fileIo } from '@kit.CoreFileKit';
import {
  ILogger,
  ISecureVault
} from '../contracts/CoreContracts';
import {
  IProfileRepository,
  CookieRecord,
  MobileUsFingerprint,
  MuseAccountProfile,
  ProfileVaultPayload,
  StorageSnapshot,
  UsTimezoneId
} from '../contracts/ProfileContracts';
import {
  backfillMobileUsFingerprint,
  generateUniqueMobileFingerprint,
  normalizeAndValidateFingerprint,
  accentColorForSlot,
  computeFingerprintHash
} from '../fingerprint/FingerprintGenerator';

const TAG: string = 'ProfileRepository';
const MAX_FALLBACK_FINGERPRINT_CACHE: number = 64;

/** Canonical home URL used when a persisted `lastUrl` is not acceptable. */
export const FALLBACK_LAST_URL: string = 'https://chatgpt.com';

/** Metadata entry persisted inside index.json. */
export interface ProfileIndexEntry {
  /** Source application, service and original ID. Never used as a filesystem path. */
  importedFrom?: string;
  id: string;
  name: string;
  badgeText: string;
  accentColor: string;
  createdAt: number;
  lastUsedAt: number;
  cookieCount: number;
  lastUrl: string;
  fingerprint: MobileUsFingerprint;
  isIncognito: boolean;
}

/** Root shape of index.json. */
export interface ProfileIndexFile {
  version: number;
  activeProfileId: string;
  nextBadgeNumber: number;
  profiles: Array<ProfileIndexEntry>;
}

/** How `loadOrCreateIndex()` should treat the on-disk index (P1-APP-8). */
export enum ProfileIndexLoadAction {
  /** Parsed + normalized successfully — use it as-is. */
  USE_PARSED = 0,
  /** Corrupt/partial file: rename to `.corrupt-<ts>` before recreating. */
  BACKUP_AND_RECREATE = 1,
  /** No usable file (fresh install / empty profile list): create profile 1. */
  RECREATE = 2
}

/** Pure result of classifying the on-disk index state. */
export interface ProfileIndexLoadPlan {
  action: ProfileIndexLoadAction;
  index: ProfileIndexFile | null;
}

/** Pure helper: builds the badge text for a slot number (M1, M2, ...). */
export function buildBadgeText(slotNumber: number): string {
  return 'G' + slotNumber.toString();
}

/** Pure helper: builds the default profile display name (GPT N). */
export function buildProfileName(slotNumber: number): string {
  return 'GPT ' + slotNumber.toString();
}

/**
 * Pure helper: backup path for a corrupt/partial index.json. The original
 * file is renamed to `<index>.corrupt-<epochMs>` before any recreation so a
 * single parse/IO error can never silently destroy profile metadata
 * (P1-APP-8).
 */
export function buildCorruptIndexBackupPath(indexPath: string, timestampMs: number): string {
  return indexPath + '.corrupt-' + timestampMs.toString();
}

/**
 * Pure helper: sanitizes a URL before it is persisted in the plaintext
 * `index.json` and replayed as the next launch URL (P2-APP-8).
 *
 * OAuth callbacks carry `?code=…` / `#token=…`; persisting them would replay
 * a one-time authorization code on the next cold start. Query strings and
 * fragments are stripped, only `https://` survives, and every non-web scheme
 * (`resource:`, `about:`, `data:`, `blob:`, `file:`, http:) falls back to the
 * Muse home page. An empty input stays empty ("no last URL").
 */
export function sanitizePersistedLastUrl(rawUrl: string): string {
  const trimmed: string = rawUrl.trim();
  if (trimmed.length === 0) {
    return '';
  }
  const lower: string = trimmed.toLowerCase();
  if (!lower.startsWith('https://')) {
    return FALLBACK_LAST_URL;
  }
  let clean: string = trimmed;
  const hashIndex: number = clean.indexOf('#');
  if (hashIndex >= 0) {
    clean = clean.substring(0, hashIndex);
  }
  const queryIndex: number = clean.indexOf('?');
  if (queryIndex >= 0) {
    clean = clean.substring(0, queryIndex);
  }
  if (clean.length <= 'https://'.length) {
    return FALLBACK_LAST_URL;
  }
  return clean;
}

/** Module-level empty index factory (usable by pure load planning). */
function emptyProfileIndex(): ProfileIndexFile {
  const idx: ProfileIndexFile = {
    version: 1,
    activeProfileId: '',
    nextBadgeNumber: 1,
    profiles: []
  };
  return idx;
}

/** Runtime-safe string read for legacy/partial index entries. */
function entryString(value: string | undefined | null, fallback: string): string {
  return (typeof value === 'string' && value.length > 0) ? value : fallback;
}

/** Runtime-safe finite-number read for legacy/partial index entries. */
function entryNumber(value: number | undefined | null, fallback: number): number {
  return (typeof value === 'number' && isFinite(value)) ? value : fallback;
}

/**
 * Normalizes a parsed index: validates every entry, backfills legacy
 * fingerprints through `backfillMobileUsFingerprint` +
 * `normalizeAndValidateFingerprint` (missing WebRTC/canvas toggles become
 * ON, `isMobile` becomes true), sanitizes `lastUrl`, drops duplicate ids,
 * and repairs `activeProfileId` / `nextBadgeNumber`.
 */
export function normalizeProfileIndex(parsed: ProfileIndexFile): ProfileIndexFile {
  const out: ProfileIndexFile = emptyProfileIndex();
  const entries: Array<ProfileIndexEntry> = [];
  const seenIds: Set<string> = new Set<string>();
  const existingFps: Array<MobileUsFingerprint> = [];
  const rawEntries: Array<ProfileIndexEntry> = parsed.profiles;
  for (let i = 0; i < rawEntries.length; i++) {
    const e: ProfileIndexEntry = rawEntries[i];
    if (e === null || e === undefined) {
      continue;
    }
    const id: string = entryString(e.id, '');
    if (id.length === 0 || seenIds.has(id)) {
      continue;
    }
    seenIds.add(id);
    const rawFp: MobileUsFingerprint | null =
      (e.fingerprint !== undefined && e.fingerprint !== null) ? e.fingerprint : null;
    let fp: MobileUsFingerprint;
    if (rawFp === null) {
      // Missing fingerprint object (very old build): generate a fresh one.
      fp = generateUniqueMobileFingerprint(existingFps);
    } else {
      fp = normalizeAndValidateFingerprint(backfillMobileUsFingerprint(rawFp), false);
    }
    existingFps.push(fp);
    const entry: ProfileIndexEntry = {
      id: id,
      name: entryString(e.name, buildProfileName(i + 1)),
      badgeText: entryString(e.badgeText, buildBadgeText(i + 1)),
      accentColor: entryString(e.accentColor, accentColorForSlot(i)),
      createdAt: entryNumber(e.createdAt, Date.now()),
      lastUsedAt: entryNumber(e.lastUsedAt, Date.now()),
      cookieCount: Math.max(0, entryNumber(e.cookieCount, 0)),
      lastUrl: sanitizePersistedLastUrl(entryString(e.lastUrl, '')),
      fingerprint: fp,
      isIncognito: e.isIncognito === true
    };
    if (typeof e.importedFrom === 'string' &&
      /^(omni|muse|chatgpt|gemini)\/(muse|chatgpt|gemini)\/[A-Za-z0-9_-]{1,180}$/.test(e.importedFrom)) {
      entry.importedFrom = e.importedFrom;
    }
    entries.push(entry);
  }
  out.profiles = entries;
  if (entries.length === 0) {
    return out;
  }
  let active: string = entryString(parsed.activeProfileId, '');
  let activeFound: boolean = false;
  for (let i = 0; i < entries.length; i++) {
    if (entries[i].id === active) {
      activeFound = true;
      break;
    }
  }
  out.activeProfileId = activeFound ? active : entries[0].id;
  let next: number = entryNumber(parsed.nextBadgeNumber, 1);
  if (next <= entries.length) {
    next = entries.length + 1;
  }
  out.nextBadgeNumber = next;
  out.version = entryNumber(parsed.version, 1);
  return out;
}

/**
 * Pure helper: classifies the on-disk index without touching the file
 * system. Corrupt JSON / empty reads / malformed shapes request a backup
 * before recreation; an empty profile list is recreated cleanly instead of
 * leaving `getActiveProfile()` to throw later (P1-APP-8).
 */
export function planProfileIndexLoad(raw: string, fileExists: boolean): ProfileIndexLoadPlan {
  const recreate: ProfileIndexLoadPlan = {
    action: ProfileIndexLoadAction.RECREATE,
    index: null
  };
  if (!fileExists) {
    return recreate;
  }
  if (raw.length === 0) {
    const backup: ProfileIndexLoadPlan = {
      action: ProfileIndexLoadAction.BACKUP_AND_RECREATE,
      index: null
    };
    return backup;
  }
  let parsed: ProfileIndexFile | null = null;
  try {
    parsed = JSON.parse(raw) as ProfileIndexFile;
  } catch (err) {
    parsed = null;
  }
  if (parsed === null || parsed === undefined || parsed.profiles === undefined
    || parsed.profiles === null || !Array.isArray(parsed.profiles)) {
    const backup: ProfileIndexLoadPlan = {
      action: ProfileIndexLoadAction.BACKUP_AND_RECREATE,
      index: null
    };
    return backup;
  }
  if (parsed.profiles.length === 0) {
    return recreate;
  }
  const normalized: ProfileIndexFile = normalizeProfileIndex(parsed);
  if (normalized.profiles.length === 0) {
    return recreate;
  }
  const use: ProfileIndexLoadPlan = {
    action: ProfileIndexLoadAction.USE_PARSED,
    index: normalized
  };
  return use;
}

export class ProfileRepository implements IProfileRepository {
  private vault: ISecureVault;
  private logger: ILogger;
  private profilesDir: string;
  private indexPath: string;
  private index: ProfileIndexFile;
  private initialized: boolean;
  /** Memoized synthesized fingerprints for index entries missing one. */
  private fallbackFingerprints: Map<string, MobileUsFingerprint>;
  /** Stable id for the empty-index fallback profile (see buildFallbackProfile). */
  private emptyIndexFallbackId: string;

  constructor(vault: ISecureVault, logger: ILogger) {
    this.vault = vault;
    this.logger = logger;
    this.profilesDir = '';
    this.indexPath = '';
    this.initialized = false;
    this.index = emptyProfileIndex();
    this.fallbackFingerprints = new Map<string, MobileUsFingerprint>();
    this.emptyIndexFallbackId = '';
  }

  // Order complete transactions (including encryption and recovery), not just renames.
  private storageTail: Promise<void> = Promise.resolve();

  private serialize<T>(work: () => Promise<T>): Promise<T> {
    const result: Promise<T> = this.storageTail.then(work);
    this.storageTail = result.then(() => {}, () => {});
    return result;
  }

  async init(filesDir: string): Promise<void> {
    return this.serialize(() => this.initLocked(filesDir));
  }

  private async initLocked(filesDir: string): Promise<void> {
    // Re-initialization can target a new app sandbox in tests/recovery; never
    // retain synthesized fingerprints from the previous repository lifetime.
    this.initialized = false;
    this.fallbackFingerprints.clear();
    this.emptyIndexFallbackId = '';
    this.profilesDir = filesDir + '/profiles';
    this.indexPath = this.profilesDir + '/index.json';
    await this.ensureDir(this.profilesDir);
    await this.loadOrCreateIndex();
    await this.recoverPortableProfiles();
    this.initialized = true;
    this.logger.info(TAG, 'init ok, profiles=' + this.index.profiles.length.toString());
  }

  private async readAccountFile(path: string): Promise<string | null> {
    try {
      if (!await fileIo.access(path)) { return null; }
      return await fileIo.readText(path);
    } catch (err) {
      throw new Error('Cannot read account storage');
    }
  }

  async loadVaultStrict(id: string): Promise<ProfileVaultPayload | null> {
    return this.serialize(() => this.loadVaultStrictLocked(id));
  }

  private async loadVaultStrictLocked(id: string): Promise<ProfileVaultPayload | null> {
    const entry: ProfileIndexEntry | null = this.findEntry(id);
    if (!entry || !/^[a-zA-Z0-9_-]{1,180}$/.test(id)) { throw new Error('Unknown account'); }
    const path: string = this.vaultPath(id);
    const cipher: string | null = await this.readAccountFile(path);
    if (cipher === null) {
      if (entry.cookieCount > 0) { throw new Error('Missing saved session'); }
      return null;
    }
    if (cipher.length === 0) { throw new Error('Empty session file'); }
    const plain: string = await this.vault.decryptString(cipher);
    const value: ProfileVaultPayload = await this.parseVaultJson(plain);
    if (!value || value.profileId !== id || !Array.isArray(value.cookies) || !value.storage ||
      !Array.isArray(value.storage.localStorage) || !Array.isArray(value.storage.sessionStorage)) {
      throw new Error('Invalid saved session');
    }
    return value;
  }

  /** Export snapshots only after the UI has collected an explicit selection. */
  async exportPortableProfiles(ids: Array<string>): Promise<string> {
    return this.serialize(() => this.exportPortableProfilesLocked(ids));
  }

  private async exportPortableProfilesLocked(ids: Array<string>): Promise<string> {
    this.assertInitialized();
    if (!Array.isArray(ids) || !ids.length || new Set<string>(ids).size !== ids.length) {
      throw new Error('请选择需要备份的账号');
    }
    const rows: Array<PortableAccount> = [];
    for (const id of ids) {
      const entry: ProfileIndexEntry | null = this.findEntry(id);
      if (!entry || entry.isIncognito) { throw new Error('账号已变更，请重新选择'); }
      const session: ProfileVaultPayload | null = await this.loadVaultStrictLocked(id);
      if (entry !== this.findEntry(id)) { throw new Error('账号已变更，请重新选择'); }
      const row: PortableAccount = { id: entry.id, service: 'chatgpt', name: entry.name, accentColor: entry.accentColor,
        isIncognito: false, session: session as PortableSession | null };
      rows.push(row);
    }
    return encodePortableAccounts('chatgpt', rows);
  }

  /** This marker contains local generated IDs only. Never use a path from a backup. */
  private async recoverPortableProfiles(): Promise<void> {
    const marker: string = this.indexPath + '.adding';
    const raw: string | null = await this.readAccountFile(marker);
    if (raw === null) { return; }
    let ids: Array<string>;
    try { ids = JSON.parse(raw) as Array<string>; } catch (_) { throw new Error('无法核对待恢复账号'); }
    if (!Array.isArray(ids) || ids.length > 1024 || !ids.every((id: string): boolean =>
      typeof id === 'string' && /^chatgpt-restore-[a-z0-9]+-[a-z0-9]+-[0-9]+$/.test(id))) {
      throw new Error('无法核对待恢复账号');
    }
    for (const id of ids) {
      if (this.findEntry(id)) { continue; }
      const folder: string = this.profilesDir + '/' + id;
      const path: string = this.vaultPath(id);
      try {
        if (await fileIo.access(path + '.tmp')) { await fileIo.unlink(path + '.tmp'); }
        if (await fileIo.access(path)) { await fileIo.unlink(path); }
        if (await fileIo.access(folder) && (await fileIo.listFile(folder)).length === 0) {
          await fileIo.rmdir(folder);
        }
      } catch (_) { throw new Error('无法清理未完成的账号导入'); }
    }
    try { await fileIo.unlink(marker); } catch (_) { throw new Error('无法清理账号导入标记'); }
  }

  /** Add inactive profiles, leaving existing sessions, selections and shortcuts untouched. */
  async importPortableProfiles(source: CapsuleApp, raw: string): Promise<number> {
    return this.serialize(() => this.importPortableProfilesLocked(source, raw));
  }

  private async importPortableProfilesLocked(source: CapsuleApp, raw: string): Promise<number> {
    this.assertInitialized();
    const accounts: Array<PortableAccount> = decodePortableAccounts(source, 'chatgpt', raw);
    if (accounts.length === 0) { return 0; }
    await this.recoverPortableProfiles();
    const before: string = JSON.stringify(this.index);
    const next: ProfileIndexFile = JSON.parse(before) as ProfileIndexFile;
    const created: Array<string> = [];
    const sealed: Map<string, string> = new Map<string, string>();
    for (const row of accounts) {
      const key: string = portableAccountKey(source, row);
      if (next.profiles.some((entry: ProfileIndexEntry): boolean =>
        entry.importedFrom === key || (source === 'chatgpt' && entry.id === row.id))) { continue; }
      const slot: number = next.nextBadgeNumber++;
      const now: number = Date.now();
      const suffix: string = '-restore-' + now.toString(36) + '-' + Math.floor(Math.random() * 1679616).toString(36)
        + '-' + slot.toString();
      const id: string = 'chatgpt' + suffix;
      if (this.findEntry(id) || created.indexOf(id) >= 0) { throw new Error('账号标识冲突，请重试'); }
      const entry: ProfileIndexEntry = {
        id: id, importedFrom: key,
        name: row.name, badgeText: buildBadgeText(slot), accentColor: row.accentColor,
        createdAt: now, lastUsedAt: now, cookieCount: 0, lastUrl: '', isIncognito: false,
        fingerprint: generateUniqueMobileFingerprint(next.profiles.map((e: ProfileIndexEntry): MobileUsFingerprint =>
          e.fingerprint), undefined, 'America/New_York')
      };
      if (row.session !== null) {
        row.session.profileId = id;
        const plain: string = JSON.stringify(row.session);
        const cipher: string = await this.vault.encryptString(plain);
        if (!cipher || cipher === plain || await this.vault.decryptString(cipher) !== plain) {
          throw new Error('无法验证账号加密存储');
        }
        sealed.set(id, cipher);
        entry.cookieCount = row.session.cookies.length;
        entry.lastUrl = row.session.lastUrl;
      }
      next.profiles.push(entry);
      created.push(id);
    }
    if (!created.length) { return 0; }
    if (before !== JSON.stringify(this.index)) { throw new Error('账号状态已变更，请重试'); }
    for (const id of created) {
      try {
        if (await fileIo.access(this.profilesDir + '/' + id)) { throw new Error('Occupied'); }
      } catch (_) { throw new Error('账号目录不可用，请重试'); }
    }
    const marker: string = this.indexPath + '.adding';
    await this.writeFileAtomic(marker, JSON.stringify(created));
    try {
      for (const id of created) {
        const cipher: string | undefined = sealed.get(id);
        if (cipher !== undefined) {
          await this.ensureDir(this.profilesDir + '/' + id);
          await this.writeFileAtomic(this.vaultPath(id), cipher);
        }
      }
      await this.writeFileAtomic(this.indexPath, JSON.stringify(next));
      this.index = next;
    } catch (_) {
      await this.recoverPortableProfiles();
      throw new Error('导入中断，原账号未修改');
    }
    await this.unlinkQuietly(marker);
    return created.length;
  }

  private assertInitialized(): void {
    if (!this.initialized) {
      throw new Error('ProfileRepository not initialized: call init(filesDir) first');
    }
  }

  /**
   * Create a directory tree, tolerating a concurrent creator. Throws a
   * contextual error only when the directory still does not exist afterwards.
   */
  private async ensureDir(dirPath: string): Promise<void> {
    try {
      if (!await fileIo.access(dirPath)) {
        await fileIo.mkdir(dirPath, true);
      }
    } catch (err) {
      // A racing creator (EEXIST) is success as long as the dir now exists.
      let exists: boolean = false;
      try {
        exists = await fileIo.access(dirPath);
      } catch (accessErr) {
        exists = false;
      }
      if (exists) {
        return;
      }
      this.logger.error(TAG, 'ensure dir failed for ' + dirPath + ': ' + JSON.stringify(err));
      throw new Error('ensure dir failed for ' + dirPath + ': ' + JSON.stringify(err));
    }
  }

  /**
   * Best-effort unlink used for temp-file cleanup; the temp path is never a
   * valid last-known-good file, so a failed cleanup is harmless.
   */
  private async unlinkQuietly(path: string): Promise<void> {
    try {
      if (await fileIo.access(path)) {
        await fileIo.unlink(path);
      }
    } catch (err) {
      // Intentionally ignored: cleanup must never mask the original error.
    }
  }

  /**
   * Recursively deletes a directory tree, including every encrypted vault
   * file (`vault.enc`), `.tmp` leftovers and any nested subdirectory.
   *
   * `fileIo.rmdir` only removes an EMPTY directory; calling it directly on
   * `profiles/<id>/` left `vault.enc` (encrypted credential blob) on disk
   * forever. Children are unlinked first, deepest-last, then the now-empty
   * directory is removed. Errors are logged by the caller.
   */
  private async removeDirectoryRecursive(dirPath: string): Promise<void> {
    let names: Array<string> = [];
    try {
      names = await fileIo.listFile(dirPath);
    } catch (err) {
      // Directory may already be gone; treat as already deleted.
      let exists: boolean = false;
      try {
        exists = await fileIo.access(dirPath);
      } catch (accessErr) {
        exists = false;
      }
      if (!exists) {
        return;
      }
      throw new Error('list dir failed for ' + dirPath + ': ' + JSON.stringify(err));
    }
    for (let i = 0; i < names.length; i++) {
      const childPath: string = dirPath + '/' + names[i];
      try {
        const stat: fileIo.Stat = await fileIo.stat(childPath);
        if (stat.isDirectory()) {
          await this.removeDirectoryRecursive(childPath);
        } else {
          await fileIo.unlink(childPath);
        }
      } catch (err) {
        throw new Error('remove child failed for ' + childPath + ': ' + JSON.stringify(err));
      }
    }
    try {
      await fileIo.rmdir(dirPath);
    } catch (err) {
      throw new Error('remove dir failed for ' + dirPath + ': ' + JSON.stringify(err));
    }
  }

  /**
   * ATOMIC file replacement: write `<path>.tmp`, close the descriptor, then
   * rename it over `<path>`. POSIX rename replaces the destination in ONE
   * step, so a process kill or write failure at any point leaves the previous
   * file fully intact (there is no unlink window). The descriptor is always
   * closed; on failure the temp file is unlinked best-effort and a contextual
   * error is rethrown.
   */
  private async writeFileAtomic(path: string, content: string): Promise<void> {
    const tmpPath: string = path + '.tmp';
    let file: fileIo.File | null = null;
    let committed: boolean = false;
    try {
      file = await fileIo.open(tmpPath,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      await fileIo.write(file.fd, content);
      await fileIo.fsync(file.fd);
      await fileIo.close(file);
      file = null;
      if (await fileIo.readText(tmpPath) !== content) { throw new Error('Incomplete write'); }
      await fileIo.rename(tmpPath, path);
      committed = true;
    } catch (err) {
      throw new Error('atomic write failed for ' + path + ': ' + JSON.stringify(err));
    } finally {
      if (file !== null) {
        try {
          await fileIo.close(file);
        } catch (closeErr) {
          // Descriptor may already be unusable; temp cleanup still applies.
        }
      }
      if (!committed) {
        await this.unlinkQuietly(tmpPath);
      }
    }
  }

  private async loadOrCreateIndex(): Promise<void> {
    let exists: boolean = false;
    let raw: string = '';
    let readFailed: boolean = false;
    try {
      exists = await fileIo.access(this.indexPath);
      if (exists) {
        raw = await fileIo.readText(this.indexPath);
      }
    } catch (err) {
      // Distinguish a missing file (ENOENT → clean install) from a real IO
      // failure (lock/permission): the latter must never silently wipe an
      // existing index without a backup (P1-APP-8).
      readFailed = true;
      raw = '';
      this.logger.warn(TAG, 'index read failed: ' + JSON.stringify(err));
    }
    let plan: ProfileIndexLoadPlan;
    if (readFailed) {
      const backup: ProfileIndexLoadPlan = {
        action: ProfileIndexLoadAction.BACKUP_AND_RECREATE,
        index: null
      };
      plan = backup;
    } else {
      plan = planProfileIndexLoad(raw, exists);
    }
    if (plan.action === ProfileIndexLoadAction.USE_PARSED && plan.index !== null) {
      this.index = plan.index;
      // Persist schema migration / lastUrl sanitization when normalization
      // changed the on-disk representation. Failure is non-fatal: the
      // in-memory index is already safe and the next write retries.
      const normalizedJson: string = JSON.stringify(this.index);
      if (normalizedJson !== raw) {
        try {
          await this.writeFileAtomic(this.indexPath, normalizedJson);
        } catch (err) {
          this.logger.warn(TAG, 'index migration flush failed: ' + JSON.stringify(err));
        }
      }
      return;
    }
    if (plan.action === ProfileIndexLoadAction.BACKUP_AND_RECREATE) {
      await this.backupCorruptIndex();
    }
    this.index = emptyProfileIndex();
    await this.createInitialProfile();
    await this.flushIndex();
  }

  /**
   * Renames a corrupt/partial `index.json` to `index.json.corrupt-<ts>`
   * before the fresh index is written. A failed backup is logged but never
   * prevents recovery (the alternative is a permanently broken app).
   */
  private async backupCorruptIndex(): Promise<void> {
    try {
      if (!await fileIo.access(this.indexPath)) {
        return;
      }
      const backupPath: string = buildCorruptIndexBackupPath(this.indexPath, Date.now());
      await fileIo.rename(this.indexPath, backupPath);
      this.logger.warn(TAG, 'corrupt index backed up');
    } catch (err) {
      this.logger.error(TAG, 'corrupt index backup failed: ' + JSON.stringify(err));
    }
  }

  /** Creates the first profile (GPT 1 / G1, New_York) on fresh install. */
  private async createInitialProfile(): Promise<void> {
    const existingFps: Array<MobileUsFingerprint> = [];
    const fp: MobileUsFingerprint =
      generateUniqueMobileFingerprint(existingFps, undefined, 'America/New_York');
    const entry: ProfileIndexEntry = {
      id: this.newProfileId(),
      name: buildProfileName(1),
      badgeText: buildBadgeText(1),
      accentColor: accentColorForSlot(0),
      createdAt: Date.now(),
      lastUsedAt: Date.now(),
      cookieCount: 0,
      lastUrl: '',
      fingerprint: fp,
      isIncognito: false
    };
    this.index.profiles.push(entry);
    this.index.activeProfileId = entry.id;
    this.index.nextBadgeNumber = 2;
  }

  private newProfileId(): string {
    return 'gpt-' + Date.now().toString(36) + '-' + Math.floor(Math.random() * 46656).toString(36);
  }

  /** Atomic index write: temp file → rename (destination replaced in place). */
  private async flushIndex(): Promise<void> {
    const json: string = JSON.stringify(this.index);
    try {
      await this.writeFileAtomic(this.indexPath, json);
    } catch (err) {
      this.logger.error(TAG, 'flushIndex failed: ' + JSON.stringify(err));
      throw err as Error;
    }
  }

  listProfiles(): Array<MuseAccountProfile> {
    const out: Array<MuseAccountProfile> = [];
    for (let i = 0; i < this.index.profiles.length; i++) {
      out.push(this.entryToProfile(this.index.profiles[i]));
    }
    return out;
  }

  private entryToProfile(entry: ProfileIndexEntry): MuseAccountProfile {
    // Iter 51: `fingerprint` can be missing on a hand-edited / legacy index
    // entry that bypassed normalizeProfileIndex. Synthesize a valid one here
    // so no consumer can ever dereference `profile.fingerprint.userAgent`.
    const rawFp: MobileUsFingerprint | null =
      (entry.fingerprint !== undefined && entry.fingerprint !== null) ? entry.fingerprint : null;
    let fingerprint: MobileUsFingerprint;
    if (rawFp === null) {
      fingerprint = this.cachedFallbackFingerprint(entry.id);
    } else {
      try {
        fingerprint = normalizeAndValidateFingerprint(backfillMobileUsFingerprint(rawFp), false);
      } catch (err) {
        // Partial/hand-edited fingerprint that normalization cannot heal:
        // synthesize a valid one rather than letting the read throw.
        this.logger.warn(TAG, 'profile fingerprint unusable for ' + entry.id + '; regenerating');
        fingerprint = this.cachedFallbackFingerprint(entry.id);
      }
    }
    const profile: MuseAccountProfile = {
      id: entry.id,
      name: entry.name,
      badgeText: entry.badgeText,
      accentColor: entry.accentColor,
      createdAt: entry.createdAt,
      lastUsedAt: entry.lastUsedAt,
      cookieCount: entry.cookieCount,
      lastUrl: entry.lastUrl,
      fingerprint: fingerprint,
      isIncognito: entry.isIncognito
    };
    return profile;
  }

  /**
   * Active profile, with a NON-THROWING fallback (Iter 51 crash hardening).
   *
   * The contract returns a `MuseAccountProfile`, and every caller (the
   * coordinator's refreshProfiles / publish path) treats a throw as fatal to
   * that refresh. An emptied index — a failed delete race, a hand-truncated
   * file, or a switch that ran while the list was momentarily empty — must
   * therefore degrade to a synthesized in-memory profile instead of throwing
   * an uncaught error into the ArkUI render pass.
   */
  getActiveProfile(): MuseAccountProfile {
    for (let i = 0; i < this.index.profiles.length; i++) {
      if (this.index.profiles[i].id === this.index.activeProfileId) {
        return this.entryToProfile(this.index.profiles[i]);
      }
    }
    const first: ProfileIndexEntry | undefined = this.index.profiles[0];
    if (first === undefined) {
      this.logger.error(TAG, 'getActiveProfile: empty profile index; using in-memory fallback');
      return this.buildFallbackProfile();
    }
    this.index.activeProfileId = first.id;
    return this.entryToProfile(first);
  }

  /**
   * Per-entry memoized fallback fingerprint. `entryToProfile` runs on EVERY
   * `listProfiles()` / `getActiveProfile()` call (and therefore on every
   * coordinator publish), so re-rolling a random fingerprint each time would
   * make the profile's UA/hash flicker across renders. The memo keeps one
   * synthesized fingerprint per entry id for this repository's lifetime.
   */
  private cachedFallbackFingerprint(entryId: string): MobileUsFingerprint {
    const cached: MobileUsFingerprint | undefined = this.fallbackFingerprints.get(entryId);
    if (cached !== undefined) {
      return cached;
    }
    const generated: MobileUsFingerprint =
      generateUniqueMobileFingerprint([], undefined, 'America/New_York');
    if (this.fallbackFingerprints.size >= MAX_FALLBACK_FINGERPRINT_CACHE) {
      const oldestEntryId: string | undefined = this.fallbackFingerprints.keys().next().value;
      if (oldestEntryId !== undefined) {
        this.fallbackFingerprints.delete(oldestEntryId);
      }
    }
    this.fallbackFingerprints.set(entryId, generated);
    return generated;
  }

  /** In-memory-only fallback profile used when the index is empty. */
  private buildFallbackProfile(): MuseAccountProfile {
    const now: number = Date.now();
    // Stable id so repeated publishes while the index is empty do not churn
    // the profile identity (and therefore the web mount key).
    if (this.emptyIndexFallbackId.length === 0) {
      this.emptyIndexFallbackId = 'fallback-' + now.toString(36);
    }
    const profile: MuseAccountProfile = {
      id: this.emptyIndexFallbackId,
      name: buildProfileName(1),
      badgeText: buildBadgeText(1),
      accentColor: accentColorForSlot(0),
      createdAt: now,
      lastUsedAt: now,
      cookieCount: 0,
      lastUrl: '',
      fingerprint: this.cachedFallbackFingerprint(this.emptyIndexFallbackId),
      isIncognito: false
    };
    return profile;
  }

  getProfileById(id: string): MuseAccountProfile | null {
    for (let i = 0; i < this.index.profiles.length; i++) {
      if (this.index.profiles[i].id === id) {
        return this.entryToProfile(this.index.profiles[i]);
      }
    }
    return null;
  }

  private findEntry(id: string): ProfileIndexEntry | null {
    for (let i = 0; i < this.index.profiles.length; i++) {
      if (this.index.profiles[i].id === id) {
        return this.index.profiles[i];
      }
    }
    return null;
  }

  async createProfile(
    name?: string,
    presetId?: string,
    timezone?: UsTimezoneId
  ): Promise<MuseAccountProfile> {
    return this.serialize(() => this.createProfileLocked(name, presetId, timezone));
  }

  private async createProfileLocked(
    name?: string,
    presetId?: string,
    timezone?: UsTimezoneId
  ): Promise<MuseAccountProfile> {
    this.assertInitialized();
    const existingFps: Array<MobileUsFingerprint> = [];
    for (let i = 0; i < this.index.profiles.length; i++) {
      existingFps.push(this.index.profiles[i].fingerprint);
    }
    const fp: MobileUsFingerprint =
      generateUniqueMobileFingerprint(existingFps, presetId, timezone);
    const slotNumber: number = this.index.nextBadgeNumber;
    const entry: ProfileIndexEntry = {
      id: this.newProfileId(),
      name: (name !== undefined && name.length > 0) ? name : buildProfileName(slotNumber),
      badgeText: buildBadgeText(slotNumber),
      accentColor: accentColorForSlot(slotNumber - 1),
      createdAt: Date.now(),
      lastUsedAt: Date.now(),
      cookieCount: 0,
      lastUrl: '',
      fingerprint: fp,
      isIncognito: false
    };
    this.index.profiles.push(entry);
    this.index.nextBadgeNumber = slotNumber + 1;
    await this.flushIndex();
    this.logger.info(TAG, 'created profile ' + entry.id + ' preset=' + fp.presetId);
    return this.entryToProfile(entry);
  }

  async updateProfileMeta(
    id: string,
    name: string,
    accentColor: string
  ): Promise<MuseAccountProfile | null> {
    return this.serialize(() => this.updateProfileMetaLocked(id, name, accentColor));
  }

  private async updateProfileMetaLocked(
    id: string,
    name: string,
    accentColor: string
  ): Promise<MuseAccountProfile | null> {
    this.assertInitialized();
    const entry: ProfileIndexEntry | null = this.findEntry(id);
    if (entry === null) {
      return null;
    }
    if (name.length > 0) {
      entry.name = name;
    }
    if (accentColor.length > 0) {
      entry.accentColor = accentColor;
    }
    entry.lastUsedAt = Date.now();
    await this.flushIndex();
    return this.entryToProfile(entry);
  }

  async updateProfileFingerprint(
    id: string,
    fp: MobileUsFingerprint
  ): Promise<MuseAccountProfile | null> {
    return this.serialize(() => this.updateProfileFingerprintLocked(id, fp));
  }

  private async updateProfileFingerprintLocked(
    id: string,
    fp: MobileUsFingerprint
  ): Promise<MuseAccountProfile | null> {
    this.assertInitialized();
    const entry: ProfileIndexEntry | null = this.findEntry(id);
    if (entry === null) {
      return null;
    }
    // CRITICAL: isMobile must ALWAYS end up true (never persist desktop).
    const normalized: MobileUsFingerprint = normalizeAndValidateFingerprint(fp, false);
    entry.fingerprint = normalized;
    await this.flushIndex();
    this.logger.info(TAG, 'updated fingerprint for ' + id + ' hash=' + normalized.fingerprintHash);
    return this.entryToProfile(entry);
  }

  async regenerateFingerprint(id: string, presetId?: string): Promise<MuseAccountProfile | null> {
    return this.serialize(() => this.regenerateFingerprintLocked(id, presetId));
  }

  private async regenerateFingerprintLocked(id: string, presetId?: string): Promise<MuseAccountProfile | null> {
    this.assertInitialized();
    const entry: ProfileIndexEntry | null = this.findEntry(id);
    if (entry === null) {
      return null;
    }
    const existingFps: Array<MobileUsFingerprint> = [];
    for (let i = 0; i < this.index.profiles.length; i++) {
      if (this.index.profiles[i].id !== id) {
        existingFps.push(this.index.profiles[i].fingerprint);
      }
    }
    let fp: MobileUsFingerprint =
      generateUniqueMobileFingerprint(existingFps, presetId, undefined);
    // Re-roll until the hash differs from the current one (guard against
    // a collision when the same preset is forced).
    for (let guard = 0; guard < 16; guard++) {
      if (fp.fingerprintHash !== entry.fingerprint.fingerprintHash) {
        break;
      }
      fp.seed = ((Math.imul(fp.seed, 48271) + 11) >>> 0) & 0x7FFFFFFF;
      fp.fingerprintHash = computeFingerprintHash(fp);
    }
    fp = normalizeAndValidateFingerprint(fp, false);
    entry.fingerprint = fp;
    await this.flushIndex();
    return this.entryToProfile(entry);
  }

  async deleteProfile(id: string): Promise<boolean> {
    return this.serialize(() => this.deleteProfileLocked(id));
  }

  private async deleteProfileLocked(id: string): Promise<boolean> {
    this.assertInitialized();
    if (this.index.profiles.length <= 1) {
      this.logger.warn(TAG, 'refuse to delete the last remaining profile');
      return false;
    }
    const entry: ProfileIndexEntry | null = this.findEntry(id);
    if (entry === null) {
      return false;
    }
    const dirPath: string = this.profilesDir + '/' + id;
    try {
      if (await fileIo.access(dirPath)) {
        // Must recurse: rmdir alone refuses a non-empty directory and
        // would leave vault.enc (encrypted credentials) on disk.
        await this.removeDirectoryRecursive(dirPath);
      }
    } catch (err) {
      this.logger.error(TAG, 'vault dir cleanup failed for ' + id + ': ' + JSON.stringify(err));
    }
    const remaining: Array<ProfileIndexEntry> = [];
    for (let i = 0; i < this.index.profiles.length; i++) {
      if (this.index.profiles[i].id !== id) {
        remaining.push(this.index.profiles[i]);
      }
    }
    this.index.profiles = remaining;
    // A deleted profile must not keep its synthesized fingerprint alive in the
    // repository-wide fallback cache.
    this.fallbackFingerprints.delete(id);
    if (this.index.activeProfileId === id) {
      // Iter 51: the remaining list is non-empty here (the last-profile guard
      // above returned early), but never index [0] blind — a concurrent
      // delete could have emptied it between the guard and this line.
      const firstRemaining: ProfileIndexEntry | undefined = this.index.profiles[0];
      this.index.activeProfileId = firstRemaining !== undefined ? firstRemaining.id : '';
    }
    await this.flushIndex();
    this.logger.info(TAG, 'deleted profile ' + id);
    return true;
  }

  async setActiveProfileId(id: string): Promise<void> {
    return this.serialize(() => this.setActiveProfileIdLocked(id));
  }

  private async setActiveProfileIdLocked(id: string): Promise<void> {
    this.assertInitialized();
    const entry: ProfileIndexEntry | null = this.findEntry(id);
    if (entry === null) {
      return;
    }
    this.index.activeProfileId = id;
    entry.lastUsedAt = Date.now();
    await this.flushIndex();
  }

  private vaultPath(profileId: string): string {
    return this.profilesDir + '/' + profileId + '/vault.enc';
  }

  async saveVault(profileId: string, payload: ProfileVaultPayload): Promise<void> {
    return this.serialize(() => this.saveVaultLocked(profileId, payload));
  }

  private async saveVaultLocked(profileId: string, payload: ProfileVaultPayload): Promise<void> {
    this.assertInitialized();
    const dirPath: string = this.profilesDir + '/' + profileId;
    await this.ensureDir(dirPath);
    // Iter 51: a hostile/corrupt payload (null cookie array) must never throw
    // from JSON.stringify or the `.length` read below.
    const cookies: Array<CookieRecord> = Array.isArray(payload.cookies) ? payload.cookies : [];
    const safePayload: ProfileVaultPayload = {
      profileId: payload.profileId,
      cookies: cookies,
      storage: payload.storage,
      lastUrl: payload.lastUrl,
      savedAt: payload.savedAt
    };
    const plain: string = await this.stringifyVaultJson(safePayload);
    const cipher: string = await this.vault.encryptString(plain);
    const path: string = this.vaultPath(profileId);
    try {
      await this.writeFileAtomic(path, cipher);
    } catch (err) {
      this.logger.error(TAG, 'saveVault failed for ' + profileId + ': ' + JSON.stringify(err));
      throw err as Error;
    }
    const entry: ProfileIndexEntry | null = this.findEntry(profileId);
    if (entry !== null) {
      entry.cookieCount = cookies.length;
      // P2-APP-8: never persist OAuth callback query/fragment (one-time
      // codes) or non-web URLs in the plaintext index.
      entry.lastUrl = sanitizePersistedLastUrl(payload.lastUrl);
      entry.lastUsedAt = Date.now();
      await this.flushIndex();
    }
  }

  async loadVault(profileId: string): Promise<ProfileVaultPayload | null> {
    return this.serialize(() => this.loadVaultLocked(profileId));
  }

  private async loadVaultLocked(profileId: string): Promise<ProfileVaultPayload | null> {
    this.assertInitialized();
    const path: string = this.vaultPath(profileId);
    try {
      if (!await fileIo.access(path)) {
        return null;
      }
      const cipher: string = await fileIo.readText(path);
      if (cipher.length === 0) {
        return null;
      }
      const plain: string = await this.vault.decryptString(cipher);
      // Iter 51: a decrypted blob that is not a JSON object (truncated write,
      // wrong key, hostile file) must degrade to "no vault" — never a raw
      // cast whose `.cookies` the caller would dereference.
      const parsed: ProfileVaultPayload | null = await this.parseVaultJson(plain);
      if (parsed === null || parsed === undefined || typeof parsed !== 'object') {
        this.logger.warn(TAG, 'loadVault: payload shape invalid for ' + profileId);
        return null;
      }
      if (!Array.isArray(parsed.cookies)) {
        this.logger.warn(TAG, 'loadVault: cookie array missing for ' + profileId);
        const storageFallback: StorageSnapshot = {
          origin: '', localStorage: [], sessionStorage: [], capturedAt: 0
        };
        const emptyCookies: ProfileVaultPayload = {
          profileId: parsed.profileId !== undefined ? parsed.profileId : profileId,
          cookies: [],
          storage: parsed.storage !== undefined && parsed.storage !== null
            ? parsed.storage : storageFallback,
          lastUrl: parsed.lastUrl !== undefined ? parsed.lastUrl : '',
          savedAt: parsed.savedAt !== undefined ? parsed.savedAt : 0
        };
        return emptyCookies;
      }
      return parsed;
    } catch (err) {
      this.logger.error(TAG, 'loadVault failed for ' + profileId + ': ' + JSON.stringify(err));
      return null;
    }
  }

  async clearVault(profileId: string): Promise<void> {
    return this.serialize(() => this.clearVaultLocked(profileId));
  }

  private async stringifyVaultJson(payload: ProfileVaultPayload): Promise<string> {
    try {
      const task = await import('./ProfileVaultJsonTask');
      return await task.stringifyProfileVault(payload);
    } catch (_) {
      return JSON.stringify(payload);
    }
  }

  private async parseVaultJson(raw: string): Promise<ProfileVaultPayload> {
    try {
      const task = await import('./ProfileVaultJsonTask');
      return await task.parseProfileVault(raw);
    } catch (_) {
      return JSON.parse(raw) as ProfileVaultPayload;
    }
  }

  private async clearVaultLocked(profileId: string): Promise<void> {
    this.assertInitialized();
    const path: string = this.vaultPath(profileId);
    try {
      if (await fileIo.access(path)) {
        await fileIo.unlink(path);
      }
    } catch (err) {
      this.logger.warn(TAG, 'clearVault failed: ' + JSON.stringify(err));
    }
    const entry: ProfileIndexEntry | null = this.findEntry(profileId);
    if (entry !== null) {
      entry.cookieCount = 0;
      entry.lastUrl = '';
      await this.flushIndex();
    }
  }

  /**
   * Builds an in-memory incognito profile: unique US mobile fingerprint,
   * never persisted to disk, ephemeral by definition.
   */
  createEphemeralIncognitoProfile(): MuseAccountProfile {
    const existingFps: Array<MobileUsFingerprint> = [];
    for (let i = 0; i < this.index.profiles.length; i++) {
      existingFps.push(this.index.profiles[i].fingerprint);
    }
    const fp: MobileUsFingerprint = generateUniqueMobileFingerprint(existingFps);
    const now: number = Date.now();
    const profile: MuseAccountProfile = {
      id: 'incognito-' + now.toString(36),
      name: 'Incognito · US',
      badgeText: 'IG',
      accentColor: '#475569',
      createdAt: now,
      lastUsedAt: now,
      cookieCount: 0,
      lastUrl: '',
      fingerprint: fp,
      isIncognito: true
    };
    return profile;
  }
}
