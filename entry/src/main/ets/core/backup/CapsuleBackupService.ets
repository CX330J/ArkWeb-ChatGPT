import { common, bundleManager, Want } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import lazy { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { fileIo } from '@kit.CoreFileKit';
import lazy { picker } from '@kit.CoreFileKit';
import { CoreServices } from '../CoreServices';
import { HUKS_PAYLOAD_PREFIX } from '../security/HuksVault';
import { PREFS_FILE_NAME } from '../storage/PreferencesStore';
import { ChainAdvancedConfig } from '../../contracts/ProxyContracts';
import { AutoScheduleSnapshot, KEY_AUTO_SCHEDULE, readAutoSchedule, DEFAULT_AUTO_GAIN_MS,
  ListenerPortValues, resolveListenerPorts } from '../../proxy/core/ProxySettings';
import { DEFAULT_CONTROLLER_PORT, DEFAULT_MIXED_PORT } from '../../proxy/core/ProxyConstants';
import { KEY_ACTIVE_ID, KEY_REGISTRY, SUB_DIR, redactUrlSecrets } from '../../proxy/subscription/Subscriptions';
import {
  CAPSULE_FIELDS, CAPSULE_FORMAT, CAPSULE_VERSION, LEGACY_PLAINTEXT_CAPSULE_VERSION, ENCRYPTED_CAPSULE_VERSION,
  CAPSULE_EXTENSION,
  CHAIN_SETTING, MAX_CAPSULE_BYTES,
  CapsuleValue, CapsuleSetting, CapsuleEnvelope, CapsuleSnapshot, CapsuleSubscription, CapsuleSubscriptionCopy,
  isCapsuleSubscriptionId, invalidCapsule, readCapsuleSnapshot, capsuleTextByteLength
} from './CapsuleBackupCodec';

import { CapsuleApp, capsuleApp } from './CapsuleAppPolicy';
import { PORTABLE_VERSION, PortableContents, openPortableCapsule, sealPortableCapsule,
  validCapsulePassword } from './PortableCapsule';
import { decodePortableAccounts } from './PortableAccounts';
import { CapsuleMergePlan, planCapsuleMerge } from './CapsuleMergePolicy';

const PENDING_RESTORE: string = '/arkweb-capsule-restore-v1.json';
/** A pending restore that can never be applied is renamed to this and never re-read. */
const REJECTED_RESTORE_SUFFIX: string = '.rejected';
/** Failed applies of a readable journal, per process, before it is set aside. */
const MAX_RESTORE_APPLY_ATTEMPTS: number = 2;
/** Emitted on the context eventHub after a pending restore was set aside instead of applied. */
export const CAPSULE_RESTORE_REJECTED_EVENT: string = 'chatgpt.capsule.restoreRejected';
const KDF_ROUNDS: number = 600000;
const TAG_BYTES: number = 16;
const SALT_BYTES: number = 16;
const IV_BYTES: number = 12;
const FILE_CHUNK_BYTES: number = 256 * 1024;
export interface CapsuleImportFile {
  snapshot: CapsuleSnapshot | null;
  encryptedArchive: string;
  version: number;
}

export interface CapsuleContents {
  snapshot: CapsuleSnapshot;
  source?: CapsuleApp;
  accountsJson?: string;
  accountCount: number;
  skippedAccounts: boolean;
}

export interface CapsulePreview {
  baseline: CapsuleSnapshot;
  incoming: CapsuleContents;
  added: number;
  conflicts: number;
  changed: boolean;
}

export interface CapsuleRestoreResult {
  accountsAdded: number;
  proxy: 'unchanged' | 'restarting' | 'pending' | 'failed';
}

let restoring: boolean = false;
let restoreApplyFailures: number = 0;

function thisApp(): CapsuleApp {
  try {
    const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    return capsuleApp(info.name);
  } catch (_) { throw new Error('无法确认当前应用'); }
}

async function ensureNoPending(context: common.Context): Promise<void> {
  let pending: boolean = false;
  try { pending = await fileIo.access(context.filesDir + PENDING_RESTORE); }
  catch (_) { throw new Error('无法检查待恢复数据'); }
  if (pending) { throw new Error('请先重启应用，完成上次导入'); }
}

function encode(value: string): Uint8Array {
  return new util.TextEncoder().encodeInto(value);
}

function decode(bytes: Uint8Array): string {
  return util.TextDecoder.create('utf-8', { fatal: true, ignoreBOM: true }).decodeToString(bytes);
}

function getStore(context: common.Context): preferences.Preferences {
  const options: preferences.Options = { name: PREFS_FILE_NAME };
  try {
    return preferences.getPreferencesSync(context, options);
  } catch (err) {
    throw err as Error;
  }
}

function prefsHas(prefs: preferences.Preferences, key: string): boolean {
  try {
    return prefs.hasSync(key);
  } catch (err) {
    throw err as Error;
  }
}

function prefsGet(prefs: preferences.Preferences, key: string, defValue: preferences.ValueType): preferences.ValueType {
  try {
    return prefs.getSync(key, defValue);
  } catch (err) {
    throw err as Error;
  }
}

function prefsPut(prefs: preferences.Preferences, key: string, value: preferences.ValueType): void {
  try {
    prefs.putSync(key, value);
  } catch (err) {
    throw err as Error;
  }
}

function prefsDelete(prefs: preferences.Preferences, key: string): void {
  try {
    prefs.deleteSync(key);
  } catch (err) {
    throw err as Error;
  }
}

async function prefsFlush(prefs: preferences.Preferences): Promise<void> {
  try {
    await prefs.flush();
  } catch (err) {
    throw err as Error;
  }
}

async function openFile(path: string, mode: number): Promise<fileIo.File> {
  try {
    return await fileIo.open(path, mode);
  } catch (err) {
    throw err as Error;
  }
}

async function closeFile(file: fileIo.File): Promise<void> {
  try {
    await fileIo.close(file);
  } catch (err) {
    throw err as Error;
  }
}

async function statFile(fd: number): Promise<fileIo.Stat> {
  try {
    return await fileIo.stat(fd);
  } catch (err) {
    throw err as Error;
  }
}

async function readFileChunk(fd: number, buffer: ArrayBuffer, length: number): Promise<number> {
  try {
    return await fileIo.read(fd, buffer, { length: length });
  } catch (err) {
    throw err as Error;
  }
}

async function writeFileChunk(fd: number, bytes: Uint8Array, length: number): Promise<number> {
  try {
    return await fileIo.write(fd, bytes.buffer, { length: length });
  } catch (err) {
    throw err as Error;
  }
}

async function fsyncFile(fd: number): Promise<void> {
  try {
    await fileIo.fsync(fd);
  } catch (err) {
    throw err as Error;
  }
}

async function renameFile(from: string, to: string): Promise<void> {
  try {
    await fileIo.rename(from, to);
  } catch (err) {
    throw err as Error;
  }
}

async function fileExists(path: string): Promise<boolean> {
  try {
    return await fileIo.access(path);
  } catch (err) {
    throw err as Error;
  }
}

async function makeDir(path: string): Promise<void> {
  try {
    await fileIo.mkdir(path);
  } catch (err) {
    throw err as Error;
  }
}

async function removeFile(path: string): Promise<void> {
  try {
    await fileIo.unlink(path);
  } catch (err) {
    throw err as Error;
  }
}

async function saveDocument(context: common.Context,
  options: picker.DocumentSaveOptions): Promise<Array<string>> {
  try {
    return await new picker.DocumentViewPicker(context).save(options);
  } catch (err) {
    throw err as Error;
  }
}

async function selectDocument(context: common.Context,
  options: picker.DocumentSelectOptions): Promise<Array<string>> {
  try {
    return await new picker.DocumentViewPicker(context).select(options);
  } catch (err) {
    throw err as Error;
  }
}

function createAesGcmCipher(): cryptoFramework.Cipher {
  try {
    return cryptoFramework.createCipher('AES256|GCM|NoPadding');
  } catch (err) {
    throw err as Error;
  }
}

async function readText(path: string, maxBytes: number = MAX_CAPSULE_BYTES): Promise<string> {
  const file: fileIo.File = await openFile(path, fileIo.OpenMode.READ_ONLY);
  try {
    const stats: fileIo.Stat = await statFile(file.fd);
    if (stats.size < 1 || stats.size > maxBytes) {
      throw new Error('备份或订阅文件为空，或超过 64 MB');
    }
    const buffer: ArrayBuffer = new ArrayBuffer(stats.size);
    const chunkSize: number = Math.min(stats.size, FILE_CHUNK_BYTES);
    const chunk: ArrayBuffer = new ArrayBuffer(chunkSize);
    const target: Uint8Array = new Uint8Array(buffer);
    const chunkBytes: Uint8Array = new Uint8Array(chunk);
    try {
      let offset: number = 0;
      while (offset < stats.size) {
        const length: number = await readFileChunk(file.fd, chunk, Math.min(chunkSize, stats.size - offset));
        if (length <= 0) {
          throw new Error('文件读取未完成，请重新选择');
        }
        target.set(chunkBytes.subarray(0, length), offset);
        offset += length;
      }
      return decode(target);
    } finally {
      target.fill(0);
      chunkBytes.fill(0);
    }
  } finally {
    await closeFile(file);
  }
}

async function writeText(path: string, value: string, sync: boolean): Promise<void> {
  if (capsuleTextByteLength(value) > MAX_CAPSULE_BYTES) {
    throw new Error('备份超过 64 MB');
  }
  const bytes: Uint8Array = encode(value);
  const chunk: Uint8Array = new Uint8Array(Math.min(bytes.byteLength, FILE_CHUNK_BYTES));
  try {
    const mode: number = fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC | (sync ? fileIo.OpenMode.CREATE : 0);
    const file: fileIo.File = await openFile(path, mode);
    try {
      let offset: number = 0;
      while (offset < bytes.byteLength) {
        const length: number = Math.min(chunk.byteLength, bytes.byteLength - offset);
        chunk.set(bytes.subarray(offset, offset + length));
        const written: number = await writeFileChunk(file.fd, chunk, length);
        if (written <= 0) {
          throw new Error('文件写入未完成');
        }
        offset += written;
      }
      if (sync) {
        await fsyncFile(file.fd);
      }
    } finally {
      await closeFile(file);
    }
  } finally {
    bytes.fill(0);
    chunk.fill(0);
  }
}

async function writeAtomic(path: string, value: string, beforeCommit?: () => Promise<void>): Promise<void> {
  const temporary: string = path + '.tmp';
  let committed: boolean = false;
  try {
    await writeText(temporary, value, true);
    if (beforeCommit !== undefined) { await beforeCommit(); }
    await renameFile(temporary, path);
    committed = true;
  } finally {
    if (!committed) {
      try {
        if (await fileIo.access(temporary)) {
          await fileIo.unlink(temporary);
        }
      } catch (err) {
        CoreServices.logger.warn('CapsuleBackup', 'temporary file cleanup failed');
      }
    }
  }
}

async function deriveKey(password: string, salt: Uint8Array): Promise<cryptoFramework.SymKey> {
  const bytes: Uint8Array = encode(password);
  const params: cryptoFramework.PBKDF2Spec = {
    algName: 'PBKDF2', password: bytes, salt: salt, iterations: KDF_ROUNDS, keySize: 32
  };
  try {
    const key: cryptoFramework.DataBlob = await cryptoFramework.createKdf('PBKDF2|SHA256').generateSecret(params);
    try {
      return await cryptoFramework.createSymKeyGenerator('AES256').convertKey(key);
    } catch (err) {
      throw err as Error;
    } finally {
      key.data.fill(0);
    }
  } catch (err) {
    throw err as Error;
  } finally {
    bytes.fill(0);
  }
}

function gcmParams(iv: Uint8Array, tag: Uint8Array): cryptoFramework.GcmParamsSpec {
  return {
    algName: 'GcmParamsSpec', iv: { data: iv },
    aad: { data: encode(CAPSULE_FORMAT + '/' + ENCRYPTED_CAPSULE_VERSION) }, authTag: { data: tag }
  };
}

export async function decryptCapsuleSnapshot(raw: string, password: string): Promise<CapsuleSnapshot> {
  if (capsuleTextByteLength(raw) > MAX_CAPSULE_BYTES) {
    throw invalidCapsule();
  }
  const envelope: CapsuleEnvelope = JSON.parse(raw);
  if (!envelope || envelope.format !== CAPSULE_FORMAT || envelope.version !== ENCRYPTED_CAPSULE_VERSION ||
    typeof envelope.salt !== 'string' || typeof envelope.iv !== 'string' || typeof envelope.contents !== 'string' ||
    envelope.salt.length > 64 || envelope.iv.length > 64) {
    throw invalidCapsule();
  }
  const base64: util.Base64Helper = new util.Base64Helper();
  const salt: Uint8Array = base64.decodeSync(envelope.salt);
  const iv: Uint8Array = base64.decodeSync(envelope.iv);
  const contents: Uint8Array = base64.decodeSync(envelope.contents);
  if (salt.byteLength !== SALT_BYTES || iv.byteLength !== IV_BYTES || contents.byteLength <= TAG_BYTES) {
    throw invalidCapsule();
  }
  const split: number = contents.byteLength - TAG_BYTES;
  const key: cryptoFramework.SymKey = await deriveKey(password, salt);
  const cipher: cryptoFramework.Cipher = createAesGcmCipher();
  let clear: cryptoFramework.DataBlob;
  try {
    await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, key, gcmParams(iv, contents.subarray(split)));
    clear = await cipher.doFinal({ data: contents.subarray(0, split) });
  } catch (err) {
    throw new Error('备份密码不正确或文件已损坏');
  } finally {
    // Cipher inputs can be archive-sized; release their native backing stores
    // before parsing the clear snapshot so only the bounded JSON remains.
    salt.fill(0);
    iv.fill(0);
    contents.fill(0);
  }
  try {
    const snapshot: CapsuleSnapshot = JSON.parse(decode(clear.data));
    return readCapsuleSnapshot(snapshot, true);
  } finally {
    clear.data.fill(0);
  }
}

