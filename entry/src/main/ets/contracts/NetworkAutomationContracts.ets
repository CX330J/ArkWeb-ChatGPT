/**
 * NetworkAutomationContracts.ets — Phase 1C additive contracts for the
 * Wi-Fi SSID & Cellular Network Automation Rules Engine.
 *
 * STRICT ARKTS RULES FOR ALL CONTRACT FILES:
 * - No `any`, no `unknown`, no index signatures.
 * - Explicit field types; named interfaces/classes only (no inline object types).
 * - Promise-based async boundaries; callbacks typed explicitly.
 *
 * Additive-only relative to the Phase 0 contract freeze: this file introduces
 * new types only and never modifies CoreContracts / ProxyContracts.
 */

/** Physical transport of the current default network. */
export enum NetworkTransportType {
  WIFI = 'wifi',
  CELLULAR = 'cellular',
  ETHERNET = 'ethernet',
  OFFLINE = 'offline',
  UNKNOWN = 'unknown'
}

/** What the automation engine should do to the proxy for a matched network. */
export enum NetworkAutoAction {
  /** No change: leave the proxy as the user last left it. */
  KEEP = 'keep',
  /** Turn the proxy off (e.g. home OpenWrt Wi-Fi already has clean routing). */
  DISABLE_PROXY = 'disable_proxy',
  /** Turn the proxy on in standard (single-hop subscription node) mode. */
  ENABLE_STANDARD = 'enable_standard',
  /** Turn the proxy on and switch to chained (transit -> landing) mode. */
  ENABLE_CHAINED = 'enable_chained'
}

/** How a Wi-Fi SSID rule pattern is compared against the live SSID. */
export enum SsidMatchMode {
  /** Whole-string equality after case-insensitive trim. */
  EXACT = 'exact',
  /** Live SSID starts with the pattern. */
  PREFIX = 'prefix',
  /** Live SSID contains the pattern anywhere. */
  CONTAINS = 'contains',
  /** Shell-style glob: `*` any run, `?` any single char (no regex). */
  WILDCARD = 'wildcard'
}

/** One user-defined SSID rule; first enabled match wins. */
export interface WifiSsidRule {
  id: string;
  pattern: string;
  matchMode: SsidMatchMode;
  action: NetworkAutoAction;
  enabled: boolean;
  note: string;
}

/**
 * Point-in-time view of the default network.
 * `networkKey` is a deterministic identity for the environment:
 * `'wifi:' + ssid` (or `'wifi:<unknown>'` when the SSID is unreadable),
 * `'cellular'`, `'ethernet'`, `'offline'`, `'unknown'`.
 */
export interface NetworkEnvironmentSnapshot {
  transport: NetworkTransportType;
  ssid: string;
  networkKey: string;
  online: boolean;
  detectedAt: number;
}

/** Full automation configuration persisted through ProxySettings. */
export interface NetworkAutomationConfig {
  enabled: boolean;
  /**
   * When true, a manual enable/disable/mode switch is honored until the
   * device leaves the network it was made on (manual override protection).
   */
  respectManualOverrideUntilNetworkChanges: boolean;
  cellularAction: NetworkAutoAction;
  defaultWifiAction: NetworkAutoAction;
  ethernetAction: NetworkAutoAction;
  offlineAction: NetworkAutoAction;
  ssidRules: Array<WifiSsidRule>;
}

/** Deterministic verdict of one policy evaluation. */
export interface AutomationDecision {
  /** KEEP can retain a verified tunnel but cannot grant a new DIRECT route. */
  holdDirect?: boolean;
  matched: boolean;
  ruleLabel: string;
  action: NetworkAutoAction;
  suppressedByManualOverride: boolean;
  networkKey: string;
}
