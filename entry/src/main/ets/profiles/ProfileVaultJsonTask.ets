import { taskpool } from '@kit.ArkTS';
import { ProfileVaultPayload } from '../contracts/ProfileContracts';

const PROFILE_VAULT_JSON_OFFLOAD_CHARS: number = 48 * 1024;

@Concurrent
export function parseProfileVaultConcurrent(raw: string): ProfileVaultPayload {
  return JSON.parse(raw) as ProfileVaultPayload;
}

@Concurrent
export function stringifyProfileVaultConcurrent(payload: ProfileVaultPayload): string {
  return JSON.stringify(payload);
}

function hasTaskPool(): boolean {
  try {
    return typeof taskpool.execute === 'function';
  } catch (_) {
    return false;
  }
}

function exceedsProfileVaultOffloadThreshold(payload: ProfileVaultPayload): boolean {
  let estimate: number = 384 + payload.profileId.length * 6 + payload.lastUrl.length * 6;
  const cookies = Array.isArray(payload.cookies) ? payload.cookies : [];
  for (let i = 0; i < cookies.length; i++) {
    const cookie = cookies[i];
    if (cookie !== null && cookie !== undefined) {
      estimate += 192 + cookie.name.length * 6 + cookie.value.length * 6 +
        cookie.domain.length * 6 + cookie.path.length * 6 + cookie.expiresDate.length * 6;
    }
    if (estimate >= PROFILE_VAULT_JSON_OFFLOAD_CHARS) {
      return true;
    }
  }
  const storage = payload.storage;
  if (storage !== null && storage !== undefined) {
    estimate += 192 + storage.origin.length * 6;
    for (let i = 0; i < storage.localStorage.length; i++) {
      estimate += 64 + storage.localStorage[i].key.length * 6 + storage.localStorage[i].value.length * 6;
      if (estimate >= PROFILE_VAULT_JSON_OFFLOAD_CHARS) {
        return true;
      }
    }
    for (let i = 0; i < storage.sessionStorage.length; i++) {
      estimate += 64 + storage.sessionStorage[i].key.length * 6 + storage.sessionStorage[i].value.length * 6;
      if (estimate >= PROFILE_VAULT_JSON_OFFLOAD_CHARS) {
        return true;
      }
    }
  }
  return estimate >= PROFILE_VAULT_JSON_OFFLOAD_CHARS;
}

/** Serialize large session snapshots away from the ArkUI event thread. */
export async function stringifyProfileVault(payload: ProfileVaultPayload): Promise<string> {
  if (!exceedsProfileVaultOffloadThreshold(payload) || !hasTaskPool()) {
    return JSON.stringify(payload);
  }
  try {
    const task = new taskpool.GenericsTask<[ProfileVaultPayload], string>(
      stringifyProfileVaultConcurrent, payload);
    return await taskpool.execute<[ProfileVaultPayload], string>(task, taskpool.Priority.HIGH);
  } catch (_) {
    return JSON.stringify(payload);
  }
}

/** Parse large session snapshots away from the ArkUI event thread. */
export async function parseProfileVault(raw: string): Promise<ProfileVaultPayload> {
  if (raw.length < PROFILE_VAULT_JSON_OFFLOAD_CHARS || !hasTaskPool()) {
    return JSON.parse(raw) as ProfileVaultPayload;
  }
  try {
    const task = new taskpool.GenericsTask<[string], ProfileVaultPayload>(parseProfileVaultConcurrent, raw);
    return await taskpool.execute<[string], ProfileVaultPayload>(task, taskpool.Priority.HIGH);
  } catch (_) {
    return JSON.parse(raw) as ProfileVaultPayload;
  }
}