async function transferLandingCredentials(setting: CapsuleSetting, restore: boolean): Promise<void> {
  if (typeof setting.value !== 'string' || !setting.value.length) {
    return;
  }
  let chain: ChainAdvancedConfig;
  try {
    chain = JSON.parse(setting.value) as ChainAdvancedConfig;
  } catch (err) {
    throw invalidCapsule();
  }
  if (!chain || typeof chain !== 'object' || !chain.landing ||
    typeof chain.landing.passwordEncrypted !== 'string' || typeof chain.landing.uuidOrSecretEncrypted !== 'string') {
    throw invalidCapsule();
  }
  chain.landing.passwordEncrypted = await transferSecret(chain.landing.passwordEncrypted, restore);
  chain.landing.uuidOrSecretEncrypted = await transferSecret(chain.landing.uuidOrSecretEncrypted, restore);
  setting.value = JSON.stringify(chain);
}

async function transferSecret(secret: string, restore: boolean): Promise<string> {
  if (!secret) {
    return '';
  }
  if (restore) {
    return CoreServices.vault.encryptString(secret);
  }
  return secret.startsWith(HUKS_PAYLOAD_PREFIX) ? CoreServices.vault.decryptString(secret) : secret;
}

async function capture(context: common.Context): Promise<CapsuleSnapshot> {
  if (!CoreServices.isInitialized) {
    throw new Error('控制中枢正在加载，请稍后重试');
  }
  const prefs: preferences.Preferences = getStore(context);
  const settings: Array<CapsuleSetting> = [];
  let schedule: AutoScheduleSnapshot | null = null;
  try {
    const raw: preferences.ValueType = prefsGet(prefs, KEY_AUTO_SCHEDULE, '');
    if (typeof raw === 'string') { schedule = readAutoSchedule(raw); }
  } catch (err) {
    throw new Error('无法读取自动切换设置');
  }
  for (const field of CAPSULE_FIELDS) {
    let value: CapsuleValue = null;
    if (prefsHas(prefs, field.key)) {
      const fallback: preferences.ValueType = field.type === 'boolean' ? false : field.type === 'number' ? 0 : '';
      const saved: preferences.ValueType = prefsGet(prefs, field.key, fallback);
      if (typeof saved === 'string' || typeof saved === 'number' || typeof saved === 'boolean') {
        value = saved;
      } else {
        throw invalidCapsule();
      }
    }
    if (schedule !== null) {
      if (field.id === 'probeInterval') { value = schedule.probeIntervalSec; }
      if (field.id === 'switchCooldown') { value = schedule.switchCooldownSec; }
      if (field.id === 'autoSwitch') { value = schedule.autoSwitchEnabled; }
    }
    settings.push({ id: field.id, value: value });
  }
  const registryJson: preferences.ValueType = prefsGet(prefs, KEY_REGISTRY, '[]');
  const active: preferences.ValueType = prefsGet(prefs, KEY_ACTIVE_ID, '');
  if (typeof registryJson !== 'string' || typeof active !== 'string') {
    throw invalidCapsule();
  }
  if (capsuleTextByteLength(registryJson) > MAX_CAPSULE_BYTES) {
    throw invalidCapsule();
  }
  const registry: Array<CapsuleSubscription> = JSON.parse(registryJson);
  if (!Array.isArray(registry)) {
    throw invalidCapsule();
  }
  // The preference snapshot is collected before any yielding decryption or file IO.
  const copied: Array<CapsuleSubscriptionCopy> = [];
  let remainingBytes: number = MAX_CAPSULE_BYTES - capsuleTextByteLength(JSON.stringify(settings));
  for (const record of registry) {
    if (!record || !isCapsuleSubscriptionId(record.id)) {
      throw invalidCapsule();
    }
    const source: string = record.urlEncrypted || '';
    if (source.length > 0) {
      record.url = await CoreServices.vault.decryptString(source);
    }
    record.urlEncrypted = '';
    remainingBytes -= capsuleTextByteLength(JSON.stringify(record));
    if (remainingBytes < 0) {
      throw new Error('备份超过 64 MB');
    }
    const file: string = context.filesDir + '/' + SUB_DIR + '/' + record.id + '.yaml';
    const yaml: string | null = await fileExists(file) ? await readText(file, remainingBytes) : null;
    if (yaml !== null) {
      remainingBytes -= capsuleTextByteLength(yaml);
    }
    if (yaml === null && !/^https?:\/\//i.test(record.url)) {
      throw new Error('有本地导入的订阅缺少原始配置，请检查后重试');
    }
    copied.push({ record: record, yaml: yaml });
  }
  const chain: CapsuleSetting | undefined = settings.find((item: CapsuleSetting): boolean => item.id === CHAIN_SETTING);
  if (chain) {
    await transferLandingCredentials(chain, false);
  }
  return { settings: settings, subscriptions: copied, activeSubscription: active,
    minGainMs: schedule?.minGainMs ?? DEFAULT_AUTO_GAIN_MS };
}

