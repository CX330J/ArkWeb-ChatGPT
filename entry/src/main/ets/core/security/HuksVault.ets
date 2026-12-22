/**
 * HuksVault.ets — HUKS-backed AES-256-GCM secure vault.
 *
 * Implements `ISecureVault` from the locked Phase 0 contracts using the
 * HarmonyOS Universal Keystore Kit (API 26 signatures, verified against
 * `@ohos.security.huks.d.ts` and the official AES/GCM/NoPadding guide):
 *
 * - Key: `AES256 / GCM / PADDING_NONE`, generated in HUKS (hardware-backed
 *   where the device offers a TEE), non-exportable.
 * - IV/nonce: 12 random bytes from CryptoArchitectureKit
 *   (`cryptoFramework.createRandom().generateRandomSync`) — never a PRNG.
 * - Envelope framing (pure, unit-testable without TEE):
 *       byte 0      : version (0x01)
 *       bytes 1..12 : IV / nonce
 *       bytes 13..  : ciphertext (last 16 bytes = GCM tag)
 *   i.e. the combined ciphertext||tag that HUKS returns from encryption.
 * - String payload: `'huks1:' + Base64(envelope)`.
 *
 * GCM session semantics (per official docs):
 * - ENCRYPT: initSession(properties with HUKS_TAG_NONCE) → finishSession
 *   with plaintext `inData`; `outData` = ciphertext||tag (combined).
 * - DECRYPT: initSession with `HUKS_TAG_AE_TAG` = last 16 bytes of the
 *   combined blob plus the same `HUKS_TAG_NONCE`; finishSession with
 *   `inData` = combined blob minus its last 16 bytes → plaintext.
 *
 * NOTE — zero `@kit.ArkTS` dependency: Base64 and UTF-8 conversion are
 * implemented in pure ArkTS below (RFC 4648 alphabet, full Unicode). The
 * DevEco local unit-test runner stubs `util.Base64Helper`/`TextEncoder` as
 * no-op mocks, so self-contained helpers are the only way to make framing
 * tests pass on BOTH the device and the local JSVM test target.
 */
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { huks } from '@kit.UniversalKeystoreKit';
import { BusinessError, SuppressWarnings, SuppressWarningsType } from '@kit.BasicServicesKit';
import { ISecureVault } from '../../contracts/CoreContracts';
import { RetryableInit } from '../RetryableInit';
import { appLogger } from '../logging/SafeLogger';

const TAG: string = 'HuksVault';

/** HUKS error: the queried key does not exist (safe to generate). */
export const HUKS_ERROR_KEY_NOT_FOUND: number = 12000011;
/** HUKS error: a key with the same alias already exists (API 20+). */
export const HUKS_ERROR_KEY_ALREADY_EXISTS: number = 12000017;

/** HUKS key alias for the vault master key (v1). */
export const VAULT_KEY_ALIAS: string = 'arkweb_chatgpt_vault_v1';

/** Envelope format version byte. */
export const ENVELOPE_VERSION: number = 1;

/** AES-GCM standard nonce length in bytes. */
export const IV_LENGTH_BYTES: number = 12;

/** GCM authentication tag length in bytes, as appended by HUKS. */
export const GCM_TAG_LENGTH_BYTES: number = 16;

/** Prefix marking a payload as a v1 HUKS-encrypted string. */
export const HUKS_PAYLOAD_PREFIX: string = 'huks1:';

/** Minimum plausible envelope size: version + IV + tag. */
const MIN_ENVELOPE_BYTES: number = 1 + IV_LENGTH_BYTES + GCM_TAG_LENGTH_BYTES;

/** Bound HUKS work buffers to keep malformed/caller-controlled input bounded. */
export const MAX_VAULT_INPUT_BYTES: number = 1024 * 1024;
/** Maximum framed size produced for a maximum-size plaintext. */
export const MAX_VAULT_ENVELOPE_BYTES: number = MAX_VAULT_INPUT_BYTES + MIN_ENVELOPE_BYTES;
/** Maximum canonical Base64 characters for a bounded envelope. */
export const MAX_VAULT_BASE64_CHARS: number = Math.ceil(MAX_VAULT_ENVELOPE_BYTES / 3) * 4;

