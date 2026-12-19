/**
 * ProxySettings.ets — typed persistence facade for the proxy runtime.
 *
 * Backing store (dependency-injected from CoreContracts, so this branch has
 * ZERO dependency on core/* implementations):
 *  - IPreferencesStore: non-secret key/value settings (mode, ports, toggles,
 *    JSON-serialized structured configs).
 *
 * Landing-exit secrets are NOT stored here: AppCoordinator encrypts them once
 * through the HUKS vault and persists the cipher payloads inside
 * `chainAdvanced.landing.*Encrypted`, which is the single secret path
 * (P2-04 removed the unused second storage path).
 *
 * Getters return safe defaults for missing or corrupt keys. Critical saves
 * propagate errors so the editor can retain the draft for a retry.
 *
 * Structured objects (ChainAdvancedConfig, NodeFilterConfig,
 * NetworkAutomationConfig, group selections) are stored as JSON strings via
 * json.stringify / json.parse with strict shape validation on read.
 *
 * `loadAll()` memoizes its snapshot: the cold-boot callers (AppCoordinator,
 * ProxyManager) each load once, every save*() keeps the cache in exact sync,
 * and a process-wide write generation invalidates the cache when ANY store
 * instance over the same preferences performs a save.
 */

import { ILogger, IPreferencesStore } from '../../contracts/CoreContracts';
import { appLogger } from '../../core/logging/SafeLogger';
import {
  ChainAdvancedConfig,
  LandingExitConfig,
  LandingProtocol,
  NodeFilterConfig,
  ProxyMode,
  ScoreWeights,
  TransitSelectionMode
} from '../../contracts/ProxyContracts';
import {
  NetworkAutoAction,
  NetworkAutomationConfig,
  SsidMatchMode,
  WifiSsidRule
} from '../../contracts/NetworkAutomationContracts';
import { createDefaultAutomationConfig } from './NetworkAutoRuleEngine';
import {
  DEFAULT_CANDIDATE_POOL_SIZE,
  DEFAULT_CONTROLLER_PORT,
  DEFAULT_MAX_SLOTS_PER_HOST,
  DEFAULT_MIXED_PORT,
  LEGACY_CANDIDATE_POOL_SIZE,
  LEGACY_MAX_SLOTS_PER_HOST
} from './ProxyConstants';
import { DEFAULT_AUTO_GAIN_MS, clampAutoGainMs } from './AutoSwitchPolicy';

export { DEFAULT_AUTO_GAIN_MS, clampAutoGainMs } from './AutoSwitchPolicy';

const TAG: string = 'ProxySettings';

/** Keys used in the preferences store. */
export const KEY_PROXY_MODE: string = 'chatgpt.proxy.mode';
export const KEY_PROXY_ENABLED: string = 'chatgpt.proxy.enabled';
export const KEY_CHAIN_ADVANCED: string = 'chatgpt.proxy.chain_advanced';
export const KEY_NETWORK_AUTOMATION: string = 'chatgpt.proxy.network_automation';
export const KEY_GROUP_SELECTIONS: string = 'chatgpt.proxy.group_selections';
/**
 * P2-18: one-shot PLAIN pool node the user tapped while the proxy was IDLE.
 * The next `buildActiveConfig()` restores it into the manager's
 * `preferredChainNode`, where the CHAINED chain composer mints it as a REAL
 * 2-hop landing chain (STANDARD re-probes the plain row directly) — a plain
 * 1-hop node is NEVER persisted as a chained group member.
 */
export const KEY_PENDING_PREFERRED_NODE: string = 'chatgpt.proxy.pending_preferred_node';
export const KEY_REFRESH_AFTER_SWITCH: string = 'chatgpt.proxy.refresh_after_switch';
export const KEY_AUTO_SELECT_ON_START: string = 'chatgpt.proxy.auto_select_on_start';
export const KEY_MIXED_PORT: string = 'chatgpt.proxy.mixed_port';
export const KEY_CONTROLLER_PORT: string = 'chatgpt.proxy.controller_port';
export const KEY_AUTO_PROBE_INTERVAL_SEC: string = 'chatgpt.proxy.auto_probe_interval_sec';
export const KEY_AUTO_SWITCH_COOLDOWN_SEC: string = 'chatgpt.proxy.auto_switch_cooldown_sec';
export const KEY_AUTO_SWITCH_ENABLED: string = 'chatgpt.proxy.auto_switch_enabled';
export const KEY_AUTO_SCHEDULE: string = 'chatgpt.proxy.auto_schedule.v2';

export interface ListenerPortValues {
  mixedPort: number;
  controllerPort: number;
}

