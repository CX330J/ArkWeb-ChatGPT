/**
 * NetworkAutoRuleEngine.ets — pure, deterministic Wi-Fi SSID & cellular
 * automation policy. 100% unit-testable: no imports of Kit APIs, no I/O,
 * no clocks — every function takes its inputs as parameters.
 *
 * Evaluation order (first hit wins):
 *  1. Automation globally disabled -> KEEP (nothing matched).
 *  2. Manual override protection: when the user manually enabled/disabled or
 *     switched mode on THIS network (manualOverrideNetworkKey equals the
 *     environment's networkKey), automation must not fight the user ->
 *     KEEP with suppressedByManualOverride.
 *  3. Wi-Fi with an unknown/redacted SSID while the user has at least one
 *     enabled SSID rule -> KEEP (hold, `Wi-Fi SSID 待识别`). HarmonyOS can
 *     briefly report an empty SSID right after `netAvailable`; firing the
 *     generic defaultWifiAction on that transient `<unknown>` could e.g.
 *     switch dorm Wi-Fi `out world` into chained mode before the SSID is
 *     readable. With no SSID rules configured there is nothing SSID-specific
 *     to protect, so the defaultWifiAction still applies (backward compatible).
 *  4. Wi-Fi: iterate enabled ssidRules in order; the first pattern match
 *     wins. No rule matched -> defaultWifiAction.
 *  5. Cellular / Ethernet / Offline: their dedicated config actions.
 *
 * SSID normalization: every SSID (live value, rule pattern and network key)
 * goes through `normalizeSsid`, which trims whitespace and strips the
 * surrounding double quotes some devices/Android-compat stacks wrap around
 * the SSID (`"out world"` -> `out world`). Matching additionally lowercases.
 * SSID matching is case-insensitive after trimming both sides. WILDCARD
 * matching is implemented with a bounded DP scan (`*` = any run incl. empty,
 * `?` = exactly one char) — no RegExp is built from user input, so a pattern
 * like `*a*a*a*a*a*a*a*b` cannot trigger regex backtracking blowups.
 */

import {
  AutomationDecision,
  NetworkAutoAction,
  NetworkAutomationConfig,
  NetworkEnvironmentSnapshot,
  NetworkTransportType,
  SsidMatchMode,
  WifiSsidRule
} from '../../contracts/NetworkAutomationContracts';

/** Sentinel SSID used in networkKey when the SSID cannot be read. */
export const UNKNOWN_SSID_PLACEHOLDER: string = '<unknown>';

/** Other transient SSID values emitted by platform/compatibility stacks. */
const UNKNOWN_SSID_LABEL: string = '<unknown ssid>';

/** Label reported when automation holds because the Wi-Fi SSID is unreadable. */
export const UNKNOWN_WIFI_HOLD_LABEL: string = 'Wi-Fi SSID 待识别';
export const UNKNOWN_BEARER_HOLD_LABEL: string = '等待确认网络类型';

/**
 * Normalize a raw SSID/pattern: trim whitespace and strip ONE pair of
 * surrounding double quotes. Some devices (and Android-compat Wi-Fi stacks)
 * hand back the SSID quoted, e.g. `"out world"` — the quotes are transport
 * noise, not part of the network name, so every comparison and the derived
 * networkKey must see `out world`.
 *
 * Case is preserved here; case-insensitive comparison is `normSsid`'s job.
 */
export function normalizeSsid(raw: string): string {
  if (raw === undefined || raw === null) {
    return '';
  }
  let value: string = raw.trim();
  if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
    value = value.substring(1, value.length - 1);
  }
  // NFC makes composed/decomposed Unicode SSIDs compare as the same network.
  return value.trim().normalize('NFC');
}

/** True when an SSID carries no usable network identity. */
export function isUnknownWifiSsid(ssid: string): boolean {
  const value: string = normalizeSsid(ssid);
  const lowered: string = value.toLowerCase();
  return value.length === 0 || lowered === UNKNOWN_SSID_PLACEHOLDER || lowered === UNKNOWN_SSID_LABEL;
}

/**
 * True when the user configured at least one ENABLED SSID rule. Disabled
 * rules do not count: they cannot protect anything, so the generic
 * defaultWifiAction must keep applying.
 */
export function hasEnabledSsidRules(config: NetworkAutomationConfig): boolean {
  for (let i = 0; i < config.ssidRules.length; i++) {
    if (config.ssidRules[i].enabled) {
      return true;
    }
  }
  return false;
}

/**
 * True when a Wi-Fi environment must be HELD (KEEP, no action) because its
 * SSID is unknown/transient while the user has SSID-specific rules that
 * could not be evaluated yet.
 *
 * Rationale: HarmonyOS may emit `netAvailable` for Wi-Fi 200-500ms before
 * `getLinkedInfoSync()` exposes the real SSID. Applying defaultWifiAction on
 * that `<unknown>` blip could flip proxy mode on dorm Wi-Fi (`out world`)
 * before the rule that says `out world -> disable_proxy` gets a chance to
 * match. Holding is the conservative choice: the bounded SSID retry in
 * NetworkWatcher re-evaluates ~600ms later with the real SSID.
 *
 * With zero enabled SSID rules the user has expressed no SSID-specific
 * intent, so this returns false and defaultWifiAction applies as before.
 */
