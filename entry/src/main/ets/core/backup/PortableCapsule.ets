/** Password-protected transfer format shared by the four ArkWeb applications. */
import { util } from '@kit.ArkTS';
import lazy { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { CAPSULE_FORMAT, MAX_CAPSULE_BYTES } from './CapsuleBackupCodec';

import { CapsuleApp, supported, canImportAccounts } from './CapsuleAppPolicy';
export { CapsuleApp, canImportAccounts, capsuleApp } from './CapsuleAppPolicy';

export const PORTABLE_VERSION: number = 4;
const BLOCK_CHARS: number = 64 * 1024;
const MAX_BLOCKS: number = Math.ceil(MAX_CAPSULE_BYTES / (BLOCK_CHARS - 1)) + 1;
const MAX_TEXT_BLOCK: number = Math.ceil((BLOCK_CHARS * 3 + 16) / 3) * 4;
const TAG_BYTES: number = 16;
const KDF_ROUNDS: number = 600000;
const BAD_ARCHIVE: string = '备份密码不正确或文件已损坏';

export interface PortableContents {
  source: CapsuleApp;
  proxyJson: string;
  accountsJson?: string;
  skippedAccounts: boolean;
}

interface PortableEnvelope {
  format: string;
  version: number;
  source: CapsuleApp;
  salt: string;
  nonce: string;
  proxy: Array<string>;
  accounts?: Array<string>;
}

interface ArchiveContext {
  source: CapsuleApp;
  nonce: Uint8Array;
  proxyCount: number;
  accountCount: number;
  key: cryptoFramework.SymKey;
}

export function validCapsulePassword(password: string): boolean {
  return typeof password === 'string' && password.trim().length >= 8 && password.length <= 256;
}

function utf8(value: string): Uint8Array {
  return new util.TextEncoder().encodeInto(value);
}

function splitBlocks(value: string): Array<string> {
  if (typeof value !== 'string' || value.length === 0 || value.length > MAX_CAPSULE_BYTES) {
    throw new Error('备份内容为空或超过大小限制');
  }
  const result: Array<string> = [];
  let start: number = 0;
  while (start < value.length) {
    let stop: number = Math.min(value.length, start + BLOCK_CHARS);
    const end: number = value.charCodeAt(stop - 1);
    if (stop < value.length && end >= 0xD800 && end <= 0xDBFF) { stop--; }
    result.push(value.slice(start, stop));
    start = stop;
  }
  return result;
}

async function derive(password: string, salt: Uint8Array): Promise<cryptoFramework.SymKey> {
  const bytes: Uint8Array = utf8(password);
  let raw: cryptoFramework.DataBlob | undefined = undefined;
  try {
    const spec: cryptoFramework.PBKDF2Spec = {
      algName: 'PBKDF2', password: bytes, salt: salt, iterations: KDF_ROUNDS, keySize: 32
    };
    raw = await cryptoFramework.createKdf('PBKDF2|SHA256').generateSecret(spec);
    return await cryptoFramework.createSymKeyGenerator('AES256').convertKey(raw);
  } catch (_) {
    throw new Error('无法创建备份密钥');
  } finally {
    bytes.fill(0);
    raw?.data.fill(0);
  }
}

function clearKey(key: cryptoFramework.SymKey): void {
  try { key.clearMem(); } catch (_) { /* A released provider key cannot be reused. */ }
}

// A fresh salt creates a new key per archive. IVs are distinct for each block,
// including the same block index in different sections. Both counts, source,
// version, section and order are authenticated to reject splicing and truncation.
function params(ctx: ArchiveContext, accounts: boolean, index: number, tag: Uint8Array): cryptoFramework.GcmParamsSpec {
  const iv: Uint8Array = new Uint8Array(12);
  iv.set(ctx.nonce);
  iv[8] = accounts ? 1 : 0;
  iv[9] = (index >>> 16) & 255;
  iv[10] = (index >>> 8) & 255;
  iv[11] = index & 255;
  const aad: string = [CAPSULE_FORMAT, PORTABLE_VERSION.toString(), ctx.source,
    ctx.proxyCount.toString(), ctx.accountCount.toString(), accounts ? 'accounts' : 'proxy', index.toString()].join('/');
  return { algName: 'GcmParamsSpec', iv: { data: iv }, aad: { data: utf8(aad) }, authTag: { data: tag } };
}

async function encryptBlocks(ctx: ArchiveContext, parts: Array<string>, accounts: boolean): Promise<Array<string>> {
  const base64: util.Base64Helper = new util.Base64Helper();
  const result: Array<string> = [];
  let size: number = 0;
  for (let i = 0; i < parts.length; i++) {
    const clear: Uint8Array = utf8(parts[i]);
    try {
      const cipher: cryptoFramework.Cipher = cryptoFramework.createCipher('AES256|GCM|NoPadding');
      await cipher.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, ctx.key,
        params(ctx, accounts, i, new Uint8Array(TAG_BYTES)));
      const sealed: cryptoFramework.DataBlob = await cipher.doFinal({ data: clear });
      if (sealed.data.byteLength !== clear.length + TAG_BYTES) { throw new Error('备份未完整加密'); }
      const encoded: string = await base64.encodeToString(sealed.data);
      size += encoded.length;
      if (size > MAX_CAPSULE_BYTES) { throw new Error('备份超过 64 MB'); }
      result.push(encoded);
    } catch (err) {
      throw err as Error;
    } finally {
      clear.fill(0);
    }
  }
  return result;
}