export async function exportCapsule(context: common.Context, password: string, accountsJson?: string,
  isCurrent: () => boolean = (): boolean => true): Promise<boolean> {
  if (!validCapsulePassword(password)) { throw new Error('请使用 8–256 位备份密码'); }
  if (!isCurrent()) { return false; }
  const source: CapsuleApp = thisApp();
  if (accountsJson !== undefined) { decodePortableAccounts(source, source, accountsJson); }
  const snapshot: CapsuleSnapshot = readCapsuleSnapshot(await capture(context), false);
  if (!isCurrent()) { return false; }
  const sealed: string = await sealPortableCapsule(source, password, JSON.stringify(snapshot), accountsJson);
  if (!isCurrent()) { return false; }
  const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
  options.newFileNames = ['ArkWeb-' + source + '-' + new Date().toISOString().slice(0, 10) + CAPSULE_EXTENSION];
  const files: Array<string> = await saveDocument(context, options);
  if (files.length === 0) {
    return false;
  }
  if (!isCurrent()) { return false; }
  await writeText(files[0], sealed, false);
  return true;
}

export async function openCapsule(context: common.Context): Promise<CapsuleImportFile | null> {
  const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
  options.maxSelectNumber = 1;
  options.fileSuffixFilters = ['ArkWeb 备份|' + CAPSULE_EXTENSION];
  const files: Array<string> = await selectDocument(context, options);
  if (files.length === 0) {
    return null;
  }
  const archive: string = await readText(files[0]);
  const envelope: CapsuleEnvelope = JSON.parse(archive);
  if (!envelope || envelope.format !== CAPSULE_FORMAT) {
    throw invalidCapsule();
  }
  if (envelope.version === PORTABLE_VERSION) {
    return { snapshot: null, encryptedArchive: archive, version: PORTABLE_VERSION };
  }
  if (envelope.version === ENCRYPTED_CAPSULE_VERSION && typeof envelope.salt === 'string' &&
    typeof envelope.iv === 'string' && typeof envelope.contents === 'string') {
    return { snapshot: null, encryptedArchive: archive, version: ENCRYPTED_CAPSULE_VERSION };
  }
  if (envelope.version !== CAPSULE_VERSION && envelope.version !== LEGACY_PLAINTEXT_CAPSULE_VERSION) {
    throw invalidCapsule();
  }
  const snapshot: CapsuleSnapshot =
    readCapsuleSnapshot(envelope.snapshot, envelope.version === LEGACY_PLAINTEXT_CAPSULE_VERSION);
  return { snapshot: snapshot, encryptedArchive: '', version: envelope.version };
}