/** Standard RFC 4648 Base64 alphabet (index === 6-bit value). */
const BASE64_ALPHABET: string =
  'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

// ==================== Pure codec helpers (unit-testable) ====================

/**
 * Standard Base64 encode. Pure ArkTS — no runtime module dependency, so it
 * behaves identically on device and in the local unit-test JSVM.
 */
export function encodeBase64(bytes: Uint8Array): string {
  let out: string = '';
  let i: number = 0;
  while (i + 3 <= bytes.length) {
    const n: number = (bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2];
    out += BASE64_ALPHABET.charAt((n >> 18) & 63);
    out += BASE64_ALPHABET.charAt((n >> 12) & 63);
    out += BASE64_ALPHABET.charAt((n >> 6) & 63);
    out += BASE64_ALPHABET.charAt(n & 63);
    i += 3;
  }
  const remaining: number = bytes.length - i;
  if (remaining === 1) {
    const n: number = bytes[i] << 16;
    out += BASE64_ALPHABET.charAt((n >> 18) & 63);
    out += BASE64_ALPHABET.charAt((n >> 12) & 63);
    out += '==';
  } else if (remaining === 2) {
    const n: number = (bytes[i] << 16) | (bytes[i + 1] << 8);
    out += BASE64_ALPHABET.charAt((n >> 18) & 63);
    out += BASE64_ALPHABET.charAt((n >> 12) & 63);
    out += BASE64_ALPHABET.charAt((n >> 6) & 63);
    out += '=';
  }
  return out;
}

/**
 * Standard Base64 decode. Pure ArkTS. Throws Error on characters outside
 * the alphabet — callers on the decrypt path treat that as corrupt payload.
 * Padding '=' and whitespace are tolerated and ignored.
 */
export function decodeBase64(str: string): Uint8Array {
  let clean: string = '';
  for (let i = 0; i < str.length; i++) {
    const ch: string = str.charAt(i);
    if (ch === ' ' || ch === '\t' || ch === '\r' || ch === '\n' || ch === '=') {
      continue;
    }
    clean += ch;
  }
  const out: number[] = [];
  let buffer: number = 0;
  let bits: number = 0;
  for (let i = 0; i < clean.length; i++) {
    const v: number = BASE64_ALPHABET.indexOf(clean.charAt(i));
    if (v < 0) {
      throw new Error('decodeBase64: invalid character at index ' + i.toString());
    }
    buffer = (buffer << 6) | v;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      out.push((buffer >> bits) & 0xFF);
    }
  }
  return new Uint8Array(out);
}

/**
 * Encodes a JS string to UTF-8 bytes. Pure ArkTS with correct surrogate
 * pair handling (astral code points included).
 */
export function utf8Encode(text: string): Uint8Array {
  const out: number[] = [];
  let i: number = 0;
  while (i < text.length) {
    let code: number = text.charCodeAt(i);
    if (code >= 0xD800 && code <= 0xDBFF && i + 1 < text.length) {
      const low: number = text.charCodeAt(i + 1);
      if (low >= 0xDC00 && low <= 0xDFFF) {
        code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
        i++;
      }
    }
    if (code < 0x80) {
      out.push(code);
    } else if (code < 0x800) {
      out.push(0xC0 | (code >> 6));
      out.push(0x80 | (code & 0x3F));
    } else if (code < 0x10000) {
      out.push(0xE0 | (code >> 12));
      out.push(0x80 | ((code >> 6) & 0x3F));
      out.push(0x80 | (code & 0x3F));
    } else {
      out.push(0xF0 | (code >> 18));
      out.push(0x80 | ((code >> 12) & 0x3F));
      out.push(0x80 | ((code >> 6) & 0x3F));
      out.push(0x80 | (code & 0x3F));
    }
    i++;
  }
  return new Uint8Array(out);
}

/**
 * Decodes UTF-8 bytes to a JS string. Pure ArkTS; malformed sequences are
 * replaced with U+FFFD instead of throwing (never crash on corrupt data).
 */