function decodeCanonical(text: string, expectedLength: number): Uint8Array {
  const base64: util.Base64Helper = new util.Base64Helper();
  try {
    const decoded: Uint8Array = base64.decodeSync(text);
    if (decoded.length !== expectedLength || base64.encodeToStringSync(decoded) !== text) {
      throw new Error(BAD_ARCHIVE);
    }
    return decoded;
  } catch (_) {
    throw new Error(BAD_ARCHIVE);
  }
}

async function decryptBlocks(ctx: ArchiveContext, blocks: Array<string>, accounts: boolean): Promise<string> {
  const base64: util.Base64Helper = new util.Base64Helper();
  const result: Array<string> = [];
  for (let i = 0; i < blocks.length; i++) {
    let clear: cryptoFramework.DataBlob | undefined = undefined;
    try {
      const bytes: Uint8Array = await base64.decode(blocks[i]);
      const split: number = bytes.byteLength - TAG_BYTES;
      if (split < 1 || base64.encodeToStringSync(bytes) !== blocks[i]) { throw new Error(BAD_ARCHIVE); }
      const cipher: cryptoFramework.Cipher = cryptoFramework.createCipher('AES256|GCM|NoPadding');
      await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, ctx.key, params(ctx, accounts, i, bytes.slice(split)));
      clear = await cipher.doFinal({ data: bytes.slice(0, split) });
      if (clear.data.byteLength !== split) { throw new Error(BAD_ARCHIVE); }
      result.push(util.TextDecoder.create('utf-8', { fatal: true, ignoreBOM: true }).decodeToString(clear.data));
    } catch (_) {
      throw new Error(BAD_ARCHIVE);
    } finally {
      clear?.data.fill(0);
    }
  }
  return result.join('');
}

function validBlocks(blocks: Array<string>): boolean {
  if (!Array.isArray(blocks) || blocks.length === 0 || blocks.length > MAX_BLOCKS) { return false; }
  return blocks.every((text: string): boolean => typeof text === 'string' &&
    text.length >= 24 && text.length <= MAX_TEXT_BLOCK && text.length % 4 === 0);
}

export async function sealPortableCapsule(source: CapsuleApp, password: string, proxyJson: string,
  accountsJson?: string): Promise<string> {
  if (!supported(source) || !validCapsulePassword(password)) { throw new Error('请使用 8–256 位备份密码'); }
  const proxy: Array<string> = splitBlocks(proxyJson);
  const accounts: Array<string> = accountsJson === undefined ? [] : splitBlocks(accountsJson);
  let random: Uint8Array;
  try {
    random = (await cryptoFramework.createRandom().generateRandom(24)).data;
  } catch (_) { throw new Error('无法生成随机数'); }
  if (random.length !== 24) { throw new Error('无法生成随机数'); }
  const salt: Uint8Array = random.slice(0, 16);
  const nonce: Uint8Array = random.slice(16);
  const key: cryptoFramework.SymKey = await derive(password, salt);
  const ctx: ArchiveContext = {
    source: source, key: key, nonce: nonce, proxyCount: proxy.length, accountCount: accounts.length
  };
  try {
    const base64: util.Base64Helper = new util.Base64Helper();
    const envelope: PortableEnvelope = {
      format: CAPSULE_FORMAT, version: PORTABLE_VERSION, source: source,
      salt: base64.encodeToStringSync(salt), nonce: base64.encodeToStringSync(nonce),
      proxy: await encryptBlocks(ctx, proxy, false)
    };
    if (accounts.length > 0) { envelope.accounts = await encryptBlocks(ctx, accounts, true); }
    const encoded: string = JSON.stringify(envelope);
    if (encoded.length > MAX_CAPSULE_BYTES) { throw new Error('备份超过 64 MB'); }
    return encoded;
  } catch (err) {
    throw err as Error;
  } finally {
    clearKey(key);
  }
}

export async function openPortableCapsule(raw: string, password: string, destination: CapsuleApp):
  Promise<PortableContents> {
  if (!supported(destination) || typeof raw !== 'string' || raw.length > MAX_CAPSULE_BYTES ||
    !validCapsulePassword(password)) { throw new Error(BAD_ARCHIVE); }
  let env: PortableEnvelope;
  try { env = JSON.parse(raw) as PortableEnvelope; } catch (_) { throw new Error(BAD_ARCHIVE); }
  if (!env || env.format !== CAPSULE_FORMAT || env.version !== PORTABLE_VERSION ||
    !supported(env.source) || typeof env.salt !== 'string' || env.salt.length !== 24 ||
    typeof env.nonce !== 'string' || env.nonce.length !== 12 || !validBlocks(env.proxy) ||
    (env.accounts !== undefined && !validBlocks(env.accounts))) { throw new Error(BAD_ARCHIVE); }
  const salt: Uint8Array = decodeCanonical(env.salt, 16);
  const nonce: Uint8Array = decodeCanonical(env.nonce, 8);
  const key: cryptoFramework.SymKey = await derive(password, salt);
  const ctx: ArchiveContext = {
    source: env.source, key: key, nonce: nonce, proxyCount: env.proxy.length, accountCount: env.accounts?.length ?? 0
  };
  try {
    const proxy: string = await decryptBlocks(ctx, env.proxy, false);
    const result: PortableContents = {
      source: env.source, proxyJson: proxy, skippedAccounts: env.accounts !== undefined
    };
    if (env.accounts !== undefined && canImportAccounts(env.source, destination)) {
      result.accountsJson = await decryptBlocks(ctx, env.accounts, true);
      result.skippedAccounts = false;
    }
    return result;
  } finally {
    clearKey(key);
  }
}
