/**
 * CoreContracts.ets — Phase 0 locked shared contracts (core services).
 *
 * STRICT ARKTS RULES FOR ALL CONTRACT FILES:
 * - No `any`, no `unknown`, no index signatures.
 * - Explicit field types; named interfaces/classes only (no inline object types).
 * - No `as` type assertions inside implementations of these contracts.
 * - Promise-based async boundaries; callbacks typed explicitly.
 *
 * These interfaces are the cross-module API surface for Phase 1 parallel
 * workers. Once Phase 0 is committed, only additive changes are allowed
 * (new optional members); changing or removing existing members requires
 * team-wide sync to avoid merge conflicts.
 */

/** Log severity levels used by all modules. */
export enum LogLevel {
  DEBUG = 0,
  INFO = 1,
  WARN = 2,
  ERROR = 3
}

/** Minimal structured logger used across all layers. */
export interface ILogger {
  debug(tag: string, msg: string): void;
  info(tag: string, msg: string): void;
  warn(tag: string, msg: string): void;
  error(tag: string, msg: string): void;
}

/**
 * Secure storage facade for secrets (proxy credentials, subscription URLs).
 * Implementations must use hardware-backed key material (HUKS) where
 * available; cipher payloads are opaque strings owned by the implementation.
 */
export interface ISecureVault {
  init(): Promise<void>;
  encryptString(plainText: string): Promise<string>;
  decryptString(cipherPayload: string): Promise<string>;
  encryptBytes(plain: Uint8Array): Promise<Uint8Array>;
  decryptBytes(cipher: Uint8Array): Promise<Uint8Array>;
}

/**
 * Key-value persistent store facade (preferences-backed).
 * `init(context)` receives the application/ability context object; callers
 * pass the context they hold, implementations narrow it internally.
 */
export interface IPreferencesStore {
  init(context: Object): Promise<void>;
  getString(key: string, fallback: string): string;
  putString(key: string, value: string): Promise<void>;
  /** Await persistence and report write/flush failures when supported. */
  putStringDurable?(key: string, value: string): Promise<void>;
  getNumber(key: string, fallback: number): number;
  putNumber(key: string, value: number): Promise<void>;
  getBoolean(key: string, fallback: boolean): boolean;
  putBoolean(key: string, value: boolean): Promise<void>;
  remove(key: string): Promise<void>;
}

/** Generic operation result. `ok === false` implies `error` is set. */
export interface OperationResult<T> {
  ok: boolean;
  data?: T;
  error?: string;
}