export function utf8Decode(bytes: Uint8Array): string {
  let out: string = '';
  let i: number = 0;
  while (i < bytes.length) {
    const b: number = bytes[i];
    let code: number;
    let extra: number;
    if (b < 0x80) {
      code = b;
      extra = 0;
    } else if ((b & 0xE0) === 0xC0) {
      code = b & 0x1F;
      extra = 1;
    } else if ((b & 0xF0) === 0xE0) {
      code = b & 0x0F;
      extra = 2;
    } else if ((b & 0xF8) === 0xF0) {
      code = b & 0x07;
      extra = 3;
    } else {
      code = 0xFFFD;
      extra = 0;
    }
    i++;
    let valid: boolean = true;
    for (let k = 0; k < extra; k++) {
      if (i >= bytes.length || (bytes[i] & 0xC0) !== 0x80) {
        valid = false;
        break;
      }
      code = (code << 6) | (bytes[i] & 0x3F);
      i++;
    }
    if (!valid) {
      out += String.fromCharCode(0xFFFD);
      continue;
    }
    if (code >= 0x10000) {
      const v: number = code - 0x10000;
      out += String.fromCharCode(0xD800 + (v >> 10));
      out += String.fromCharCode(0xDC00 + (v & 0x3FF));
    } else {
      out += String.fromCharCode(code);
    }
  }
  return out;
}

/** Typed result of `unpackEnvelope` (named class — strict ArkTS). */
export class EnvelopeParts {
  public readonly version: number;
  public readonly iv: Uint8Array;
  /** Ciphertext with the GCM tag still appended (HUKS combined form). */
  public readonly body: Uint8Array;

  constructor(version: number, iv: Uint8Array, body: Uint8Array) {
    this.version = version;
    this.iv = iv;
    this.body = body;
  }
}

/**
 * Packs version || IV || body into the wire envelope.
 * Throws Error when the body is empty or the IV has the wrong length —
 * corrupt framing must never be persisted silently.
 */
export function packEnvelope(version: number, iv: Uint8Array, body: Uint8Array): Uint8Array {
  if (iv.length !== IV_LENGTH_BYTES) {
    throw new Error('packEnvelope: IV must be ' + IV_LENGTH_BYTES.toString() + ' bytes, got '
      + iv.length.toString());
  }
  if (body.length === 0) {
    throw new Error('packEnvelope: body must not be empty');
  }
  const out: Uint8Array = new Uint8Array(1 + iv.length + body.length);
  out[0] = version;
  out.set(iv, 1);
  out.set(body, 1 + iv.length);
  return out;
}

/**
 * Unpacks the wire envelope. Returns the version, IV and combined body.
 * Throws Error on truncated or unknown-version framing.
 */
export function unpackEnvelope(envelope: Uint8Array): EnvelopeParts {
  if (envelope.length < MIN_ENVELOPE_BYTES) {
    throw new Error('unpackEnvelope: envelope too short (' + envelope.length.toString() + ' bytes)');
  }
  const version: number = envelope[0];
  if (version !== ENVELOPE_VERSION) {
    throw new Error('unpackEnvelope: unsupported version ' + version.toString());
  }
  const iv: Uint8Array = envelope.slice(1, 1 + IV_LENGTH_BYTES);
  const body: Uint8Array = envelope.slice(1 + IV_LENGTH_BYTES);
  if (body.length < GCM_TAG_LENGTH_BYTES) {
    throw new Error('unpackEnvelope: body shorter than GCM tag (' + body.length.toString() + ' bytes)');
  }
  return new EnvelopeParts(version, iv, body);
}

// ==================== HUKS options builders (internal) ====================

/** Tags for generating the vault master key. */
function makeGenerateProperties(): huks.HuksParam[] {
  const params: huks.HuksParam[] = [
    { tag: huks.HuksTag.HUKS_TAG_ALGORITHM, value: huks.HuksKeyAlg.HUKS_ALG_AES },
    { tag: huks.HuksTag.HUKS_TAG_KEY_SIZE, value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256 },
    { tag: huks.HuksTag.HUKS_TAG_PURPOSE,
      value: huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT | huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_DECRYPT },
    { tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE, value: huks.HuksCipherMode.HUKS_MODE_GCM },
    { tag: huks.HuksTag.HUKS_TAG_PADDING, value: huks.HuksKeyPadding.HUKS_PADDING_NONE }
  ];
  return params;
}