export async function unlockPortableBackup(raw: string, password: string): Promise<CapsuleContents> {
  const destination: CapsuleApp = thisApp();
  const opened: PortableContents = await openPortableCapsule(raw, password, destination);
  const snapshot: CapsuleSnapshot = readCapsuleSnapshot(JSON.parse(opened.proxyJson), false);
  const count: number = opened.accountsJson === undefined ? 0 :
    decodePortableAccounts(opened.source, destination, opened.accountsJson).length;
  return { source: opened.source, accountsJson: opened.accountsJson, accountCount: count,
    snapshot: snapshot, skippedAccounts: opened.skippedAccounts };
}

export async function previewCapsuleRestore(context: common.Context, incoming: CapsuleContents): Promise<CapsulePreview> {
  if (restoring) { throw new Error('正在导入，请稍后重试'); }
  await ensureNoPending(context);
  const baseline: CapsuleSnapshot = await capture(context);
  const plan: CapsuleMergePlan = planCapsuleMerge(baseline, incoming.snapshot, false);
  return { baseline: baseline, incoming: incoming, added: plan.added, changed: plan.changed,
    conflicts: plan.settingsInConflict + plan.subscriptionsInConflict };
}

// Compare immutable YAML directly. Serializing both entire archives would briefly
// duplicate potentially tens of MiB on the UI thread while the dialog closes.
function unchanged(a: CapsuleSnapshot, b: CapsuleSnapshot): boolean {
  if (a.activeSubscription !== b.activeSubscription || a.minGainMs !== b.minGainMs ||
    a.subscriptions.length !== b.subscriptions.length || JSON.stringify(a.settings) !== JSON.stringify(b.settings)) {
    return false;
  }
  for (let i = 0; i < a.subscriptions.length; i++) {
    const prior: CapsuleSubscriptionCopy = a.subscriptions[i];
    const live: CapsuleSubscriptionCopy = b.subscriptions[i];
    if (prior.yaml !== live.yaml || JSON.stringify(prior.record) !== JSON.stringify(live.record)) { return false; }
  }
  return true;
}

