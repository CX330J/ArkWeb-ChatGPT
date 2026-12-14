/**
 * LastExitMemory.ets — pure helpers for the "restore what the user left"
 * contract (Iter 51).
 *
 * The user asked for sticky memory: `上一次退出使用哪个模式就要保留记忆，
 * 无痕也要保留，不要乱切换`. These helpers are deliberately pure and total so
 * the exact cold-start policy is pinned by the local Hypium suite:
 *
 *  - proxy mode: a missing/corrupt key degrades to UNKNOWN, which lets the
 *    legacy `settings.enabled` / `chainAdvanced.enabled` / automation path
 *    behave EXACTLY as before (no behavior change for existing installs);
 *  - every persisted value is one of the canonical ASCII tokens below, never
 *    a display string, so parsing is locale-independent;
 *  - automation may override the remembered mode ONLY when it carries an
 *    explicit matching Wi-Fi SSID rule AND the device is on a DIFFERENT
 *    network than the one the mode was chosen on;
 *  - incognito memory is a strict `'1'` / `'0'` flag.
 */

import { ProxyMode } from '../contracts/ProxyContracts';

/** Canonical persisted tokens (the ONLY values ever written). */
export const LAST_PROXY_MODE_DIRECT: string = 'direct';
export const LAST_PROXY_MODE_STANDARD: string = 'standard';
export const LAST_PROXY_MODE_CHAINED: string = 'chained';

/** Canonical incognito session tokens. */
export const LAST_SESSION_INCOGNITO_ON: string = '1';
export const LAST_SESSION_INCOGNITO_OFF: string = '0';

/** Parsed last-exit proxy mode. UNKNOWN = legacy install / corrupt value. */
export enum LastProxyMode {
  UNKNOWN = 'unknown',
  DIRECT = 'direct',
  STANDARD = 'standard',
  CHAINED = 'chained'
}

/** Resolved cold-start requirement for a remembered mode. */
export interface LastExitRequirement {
  /** False for UNKNOWN: the caller keeps its existing policy. */
  recognized: boolean;
  /** Whether the proxy must be acquired (DIRECT = false). */
  required: boolean;
  /** Target runtime mode to project while acquiring. */
  targetMode: ProxyMode;
}

/**
 * Parse the persisted token. Anything outside the three canonical values
 * (missing key, legacy garbage, display text) resolves to UNKNOWN — fail
 * SAFE by doing nothing rather than inventing a mode.
 */
export function parseLastProxyMode(raw: string): LastProxyMode {
  if (typeof raw !== 'string') {
    return LastProxyMode.UNKNOWN;
  }
  const value: string = raw.trim().toLowerCase();
  if (value === LAST_PROXY_MODE_DIRECT) {
    return LastProxyMode.DIRECT;
  }
  if (value === LAST_PROXY_MODE_STANDARD) {
    return LastProxyMode.STANDARD;
  }
  if (value === LAST_PROXY_MODE_CHAINED) {
    return LastProxyMode.CHAINED;
  }
  return LastProxyMode.UNKNOWN;
}

/** Canonical token for a runtime mode ('' never persisted). */
export function serializeLastProxyMode(mode: ProxyMode): string {
  if (mode === ProxyMode.DIRECT) {
    return LAST_PROXY_MODE_DIRECT;
  }
  if (mode === ProxyMode.CHAINED) {
    return LAST_PROXY_MODE_CHAINED;
  }
  if (mode === ProxyMode.STANDARD) {
    return LAST_PROXY_MODE_STANDARD;
  }
  return '';
}

/** Canonical token for an explicit chain toggle (ON = chained, OFF = standard). */
export function lastProxyModeForChainEnabled(enabled: boolean): string {
  return enabled ? LAST_PROXY_MODE_CHAINED : LAST_PROXY_MODE_STANDARD;
}

/** Resolve a remembered mode into the cold-start proxy requirement. */
export function resolveLastExitRequirement(mode: LastProxyMode): LastExitRequirement {
  if (mode === LastProxyMode.DIRECT) {
    const direct: LastExitRequirement = {
      recognized: true,
      required: false,
      targetMode: ProxyMode.DIRECT
    };
    return direct;
  }
  if (mode === LastProxyMode.STANDARD) {
    const standard: LastExitRequirement = {
      recognized: true,
      required: true,
      targetMode: ProxyMode.STANDARD
    };
    return standard;
  }
  if (mode === LastProxyMode.CHAINED) {
    const chained: LastExitRequirement = {
      recognized: true,
      required: true,
      targetMode: ProxyMode.CHAINED
    };
    return chained;
  }
  const unknown: LastExitRequirement = {
    recognized: false,
    required: false,
    targetMode: ProxyMode.DIRECT
  };
  return unknown;
}

/** True when cold start has a remembered mode worth honoring. */
export function hasLastExitMode(mode: LastProxyMode): boolean {
  return mode !== LastProxyMode.UNKNOWN;
}

/**
 * Whether network automation may override the remembered last-exit mode.
 *
 * Contract (user requirement): ONLY an explicit Wi-Fi SSID rule — while
 * automation is enabled — may override, and ONLY after moving to a DIFFERENT
 * network. On the same network, with automation off, or for a generic
 * default/cellular action, the last-exit mode always wins. A missing persisted
 * network key counts as "different" (a first launch after the upgrade cannot
 * prove the network is the same), so an explicit rule still works there.
 */
export function shouldAutomationOverrideLastExit(lastMode: LastProxyMode,
  automationEnabled: boolean, explicitWifiRuleMatched: boolean,
  lastNetworkKey: string, currentNetworkKey: string): boolean {
  if (!hasLastExitMode(lastMode) || !automationEnabled || !explicitWifiRuleMatched) {
    return false;
  }
  return !networkKeysEqual(lastNetworkKey, currentNetworkKey);
}

/** Compare persisted/live keys without treating SSID case or Unicode form as a network change. */
export function networkKeysEqual(left: string, right: string): boolean {
  const a: string = left.trim();
  const b: string = right.trim();
  if (a.toLowerCase().startsWith('wifi:') && b.toLowerCase().startsWith('wifi:')) {
    const aSsid: string = normalizeNetworkSsid(a.substring(5));
    const bSsid: string = normalizeNetworkSsid(b.substring(5));
    if (aSsid === '<unknown>' || aSsid === '<unknown ssid>') {
      return bSsid === '<unknown>' || bSsid === '<unknown ssid>';
    }
    return aSsid === bSsid;
  }
  return a.toLowerCase() === b.toLowerCase();
}

function normalizeNetworkSsid(value: string): string {
  let text: string = value.trim();
  if (text.length >= 2 && text.startsWith('"') && text.endsWith('"')) {
    text = text.substring(1, text.length - 1);
  }
  return text.trim().normalize('NFC').toLowerCase();
}

/** Strict parse of the persisted incognito flag ('1' only). */
export function parseLastSessionIncognito(raw: string): boolean {
  return typeof raw === 'string' && raw.trim() === LAST_SESSION_INCOGNITO_ON;
}

/** Canonical persisted incognito flag. */
export function serializeLastSessionIncognito(incognito: boolean): string {
  return incognito ? LAST_SESSION_INCOGNITO_ON : LAST_SESSION_INCOGNITO_OFF;
}
