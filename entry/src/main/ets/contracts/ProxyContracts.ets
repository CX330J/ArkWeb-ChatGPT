/**
 * ProxyContracts.ets — Phase 0 locked shared contracts (proxy & filtering).
 *
 * Models the mihomo-backed app-scoped proxy: standard mode (subscription
 * nodes direct) and chained mode (front transit -> landing exit), plus the
 * OpenWrt-inspired node screening pipeline (purity scoring, region tiers,
 * hop attribution).
 */

/** Lifecycle state of the proxy runtime. */
export enum ProxyRuntimeState {
  IDLE = 'idle',
  STARTING = 'starting',
  RUNNING = 'running',
  STOPPING = 'stopping',
  ERROR = 'error'
}

/** Proxy routing mode. */
export enum ProxyMode {
  /** No proxy: bypass mihomo entirely. */
  DIRECT = 'direct',
  /** Single hop through selected subscription node. */
  STANDARD = 'standard',
  /** Front transit node -> landing exit (chained). */
  CHAINED = 'chained'
}

/** Supported landing-exit protocols. */
export enum LandingProtocol {
  HTTP = 'http',
  SOCKS5 = 'socks5',
  VLESS = 'vless',
  TROJAN = 'trojan'
}

/** How the transit (front) node is chosen in chained mode. */
export enum TransitSelectionMode {
  /** Maintain a scored fallback pool of transit nodes. */
  AUTO_FALLBACK_POOL = 'auto_fallback_pool',
  /** Always use one pinned transit node. */
  SINGLE_NODE = 'single_node',
  /** Prefer transit nodes by region priority list. */
  REGION_PRIORITY = 'region_priority'
}

/** Outcome of attributing a failure (or success) to a chain hop. */
export enum HopAttributionStatus {
  OK = 'ok',
  FRONT_FAIL = 'front_fail',
  EXIT_OR_TRANSIT_FAIL = 'exit_or_transit_fail',
  TRANSIENT = 'transient',
  OFFLINE = 'offline',
  UNKNOWN = 'unknown'
}

/** Region classification tiers for exit nodes (US best, blocked worst). */
export enum RegionTier {
  UNITED_STATES = 0,
  JAPAN = 1,
  SINGAPORE = 2,
  SUPPORTED = 3,
  UNKNOWN = 4,
  BLOCKED = 5
}

/** Phases of the node screening pipeline. */
export enum ScreeningPhase {
  IDLE = 'idle',
  NETWORK = 'network',
  SCREEN = 'screen',
  PLANNING = 'planning',
  VERIFY = 'verify',
  EVALUATED = 'evaluated',
  ERROR = 'error'
}

/** One proxy node parsed from subscriptions, enriched with metadata. */
export interface ProxyNode {
  name: string;
  type: string;
  server: string;
  port: number;
  lines: Array<string>;
  airport: string;
  regionCode: string;
  regionLabel: string;
  regionTier: RegionTier;
  multiplier?: number;
  ispTag?: string;
  isNativeTag: boolean;
  delayMs: number;
  alive: boolean;
}

/** A mihomo proxy group and its current selection. */
export interface ProxyGroup {
  name: string;
  type: string;
  members: Array<string>;
  now: string;
}

/** Live traffic counters. */
export interface ProxyTraffic {
  uploadBytes: number;
  downloadBytes: number;
  activeConnections: number;
}

/** One subscription source tracked by the app. */
export interface SubscriptionRecord {
  id: string;
  name: string;
  url: string;
  updatedAt: number;
  nodeCount: number;
  updateIntervalHours: number;
  active: boolean;
  /**
   * Chained-mode pool membership. `false` keeps this subscription out of the
   * merged chained transit pool; omitted (legacy persisted registries) means
   * ENABLED, so existing installs keep their full airport pool after upgrade.
   * Standard mode ignores this flag and always uses the single active
   * subscription selected by `activeSubscriptionId`.
   */
  enabled?: boolean;
}

/**
 * Landing-exit endpoint used in chained mode. Secrets arrive already
 * encrypted via ISecureVault (`*Encrypted` fields); implementations never
 * persist plaintext credentials.
 */
export interface LandingExitConfig {
  enabled: boolean;
  name: string;
  protocol: LandingProtocol;
  server: string;
  port: number;
  username: string;
  passwordEncrypted: string;
  uuidOrSecretEncrypted: string;
  sni: string;
  skipCertVerify: boolean;
  tls?: boolean;
}