// A valid explicit port pair is a preference, even if it came from a backup.
// Only a live local bind check can decide whether another app owns a port.
export function resolveListenerPorts(snapshot: ListenerPortValues, mixed: number, controller: number): void {
  const inbound: number = Number.isInteger(mixed) && mixed > 0 && mixed <= 65535 ? mixed : DEFAULT_MIXED_PORT;
  const api: number = Number.isInteger(controller) && controller > 0 && controller <= 65535
    ? controller : DEFAULT_CONTROLLER_PORT;
  snapshot.mixedPort = inbound === api ? DEFAULT_MIXED_PORT : inbound;
  snapshot.controllerPort = inbound === api ? DEFAULT_CONTROLLER_PORT : api;
}

/** User-adjustable auto-probe / auto-switch schedule. */
export interface AutoScheduleSnapshot {
  /** Foreground probe heartbeat interval (15..1800 s). */
  probeIntervalSec: number;
  /** Proactive / fast-upgrade switch cooldown (30..3600 s). */
  switchCooldownSec: number;
  /** False keeps the selected node fixed, including during emergencies. */
  autoSwitchEnabled: boolean;
  minGainMs: number;
}

export const DEFAULT_AUTO_PROBE_INTERVAL_SEC: number = 20;
export const DEFAULT_AUTO_SWITCH_COOLDOWN_SEC: number = 60;

export function readAutoSchedule(raw: string): AutoScheduleSnapshot | null {
  if (!raw) { return null; }
  try {
    const parsed: AutoScheduleSnapshot = JSON.parse(raw) as AutoScheduleSnapshot;
    if (!parsed || !Number.isFinite(parsed.probeIntervalSec) || !Number.isFinite(parsed.switchCooldownSec) ||
      typeof parsed.autoSwitchEnabled !== 'boolean' || !Number.isFinite(parsed.minGainMs)) { return null; }
    return { probeIntervalSec: clampAutoProbeIntervalSec(parsed.probeIntervalSec),
      switchCooldownSec: clampAutoSwitchCooldownSec(parsed.switchCooldownSec),
      autoSwitchEnabled: parsed.autoSwitchEnabled, minGainMs: clampAutoGainMs(parsed.minGainMs) };
  } catch (err) {
    return null;
  }
}

/** Clamp a probe interval into 15..1800 s (fallback = 20). */
export function clampAutoProbeIntervalSec(value: number): number {
  if (!Number.isFinite(value)) {
    return DEFAULT_AUTO_PROBE_INTERVAL_SEC;
  }
  return Math.max(15, Math.min(1800, Math.round(value)));
}

/** Clamp a switch cooldown into 30..3600 s (fallback = 60). */
export function clampAutoSwitchCooldownSec(value: number): number {
  if (!Number.isFinite(value)) {
    return DEFAULT_AUTO_SWITCH_COOLDOWN_SEC;
  }
  return Math.max(30, Math.min(3600, Math.round(value)));
}
/** One persisted group selection (group name -> chosen member). */
export interface GroupSelectionEntry {
  group: string;
  node: string;
}

/** Everything the proxy runtime persists, as one typed snapshot. */
export interface ProxySettingsSnapshot extends ListenerPortValues {
  mode: ProxyMode;
  enabled: boolean;
  chainAdvanced: ChainAdvancedConfig;
  nodeFilter: NodeFilterConfig;
  automation: NetworkAutomationConfig;
  groupSelections: Array<GroupSelectionEntry>;
  /**
   * P2-18: PLAIN pool node the user tapped while the proxy was IDLE.
   * Consumed once by the next `buildActiveConfig()` / verified boot race.
   */
  pendingPreferredNode: string;
  refreshAfterSwitch: boolean;
  autoSelectOnStart: boolean;
  /** Live foreground heartbeat interval (default 20 s). */
  autoProbeIntervalSec: number;
  /** Proactive / fast-upgrade switch cooldown (default 60 s). */
  autoSwitchCooldownSec: number;
  /** User's fixed-node or automatic mode. */
  autoSwitchEnabled: boolean;
  autoSwitchGainMs: number;
}

/** Default chain config matching ProxyContracts defaults. */
function defaultChainAdvanced(): ChainAdvancedConfig {
  return {
    enabled: false,
    transitMode: TransitSelectionMode.AUTO_FALLBACK_POOL,
    pinnedTransitNode: '',
    landing: {
      enabled: false,
      name: '',
      protocol: LandingProtocol.VLESS,
      server: '',
      port: 443,
      username: '',
      passwordEncrypted: '',
      uuidOrSecretEncrypted: '',
      sni: '',
      skipCertVerify: false,
      tls: false
    },
    probeTransitSeparately: true,
    consecutiveFailThreshold: 3,
    switchCooldownSeconds: DEFAULT_AUTO_SWITCH_COOLDOWN_SEC,
    fallbackPoolSize: DEFAULT_CANDIDATE_POOL_SIZE,
    maxSlotsPerSharedHost: DEFAULT_MAX_SLOTS_PER_HOST,
    strictProtocolGate: true,
    rejectOverseasQuic: true,
    bypassAirportDomains: true
  };
}