/** Base session properties: algorithm binding + nonce. */
function makeSessionProperties(purpose: huks.HuksKeyPurpose, nonce: Uint8Array): huks.HuksParam[] {
  const params: huks.HuksParam[] = [
    { tag: huks.HuksTag.HUKS_TAG_ALGORITHM, value: huks.HuksKeyAlg.HUKS_ALG_AES },
    { tag: huks.HuksTag.HUKS_TAG_KEY_SIZE, value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256 },
    { tag: huks.HuksTag.HUKS_TAG_PURPOSE, value: purpose },
    { tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE, value: huks.HuksCipherMode.HUKS_MODE_GCM },
    { tag: huks.HuksTag.HUKS_TAG_PADDING, value: huks.HuksKeyPadding.HUKS_PADDING_NONE },
    { tag: huks.HuksTag.HUKS_TAG_NONCE, value: nonce }
  ];
  return params;
}

/**
 * Encrypts one payload: initSession(ENCRYPT props + NONCE) →
 * finishSession(plaintext). Returns the combined ciphertext||tag.
 */
async function gcmEncrypt(nonce: Uint8Array, plain: Uint8Array): Promise<Uint8Array> {
  const workingPlain: Uint8Array = plain.slice();
  const options: huks.HuksOptions = {
    properties: makeSessionProperties(huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT, nonce),
    inData: workingPlain
  };
  let sessionHandle: huks.HuksSessionHandle | null = null;
  let finishCompleted: boolean = false;
  try {
    sessionHandle = await huks.initSession(VAULT_KEY_ALIAS, options);
    const result: huks.HuksReturnResult = await huks.finishSession(sessionHandle.handle, options);
    finishCompleted = true;
    const outData: Uint8Array | undefined = result.outData;
    if (outData === undefined || outData.length === 0) {
      throw new Error('HuksVault: HUKS encrypt produced no output data');
    }
    return outData;
  } catch (err) {
    if (sessionHandle !== null && !finishCompleted) {
      try {
        await huks.abortSession(sessionHandle.handle, options);
      } catch (abortErr) {
        appLogger.warn(TAG, 'HUKS encrypt abort failed');
      }
    }
    // Rethrow unchanged: callers surface the contextual HUKS failure and the
    // vault stays fail-closed. Swallowing here would return bogus ciphertext.
    throw err as Error;
  } finally {
    workingPlain.fill(0);
  }
}

/**
 * Decrypts one payload: initSession(DECRYPT props + NONCE + AE_TAG) →
 * finishSession(ciphertext-only). `combined` must be ciphertext||tag.
 */
async function gcmDecrypt(nonce: Uint8Array, combined: Uint8Array): Promise<Uint8Array> {
  if (combined.length <= GCM_TAG_LENGTH_BYTES) {
    throw new Error('HuksVault: combined payload too short to contain a GCM tag');
  }
  const aeadTag: Uint8Array = combined.slice(combined.length - GCM_TAG_LENGTH_BYTES);
  const cipherOnly: Uint8Array = combined.slice(0, combined.length - GCM_TAG_LENGTH_BYTES);
  const props: huks.HuksParam[] = makeSessionProperties(huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_DECRYPT, nonce);
  props.push({ tag: huks.HuksTag.HUKS_TAG_AE_TAG, value: aeadTag });
  const options: huks.HuksOptions = {
    properties: props,
    inData: cipherOnly
  };
  let sessionHandle: huks.HuksSessionHandle | null = null;
  let finishCompleted: boolean = false;
  try {
    sessionHandle = await huks.initSession(VAULT_KEY_ALIAS, options);
    const result: huks.HuksReturnResult = await huks.finishSession(sessionHandle.handle, options);
    finishCompleted = true;
    const outData: Uint8Array | undefined = result.outData;
    if (outData === undefined || outData.length === 0) {
      throw new Error('HuksVault: HUKS decrypt produced no output data');
    }
    return outData;
  } catch (err) {
    if (sessionHandle !== null && !finishCompleted) {
      try {
        await huks.abortSession(sessionHandle.handle, options);
      } catch (abortErr) {
        appLogger.warn(TAG, 'HUKS decrypt abort failed');
      }
    }
    // Rethrow unchanged: a failed decrypt must never look like empty
    // plaintext (that would silently drop an account session).
    throw err as Error;
  } finally {
    aeadTag.fill(0);
    cipherOnly.fill(0);
  }
}