async function prepareJournal(prepared: CapsuleSnapshot): Promise<string> {
  // planCapsuleMerge owns detached records. Only the proxy section may enter this journal.
  const chain: CapsuleSetting | undefined =
    prepared.settings.find((item: CapsuleSetting): boolean => item.id === CHAIN_SETTING);
  if (chain) {
    await transferLandingCredentials(chain, true);
  }
  for (const copy of prepared.subscriptions) {
    const record: CapsuleSubscription = copy.record;
    record.urlEncrypted = /^https?:\/\//i.test(record.url) ? await CoreServices.vault.encryptString(record.url) : '';
    if (record.urlEncrypted.length > 0) {
      record.url = redactUrlSecrets(record.url);
    }
  }
  return JSON.stringify(prepared);
}

export async function scheduleCapsuleRestore(context: common.Context, preview: CapsulePreview,
  replace: boolean, importAccounts: (source: CapsuleApp, data: string) => Promise<number>,
  isCurrent: () => boolean): Promise<CapsuleRestoreResult> {
  if (restoring || !isCurrent()) { throw new Error('导入已取消'); }
  restoring = true;
  const result: CapsuleRestoreResult = { accountsAdded: 0, proxy: 'unchanged' };
  try {
    await ensureNoPending(context);
    const incoming: CapsuleContents = preview.incoming;
    const plan: CapsuleMergePlan = planCapsuleMerge(preview.baseline, incoming.snapshot, replace);
    const verify: () => Promise<void> = async (): Promise<void> => {
      if (!unchanged(preview.baseline, await capture(context)) || !isCurrent()) {
        throw new Error('本机数据已变更，请重新导入');
      }
    };
    const commit: () => Promise<void> = async (): Promise<void> => {
      await ensureNoPending(context);
      await verify();
      if (incoming.accountsJson !== undefined) {
        if (!incoming.source || !incoming.accountCount) { throw invalidCapsule(); }
        result.accountsAdded = await importAccounts(incoming.source, incoming.accountsJson);
        if (plan.changed) { await verify(); }
      }
    };
    if (!plan.changed) {
      if (incoming.accountsJson !== undefined) { await commit(); }
      return result;
    }
    // Stage and fsync first. Account addition is independently atomic and idempotent.
    // If the final rename fails, report that partial outcome so retry is safe.
    await writeAtomic(context.filesDir + PENDING_RESTORE, await prepareJournal(plan.snapshot), commit);
    try {
      const bundle = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      const want: Want = { bundleName: bundle.name, abilityName: 'EntryAbility' };
      context.getApplicationContext().restartApp(want);
      result.proxy = 'restarting';
    } catch (_) {
      result.proxy = 'pending';
      CoreServices.logger.warn('CapsuleBackup', 'restart deferred until next launch');
    }
    return result;
  } catch (err) {
    if (result.accountsAdded > 0) { result.proxy = 'failed'; return result; }
    throw err as Error;
  } finally { restoring = false; }
}