/** Default node filter matching ProxyContracts defaults. */
function defaultNodeFilter(): NodeFilterConfig {
  return {
    excludeMetadataNodes: true,
    allowedProtocols: [],
    blockedRegions: [],
    preferredRegions: [],
    dedupeMode: 'none',
    maxMultiplier: 0,
    ispFilter: '',
    nativeOnly: false,
    requireStrictUnknownNotClean: false,
    weights: {
      ai: 1,
      ipure: 1,
      quality: 1,
      ipcece: 1,
      social: 1,
      streaming: 1,
      gaming: 1,
      ecommerce: 1,
      email: 1
    } as ScoreWeights,
    minSamples: 3,
    minSuccessRate: 0.5,
    maxEwmaFail: 0.5,
    dwellSeconds: 30,
    replacePointDelta: 100,
    replaceRatio: 0.5
  };
}

/** Whole-snapshot defaults (automation OFF until user opts in). */
function defaultSnapshot(): ProxySettingsSnapshot {
  return {
    mode: ProxyMode.DIRECT,
    enabled: false,
    chainAdvanced: defaultChainAdvanced(),
    nodeFilter: defaultNodeFilter(),
    automation: createDefaultAutomationConfig(),
    groupSelections: [],
    pendingPreferredNode: '',
    refreshAfterSwitch: true,
    autoSelectOnStart: true,
    mixedPort: DEFAULT_MIXED_PORT,
    controllerPort: DEFAULT_CONTROLLER_PORT,
    autoProbeIntervalSec: DEFAULT_AUTO_PROBE_INTERVAL_SEC,
    autoSwitchCooldownSec: DEFAULT_AUTO_SWITCH_COOLDOWN_SEC,
    autoSwitchGainMs: DEFAULT_AUTO_GAIN_MS,
    autoSwitchEnabled: true
  };
}

/** Strict enum parse with fallback (JSON payloads are untrusted). */
function parseProxyMode(raw: string): ProxyMode {
  if (raw === ProxyMode.STANDARD) {
    return ProxyMode.STANDARD;
  }
  if (raw === ProxyMode.CHAINED) {
    return ProxyMode.CHAINED;
  }
  return ProxyMode.DIRECT;
}

function parseAutoAction(raw: string, fallback: NetworkAutoAction): NetworkAutoAction {
  if (raw === NetworkAutoAction.KEEP) {
    return NetworkAutoAction.KEEP;
  }
  if (raw === NetworkAutoAction.DISABLE_PROXY) {
    return NetworkAutoAction.DISABLE_PROXY;
  }
  if (raw === NetworkAutoAction.ENABLE_STANDARD) {
    return NetworkAutoAction.ENABLE_STANDARD;
  }
  if (raw === NetworkAutoAction.ENABLE_CHAINED) {
    return NetworkAutoAction.ENABLE_CHAINED;
  }
  return fallback;
}

function parseSsidMatchMode(raw: string): SsidMatchMode {
  if (raw === SsidMatchMode.PREFIX) {
    return SsidMatchMode.PREFIX;
  }
  if (raw === SsidMatchMode.CONTAINS) {
    return SsidMatchMode.CONTAINS;
  }
  if (raw === SsidMatchMode.WILDCARD) {
    return SsidMatchMode.WILDCARD;
  }
  return SsidMatchMode.EXACT;
}