// ==================== The vault ====================

/** Numeric BusinessError code of a caught object (-1 when unavailable). */
function huksErrorCode(err: Object): number {
  const business: BusinessError = err as BusinessError;
  return typeof business.code === 'number' ? business.code : -1;
}

/**
 * Hardware-backed secure vault. One process-wide master key; every
 * `encryptBytes` call draws a fresh random nonce, so identical plaintexts
 * map to different ciphertexts (GCM nonce-misuse safety).
 */
export class HuksVault implements ISecureVault {
  private ready: boolean = false;
  /**
   * P1-APP-9: a failed init is retryable — RetryableInit clears its in-flight
   * slot on rejection instead of caching it for the process lifetime.
   */
  private readonly initGate: RetryableInit = new RetryableInit();

  /**
   * Idempotent async init: ensures the HUKS master key exists (generates it
   * on first use). Concurrent callers share one in-flight promise; a failed
   * attempt can be retried by the next caller.
   */
  init(): Promise<void> {
    return this.initGate.run((): Promise<void> => {
      return this.ensureKey().then((): void => {
        this.ready = true;
      });
    });
  }

  /** Whether `init` has completed successfully. */
  isReady(): boolean {
    return this.ready;
  }

  encryptBytes(plain: Uint8Array): Promise<Uint8Array> {
    return this.runEnvelope(plain, huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT);
  }

  decryptBytes(cipher: Uint8Array): Promise<Uint8Array> {
    return this.runEnvelope(cipher, huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_DECRYPT);
  }

  encryptString(plainText: string): Promise<string> {
    const plainBytes: Uint8Array = utf8Encode(plainText);
    return this.encryptBytes(plainBytes).then((envelope: Uint8Array): string => {
      try {
        return HUKS_PAYLOAD_PREFIX + encodeBase64(envelope);
      } finally {
        plainBytes.fill(0);
        envelope.fill(0);
      }
    }, (err: Error): Promise<string> => {
      plainBytes.fill(0);
      return Promise.reject(err);
    });
  }

  decryptString(cipherPayload: string): Promise<string> {
    if (!cipherPayload.startsWith(HUKS_PAYLOAD_PREFIX)) {
      return Promise.reject(new Error('HuksVault: payload lacks "' + HUKS_PAYLOAD_PREFIX + '" prefix'));
    }
    const b64: string = cipherPayload.substring(HUKS_PAYLOAD_PREFIX.length);
    if (b64.length > MAX_VAULT_BASE64_CHARS) {
      return Promise.reject(new Error('HuksVault: payload exceeds ' + MAX_VAULT_BASE64_CHARS.toString()
        + ' Base64 characters'));
    }
    let envelope: Uint8Array;
    try {
      envelope = decodeBase64(b64);
    } catch (err) {
      return Promise.reject(new Error('HuksVault: payload is not valid Base64'));
    }
    return this.decryptBytes(envelope).then((plainBytes: Uint8Array): string => {
      try {
        return utf8Decode(plainBytes);
      } finally {
        plainBytes.fill(0);
        envelope.fill(0);
      }
    }, (err: Error): Promise<string> => {
      envelope.fill(0);
      return Promise.reject(err);
    });
  }