/**
 * Runs on every cold start before the proxy gate can open, and AppCoordinator
 * fails init on any rejection. A journal that cannot be applied must therefore
 * never stay in place, or every launch and every 重试 fails the same way.
 */
export async function applyPendingCapsuleRestore(context: common.Context): Promise<void> {
  const journal: string = context.filesDir + PENDING_RESTORE;
  // A failed probe is an I/O fault, not evidence against the journal: keep it and fail this init.
  if (!await fileExists(journal)) {
    return;
  }
  const snapshot: CapsuleSnapshot | null = await readPendingRestore(journal);
  if (snapshot === null) {
    await setAsidePendingRestore(context, journal, 'unreadable');
    return;
  }
  const prefs: preferences.Preferences = getStore(context);
  const keys: Array<string> = restoredPreferenceKeys();
  const previous: Map<string, preferences.ValueType> = readPreferences(prefs, keys);
  try {
    await writeRestoredState(context, snapshot, prefs);
  } catch (err) {
    // Undo half-applied in-memory values; the shared store would otherwise flush them later.
    rollbackPreferences(prefs, keys, previous);
    restoreApplyFailures++;
    if (restoreApplyFailures < MAX_RESTORE_APPLY_ATTEMPTS) {
      throw err as Error;
    }
    restoreApplyFailures = 0;
    await setAsidePendingRestore(context, journal, 'apply failed');
    return;
  }
  restoreApplyFailures = 0;
  await removeFile(journal);
}