/** Advanced chained-mode configuration. */
export interface ChainAdvancedConfig {
  enabled: boolean;
  transitMode: TransitSelectionMode;
  pinnedTransitNode: string;
  landing: LandingExitConfig;
  probeTransitSeparately: boolean;
  consecutiveFailThreshold: number;
  switchCooldownSeconds: number;
  fallbackPoolSize: number;
  maxSlotsPerSharedHost: number;
  strictProtocolGate: boolean;
  rejectOverseasQuic: boolean;
  bypassAirportDomains: boolean;
}

/** Result of probing a full chain (front + exit) with per-hop delays. */
export interface HopAttributionResult {
  status: HopAttributionStatus;
  chainDelayMs: number;
  frontDelayMs: number;
  overheadMs: number;
  activeChainName: string;
  activeFrontName: string;
  checkedAt: number;
}

/** Region classification verdict for one node. */
export interface RegionMatch {
  code: string;
  label: string;
  tier: RegionTier;
  reason: string;
}

/** Multi-dimension scoring weights for node screening. */
export interface ScoreWeights {
  ai: number;
  ipure: number;
  quality: number;
  ipcece: number;
  social: number;
  streaming: number;
  gaming: number;
  ecommerce: number;
  email: number;
}

/** Shares of a 100-point automatic-selection score. Higher quality wins. */
export interface AutoSelectScoreWeights {
  latency: number;
  success: number;
  jitter: number;
  nodeFailure: number;
  hostFailure: number;
  sampleConfidence: number;
}

/**
 * Screening pipeline filter configuration.
 *
 * The optional toggle block at the tail is ADDITIVE (Iter 51): configs that
 * predate it — every existing object literal in tests and callers — keep
 * compiling and keep their historical behavior. See `defaultFilterConfig()`
 * and `isAdvancedRulesEnabled()` in FilterEngine for the resolved defaults.
 */
export interface NodeFilterConfig {
  excludeMetadataNodes: boolean;
  allowedProtocols: Array<string>;
  blockedRegions: Array<string>;
  preferredRegions: Array<string>;
  dedupeMode: string;
  maxMultiplier: number;
  ispFilter: string;
  nativeOnly: boolean;
  requireStrictUnknownNotClean: boolean;
  weights: ScoreWeights;
  minSamples: number;
  minSuccessRate: number;
  maxEwmaFail: number;
  dwellSeconds: number;
  replacePointDelta: number;
  replaceRatio: number;
  /**
   * Silent low-concurrency background screening when the alive pool drops
   * below `minAliveThreshold`. Default `true`; optional so legacy configs
   * compile unchanged.
   */
  autoSilentScreen?: boolean;
  /** Alive-node count that triggers an automatic silent screen. Default 10. */
  minAliveThreshold?: number;
  /** Live route-selection scoring; separate from exit-purity screening weights. */
  autoSelectWeights?: AutoSelectScoreWeights;
  /**
   * 3-sample `oks >= 2` verification. Default `false`: a single successful
   * network probe qualifies immediately (fast screening).
   */
  enableMultiVerify?: boolean;
  /**
   * Composite weighted score ranking (`computeCompositeScore`). Default
   * `false`: rank by preferred region tier, then lowest latency.
   */
  enableScoring?: boolean;
  /**
   * Master toggle for the strict advanced rules (blocked regions, ambiguous
   * region drop, multiplier cap, ISP restriction). Default `false`. A config
   * that OMITS the field keeps the historical strict behavior for backward
   * compatibility; only an explicit `false` relaxes it.
   */
  enableAdvancedRules?: boolean;
}

/** One purity measurement from one checking source. */
export interface PuritySourceSample {
  source: string;
  ip: string;
  purity: number;
  complete: boolean;
  estimated: boolean;
  hardVeto: boolean;
  riskFlag: boolean;
  aiScore: number;
  checkedAt: number;
}

/** Aggregated purity + health verdict for one node's exit IP. */
export interface NodePuritySnapshot {
  nodeName: string;
  exitIp: string;
  ipure?: PuritySourceSample;
  ipcece?: PuritySourceSample;
  compositeScore: number;
  healthScore: number;
  chatgptReachable: boolean;
  isolated: boolean;
  evaluatedAt: number;
}

/** Progress event emitted during node screening. */
export interface ScreeningProgress {
  phase: ScreeningPhase;
  completed: number;
  total: number;
  qualifiedCount: number;
  message: string;
}