export function shouldHoldUnknownWifi(config: NetworkAutomationConfig,
  env: NetworkEnvironmentSnapshot): boolean {
  if (env.transport !== NetworkTransportType.WIFI) {
    return false;
  }
  if (!isUnknownWifiSsid(env.ssid)) {
    return false;
  }
  return hasEnabledSsidRules(config);
}

/**
 * Choose the debounce window (ms) for one network transition.
 *
 * Asymmetric on purpose:
 *  - Any transition that ENDS online (`offline -> online`, `wifi -> cellular`,
 *    `cellular -> wifi`, `ethernet -> wifi`, …) is confirmed with the fast
 *    `onlineMs` window. The device already has a usable default network, so
 *    waiting longer only delays automation.
 *  - Any transition that ENDS offline (`online -> offline`) gets the longer
 *    `offlineMs` grace window. During a Wi-Fi <-> 5G handoff HarmonyOS
 *    commonly emits `netLost` (no default net) 500-1000ms BEFORE
 *    `netAvailable(CELLULAR)`; a short window would emit a spurious OFFLINE
 *    transition mid-handoff and automation would see a phantom network.
 *
 * Pure: the caller passes the windows, so the policy is fully unit-testable
 * without timers or Kit APIs.
 */
export function classifyTransitionDebounceMs(prevOnline: boolean, nextOnline: boolean,
  onlineMs: number, offlineMs: number): number {
  if (nextOnline) {
    // offline -> online or an online bearer switch: confirm fast.
    return onlineMs;
  }
  if (prevOnline) {
    // online -> offline: handoff gap candidate, wait out the grace window.
    return offlineMs;
  }
  // offline -> offline: still no network; keep the same long window so a
  // reconnect inside the gap cannot be split into two evaluations.
  return offlineMs;
}

/** Normalize an SSID/pattern for comparison: trim + unquote + lowercase. */
function normSsid(value: string): string {
  return normalizeSsid(value).toLowerCase();
}

/**
 * CASE-SENSITIVE shell-style wildcard match with `*` (any run, incl. empty)
 * and `?` (any single char). Iterative two-pointer DP: O(len(pattern)*len(text))
 * time, O(1) extra space, no regex — safe for arbitrary user patterns.
 *
 * This is the rule-engine variant: callers (`matchSsidPattern`) lowercase both
 * sides BEFORE matching, so the comparison itself stays byte-exact. Do not
 * confuse it with `ProxyUiModels.wildcardMatchIgnoreCase`, which lowercases
 * internally for the UI's SSID preview path (P2-07).
 */
export function wildcardMatchCaseSensitive(text: string, pattern: string): boolean {
  const t: string = text;
  const p: string = pattern;
  let ti: number = 0;
  let pi: number = 0;
  let starPi: number = -1;
  let starTi: number = 0;
  while (ti < t.length) {
    if (pi < p.length && (p.charAt(pi) === '?' || p.charAt(pi) === t.charAt(ti))) {
      ti++;
      pi++;
    } else if (pi < p.length && p.charAt(pi) === '*') {
      starPi = pi;
      starTi = ti;
      pi++;
    } else if (starPi >= 0) {
      // Backtrack into the last '*': let it swallow one more character.
      pi = starPi + 1;
      starTi++;
      ti = starTi;
    } else {
      return false;
    }
  }
  while (pi < p.length && p.charAt(pi) === '*') {
    pi++;
  }
  return pi === p.length;
}

/**
 * Match an SSID against a pattern in the given mode.
 * Both sides are trimmed and lowercased first, so `Home_*` matches
 * `home_lab_5g`. An empty pattern matches only an empty SSID (EXACT mode),
 * i.e. never matches real SSIDs — safe default.
 */
export function matchSsidPattern(ssid: string, pattern: string, mode: SsidMatchMode): boolean {
  const s: string = normSsid(ssid);
  const pat: string = normSsid(pattern);
  if (mode === SsidMatchMode.EXACT) {
    return s === pat;
  }
  if (mode === SsidMatchMode.PREFIX) {
    return pat.length > 0 && s.startsWith(pat);
  }
  if (mode === SsidMatchMode.CONTAINS) {
    return pat.length > 0 && s.indexOf(pat) >= 0;
  }
  if (mode === SsidMatchMode.WILDCARD) {
    return wildcardMatchCaseSensitive(s, pat);
  }
  return false;
}