/** Null when the journal is truncated, undecodable or invalid, which repeats on every read. */
async function readPendingRestore(journal: string): Promise<CapsuleSnapshot | null> {
  try {
    const archived: CapsuleSnapshot = JSON.parse(await readText(journal));
    return readCapsuleSnapshot(archived, true);
  } catch (err) {
    return null;
  }
}

/** Moves the journal out of the boot path (deleting it if rename fails) and tells the UI once. */
async function setAsidePendingRestore(context: common.Context, journal: string, reason: string): Promise<void> {
  CoreServices.logger.warn('CapsuleBackup', 'pending restore set aside: ' + reason);
  try {
    await renameFile(journal, journal + REJECTED_RESTORE_SUFFIX);
  } catch (renameErr) {
    try {
      await removeFile(journal);
    } catch (removeErr) {
      // Boot still continues; only a later import stays blocked until the file can be removed.
      CoreServices.logger.warn('CapsuleBackup', 'pending restore could not be moved or removed');
    }
  }
  try {
    context.eventHub.emit(CAPSULE_RESTORE_REJECTED_EVENT);
  } catch (emitErr) {
    // No ability eventHub (background start or harness): nothing to notify.
  }
}

function restoredPreferenceKeys(): Array<string> {
  const keys: Array<string> = [KEY_AUTO_SCHEDULE, KEY_REGISTRY, KEY_ACTIVE_ID];
  for (const field of CAPSULE_FIELDS) {
    keys.push(field.key);
  }
  return keys;
}