/**
 * Outcome of one automatic chained-pool replenishment pass (iter31d).
 *
 * A replenishment rebuilds the live config from the latest probe samples so
 * confirmed-dead slots are evicted and fresh unprobed nodes from the remaining
 * enabled airports are admitted, then hot-reloads the kernel without dropping
 * established connections.
 */
export interface PoolReplenishResult {
  /** True when the config was rebuilt AND the kernel accepted the reload. */
  replenished: boolean;
  /** Number of chain members added by this pass (= newlyAddedChains.length). */
  replacedCount: number;
  /** Live chained-pool member count after the pass. */
  poolSize: number;
  /** Chain names present in the new pool but absent from the old pool. */
  newlyAddedChains: Array<string>;
  /** Confirmed-alive pool members counted BEFORE the rebuild. */
  aliveBefore: number;
}

export interface DirectNetworkGrant {
  readonly networkId: number;
  readonly networkKey: string;
  readonly observation: number;
  readonly handoffEpoch: number;
  readonly validated: boolean;
}

/** Immutable point-in-time view of the proxy runtime for the UI. */
export interface ProxySnapshot {
  state: ProxyRuntimeState;
  mode: ProxyMode;
  activeSubscriptionId: string;
  activeGroup: string;
  activeNode: string;
  activeDelayMs: number;
  mixedPort: number;
  controllerPort: number;
  traffic: ProxyTraffic;
  attribution: HopAttributionResult;
  lastError: string;
  /**
   * Fail-closed exit verification: true ONLY after the booted kernel has a
   * reachable, measured exit (node or 2-hop chain). ArkWeb / OAuth must stay
   * hard-gated until this flips true, so a half-booted runtime can never leak
   * a direct connection.
   */
  verifiedExitReady?: boolean;
  /** Human-readable reason the gate is still closed (empty when ready). */
  gateReason?: string;
  /** Raw network change has blocked native sockets; policy/exit not settled. */
  networkTransitionPending?: boolean;
  /** Network of the settled route. An ID alone never grants DIRECT. */
  approvedDirectNetworkId?: number;
  directGrant?: DirectNetworkGrant;
  /**
   * Monotonic counter of pipelined-background-verification MID-LOAD route
   * switches (Iter 40B).
   *
   * A pipelined cold boot opens the gate on the remembered slot-0 route while
   * a gentle background probe re-verifies it. When that probe fails and the
   * escalated verified race selects a DIFFERENT replacement, this counter
   * increments — BEFORE the selection publish — so the web host can tear
   * down an initial page load that is still stuck on the dead route and
   * immediately reload over the freshly verified replacement, instead of
   * waiting out ArkWeb's 15 s `NetworkTransactionTimeout`.
   *
   * Additive and optional so every existing `ProxySnapshot` builder / fixture
   * stays source compatible; consumers treat `undefined` as `0`.
   */
  pipelinedSwitchTick?: number;
}

/**
 * Manager facade over the mihomo kernel + controller API.
 * `init` receives the app context object, private files dir, and the HAP
 * bundle code dir (needed by the native bridge to locate libmihomo_core.so).
 */
export interface IProxyManager {
  init(context: Object, filesDir: string, bundleCodeDir: string): Promise<void>;
  getSnapshot(): ProxySnapshot;
  enable(): Promise<boolean>;
  disable(): Promise<void>;
  restartIfRunning(): Promise<boolean>;
  selectNode(group: string, node: string): Promise<boolean>;
  runAutoSelect(): Promise<boolean>;
  /**
   * Evict confirmed-dead slots from the live chained pool and refill them from
   * the remaining unprobed nodes across every enabled airport. No-op outside
   * CHAINED mode, while another lifecycle op owns the kernel, during the
   * anti-loop cooldown, or when the pool is healthy. `minHealthyRatio` (0..1)
   * optionally tightens the healthy-ratio trigger. Never weakens the
   * fail-closed gate: a failed rebuild/reload keeps the verified live config.
   */
  replenishDepletedChainedPool(minHealthyRatio?: number): Promise<PoolReplenishResult>;
  pingNode(name: string): Promise<number>;
  setMode(mode: ProxyMode): Promise<void>;
  /**
   * Persist one subscription's membership in the CHAINED pool and re-resolve
   * the live node list. Optional so lightweight facade mocks stay source
   * compatible; ProxyManagerImpl always implements it.
   */
  setSubscriptionEnabled?(id: string, enabled: boolean): Promise<void>;
  /** Register a snapshot listener; returns an unsubscribe function. */
  subscribe(listener: (snap: ProxySnapshot) => void): () => void;
}