  /**
   * Ensures the master key exists, generating it on first launch.
   *
   * P1-APP-9: a transient `isKeyItemExist` failure (TEE/IPC hiccup) must NOT
   * be treated as "key missing" — generating a replacement key would make
   * every existing vault payload undecryptable. Only the explicit
   * "not found" code (12000011) or a resolved `false` may trigger generation.
   */
  private async ensureKey(): Promise<void> {
    const checkOptions: huks.HuksOptions = {
      properties: []
    };
    let exists: boolean = false;
    try {
      exists = await huks.isKeyItemExist(VAULT_KEY_ALIAS, checkOptions);
    } catch (err) {
      const code: number = huksErrorCode(err);
      if (code !== HUKS_ERROR_KEY_NOT_FOUND) {
        appLogger.warn(TAG, 'vault key existence check failed: code=' + code.toString());
        throw err as Error;
      }
      // 12000011 "queried entity does not exist" → genuinely missing.
      exists = false;
    }
    if (exists) {
      appLogger.info(TAG, 'vault master key already present');
      return;
    }
    const genOptions: huks.HuksOptions = {
      properties: makeGenerateProperties()
    };
    try {
      await huks.generateKeyItem(VAULT_KEY_ALIAS, genOptions);
    } catch (err) {
      const code: number = huksErrorCode(err);
      if (code === HUKS_ERROR_KEY_ALREADY_EXISTS) {
        // A concurrent creator won the race: the key is present, keep it.
        appLogger.info(TAG, 'vault master key already present');
        return;
      }
      appLogger.warn(TAG, 'vault key generation failed: code=' + code.toString());
      throw err as Error;
    }
    appLogger.info(TAG, 'vault master key generated');
  }

  /** Common path for both directions: frame → session → frame. */
  private async runEnvelope(data: Uint8Array, purpose: huks.HuksKeyPurpose): Promise<Uint8Array> {
    if (!this.ready) {
      // Fail fast with a clear message; CoreServices.init guarantees init
      // before any consumer can reach this class.
      return Promise.reject(new Error('HuksVault: init() has not completed'));
    }
    if (data.length === 0) {
      return Promise.reject(new Error('HuksVault: empty input'));
    }
    const maxBytes: number = purpose === huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT
      ? MAX_VAULT_INPUT_BYTES : MAX_VAULT_ENVELOPE_BYTES;
    if (data.length > maxBytes) {
      return Promise.reject(new Error('HuksVault: input exceeds ' + maxBytes.toString() + ' bytes'));
    }
    // Keep caller-owned buffers untouched while ensuring temporary plaintext,
    // nonce and ciphertext slices are released on both success and failure.
    const working: Uint8Array = data.slice();
    try {
      if (purpose === huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT) {
        const iv: Uint8Array = randomBytes(IV_LENGTH_BYTES);
        try {
          const cipherBody: Uint8Array = await gcmEncrypt(iv, working);
          try {
            return packEnvelope(ENVELOPE_VERSION, iv, cipherBody);
          } finally {
            cipherBody.fill(0);
          }
        } finally {
          iv.fill(0);
        }
      }
      const parts: EnvelopeParts = unpackEnvelope(working);
      try {
        return await gcmDecrypt(parts.iv, parts.body);
      } finally {
        parts.iv.fill(0);
        parts.body.fill(0);
      }
    } finally {
      working.fill(0);
    }
  }
}

/**
 * Cryptographically secure random bytes via CryptoArchitectureKit.
 * Synchronous by design (12 bytes is trivial work for the crypto service).
 *
 * CSPRNG (`SystemCapability.Security.CryptoFramework.Rand`) is optional per
 * SysCap. Without it a nonce cannot be generated safely, so this FAILS
 * CLOSED: the guarded throw below runs on every device that lacks the
 * capability, and the warning is suppressed because the failure path is
 * already explicit and audited (never fall back to predictable bytes).
 */
@SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
export function randomBytes(len: number): Uint8Array {
  try {
    if (!canIUse('SystemCapability.Security.CryptoFramework.Rand')) {
      throw new Error('CSPRNG unavailable');
    }
    const rand: cryptoFramework.Random = cryptoFramework.createRandom();
    const blob: cryptoFramework.DataBlob = rand.generateRandomSync(len);
    return blob.data;
  } catch (err) {
    // Rethrow unchanged: a nonce must never fall back to predictable bytes.
    throw err as Error;
  }
}