function readPreferences(prefs: preferences.Preferences, keys: Array<string>): Map<string, preferences.ValueType> {
  const values: Map<string, preferences.ValueType> = new Map<string, preferences.ValueType>();
  for (const key of keys) {
    if (prefsHas(prefs, key)) {
      values.set(key, prefsGet(prefs, key, ''));
    }
  }
  return values;
}

function rollbackPreferences(prefs: preferences.Preferences, keys: Array<string>,
  previous: Map<string, preferences.ValueType>): void {
  for (const key of keys) {
    const value: preferences.ValueType | undefined = previous.get(key);
    try {
      if (value === undefined) {
        prefsDelete(prefs, key);
      } else {
        prefsPut(prefs, key, value);
      }
    } catch (err) {
      CoreServices.logger.warn('CapsuleBackup', 'restore rollback skipped a preference');
    }
  }
}

async function writeRestoredState(context: common.Context, snapshot: CapsuleSnapshot,
  prefs: preferences.Preferences): Promise<void> {
  const dir: string = context.filesDir + '/' + SUB_DIR;
  if (snapshot.subscriptions.length > 0 && !await fileExists(dir)) {
    await makeDir(dir);
  }
  const registry: Array<CapsuleSubscription> = [];
  for (const copy of snapshot.subscriptions) {
    const base: string = dir + '/' + copy.record.id;
    const yaml: string = base + '.yaml';
    const parsed: string = base + '.parsed.json';
    if (copy.yaml !== null) {
      await writeAtomic(yaml, copy.yaml);
    } else if (await fileExists(yaml)) {
      await removeFile(yaml);
    }
    if (await fileExists(parsed)) {
      await removeFile(parsed);
    }
    registry.push(copy.record);
  }
  const mixedPortSetting: CapsuleSetting | undefined = snapshot.settings.find((item: CapsuleSetting): boolean =>
    item.id === 'mixedPort');
  const controllerPortSetting: CapsuleSetting | undefined = snapshot.settings.find((item: CapsuleSetting): boolean =>
    item.id === 'controllerPort');
  const ports: ListenerPortValues = {
    mixedPort: mixedPortSetting && typeof mixedPortSetting.value === 'number'
      ? mixedPortSetting.value : DEFAULT_MIXED_PORT,
    controllerPort: controllerPortSetting && typeof controllerPortSetting.value === 'number'
      ? controllerPortSetting.value : DEFAULT_CONTROLLER_PORT
  };
  resolveListenerPorts(ports, ports.mixedPort, ports.controllerPort);
  if (mixedPortSetting) { mixedPortSetting.value = ports.mixedPort; }
  if (controllerPortSetting) { controllerPortSetting.value = ports.controllerPort; }
  for (const field of CAPSULE_FIELDS) {
    const setting: CapsuleSetting | undefined =
      snapshot.settings.find((item: CapsuleSetting): boolean => item.id === field.id);
    if (setting && setting.value !== null) {
      prefsPut(prefs, field.key, setting.value);
    } else {
      prefsDelete(prefs, field.key);
    }
  }
  const probe: CapsuleValue = snapshot.settings.find((item: CapsuleSetting): boolean => item.id === 'probeInterval')?.value ?? null;
  const cooldown: CapsuleValue = snapshot.settings.find((item: CapsuleSetting): boolean => item.id === 'switchCooldown')?.value ?? null;
  const enabled: CapsuleValue = snapshot.settings.find((item: CapsuleSetting): boolean => item.id === 'autoSwitch')?.value ?? null;
  if (typeof probe === 'number' && typeof cooldown === 'number' && typeof enabled === 'boolean') {
    const schedule: AutoScheduleSnapshot = { probeIntervalSec: probe, switchCooldownSec: cooldown,
      autoSwitchEnabled: enabled, minGainMs: snapshot.minGainMs ?? DEFAULT_AUTO_GAIN_MS };
    prefsPut(prefs, KEY_AUTO_SCHEDULE, JSON.stringify(schedule));
  } else {
    prefsDelete(prefs, KEY_AUTO_SCHEDULE);
  }
  prefsPut(prefs, KEY_REGISTRY, JSON.stringify(registry));
  prefsPut(prefs, KEY_ACTIVE_ID, snapshot.activeSubscription);
  await prefsFlush(prefs);
}