function isPlainObject(value: Object | null): boolean {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function asString(value: Object | null | undefined): string {
  if (typeof value === 'string') {
    return value as string;
  }
  return '';
}

function asBool(value: Object | null | undefined): boolean {
  return typeof value === 'boolean' ? value as boolean : false;
}

function asNumber(value: Object | null | undefined): number {
  return typeof value === 'number' ? value as number : 0;
}

function asArray(value: Object | null | undefined): Array<Object> {
  if (Array.isArray(value)) {
    return value as Array<Object>;
  }
  return [];
}

/** Rebuild an automation config from parsed JSON with strict validation. */
function parseAutomation(value: Object | null): NetworkAutomationConfig {
  const def: NetworkAutomationConfig = createDefaultAutomationConfig();
  if (!isPlainObject(value)) {
    return def;
  }
  const obj: Object = value as Object;
  const rulesRaw: Array<Object> = asArray((obj as Record<string, Object>)['ssidRules']);
  const rules: Array<WifiSsidRule> = [];
  for (let i = 0; i < rulesRaw.length; i++) {
    const r: Object | null = rulesRaw[i];
    if (!isPlainObject(r)) {
      continue;
    }
    const ro: Object = r as Object;
    const rule: WifiSsidRule = {
      id: asString((ro as Record<string, Object>)['id']),
      pattern: asString((ro as Record<string, Object>)['pattern']),
      matchMode: parseSsidMatchMode(asString((ro as Record<string, Object>)['matchMode'])),
      action: parseAutoAction(asString((ro as Record<string, Object>)['action']), NetworkAutoAction.KEEP),
      enabled: asBool((ro as Record<string, Object>)['enabled']),
      note: asString((ro as Record<string, Object>)['note'])
    };
    if (rule.id.length > 0) {
      rules.push(rule);
    }
  }
  const out: NetworkAutomationConfig = {
    enabled: asBool((obj as Record<string, Object>)['enabled']),
    respectManualOverrideUntilNetworkChanges: true,
    cellularAction: parseAutoAction(
      asString((obj as Record<string, Object>)['cellularAction']), def.cellularAction),
    defaultWifiAction: parseAutoAction(
      asString((obj as Record<string, Object>)['defaultWifiAction']), def.defaultWifiAction),
    ethernetAction: parseAutoAction(
      asString((obj as Record<string, Object>)['ethernetAction']), def.ethernetAction),
    offlineAction: parseAutoAction(
      asString((obj as Record<string, Object>)['offlineAction']), def.offlineAction),
    ssidRules: rules
  };
  // respectManualOverride defaults to true; only an explicit false disables it.
  const overrideRaw: Object | null = (obj as Record<string, Object>)['respectManualOverrideUntilNetworkChanges'];
  if (typeof overrideRaw === 'boolean') {
    out.respectManualOverrideUntilNetworkChanges = overrideRaw as boolean;
  }
  return out;
}

/** Rebuild chain advanced config from parsed JSON with strict validation. */
function parseChainAdvanced(value: Object | null): ChainAdvancedConfig {
  const def: ChainAdvancedConfig = defaultChainAdvanced();
  if (!isPlainObject(value)) {
    return def;
  }
  const obj: Object = value as Object;
  const landingRaw: Object | null = (obj as Record<string, Object>)['landing'];
  let landing: LandingExitConfig = def.landing;
  if (isPlainObject(landingRaw)) {
    const lo: Object = landingRaw as Object;
    let protocol: LandingProtocol = LandingProtocol.VLESS;
    const protoRaw: string = asString((lo as Record<string, Object>)['protocol']);
    if (protoRaw === LandingProtocol.HTTP) {
      protocol = LandingProtocol.HTTP;
    } else if (protoRaw === LandingProtocol.SOCKS5) {
      protocol = LandingProtocol.SOCKS5;
    } else if (protoRaw === LandingProtocol.TROJAN) {
      protocol = LandingProtocol.TROJAN;
    } else if (protoRaw === LandingProtocol.VLESS) {
      protocol = LandingProtocol.VLESS;
    }
    landing = {
      enabled: asBool((lo as Record<string, Object>)['enabled']),
      name: asString((lo as Record<string, Object>)['name']),
      protocol: protocol,
      server: asString((lo as Record<string, Object>)['server']),
      port: asNumber((lo as Record<string, Object>)['port']),
      username: asString((lo as Record<string, Object>)['username']),
      // Encrypted payloads pass through verbatim; plaintext never lands here.
      passwordEncrypted: asString((lo as Record<string, Object>)['passwordEncrypted']),
      uuidOrSecretEncrypted: asString((lo as Record<string, Object>)['uuidOrSecretEncrypted']),
      sni: asString((lo as Record<string, Object>)['sni']),
      skipCertVerify: asBool((lo as Record<string, Object>)['skipCertVerify']),
      tls: asBool((lo as Record<string, Object>)['tls'])
    };
  }
  let transitMode: TransitSelectionMode = def.transitMode;
  const tmRaw: string = asString((obj as Record<string, Object>)['transitMode']);
  if (tmRaw === TransitSelectionMode.SINGLE_NODE) {
    transitMode = TransitSelectionMode.SINGLE_NODE;
  } else if (tmRaw === TransitSelectionMode.REGION_PRIORITY) {
    transitMode = TransitSelectionMode.REGION_PRIORITY;
  } else if (tmRaw === TransitSelectionMode.AUTO_FALLBACK_POOL) {
    transitMode = TransitSelectionMode.AUTO_FALLBACK_POOL;
  }
  const out: ChainAdvancedConfig = {
    enabled: asBool((obj as Record<string, Object>)['enabled']),
    transitMode: transitMode,
    pinnedTransitNode: asString((obj as Record<string, Object>)['pinnedTransitNode']),
    landing: landing,
    probeTransitSeparately: def.probeTransitSeparately,
    consecutiveFailThreshold: def.consecutiveFailThreshold,
    switchCooldownSeconds: def.switchCooldownSeconds,
    fallbackPoolSize: def.fallbackPoolSize,
    maxSlotsPerSharedHost: def.maxSlotsPerSharedHost,
    strictProtocolGate: def.strictProtocolGate,
    rejectOverseasQuic: def.rejectOverseasQuic,
    bypassAirportDomains: def.bypassAirportDomains
  };
  const probeRaw: Object | null = (obj as Record<string, Object>)['probeTransitSeparately'];
  if (typeof probeRaw === 'boolean') {
    out.probeTransitSeparately = probeRaw as boolean;
  }
  const gateRaw: Object | null = (obj as Record<string, Object>)['strictProtocolGate'];
  if (typeof gateRaw === 'boolean') {
    out.strictProtocolGate = gateRaw as boolean;
  }
  const quicRaw: Object | null = (obj as Record<string, Object>)['rejectOverseasQuic'];
  if (typeof quicRaw === 'boolean') {
    out.rejectOverseasQuic = quicRaw as boolean;
  }
  const bypassRaw: Object | null = (obj as Record<string, Object>)['bypassAirportDomains'];
  if (typeof bypassRaw === 'boolean') {
    out.bypassAirportDomains = bypassRaw as boolean;
  }
  const failRaw: Object | null = (obj as Record<string, Object>)['consecutiveFailThreshold'];
  if (typeof failRaw === 'number' && (failRaw as number) > 0) {
    out.consecutiveFailThreshold = failRaw as number;
  }
  const cooldownRaw: Object | null = (obj as Record<string, Object>)['switchCooldownSeconds'];
  if (typeof cooldownRaw === 'number' && (cooldownRaw as number) >= 0) {
    out.switchCooldownSeconds = cooldownRaw as number;
  }
  // Legacy installs persisted the old tiny defaults (pool 5 / 2 slots per
  // host). Migrate those exact values to the deep 60-slot / 4-slot pool while
  // leaving every deliberate custom value (10/30/40 …) untouched.
  const poolRaw: Object | null = (obj as Record<string, Object>)['fallbackPoolSize'];
  if (typeof poolRaw === 'number' && (poolRaw as number) > 0) {
    const pool: number = poolRaw as number;
    out.fallbackPoolSize = pool === LEGACY_CANDIDATE_POOL_SIZE
      ? DEFAULT_CANDIDATE_POOL_SIZE : pool;
  }
  const slotsRaw: Object | null = (obj as Record<string, Object>)['maxSlotsPerSharedHost'];
  if (typeof slotsRaw === 'number' && (slotsRaw as number) > 0) {
    const slots: number = slotsRaw as number;
    out.maxSlotsPerSharedHost = slots === LEGACY_MAX_SLOTS_PER_HOST
      ? DEFAULT_MAX_SLOTS_PER_HOST : slots;
  }
  return out;
}

/**
 * Process-wide settings write generation shared by EVERY ProxySettingsStore
 * instance.
 *
 * AppCoordinator and ProxyManager each construct their own store over the SAME
 * preferences file, and both memoize `loadAll()`. A save through one instance
 * must invalidate the other instance's snapshot — otherwise (for example) a
 * chain-config save could stay invisible to the runtime and network automation
 * would still believe the chain is disabled, downgrading a boot to plain
 * 1-hop. Every completed preferences write bumps this counter; a store only
 * serves its memoized snapshot while its load generation still matches.
 */
let settingsWriteGeneration: number = 0;

/**
 * Typed settings facade. One instance is created by ProxyManager.init with
 * the injected stores; callers never touch preferences directly.
 */
export class ProxySettingsStore {
  private prefs: IPreferencesStore | null = null;
  private logger: ILogger | null = null;
  /** In-memory mirror of the latest known snapshot (sync reads). */
  private cached: ProxySettingsSnapshot = defaultSnapshot();
  /** True once a full loadAll() read completed into `cached`. */
  private loaded: boolean = false;
  /** Write generation `cached` was loaded at (see settingsWriteGeneration). */
  private loadedGeneration: number = 0;

  constructor(prefs: IPreferencesStore, logger: ILogger | null) {
    this.prefs = prefs;
    this.logger = logger;
  }

  /** Latest in-memory snapshot (never null). */
  getCached(): ProxySettingsSnapshot {
    return this.cached;
  }

  /**
   * Load every setting from the stores into the cache.
   *
   * COLD-START MEMOIZATION: `AppCoordinator.init()`, `ProxyManager.
   * getAutomationConfig()` and `ProxyManager.buildActiveConfig()` all load the
   * same snapshot, and every save*() below keeps `cached` in exact lock-step.
   * Once a load has succeeded, a repeat call is therefore an O(1) cache hit
   * instead of re-reading Preferences and re-parsing the `groupSelections` /
   * `automation` / `chainAdvanced` JSON payloads.
   *
   * The memoized snapshot is invalidated when ANY store instance over the same
   * preferences performs a save (shared write generation), so cross-instance
   * writes are still observed. Pass `forceReload = true` to bypass the cache
   * explicitly (e.g. a hypothetical writer outside this facade).
   */
  async loadAll(forceReload: boolean = false): Promise<ProxySettingsSnapshot> {
    if (!forceReload && this.loaded && this.loadedGeneration === settingsWriteGeneration) {
      return this.cached;
    }
    const snap: ProxySettingsSnapshot = defaultSnapshot();
    const prefs: IPreferencesStore | null = this.prefs;
    if (prefs === null) {
      return snap;
    }
    let readOk: boolean = true;
    try {
      snap.mode = parseProxyMode(prefs.getString(KEY_PROXY_MODE, ProxyMode.DIRECT));
      snap.enabled = prefs.getBoolean(KEY_PROXY_ENABLED, false);
      snap.refreshAfterSwitch = prefs.getBoolean(KEY_REFRESH_AFTER_SWITCH, true);
      snap.autoSelectOnStart = prefs.getBoolean(KEY_AUTO_SELECT_ON_START, true);
      resolveListenerPorts(snap, prefs.getNumber(KEY_MIXED_PORT, DEFAULT_MIXED_PORT),
        prefs.getNumber(KEY_CONTROLLER_PORT, DEFAULT_CONTROLLER_PORT));
      snap.chainAdvanced = parseChainAdvanced(this.parseJson(prefs.getString(KEY_CHAIN_ADVANCED, '')));
      // The auto schedule is backward-compatible: a legacy install has no
      // keys, so the switch cooldown inherits the persisted chain cooldown
      // (never silently resets a deliberate 120 s choice to 180 s).
      snap.autoProbeIntervalSec = clampAutoProbeIntervalSec(
        prefs.getNumber(KEY_AUTO_PROBE_INTERVAL_SEC, DEFAULT_AUTO_PROBE_INTERVAL_SEC));
      snap.autoSwitchCooldownSec = clampAutoSwitchCooldownSec(
        prefs.getNumber(KEY_AUTO_SWITCH_COOLDOWN_SEC, snap.chainAdvanced.switchCooldownSeconds));
      snap.autoSwitchEnabled = prefs.getBoolean(KEY_AUTO_SWITCH_ENABLED, true);
      const savedSchedule: AutoScheduleSnapshot | null = readAutoSchedule(prefs.getString(KEY_AUTO_SCHEDULE, ''));
      if (savedSchedule !== null) {
        snap.autoProbeIntervalSec = savedSchedule.probeIntervalSec;
        snap.autoSwitchCooldownSec = savedSchedule.switchCooldownSec;
        snap.autoSwitchEnabled = savedSchedule.autoSwitchEnabled;
        snap.autoSwitchGainMs = savedSchedule.minGainMs;
      }
      // Keep the two cooldown representations coherent even on first load.
      snap.chainAdvanced.switchCooldownSeconds = snap.autoSwitchCooldownSec;
      snap.nodeFilter = defaultNodeFilter();
      snap.automation = parseAutomation(this.parseJson(prefs.getString(KEY_NETWORK_AUTOMATION, '')));
      snap.groupSelections = this.parseGroupSelections(prefs.getString(KEY_GROUP_SELECTIONS, '[]'));
      snap.pendingPreferredNode =
        prefs.getString(KEY_PENDING_PREFERRED_NODE, '');
    } catch (err) {
      // A partial read is never memoized: the next call retries the disk.
      readOk = false;
      this.logWarn('loadAll failed, using defaults: ' + JSON.stringify(err));
    }
    this.cached = snap;
    this.loaded = readOk;
    this.loadedGeneration = settingsWriteGeneration;
    return snap;
  }

  /** Persist mode. */
  async saveMode(mode: ProxyMode): Promise<void> {
    this.cached.mode = mode;
    await this.putString(KEY_PROXY_MODE, mode);
  }

  /** Persist enabled flag. */
  async saveEnabled(enabled: boolean): Promise<void> {
    this.cached.enabled = enabled;
    await this.putBoolean(KEY_PROXY_ENABLED, enabled);
  }

  /**
   * Persist chain advanced config.
   *
   * P2-20: `chainAdvanced.switchCooldownSeconds` (the chain editor's
   * 切换冷却) and the auto schedule's `autoSwitchCooldownSec` (the
   * 自动优选巡检 cooldown) are the SAME user-facing switch cooldown persisted
   * under two keys. `buildActiveConfig` runs `applyChainPolicy(chain)` and then
   * `applyAutoScheduleValues(auto)`, so the auto value always wins at runtime;
   * `loadAll` already mirrors auto -> chain. The missing half was the write
   * path: `saveChainAdvanced` persisted a stale editor draft verbatim, so a
   * chain save could resurrect an old cooldown that the next build/load then
   * reverted — the "silently reverts" behaviour.
   *
   * Resolution (audit option 1): the auto schedule is the SINGLE source of
   * truth. The chain field is kept in lock-step with it on every save, so a
   * stale or mismatched editor draft can never fight the live schedule. The
   * value is normalized in place so the caller's draft (AppCoordinator passes
   * a clone) shows exactly what was persisted.
   */
  async saveChainAdvanced(cfg: ChainAdvancedConfig): Promise<void> {
    if (cfg.enabled && cfg.transitMode === TransitSelectionMode.SINGLE_NODE && !cfg.pinnedTransitNode.trim()) {
      throw new Error('请选择固定中转节点');
    }
    const prefs: IPreferencesStore | null = this.prefs;
    if (prefs === null || prefs.putStringDurable === undefined) {
      throw new Error('链式配置存储尚未就绪，请重试');
    }
    cfg.switchCooldownSeconds = this.cached.autoSwitchCooldownSec;
    await prefs.putStringDurable(KEY_CHAIN_ADVANCED, JSON.stringify(cfg));
    cfg.switchCooldownSeconds = this.cached.autoSwitchCooldownSec;
    this.cached.chainAdvanced = cfg;
    this.markPersisted();
  }

  /** Persist automation config. */
  async saveAutomation(cfg: NetworkAutomationConfig): Promise<void> {
    const prefs: IPreferencesStore | null = this.prefs;
    if (prefs === null || prefs.putStringDurable === undefined) {
      throw new Error('网络规则存储尚未就绪，请重试');
    }
    const payload: string = JSON.stringify(cfg);
    await prefs.putStringDurable(KEY_NETWORK_AUTOMATION, payload);
    this.cached.automation = parseAutomation(this.parseJson(payload));
    this.markPersisted();
  }

  /** Persist group selections. */
  async saveGroupSelections(selections: Array<GroupSelectionEntry>): Promise<void> {
    this.cached.groupSelections = selections;
    const arr: Array<GroupSelectionEntry> = selections;
    await this.putString(KEY_GROUP_SELECTIONS, JSON.stringify(arr));
  }

  /** Record one group selection (upsert by group name). */
  async saveGroupSelection(group: string, node: string): Promise<void> {
    const next: Array<GroupSelectionEntry> = [];
    for (let i = 0; i < this.cached.groupSelections.length; i++) {
      const cur: GroupSelectionEntry = this.cached.groupSelections[i];
      if (cur.group !== group) {
        next.push(cur);
      }
    }
    next.push({ group: group, node: node });
    await this.saveGroupSelections(next);
  }

  /**
   * P2-18: persist the plain pool node the user tapped while the proxy was
   * IDLE. The next `buildActiveConfig()` restores it into the manager's
   * one-shot `preferredChainNode`: CHAINED mints a REAL 2-hop landing chain
   * for it (STANDARD re-probes the plain row), so this value is a PLAIN
   * transit name and is never emitted as a 1-hop route by itself.
   */
  async savePendingPreferredNode(nodeName: string): Promise<void> {
    this.cached.pendingPreferredNode = nodeName;
    await this.putString(KEY_PENDING_PREFERRED_NODE, nodeName);
  }

  /** Consume / drop the one-shot idle-tap preference. */
  async clearPendingPreferredNode(): Promise<void> {
    this.cached.pendingPreferredNode = '';
    await this.putString(KEY_PENDING_PREFERRED_NODE, '');
  }

  /**
   * Synchronous read of the pending idle-tap preference.
   *
   * `wireDependencies()` runs before the first `loadAll()`, yet the very
   * first config build must already carry the preference (an app relaunch
   * after an idle tap boots straight into `enable()`). A direct preference
   * read is cheap and cannot fail the wiring path.
   */
  getPendingPreferredNodeSync(): string {
    const prefs: IPreferencesStore | null = this.prefs;
    if (prefs === null) {
      return this.cached.pendingPreferredNode;
    }
    try {
      return prefs.getString(KEY_PENDING_PREFERRED_NODE, '');
    } catch (err) {
      this.logWarn('getPendingPreferredNodeSync failed: ' + JSON.stringify(err));
      return '';
    }
  }

  async saveRefreshAfterSwitch(value: boolean): Promise<void> {
    this.cached.refreshAfterSwitch = value;
    await this.putBoolean(KEY_REFRESH_AFTER_SWITCH, value);
  }

  async saveAutoSelectOnStart(value: boolean): Promise<void> {
    this.cached.autoSelectOnStart = value;
    await this.putBoolean(KEY_AUTO_SELECT_ON_START, value);
  }

  /**
   * Persist the user-adjustable auto-probe / auto-switch schedule. Keeps
   * `chainAdvanced.switchCooldownSeconds` in lock-step so a later chain config
   * load cannot resurrect a stale cooldown.
   */
  async saveAutoSchedule(probeIntervalSec: number, switchCooldownSec: number,
    autoSwitchEnabled: boolean, minGainMs: number = this.cached.autoSwitchGainMs): Promise<void> {
    const prefs: IPreferencesStore | null = this.prefs;
    if (!prefs || prefs.putStringDurable === undefined) { throw new Error('自动切换设置存储尚未就绪'); }
    const schedule: AutoScheduleSnapshot = {
      probeIntervalSec: clampAutoProbeIntervalSec(probeIntervalSec),
      switchCooldownSec: clampAutoSwitchCooldownSec(switchCooldownSec),
      autoSwitchEnabled: autoSwitchEnabled,
      minGainMs: clampAutoGainMs(minGainMs)
    };
    await prefs.putStringDurable(KEY_AUTO_SCHEDULE, JSON.stringify(schedule));
    this.cached.autoProbeIntervalSec = schedule.probeIntervalSec;
    this.cached.autoSwitchCooldownSec = schedule.switchCooldownSec;
    this.cached.autoSwitchEnabled = schedule.autoSwitchEnabled;
    this.cached.autoSwitchGainMs = schedule.minGainMs;
    this.cached.chainAdvanced.switchCooldownSeconds = schedule.switchCooldownSec;
    this.markPersisted();
  }

  /** Current auto schedule (in-memory mirror, never null). */
  getAutoSchedule(): AutoScheduleSnapshot {
    const schedule: AutoScheduleSnapshot = {
      probeIntervalSec: this.cached.autoProbeIntervalSec,
      switchCooldownSec: this.cached.autoSwitchCooldownSec,
      autoSwitchEnabled: this.cached.autoSwitchEnabled,
      minGainMs: this.cached.autoSwitchGainMs
    };
    return schedule;
  }

  async savePorts(mixedPort: number, controllerPort: number): Promise<void> {
    const previousMixed: number = this.cached.mixedPort;
    const previousController: number = this.cached.controllerPort;
    resolveListenerPorts(this.cached, mixedPort > 0 ? mixedPort : previousMixed,
      controllerPort > 0 ? controllerPort : previousController);
    if (mixedPort > 0 || this.cached.mixedPort !== previousMixed) {
      await this.putNumber(KEY_MIXED_PORT, this.cached.mixedPort);
    }
    if (controllerPort > 0 || this.cached.controllerPort !== previousController) {
      await this.putNumber(KEY_CONTROLLER_PORT, this.cached.controllerPort);
    }
  }

  // --------------------------------------------------------------------------
  // internals
  // --------------------------------------------------------------------------

  private parseJson(raw: string): Object | null {
    if (raw.length === 0) {
      return null;
    }
    try {
      const parsed: Object | null = JSON.parse(raw) as Object | null;
      return parsed;
    } catch (err) {
      this.logWarn('parseJson failed: ' + JSON.stringify(err));
      return null;
    }
  }

  private parseGroupSelections(raw: string): Array<GroupSelectionEntry> {
    const out: Array<GroupSelectionEntry> = [];
    if (raw.length === 0) {
      return out;
    }
    const parsed: Object | null = this.parseJson(raw);
    const arr: Array<Object> = asArray(parsed);
    for (let i = 0; i < arr.length; i++) {
      const item: Object | null = arr[i];
      if (!isPlainObject(item)) {
        continue;
      }
      const io: Object = item as Object;
      const group: string = asString((io as Record<string, Object>)['group']);
      const node: string = asString((io as Record<string, Object>)['node']);
      if (group.length > 0) {
        out.push({ group: group, node: node });
      }
    }
    return out;
  }

  private async putString(key: string, value: string): Promise<void> {
    const prefs: IPreferencesStore | null = this.prefs;
    if (prefs === null) {
      return;
    }
    try {
      await prefs.putString(key, value);
    } catch (err) {
      this.logWarn('putString ' + key + ' failed: ' + JSON.stringify(err));
    }
    this.markPersisted();
  }

  private async putBoolean(key: string, value: boolean): Promise<void> {
    const prefs: IPreferencesStore | null = this.prefs;
    if (prefs === null) {
      return;
    }
    try {
      await prefs.putBoolean(key, value);
    } catch (err) {
      this.logWarn('putBoolean ' + key + ' failed: ' + JSON.stringify(err));
    }
    this.markPersisted();
  }

  private async putNumber(key: string, value: number): Promise<void> {
    const prefs: IPreferencesStore | null = this.prefs;
    if (prefs === null) {
      return;
    }
    try {
      await prefs.putNumber(key, value);
    } catch (err) {
      this.logWarn('putNumber ' + key + ' failed: ' + JSON.stringify(err));
    }
    this.markPersisted();
  }

  /**
   * One preferences write completed: bump the process-wide generation so OTHER
   * ProxySettingsStore instances reload, and keep THIS instance memoized only
   * when it was fresh before the write. A store that was already stale
   * (another instance wrote keys it never reloaded) must stay stale so its
   * next loadAll() performs a real read.
   */
  private markPersisted(): void {
    const wasFresh: boolean = this.loaded && this.loadedGeneration === settingsWriteGeneration;
    settingsWriteGeneration++;
    if (wasFresh) {
      this.loadedGeneration = settingsWriteGeneration;
    }
  }

  private logWarn(msg: string): void {
    if (this.logger !== null) {
      this.logger.warn(TAG, msg);
    } else {
      appLogger.warn(TAG, msg);
    }
  }
}