/** Build the deterministic network identity key for a snapshot's transport. */
export function buildNetworkKey(transport: NetworkTransportType, ssid: string): string {
  if (transport === NetworkTransportType.WIFI) {
    if (isUnknownWifiSsid(ssid)) {
      return 'wifi:' + UNKNOWN_SSID_PLACEHOLDER;
    }
    // Network identity is case-insensitive just like SSID rule matching.
    const normalized: string = normalizeSsid(ssid).toLowerCase();
    return 'wifi:' + normalized;
  }
  if (transport === NetworkTransportType.CELLULAR) {
    return 'cellular';
  }
  if (transport === NetworkTransportType.ETHERNET) {
    return 'ethernet';
  }
  if (transport === NetworkTransportType.OFFLINE) {
    return 'offline';
  }
  return 'unknown';
}

/** Default config: automation OFF until the user enables it or adds rules. */
export function createDefaultAutomationConfig(): NetworkAutomationConfig {
  return {
    enabled: false,
    respectManualOverrideUntilNetworkChanges: true,
    cellularAction: NetworkAutoAction.ENABLE_STANDARD,
    defaultWifiAction: NetworkAutoAction.KEEP,
    ethernetAction: NetworkAutoAction.KEEP,
    offlineAction: NetworkAutoAction.KEEP,
    ssidRules: []
  };
}

/**
 * Evaluate the automation policy for one network snapshot.
 * Pure function: same (config, env, overrideKey) triple always yields the
 * same decision, and no input is mutated.
 */
export function evaluateNetworkPolicy(config: NetworkAutomationConfig,
  env: NetworkEnvironmentSnapshot, manualOverrideNetworkKey: string): AutomationDecision {
  const base: AutomationDecision = {
    matched: false,
    ruleLabel: '',
    action: NetworkAutoAction.KEEP,
    suppressedByManualOverride: false,
    networkKey: env.networkKey
  };
  if (!config.enabled) {
    return base;
  }
  // A positive netId without bearer capabilities is not a network identity.
  if (env.transport === NetworkTransportType.UNKNOWN) {
    base.holdDirect = true;
    base.ruleLabel = UNKNOWN_BEARER_HOLD_LABEL;
    return base;
  }
  // Manual override protection: the user acted on THIS network; their choice
  // stands until the device leaves it. Returning KEEP (with the flag set)
  // tells the caller to do nothing this round.
  if (config.respectManualOverrideUntilNetworkChanges &&
    manualOverrideNetworkKey.length > 0 &&
    sameNetworkKey(manualOverrideNetworkKey, env.networkKey)) {
    const suppressed: AutomationDecision = base;
    suppressed.suppressedByManualOverride = true;
    return suppressed;
  }
  if (env.transport === NetworkTransportType.WIFI) {
    // Transient/redacted SSID while SSID rules exist: hold instead of firing
    // the generic defaultWifiAction on an identity we cannot verify yet.
    if (shouldHoldUnknownWifi(config, env)) {
      const hold: AutomationDecision = base;
      hold.holdDirect = true;
      hold.ruleLabel = UNKNOWN_WIFI_HOLD_LABEL;
      return hold;
    }
    for (let i = 0; i < config.ssidRules.length; i++) {
      const rule: WifiSsidRule = config.ssidRules[i];
      if (!rule.enabled) {
        continue;
      }
      if (matchSsidPattern(env.ssid, rule.pattern, rule.matchMode)) {
        const hit: AutomationDecision = base;
        hit.matched = true;
        hit.ruleLabel = 'Wi-Fi: ' + rule.pattern;
        hit.action = rule.action;
        return hit;
      }
    }
    const fallback: AutomationDecision = base;
    fallback.action = config.defaultWifiAction;
    return fallback;
  }
  if (env.transport === NetworkTransportType.CELLULAR) {
    const cellular: AutomationDecision = base;
    cellular.action = config.cellularAction;
    return cellular;
  }
  if (env.transport === NetworkTransportType.ETHERNET) {
    const ethernet: AutomationDecision = base;
    ethernet.action = config.ethernetAction;
    return ethernet;
  }
  if (env.transport === NetworkTransportType.OFFLINE) {
    const offline: AutomationDecision = base;
    offline.action = config.offlineAction;
    return offline;
  }
  // Future transport values cannot inherit a DIRECT grant either.
  base.holdDirect = true;
  base.ruleLabel = UNKNOWN_BEARER_HOLD_LABEL;
  return base;
}

/** Compare persisted/live network keys using the same canonical SSID rules. */
function sameNetworkKey(left: string, right: string): boolean {
  const a: string = left.trim();
  const b: string = right.trim();
  if (a.toLowerCase().startsWith('wifi:') && b.toLowerCase().startsWith('wifi:')) {
    const aSsid: string = normalizeSsid(a.substring(5)).toLowerCase();
    const bSsid: string = normalizeSsid(b.substring(5)).toLowerCase();
    if (isUnknownWifiSsid(aSsid) && isUnknownWifiSsid(bSsid)) {
      return true;
    }
    return aSsid === bSsid;
  }
  return a.toLowerCase() === b.toLowerCase();
}
