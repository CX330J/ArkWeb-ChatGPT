import { Wave3Telemetry } from '../core/performance/Wave3Telemetry';
import { continuitySnapshot } from '../web/ContinuitySnapshot';
import { TRANSIENT_TAIL_COMPLETED_EVENT } from '../core/constants/StorageKeys';
import { systemToastOptions } from '../ui/shell/SystemToast';
/**
 * AppCoordinator.ets — Phase 3 shell state & service coordinator.
 *
 * Owns every non-UI service the Index shell needs and pushes one immutable
 * AppUiSnapshot to its listener after each state transition:
 *   - core services (prefs / HUKS vault), profile repository, session isolator
 *   - ProxyManagerImpl (standard + chained + network automation)
 *   - subscription registry (shared with the manager), smart screening
 *   - web permissions, downloads, fingerprint scripts, FAB position
 *
 * Strict ArkTS: no `any`, no `unknown`, no deprecated getContext(), and no
 * bare promptAction — toasts go through UIContext.getPromptAction().
 */

import { PILL_FADE_KEY } from '../core/storage/PillFadeSettings';
import { applyPendingCapsuleRestore } from '../core/backup/CapsuleBackupService';
import { CapsuleApp } from '../core/backup/CapsuleAppPolicy';
import { BackupAccountOption } from '../core/backup/PortableAccounts';
import { AbilityConstant, bundleManager, common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { emitter } from '@kit.BasicServicesKit';
import { webview } from '@kit.ArkWeb';
import { CoreServices } from '../core/CoreServices';
import { normalizePoolTargetCount } from '../proxy/core/PoolTargetPolicy';
import { hasAutoSelectScoreWeight, normalizeAutoSelectScoreWeights } from '../proxy/core/AutoSelectScorePolicy';
import { AutoSelectScoreWeights } from '../contracts/ProxyContracts';
import { AppNotificationService } from '../core/notifications/AppNotificationService';
import {
  APP_FOREGROUND_KEY,
  NotificationPayload,
  NotificationRoute,
  NotificationThrottle,
  PendingNotificationResolution,
  formatNotificationDisplay,
  parseBridgePayload,
  parseNotificationRoute,
  resolveNotificationThrottleTag,
  resolvePendingNotificationUrl,
  sanitizeNotificationTargetUrl
} from '../core/notifications/NotificationModels';
import { migrateLegacySubscriptions } from '../core/storage/LegacySubscriptions';
import { BackgroundKeeper } from '../proxy/core/BackgroundKeeper';
import {
  COOKIE_JAR_EPOCH,
  COOKIE_JAR_MARKER_JSON,
  EDGE_PILL_SIDE,
  EDGE_PILL_Y_RATIO,
  FILTER_CONFIG_JSON,
  LAST_PROXY_MODE,
  LAST_PROXY_NETWORK_KEY,
  LAST_SESSION_INCOGNITO,
  STAGE_STARTED_AT_MS,
  UPDATE_DISMISSED_TAG,
  UPDATE_LAST_CHECKED_AT,
  SUBSCRIPTION_LAST_CHECKED_AT,
  blanklessSessionEpochKey
} from '../core/constants/StorageKeys';
import {
  AppUpdateState,
  buildDefaultAppUpdateState,
  UpdateCheckStatus
} from '../contracts/UpdateContracts';
import {
  fetchLatestGitHubRelease,
  shouldAutoCheckUpdate,
  UPDATE_CHECK_COOLDOWN_MS
} from '../core/update/GitHubUpdateChecker';
import {
  LastExitRequirement,
  LastProxyMode,
  lastProxyModeForChainEnabled,
  parseLastProxyMode,
  parseLastSessionIncognito,
  resolveLastExitRequirement,
  serializeLastProxyMode,
  serializeLastSessionIncognito,
  shouldAutomationOverrideLastExit
} from './LastExitMemory';
import { DEFAULT_CONTROLLER_PORT, DEFAULT_MIXED_PORT, PRIMARY_PROBE_URL } from '../proxy/core/ProxyConstants';
import { HUKS_PAYLOAD_PREFIX } from '../core/security/HuksVault';
import {
  ILogger,
  ISecureVault,
  IPreferencesStore
} from '../contracts/CoreContracts';
import {
  ChainAdvancedConfig,
  HopAttributionResult,
  HopAttributionStatus,
  LandingExitConfig,
  LandingProtocol,
  NodeFilterConfig,
  PoolReplenishResult,
  ProxyMode,
  ProxyNode,
  ProxyRuntimeState,
  ProxySnapshot,
  ProxyTraffic,
  ScreeningPhase,
  ScreeningProgress,
  ScoreWeights,
  SubscriptionRecord,
  TransitSelectionMode
} from '../contracts/ProxyContracts';
import {
  IsolationAuditState,
  MobileUsFingerprint,
  MuseAccountProfile,
  ProfileSwitchProgress,
  SwitchProgressStage
} from '../contracts/ProfileContracts';
import {
  AutomationDecision,
  NetworkAutomationConfig,
  NetworkAutoAction
} from '../contracts/NetworkAutomationContracts';
import { DownloadTaskUiState, WebLoadState } from '../contracts/WebContracts';
import { ProfileRepository } from '../profiles/ProfileRepository';
import { SessionIsolator } from '../profiles/SessionIsolator';
import { WebEgressGate } from '../proxy/core/WebEgressGate';
import {
  computeProxyGateView,
  ConfigApplyAction,
  formatBatchRefreshSummary,
  GateHoldAction,
  ProxyGateView,
  resolveConfigApplyAction,
  resolveGateHoldAction,
  shouldRetryEnableAfterFailure
} from '../proxy/core/ProxyRecoveryPolicy';
import {
  PROXY_LANE_AUTOMATION,
  PROXY_LANE_CHAIN,
  PROXY_LANE_FILTER,
  PROXY_LANE_HEAL,
  PROXY_LANE_POOL,
  PROXY_LANE_RECOVERY,
  PROXY_LANE_STARTUP,
  PROXY_LANE_SUBSCRIPTION_ACTIVE,
  PROXY_LANE_SUBSCRIPTION_ENABLED,
  PROXY_LANE_TOGGLE,
  ProxyLifecycleQueue,
  ProxyTransitionCompletion,
  ProxyTransitionOutcome,
  ProxyTransitionResult,
  proxyTransitionBusy,
  proxyTransitionDone,
  proxyTransitionFailed
} from './ProxyLifecycleQueue';
import {
  buildNodeLookupIndexes,
  DIRECT_PREWARM_BATCH_GAP_MS,
  DIRECT_PREWARM_MAX_ROUNDS,
  MIN_ALIVE_AUTO_SCREEN_THRESHOLD,
  NodeLookupIndexes,
  HopProbeContext,
  ProxyManagerImpl,
  ManualProbeScan,
  resolveFrontNodeForCandidate,
  shouldAutoPrewarmDirectStandby,
  shouldContinueDirectPrewarm
} from '../proxy/core/ProxyManager';
import { appLogger, redactSensitiveText } from '../core/logging/SafeLogger';
import {
  AutoScheduleSnapshot,
  DEFAULT_AUTO_PROBE_INTERVAL_SEC,
  DEFAULT_AUTO_SWITCH_COOLDOWN_SEC,
  DEFAULT_AUTO_GAIN_MS,
  ProxySettingsStore,
  ProxySettingsSnapshot
} from '../proxy/core/ProxySettings';
import {
  createDefaultAutomationConfig,
  evaluateNetworkPolicy
} from '../proxy/core/NetworkAutoRuleEngine';
import {
  BatchRefreshSummary,
  DEFAULT_REFRESH_CONCURRENCY,
  isSubscriptionEnabled,
  redactUrlSecrets,
  Subscriptions,
  SubscriptionOpResult
} from '../proxy/subscription/Subscriptions';
import { SubscriptionUpdater, UpdateOutcome } from '../proxy/subscription/SubscriptionUpdater';
import { ChainConfigInjection } from '../proxy/config/ConfigBuilder';
import { buildChainedPool } from '../proxy/chain/ChainBuilder';
import { passesProtocolGate } from '../proxy/chain/ChainValidator';
import {
  ChainBuildOutput,
  ChainValidationIssue,
  decodeYamlUnicodeEscapes
} from '../proxy/chain/ChainModel';
import { attributeChainHealth, PROBE_OFFLINE } from '../proxy/chain/HopAttribution';
import {
  applyStaticFilters,
  applyStaticFiltersNeverEmpty,
  defaultFilterConfig,
  enrichNodeMetadata,
  StaticFilterReport
} from '../proxy/filter/FilterEngine';
import {
  CancellationToken,
  DEFAULT_CONCURRENCY,
  ScreeningPipeline,
  ScreeningReport
} from '../proxy/filter/ScreeningPipeline';
import {
  buildFingerprintDocumentStartScript,
  resetFingerprintScriptCache
} from '../fingerprint/FingerprintScriptBuilder';
import { resetDocumentStartScriptCache } from '../fingerprint/DocumentStartScriptCache';
import { MemoryPressureBridge } from '../core/performance/MemoryPressureBridge';
// Stage 2: the web-host layer (web/**) is owned by the parallel web-host
// workstream, so the exact helper subset this coordinator consumes lives in
// app-local bridge modules with identical contracts. Stage 3 can repoint
// these imports to web/* without touching any coordinator logic.
import {
  applyWebMemoryTrim,
  BF_CACHE_DEFAULT_SIZE,
  BF_CACHE_DEFAULT_TTL_SEC,
  buildDefaultEnhancementScripts,
  clearAllBlanklessCacheSafe,
  configureControllerPerformance,
  isChatGptOrigin
} from './WebHostBridge';
import {
  CookieJarStateMarker,
  CookieRestoreDecision,
  ScriptBundleReport,
  ScriptSourceEntry,
  StartupPhase,
  StartupTimelineTracker,
  evaluateColdCookieRestoreWithLiveJar,
  measureScriptBundleBytes,
  parseCookieJarMarker,
  serializeCookieJarMarker
} from './StartupTimingPolicy';
import { MemoryPressurePolicy, MemoryTrimPlan } from '../core/performance/MemoryPressurePolicy';
import { WebPermissionCoordinator } from './WebPermissions';
import {
  createWebDownloadCoordinator,
  SaveCompletedFileResult,
  WebDownloadCoordinator
} from './WebDownloadService';
import { NodePurityEntry } from '../ui/proxy/NodeExplorerView';
import {
  ScreenedNodeBrief,
  toUserFacingProxyError,
  UiNetworkAutoAction,
  UiNetworkAutomationState,
  UiNetworkEnv,
  UiWifiSsidRule
} from '../ui/proxy/ProxyUiModels';
import {
  mapAutomationConfig,
  mapNetworkEnvironment,
  mapUiAutomationState,
  formatDecisionText
} from './ProxyAutomationMapper';
import {
  applyDelaysToNodes,
  chainLandingComplete,
  chainLandingSecretRequired,
  chainSecretFieldFor,
  ChainSecretField,
  ChainSecretSavePlan,
  copyProxyNode,
  DelayBatchCollector,
  formatBatchPingSummary,
  formatConfigSavedToast,
  filterSaveRequiresKernelRestart,
  filterConfigChangesChainedRouting,
  formatSubscriptionActivatedToast,
  formatSubscriptionRefreshToast,
  isSubscriptionCacheFallback,
  ManualDirectDisableOutcome,
  ManualProxyRequirement,
  mapPurityNamesToPlain,
  normalizeLandingUsername,
  NotificationProfileResolution,
  planChainSecretSave,
  planIdlePrefetchRoutes,
  resolveManualDirectDisable,
  resolveAdvancedRulesOnLoad,
  resolveManualProxyRequirement,
  resolveNotificationTargetProfile,
  reuseOrRebuildNodeList,
  runBoundedBatch,
  shouldFallbackEnableOnRetry,
  shouldPublishWhileHubHidden,
  stabilizeNames,
  stabilizeSubscriptions,
  StableSubscriptionList,
  stringArraysEqual,
  subscriptionActivationUsesPoolSignatureGuard,
  transitionKeepsProxyRequired,
  ProxyUiPublishSignals
} from './CoordinatorHelpers';

const TAG: string = 'AppCoordinator';
const FILTER_PERSIST_DEBOUNCE_MS: number = 80;
/** Download UI emitter ids (owned by WebDownloadService; string constants). */
const DOWNLOAD_PROGRESS_EVENT: string = 'webDownloadProgress';
const DOWNLOAD_STATE_EVENT: string = 'webDownloadState';
/**
 * P2-20: the download coordinator announces the resolved file name on its
 * own string emitter event, so the confirmation dialog can show it instead of
 * an empty title.
 */
const DOWNLOAD_NAME_EVENT: string = 'webDownloadName';
const DOWNLOAD_STATE_DOWNLOADING: number = 1;
const DOWNLOAD_STATE_SUCCESS: number = 2;
const DOWNLOAD_STATE_FAILED: number = 3;
/** Smart screening shortlist. Manual measurements visit every eligible node. */
const SCREENING_SLOTS: number = 5;
const SCREENING_PUBLISH_INTERVAL_MS: number = 180;
/** Live traffic/connection counter refresh cadence while RUNNING + visible. */
const TRAFFIC_REFRESH_INTERVAL_MS: number = 5000;
/**
 * Default BFCache sizing is restored this long after a high-pressure trim,
 * so a transient memory spike cannot disable back/forward navigation for the
 * rest of the session.
 */
const BF_CACHE_RELAX_DELAY_MS: number = 60000;
/**
 * Rapid-switch recovery: after an explicit enable() failed and left the
 * runtime in ERROR, give the kernel one short beat (dying listener / socket
 * release) before the single clean retry. A second immediate attempt used to
 * hit the same transient port state and surface 代理启动失败.
 */
const PROXY_ENABLE_RECOVERY_RETRY_MS: number = 250;
const CHAIN_APPLY_WAIT_MS: number = 2500;
const CHAIN_APPLY_POLL_MS: number = 80;
/**
 * Iter 16D idle prefetch: wait this long after the first completed Muse page
 * end before warming the fixed tab routes, so the warm-up never competes with
 * the page's own subresources / first interactions.
 */
const IDLE_PREFETCH_START_DELAY_MS: number = 1800;
/**
 * Spacing between `prefetchPage()` calls — above ArkWeb's 500 ms engine
 * throttle, so every call is actually admitted instead of silently dropped.
 */
const IDLE_PREFETCH_SPACING_MS: number = 650;
/**
 * Iter 48: master switch for the automatic post-load idle tab prefetch burst.
 *
 * Iter 47 emulator proof (`emu_v19_verification_report.md` §4) cracked the
 * cold-start bottom-6-tab icon blink: in ArkWeb API 26 `RenderProcessMode.
 * MULTIPLE`, each `controller.prefetchPage()` call spawns a FULL `web_render`
 * child process (`isBrowserInitiated:1, is_same_document:0`). The 4-route
 * burst at `IDLE_PREFETCH_START_DELAY_MS` (+1.8 s) spaced 650 ms apart spawned
 * 4 renderer processes at +1.09 / +1.81 / +2.54 / +3.25 s right after FCP,
 * flushed `GpuChannelExt` and produced 12 / 54 frames of 4-icon ghosting,
 * while a steady state with zero in-flight `prefetchPage()` was a clean
 * 0 / 18. `chatgpt.com` is a Next.js SPA whose tab taps use `history.pushState`
 * plus `/_next/static/chunks/*.js`, already warmed cheaply by the low-priority
 * JS `fetch` in `WebEnhancementScripts` WITHOUT extra renderer processes — so
 * the full-HTML prefetch burst was 100% wasted CPU, RAM and proxy sockets.
 *
 * Disabled by default (explicitly typed `boolean`, never inlined as `false`,
 * so the planner below stays compiled and remain re-enableable on an engine
 * whose prefetch no longer costs a whole renderer). `planIdlePrefetchRoutes`,
 * `MUSE_IDLE_PREFETCH_ROUTES` and `MuseWebHost.prefetchMuseUrl` stay intact
 * for genuine user-intent prefetch and the pure-policy tests.
 */
export const ENABLE_IDLE_TAB_PREFETCH_PAGE: boolean = false;

/**
 * Local version used until `bundleManager` reports the real installed
 * `versionName` (and in non-device harnesses where the API is unavailable).
 * Matches `AppScope/app.json5`.
 */
const DEFAULT_APP_VERSION: string = '1.0.0';

/**
 * Delay before the one silent GitHub update check after bootstrap (ms).
 * ~3 s: late enough that it never competes with the first paint, the HUKS
 * restore or the startup proxy acquisition; the check itself is a quiet
 * background request (zero toast unless a newer release is found).
 */
const UPDATE_SILENT_CHECK_DELAY_MS: number = 3000;
const RUN_JS_TIMEOUT_MAX_MS: number = 3000;

/**
 * Delay before the automatic DIRECT (直连) standby pre-warm after a cold
 * start (ms). Late enough that the first paint, the HUKS restore and a
 * startup proxy acquisition win the race; early enough that the node list
 * lights up while the user is still on the first screen.
 */
const DIRECT_PREWARM_STARTUP_DELAY_MS: number = 2000;

/**
 * Delay before re-arming the automatic DIRECT pre-warm after the runtime
 * transitions into IDLE (the user turned the proxy off). Short settle window
 * so a rapid ON -> OFF toggle never starts a probe kernel for a runtime that
 * is about to leave IDLE again.
 */
const DIRECT_PREWARM_TRANSITION_DELAY_MS: number = 800;

/** One immutable UI snapshot pushed to the Index shell. */
export interface AppUiSnapshot {
  initialized: boolean;
  /** Persisted edge-pill docking (`left` | `right`). */
  edgePillSide: string;
  /** Persisted edge-pill vertical ratio (0.10..0.84). */
  edgePillYRatio: number;
  webMountKey: string;
  profiles: Array<MuseAccountProfile>;
  activeProfile: MuseAccountProfile;
  documentStartScripts: Array<ScriptItem>;
  /** False while the array contains a one-shot session-storage restore payload. */
  documentStartScriptsCacheable: boolean;
  auditState: IsolationAuditState;
  switchProgress: ProfileSwitchProgress;
  proxySnapshot: ProxySnapshot;
  subscriptions: Array<SubscriptionRecord>;
  /** IDs of saved subscriptions included in the chained transit pool. */
  enabledSubscriptionIds: Array<string>;
  activeSubName: string;
  activeSubNodeCount: number;
  nodes: Array<ProxyNode>;
  purityEntries: Array<NodePurityEntry>;
  batchTesting: boolean;
  /** Live batch-test progress (`正在测速 (12/60)…`) or last summary. */
  batchTestStatusText: string;
  batchResumeText: string;
  automationState: UiNetworkAutomationState;
  networkEnv: UiNetworkEnv;
  chainConfig: ChainAdvancedConfig;
  /** Persisted/live filter policy (committed). */
  filterConfig: NodeFilterConfig;
  /** Editable filter draft; only 保存 commits it to `filterConfig`. */
  filterDraft: NodeFilterConfig;
  /** Plain pool rows that belong to the LIVE 60-slot chained pool. */
  chainedEligibleNames: Array<string>;
  screeningProgress: ScreeningProgress;
  screeningActive: boolean;
  /** Top-3 winners of the last screening (`筛选胜出节点`). */
  screeningTopNodes: Array<ScreenedNodeBrief>;
  hasPendingScreeningResult: boolean;
  /** Persisted auto-probe / auto-switch schedule (live-tunable). */
  autoProbeIntervalSec: number;
  autoSwitchCooldownSec: number;
  autoSwitchEnabled: boolean;
  autoSwitchGainMs: number;
  refreshAfterSwitch: boolean;
  autoSelectOnStart: boolean;
  autoScheduleSaving: boolean;
  chainSaving: boolean;
  filterSaving: boolean;
  chainError: string;
  filterError: string;
  downloadState: DownloadTaskUiState;
  /** True while a bounded auto-select pass owns the kernel (选优中). */
  autoSelecting: boolean;
  /** Node name currently being probed by a manual 测 tap (empty when idle). */
  pingingNodeName: string;
  /** Fail-closed gate: ArkWeb/OAuth may only issue requests when true. */
  proxyGateReady: boolean;
  /** Gate overlay progress line (empty while ready). */
  proxyGateStatusText: string;
  /** Gate overlay error line (non-empty = acquisition failed). */
  proxyGateError: string;
  /**
   * Live fail-closed policy: true when the effective automation/manual policy
   * demands a proxy or chain. Native requests (e.g. image saves) must route
   * through 127.0.0.1:<mixedPort> or refuse to open a socket while true.
   */
  proxyRequired: boolean;
  /**
   * Per-profile Blankless session epoch (0 = first-ever session, ineligible).
   * Part of every Blankless cache key; bumped on privacy/visual transitions.
   */
  blanklessSessionEpoch: number;
  /**
   * Monotonic transition tick. A change tells MuseWebHost to invalidate any
   * in-flight Blankless enable and drop the session's pending key immediately.
   */
  blanklessTransitionTick: number;
  /**
   * GitHub Release update-checker state: current/latest version, lifecycle
   * status, the parsed release (if any) and the dismissed tag. Never null;
   * idle with `currentVersion` seeded from the installed `versionName`.
   */
  updateState: AppUpdateState;
}

/** Placeholder profile rendered before the repository finishes loading. */
function buildPlaceholderProfile(): MuseAccountProfile {
  const fp: MobileUsFingerprint = {
    presetId: 'placeholder',
    deviceLabel: 'GPT Device (US)',
    deviceModel: 'Pixel 8',
    androidVersion: '14',
    buildId: 'UD1A.230803.024',
    chromeMajor: 131,
    chromeFullVersion: '131.0.6778.81',
    isMobile: true,
    userAgent: 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) ' +
      'Chrome/131.0.0.0 Mobile Safari/537.36',
    brands: [{ brand: 'Google Chrome', majorVersion: '131', fullVersion: '131.0.6778.81' }],
    platform: 'Android',
    platformVersion: '14.0.0',
    screenWidth: 412,
    screenHeight: 915,
    devicePixelRatio: 2.625,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Qualcomm',
    webglRenderer: 'Adreno (TM) 740',
    timezone: 'America/New_York',
    // Date.prototype.getTimezoneOffset() semantics: positive west of UTC.
    timezoneOffsetMinutes: 300,
    locale: 'en-US',
    languages: ['en-US', 'en'],
    acceptLanguage: 'en-US,en;q=0.9',
    seed: 123456789,
    fingerprintHash: '00000000',
    canvasNoiseEnabled: true,
    webglNoiseEnabled: true,
    audioNoiseEnabled: true,
    clientRectsNoiseEnabled: true,
    webrtcProtectionEnabled: true,
    hideWebViewArtifacts: true
  };
  const profile: MuseAccountProfile = {
    id: 'placeholder',
    name: 'GPT 账号',
    badgeText: 'G1',
    accentColor: '#0A59F7',
    createdAt: 0,
    lastUsedAt: 0,
    cookieCount: 0,
    lastUrl: '',
    fingerprint: fp,
    isIncognito: false
  };
  return profile;
}

/** Neutral idle proxy snapshot (matches ProxyManager.emptySnapshot shape). */
function buildDefaultProxySnapshot(): ProxySnapshot {
  const traffic: ProxyTraffic = {
    uploadBytes: 0,
    downloadBytes: 0,
    activeConnections: 0
  };
  const attribution: HopAttributionResult = {
    status: HopAttributionStatus.UNKNOWN,
    chainDelayMs: -1,
    frontDelayMs: -1,
    overheadMs: -1,
    activeChainName: '',
    activeFrontName: '',
    checkedAt: 0
  };
  const snapshot: ProxySnapshot = {
    state: ProxyRuntimeState.IDLE,
    mode: ProxyMode.DIRECT,
    activeSubscriptionId: '',
    activeGroup: '',
    activeNode: '',
    activeDelayMs: -1,
    mixedPort: DEFAULT_MIXED_PORT,
    controllerPort: DEFAULT_CONTROLLER_PORT,
    traffic: traffic,
    attribution: attribution,
    lastError: '',
    verifiedExitReady: false,
    gateReason: '',
    networkTransitionPending: false,
    approvedDirectNetworkId: 0,
    pipelinedSwitchTick: 0
  };
  return snapshot;
}

/** Default chained-mode config (mirrors ProxySettingsStore defaults). */
function buildDefaultChainConfig(): ChainAdvancedConfig {
  const landing: LandingExitConfig = {
    enabled: false,
    name: '',
    protocol: LandingProtocol.VLESS,
    server: '',
    port: 443,
    username: '',
    passwordEncrypted: '',
    uuidOrSecretEncrypted: '',
    sni: '',
    skipCertVerify: false
  };
  const config: ChainAdvancedConfig = {
    enabled: false,
    transitMode: TransitSelectionMode.AUTO_FALLBACK_POOL,
    pinnedTransitNode: '',
    landing: landing,
    probeTransitSeparately: true,
    consecutiveFailThreshold: 3,
    switchCooldownSeconds: 180,
    fallbackPoolSize: 60,
    maxSlotsPerSharedHost: 4,
    strictProtocolGate: true,
    rejectOverseasQuic: true,
    bypassAirportDomains: true
  };
  return config;
}

function buildIdleSwitchProgress(): ProfileSwitchProgress {
  const progress: ProfileSwitchProgress = {
    stage: SwitchProgressStage.IDLE,
    message: '',
    targetProfileId: ''
  };
  return progress;
}

function buildIdleScreeningProgress(): ScreeningProgress {
  const progress: ScreeningProgress = {
    phase: ScreeningPhase.IDLE,
    completed: 0,
    total: 0,
    qualifiedCount: 0,
    message: ''
  };
  return progress;
}

function buildHiddenDownloadState(): DownloadTaskUiState {
  const state: DownloadTaskUiState = {
    visible: false,
    fileName: '',
    mimeType: '',
    totalBytes: 0,
    receivedBytes: 0,
    percent: 0,
    isDownloading: false,
    completed: false,
    errorText: ''
  };
  return state;
}

function buildOfflineEnv(): UiNetworkEnv {
  const env: UiNetworkEnv = {
    transport: 'offline',
    ssid: '',
    networkKey: 'offline',
    online: false
  };
  return env;
}

function buildAuditState(profile: MuseAccountProfile, sanitizeClean: boolean): IsolationAuditState {
  const audit: IsolationAuditState = {
    // P0-APP-3: the audit card must never claim isolation after a failed
    // sandbox wipe — a residue means the next account could inherit data.
    cookieIsolated: sanitizeClean,
    storageIsolated: sanitizeClean,
    usMobileFingerprintActive: profile.fingerprint.isMobile,
    webrtcUdpBlocked: profile.fingerprint.webrtcProtectionEnabled,
    serviceWorkerDisabled: true,
    activeProfileId: profile.id,
    activeFingerprintHash: profile.fingerprint.fingerprintHash
  };
  return audit;
}

/** Initial snapshot rendered before init() resolves. */
export function buildDefaultAppUiSnapshot(): AppUiSnapshot {
  const profile: MuseAccountProfile = buildPlaceholderProfile();
  const snapshot: AppUiSnapshot = {
    initialized: false,
    edgePillSide: 'right',
    edgePillYRatio: 0.24,
    webMountKey: 'boot_' + Date.now().toString(),
    profiles: [],
    activeProfile: profile,
    documentStartScripts: [],
    documentStartScriptsCacheable: false,
    auditState: buildAuditState(profile, true),
    switchProgress: buildIdleSwitchProgress(),
    proxySnapshot: buildDefaultProxySnapshot(),
    subscriptions: [],
    enabledSubscriptionIds: [],
    activeSubName: '',
    activeSubNodeCount: 0,
    nodes: [],
    purityEntries: [],
    batchTesting: false,
    batchTestStatusText: '',
    batchResumeText: '',
    automationState: mapAutomationConfig(createDefaultAutomationConfig(), null),
    networkEnv: buildOfflineEnv(),
    chainConfig: buildDefaultChainConfig(),
    filterConfig: defaultFilterConfig(),
    filterDraft: defaultFilterConfig(),
    chainedEligibleNames: [],
    screeningProgress: buildIdleScreeningProgress(),
    screeningActive: false,
    screeningTopNodes: [],
    hasPendingScreeningResult: false,
    autoProbeIntervalSec: DEFAULT_AUTO_PROBE_INTERVAL_SEC,
    autoSwitchCooldownSec: DEFAULT_AUTO_SWITCH_COOLDOWN_SEC,
    autoSwitchGainMs: DEFAULT_AUTO_GAIN_MS,
    autoScheduleSaving: false,
    autoSwitchEnabled: true,
    refreshAfterSwitch: true,
    autoSelectOnStart: true,
    chainSaving: false,
    filterSaving: false,
    chainError: '',
    filterError: '',
    downloadState: buildHiddenDownloadState(),
    autoSelecting: false,
    pingingNodeName: '',
    proxyGateReady: false,
    proxyGateStatusText: '正在初始化安全代理环境…',
    proxyGateError: '',
    // Fail closed by default: until the live policy says otherwise, native
    // requests must not open a direct socket.
    proxyRequired: true,
    blanklessSessionEpoch: 0,
    blanklessTransitionTick: 0,
    updateState: buildDefaultAppUpdateState(DEFAULT_APP_VERSION)
  };
  return snapshot;
}

/**
 * P1-1: the 5 s live traffic/connection poll may run ONLY while every gate is
 * open — the coordinator is alive, the page is foregrounded, the Control Hub
 * is visible (its hero card is the only consumer of the counters) and the
 * kernel is RUNNING. Pure so the mirrored unit suites can pin the invariant.
 */
export function shouldPollLiveTraffic(disposed: boolean, pageVisible: boolean,
  hubVisible: boolean, state: ProxyRuntimeState): boolean {
  return !disposed && pageVisible && hubVisible && state === ProxyRuntimeState.RUNNING;
}

/**
 * Iter 35C: may `AppCoordinator.initRuntimeBranch()` fire the startup proxy
 * boot EARLY, overlapping the config build + kernel start + readiness probe
 * with the remaining cold-start work (HUKS session restore, document-start
 * script build, web-host remount)?
 *
 * Pure so both mirrored unit suites pin the fail-closed truth table:
 *  - `proxyRequired === false` (an intentional DIRECT runtime, e.g. the dorm
 *    router `out world` SSID rule → DISABLE_PROXY, or the user turned the
 *    proxy off) must NEVER boot the kernel;
 *  - `automationOwnsBoot === true` (the automation engine itself decided
 *    ENABLE_STANDARD / ENABLE_CHAINED) keeps the existing ordering: the
 *    network watcher applies the mode FIRST and then boots, after init;
 *  - an explicit manual DIRECT intent wins over everything;
 *  - only a genuinely IDLE runtime may be booted — STARTING / RUNNING /
 *    STOPPING / ERROR are never double-started.
 */
export function shouldStartProxyEarlyDuringInit(proxyRequired: boolean,
  automationOwnsBoot: boolean, manualDirectIntent: boolean,
  currentState: ProxyRuntimeState): boolean {
  return proxyRequired && !automationOwnsBoot && !manualDirectIntent &&
    currentState === ProxyRuntimeState.IDLE;
}

/**
 * Iter 42B: should `init()` JOIN the existing bootstrap instead of starting a
 * new one? True once the process-shared coordinator completed (delivers the
 * latest snapshot immediately) and while an attempt is still in flight (a
 * second caller awaits the SAME promise). False only for a fresh/retried
 * bootstrap. Pure so both mirrored suites pin the exact single-flight rule.
 */
export function shouldJoinInFlightInit(initialized: boolean,
  hasInFlightPromise: boolean): boolean {
  return initialized || hasInFlightPromise;
}

/**
 * Iter 42B: resolve the monotonic startup anchor for one bootstrap attempt.
 *
 * Precedence: the explicit `launchAnchorMs` handed over by
 * `EntryAbility.onCreate()` (the AbilityStage timestamp captured before any
 * UIAbility ran) → the persisted `STAGE_STARTED_AT_MS` AppStorage copy → the
 * local `fallbackNowMs`. Invalid/non-positive inputs are skipped so a broken
 * caller can never poison the timeline with 0 / NaN / a backwards clock.
 */
export function resolveStartupAnchorMs(explicitLaunchAnchorMs: number,
  stageStartedAtMs: number, fallbackNowMs: number): number {
  if (Number.isFinite(explicitLaunchAnchorMs) && explicitLaunchAnchorMs > 0) {
    return Math.round(explicitLaunchAnchorMs);
  }
  if (Number.isFinite(stageStartedAtMs) && stageStartedAtMs > 0) {
    return Math.round(stageStartedAtMs);
  }
  if (Number.isFinite(fallbackNowMs) && fallbackNowMs > 0) {
    return Math.round(fallbackNowMs);
  }
  return 0;
}

/**
 * Iter 42B: pure single-flight state machine behind the process-shared
 * AppCoordinator bootstrap.
 *
 * IDLE → `tryBegin()` (exactly ONE caller wins) → RUNNING → `complete()` or
 * `fail()`. A failed attempt releases the gate back to IDLE so the
 * P1-APP-14 retry can run from scratch; a completed attempt refuses every
 * later start (callers join the resolved promise / latest snapshot instead).
 * The coordinator consults this for real, so the mirrored tests exercise the
 * exact production rule: one CoreServices.init, one ProfileRepository.init,
 * one enableForStartup per launch.
 */
export class BootstrapInitGate {
  private running: boolean = false;
  private completed: boolean = false;

  /** True for the FIRST caller of a fresh attempt; false otherwise. */
  tryBegin(): boolean {
    if (this.running || this.completed) {
      return false;
    }
    this.running = true;
    return true;
  }

  /** True while one attempt is in flight. */
  isRunning(): boolean {
    return this.running;
  }

  /** True once an attempt fully succeeded. */
  isCompleted(): boolean {
    return this.completed;
  }

  /** Mark the in-flight attempt successful; later starts are refused. */
  complete(): void {
    this.running = false;
    this.completed = true;
  }

  /** Release a failed attempt so a retry may start from scratch. */
  fail(): void {
    this.running = false;
    this.completed = false;
  }
}

// The manager owns mutable records. Keep published values detached, including
// attribution fields that the manager updates in place between notifications.
function stabilizeTraffic(previous: ProxyTraffic, source: ProxyTraffic): ProxyTraffic {
  if (previous.uploadBytes === source.uploadBytes &&
    previous.downloadBytes === source.downloadBytes &&
    previous.activeConnections === source.activeConnections) {
    return previous;
  }
  return {
    uploadBytes: source.uploadBytes,
    downloadBytes: source.downloadBytes,
    activeConnections: source.activeConnections
  };
}

function stabilizeAttribution(previous: HopAttributionResult, source: HopAttributionResult): HopAttributionResult {
  if (previous.status === source.status && previous.chainDelayMs === source.chainDelayMs &&
    previous.frontDelayMs === source.frontDelayMs && previous.overheadMs === source.overheadMs &&
    previous.activeChainName === source.activeChainName && previous.activeFrontName === source.activeFrontName &&
    previous.checkedAt === source.checkedAt) {
    return previous;
  }
  return {
    status: source.status,
    chainDelayMs: source.chainDelayMs,
    frontDelayMs: source.frontDelayMs,
    overheadMs: source.overheadMs,
    activeChainName: source.activeChainName,
    activeFrontName: source.activeFrontName,
    checkedAt: source.checkedAt
  };
}

function copyProxySnapshot(previous: ProxySnapshot, source: ProxySnapshot,
  activeSubscriptionId: string, traffic: ProxyTraffic = source.traffic): ProxySnapshot {
  const nextTraffic: ProxyTraffic = stabilizeTraffic(previous.traffic, traffic);
  const attribution: HopAttributionResult = stabilizeAttribution(previous.attribution, source.attribution);
  const verifiedExitReady: boolean = source.verifiedExitReady === true;
  const gateReason: string = source.gateReason ?? '';
  const networkTransitionPending: boolean = source.networkTransitionPending === true;
  const approvedDirectNetworkId: number = source.approvedDirectNetworkId ?? 0;
  const pipelinedSwitchTick: number = source.pipelinedSwitchTick ?? 0;
  if (previous.state === source.state && previous.mode === source.mode &&
    previous.activeSubscriptionId === activeSubscriptionId && previous.activeGroup === source.activeGroup &&
    previous.activeNode === source.activeNode && previous.activeDelayMs === source.activeDelayMs &&
    previous.mixedPort === source.mixedPort && previous.controllerPort === source.controllerPort &&
    previous.traffic === nextTraffic && previous.attribution === attribution &&
    previous.lastError === source.lastError && previous.verifiedExitReady === verifiedExitReady &&
    previous.gateReason === gateReason && previous.networkTransitionPending === networkTransitionPending &&
    previous.approvedDirectNetworkId === approvedDirectNetworkId && previous.directGrant === source.directGrant &&
    previous.pipelinedSwitchTick === pipelinedSwitchTick) {
    return previous;
  }
  const copy: ProxySnapshot = {
    state: source.state,
    mode: source.mode,
    activeSubscriptionId: activeSubscriptionId,
    activeGroup: source.activeGroup,
    activeNode: source.activeNode,
    activeDelayMs: source.activeDelayMs,
    mixedPort: source.mixedPort,
    controllerPort: source.controllerPort,
    traffic: nextTraffic,
    attribution: attribution,
    lastError: source.lastError,
    verifiedExitReady: verifiedExitReady,
    gateReason: gateReason,
    networkTransitionPending: networkTransitionPending,
    approvedDirectNetworkId: approvedDirectNetworkId,
    pipelinedSwitchTick: pipelinedSwitchTick
  };
  if (source.directGrant !== undefined) { copy.directGrant = source.directGrant; }
  return copy;
}

function copyDownloadState(source: DownloadTaskUiState): DownloadTaskUiState {
  const copy: DownloadTaskUiState = {
    visible: source.visible,
    fileName: source.fileName,
    mimeType: source.mimeType,
    totalBytes: source.totalBytes,
    receivedBytes: source.receivedBytes,
    percent: source.percent,
    isDownloading: source.isDownloading,
    completed: source.completed,
    errorText: source.errorText
  };
  return copy;
}

/**
 * Iter 16D cold-start Phase A: first failure captured across the two parallel
 * init branches. Both branches are always awaited to settlement BEFORE the
 * error is rethrown, so a P1-APP-14 retry can never overlap a still-running
 * branch from the failed attempt.
 */
class ColdStartBranchOutcome {
  error: Error | null = null;
}

/** Result of one enable attempt (manual or non-manual) inside the queue. */
interface EnableTransitionOutcome {
  ok: boolean;
  /** ProxyManager still owned the kernel: let the queue retry after idle. */
  busy: boolean;
}

/** Result of the post-persist kernel apply (restart / ERROR recovery). */
interface KernelReloadOutcome {
  restarted: boolean;
  /** ProxyManager still owned the kernel: let the queue retry after idle. */
  busy: boolean;
}

/** Result of one chain-config persist + apply transition. */
interface ChainConfigTransitionOutcome {
  result: ProxyTransitionResult;
  notice: string;
}

/** Result of one subscription-activation persist + apply transition. */
interface SubscriptionTransitionOutcome {
  result: ProxyTransitionResult;
  restarted: boolean;
}

function buildEnableOutcome(ok: boolean, busy: boolean): EnableTransitionOutcome {
  const outcome: EnableTransitionOutcome = { ok: ok, busy: busy };
  return outcome;
}

function buildKernelReloadOutcome(restarted: boolean,
  busy: boolean): KernelReloadOutcome {
  const outcome: KernelReloadOutcome = { restarted: restarted, busy: busy };
  return outcome;
}

/**
 * State & service coordinator for the Index shell. ONE process-shared
 * instance: EntryAbility.onCreate() preloads it via preloadForAbility(),
 * Index acquires the same object through acquireShared(), calls the
 * idempotent init() and subscribes for snapshots. EntryAbility.onDestroy()
 * disposes it via disposeShared().
 */
export class AppCoordinator {
  /**
   * Iter 42B: ONE coordinator per process. `EntryAbility.onCreate()` preloads
   * it before `loadContent`, so profile/HUKS/settings/core work overlaps
   * window chrome setup and page inflation; `Index` then acquires the SAME
   * instance instead of constructing a page-scoped one (which used to start
   * the whole bootstrap only after `aboutToAppear`, ~1.7 s later).
   */
  private static sharedCoordinator: AppCoordinator | null = null;

  /**
   * Returns the process-shared coordinator, creating it on first use.
   * A disposed instance is never handed out again (the ability that owned
   * it has exited); a fresh one replaces it.
   */
  static acquireShared(): AppCoordinator {
    const current: AppCoordinator | null = AppCoordinator.sharedCoordinator;
    if (current !== null && !current.disposed) {
      return current;
    }
    const created: AppCoordinator = new AppCoordinator();
    AppCoordinator.sharedCoordinator = created;
    return created;
  }

  /** Current shared instance without creating one (tests / diagnostics). */
  static peekShared(): AppCoordinator | null {
    return AppCoordinator.sharedCoordinator;
  }

  /**
   * EntryAbility.onCreate() entry point: acquire the shared coordinator and
   * kick off its idempotent single-flight `init()` WITHOUT blocking the
   * ability. `launchAnchorMs` is the AbilityStage timestamp so the startup
   * timeline stays anchored to the real process start.
   */
  static preloadForAbility(context: common.UIAbilityContext,
    launchAnchorMs: number): AppCoordinator {
    const coordinator: AppCoordinator = AppCoordinator.acquireShared();
    // `init()` resolves even on failure (it publishes a retryable gate
    // error); the catch only guards an unexpected synchronous rejection.
    coordinator.init(context, null, launchAnchorMs).catch((err: Error): void => {
      appLogger.warn(TAG, 'coordinator preload init failed: ' + err.name);
    });
    return coordinator;
  }

  /**
   * EntryAbility.onDestroy() teardown: dispose the shared coordinator (timers,
   * emitter listeners, manager subscriptions, background keeper) and clear
   * the singleton so a recreated ability preloads a clean instance.
   */
  static disposeShared(): void {
    const current: AppCoordinator | null = AppCoordinator.sharedCoordinator;
    AppCoordinator.sharedCoordinator = null;
    if (current !== null) {
      current.dispose();
    }
  }

  private context: common.UIAbilityContext | null = null;
  private uiContext: UIContext | null = null;
  private repo: ProfileRepository | null = null;
  private isolator: SessionIsolator | null = null;
  private settings: ProxySettingsStore | null = null;
  private subs: Subscriptions | null = null;
  private readonly proxyManager: ProxyManagerImpl = new ProxyManagerImpl(CoreServices.logger);
  /**
   * The ONLY caller of ProxyManager lifecycle transitions. Serializes rapid
   * toggles/config saves/subscription switches, coalesces them latest-wins and
   * waits out a briefly busy kernel instead of surfacing 内核未重启.
   */
  private readonly lifecycleQueue: ProxyLifecycleQueue =
    new ProxyLifecycleQueue((): boolean => this.proxyManager.isBusy());
  private readonly permissionCoordinator: WebPermissionCoordinator = new WebPermissionCoordinator();
  private readonly notificationService: AppNotificationService = new AppNotificationService();
  private downloadCoordinator: WebDownloadCoordinator | null = null;
  private controller: webview.WebviewController | null = null;

  private initialized: boolean = false;
  /**
   * Iter 42B single-flight bootstrap: the in-flight/completed init promise
   * (joined by every later caller) plus the pure state gate that guarantees
   * EXACTLY one attempt starts.
   */
  private initPromise: Promise<void> | null = null;
  private readonly initGate: BootstrapInitGate = new BootstrapInitGate();
  /**
   * P1-6 split cold-start timings (ms, numeric only): `initSubLoadMs` covers
   * the awaited `getActiveData()` provider read, `initCoreLoadMs` covers the
   * synchronous `ensureCoreLoaded()` dlopen. Surfaced in the `init timing:` log.
   */
  private initSubLoadMs: number = 0;
  private initCoreLoadMs: number = 0;
  /**
   * P1-APP-14 retry hardening: a failed init() is re-run from scratch, but
   * the proxy snapshot subscription must not be registered twice (duplicate
   * listeners would double-publish every state transition).
   */
  private proxySubscribed: boolean = false;
  /**
   * Iter 35C: true when `initRuntimeBranch()` already fired the startup
   * proxy boot, so the post-Promise.all section must not start it again.
   */
  private earlyStartupTriggered: boolean = false;
  /** Unsubscribe handle for the manager snapshot listener (see dispose()). */
  private proxyUnsubscribe: (() => void) | null = null;
  private pageVisible: boolean = true;
  /**
   * Control Hub visibility (pushed by Index.ets). While false the user is
   * browsing chatgpt.com in ArkWeb: traffic-only ticks keep updating the internal
   * snapshot but skip the ArkUI publish entirely, leaving the main thread at
   * full 120 Hz headroom. Opening the hub republishes immediately.
   */
  private hubVisible: boolean = false;
  private switching: boolean = false;
  private profileTransferBusy: boolean = false;
  private currentUrl: string = '';
  private pendingUrl: string = '';
  /** Route URL waiting for the post-switch web-host remount. */
  private pendingRouteUrl: string = '';
  /**
   * Sanitized notification target held while the proxy gate is closed. A
   * cold-start tap can arrive long before the residential proxy is verified;
   * loading it then would be aborted by MuseWebHost's onLoadIntercept and the
   * target lost. Released the instant `proxyGateReady` flips true.
   */
  private pendingNotificationUrl: string = '';
  /** Notification tap that arrived before init() / during a profile switch. */
  private pendingNotificationRouteJson: string = '';
  /**
   * P1-2: true while the navigation currently in flight was issued by the
   * notification flush. MuseWebHost's own gate-open reload (`loadGateTarget`)
   * must not also fire in that window — two competing loads lose the target.
   * Cleared as soon as a real Muse page begins loading.
   */
  private gateOpenNavigationOwned: boolean = false;
  private downloadEventsBound: boolean = false;
  private downloadCompleted: boolean = false;
  /** Exact `emitter.on` callback references so dispose() can unregister them. */
  private downloadProgressListener: Callback<emitter.GenericEventData<number>> | null = null;
  private downloadStateListener: Callback<emitter.GenericEventData<number>> | null = null;
  /** P2-20: resolved download file name (string emitter event). */
  private downloadNameListener: Callback<emitter.GenericEventData<string>> | null = null;
  /** One completion-paced live counter refresh (RUNNING + visible hub only). */
  private trafficRefreshTimerId: number = -1;
  /** Guards against stacking polls on a wedged local controller. */
  private trafficRefreshInFlight: boolean = false;
  private trafficRefreshGeneration: number = 0;
  /** True once Index.aboutToDisappear() tore this coordinator down. */
  private disposed: boolean = false;

  /** Deterministic memory-pressure policy (cooldown-gated trim plans). */
  private readonly memoryPressurePolicy: MemoryPressurePolicy = new MemoryPressurePolicy();
  /** Restores default BFCache sizing after a high-pressure trim window. */
  private bfCacheRelaxTimerId: number = -1;
  /**
   * Iter 16D: one-shot post-load idle prefetch of the fixed Muse tab routes.
   * `idlePrefetchDone` flips true when a pass is scheduled (at most once per
   * mount); the timer id is -1 whenever no stagger timer is pending.
   */
  private idlePrefetchTimerId: number = -1;
  private idlePrefetchRoutes: Array<string> = [];
  private idlePrefetchIndex: number = 0;
  private idlePrefetchDone: boolean = false;
  /** This instance's onMemoryLevel sink (identity-checked on dispose). */
  private ownMemoryLevelSink: ((level: AbilityConstant.MemoryLevel) => void) | null = null;

  private readonly notificationThrottle: NotificationThrottle = new NotificationThrottle();
  /** True once notifications are confirmed enabled (stops re-checking). */
  private permissionConfirmed: boolean = false;
  private titleBaseline: string = '';
  private titleBaselineAt: number = 0;

  /** Edge pill docking restored on cold launch (`left` | `right`). */
  private edgePillSide: string = 'right';
  /** Edge pill vertical ratio restored on cold launch. */
  private edgePillYRatio: number = 0.24;
  private webMountKey: string = 'boot_' + Date.now().toString();
  /** Fingerprint locale last pushed to ApplicationContext.setLanguage. */
  private appliedFingerprintLocale: string = '';
  private profiles: Array<MuseAccountProfile> = [];
  private activeProfile: MuseAccountProfile = buildPlaceholderProfile();
  private documentStartScripts: Array<ScriptItem> = [];
  private pendingStorageRestoreScript: string = '';
  private auditState: IsolationAuditState = buildAuditState(buildPlaceholderProfile(), true);
  /** P0-APP-3: last sanitize verdict; false keeps the audit card honest. */
  private lastSanitizeClean: boolean = true;
  private switchProgress: ProfileSwitchProgress = buildIdleSwitchProgress();

  /**
   * Iter 39 atomic clean-jar marker state. `cookieJarEpoch` is the persisted
   * monotonic epoch; 0 means no clean save has ever completed.
   */
  private cookieJarEpoch: number = 0;
  /**
   * True only once the CURRENT session is certified clean on disk: either the
   * cold-start marker matched (skip) or the first clean Muse page end proved
   * the document-start localStorage replay already ran. A kill before that
   * page end leaves the persisted marker dirty, so the next cold start does
   * the full restore instead of trusting a half-restored sandbox.
   */
  private cookieJarCleanCommitted: boolean = false;
  /**
   * True only when the CURRENT session's vault restore (or an intentional
   * clear) completed without throwing. A failed HUKS restore must never be
   * certified clean by a later page end.
   */
  private cookieJarRestoreHealthy: boolean = false;
  /**
   * Iter 44B: true once the CURRENT profile's Muse document completed a clean
   * load in this process — evidence the live jar reflects a loaded session.
   * Reset on every switch / restore so a capture taken while the outgoing page
   * never loaded can be recognized as a suspect empty vault overwrite.
   */
  private museLoadCompleted: boolean = false;
  /** Per-profile Blankless session epoch (0 = first-ever session). */
  private blanklessSessionEpoch: number = 0;
  /** Monotonic transition tick consumed by MuseWebHost's @Watch. */
  private blanklessTransitionTick: number = 0;
  /** One monotonic startup timeline per coordinator (shared with the host). */
  private startupTimeline: StartupTimelineTracker = new StartupTimelineTracker();
  /** Exact UTF-8 document-start script audit, measured once per cold start. */
  private scriptByteReport: ScriptBundleReport | null = null;
  /** True once the one compact startup timeline line was emitted. */
  private startupLogEmitted: boolean = false;

  private snapshot: AppUiSnapshot = buildDefaultAppUiSnapshot();
  private proxySnapshot: ProxySnapshot = this.snapshot.proxySnapshot;
  private subscriptions: Array<SubscriptionRecord> = [];
  /** Subscription ids currently feeding the chained transit pool. */
  private enabledSubscriptionIds: Array<string> = [];
  private activeSubName: string = '';
  private activeSubNodeCount: number = 0;
  private nodes: Array<ProxyNode> = [];
  /** Last raw pool array the manager exposed (reference identity guard). */
  private lastLoadedNodesRef: Array<ProxyNode> | null = null;
  /** Last measured-delay map applied to `nodes` (content guard). */
  private lastMeasuredDelays: Map<string, number> | null = null;
  /** Signature backing the last projected subscription array. */
  private lastSubscriptionsSignature: string = '';
  private purityEntries: Array<NodePurityEntry> = [];
  private batchTesting: boolean = false;
  private batchStopRequested: boolean = false;
  private cancelBatchScan: (() => void) | null = null;
  private batchTestStatusText: string = '';

  private automationConfig: NetworkAutomationConfig = createDefaultAutomationConfig();
  private automationDraft: UiNetworkAutomationState | null = null;
  private automationSaveRevision: number = 0;
  private automationState: UiNetworkAutomationState =
    mapAutomationConfig(createDefaultAutomationConfig(), null);
  private networkEnv: UiNetworkEnv = buildOfflineEnv();
  /** P0-APP-1: network key of the last gate-policy evaluation. */
  private lastEvaluatedNetworkKey: string = '';

  private chainConfig: ChainAdvancedConfig = buildDefaultChainConfig();
  private filterConfig: NodeFilterConfig = defaultFilterConfig();
  /** P2-APP-2: editable draft; never applied until saveFilterConfig(). */
  private filterDraft: NodeFilterConfig = defaultFilterConfig();
  /** P1-APP-2: plain rows backing the live chained pool. */
  private chainedEligibleNames: Array<string> = [];
  private screeningProgress: ScreeningProgress = buildIdleScreeningProgress();
  private screeningPublishTimerId: number = -1;
  private screeningActive: boolean = false;
  private screeningTopNodes: Array<ScreenedNodeBrief> = [];
  private screeningToken: CancellationToken | null = null;
  /** HTTP controller probes owned by the current screening pass. */
  private screeningProbeCancels: Set<() => void> = new Set<() => void>();
  private screeningReport: ScreeningReport | null = null;
  private screeningResultSource: string = '';
  private applyingScreeningResult: boolean = false;
  private autoProbeIntervalSec: number = DEFAULT_AUTO_PROBE_INTERVAL_SEC;
  private autoSwitchCooldownSec: number = DEFAULT_AUTO_SWITCH_COOLDOWN_SEC;
  private autoSwitchGainMs: number = DEFAULT_AUTO_GAIN_MS;
  private autoScheduleSaving: boolean = false;
  private autoSwitchEnabled: boolean = true;
  private refreshAfterSwitch: boolean = true;
  private autoSelectOnStart: boolean = true;
  private lastHandledPipelinedSwitchTick: number = 0;
  private hasPendingScreeningResult: boolean = false;
  private chainSaving: boolean = false;
  private filterSaving: boolean = false;
  private chainError: string = '';
  private filterError: string = '';
  /**
   * Latest-save request ids: a coalesced (superseded) save must not clear the
   * spinner that a newer save still owns.
   */
  private chainSaveRequestSeq: number = 0;
  private filterSaveRequestSeq: number = 0;
  private filterPersistPending: boolean = false;
  private filterApplyPendingCount: number = 0;
  private filterPersistRevision: number = 0;
  private filterPersistPayload: string = '';
  private filterPersistTimerId: number = -1;
  private filterPersistTail: Promise<void> = Promise.resolve();
  /**
   * Signature of the chain config the RUNNING kernel was actually built with.
   * Saving the same draft twice must not drop live connections (P2-APP-3), but
   * a retry after a BUSY refusal must still reload when the kernel kept the
   * OLD config. Comparing against the persisted cache alone is not enough.
   */
  private appliedChainConfigSignature: string = '';
  /**
   * Last-exit memory (Iter 51): the mode the user explicitly left in and the
   * network key it was chosen on. Loaded ONCE from prefs before the first gate
   * evaluation; missing/unknown keeps the legacy behavior untouched.
   */
  private lastExitMode: LastProxyMode = LastProxyMode.UNKNOWN;
  private lastExitNetworkKey: string = '';

  private downloadState: DownloadTaskUiState = buildHiddenDownloadState();

  /** True while a bounded auto-select pass owns the kernel (选优中). */
  private autoSelecting: boolean = false;
  /** Node name being probed by a manual 测 tap (empty when idle). */
  private pingingNodeName: string = '';
  /**
   * Fail-closed gate inputs. `proxyRequired` is true whenever the effective
   * policy demands a proxy/chain (automation decision or the saved manual
   * setting); only an intentional DIRECT (dorm router `out world` SSID rule
   * -> DISABLE_PROXY, or the user explicitly turned the proxy off) sets it
   * false and lets ArkWeb connect directly.
   */
  private proxyRequired: boolean = true;
  private targetMode: ProxyMode = ProxyMode.CHAINED;
  private proxyGateReady: boolean = false;
  private proxyGateStatusText: string = '正在初始化安全代理环境…';
  private proxyGateError: string = '';
  /** True when the automation decision itself will boot the proxy/chain. */
  private automationBootsProxy: boolean = false;
  /**
   * Explicit user intent to stay DIRECT (manual proxy-off tap). Wins over an
   * automation rule that would otherwise demand a proxy, so a deliberate
   * "turn it off" opens the gate instead of leaving the user stuck behind it.
   */
  private manualDirectIntent: boolean = false;
  /** Network key the manual DIRECT intent was recorded on ('' = none). */
  private manualDirectNetworkKey: string = '';

  /** Published GitHub update state (also carried in AppUiSnapshot). */
  private updateState: AppUpdateState = buildDefaultAppUpdateState(DEFAULT_APP_VERSION);
  /** Tag the user dismissed; suppresses the badge, never the check itself. */
  private updateDismissedTag: string = '';
  /** Epoch ms of the last successful check (persisted across sessions). */
  private updateLastCheckedAt: number = 0;
  /** Single-flight guard: at most one GitHub request may be in flight. */
  private updateChecking: boolean = false;
  /** One-shot silent update-check timer (-1 = disarmed). */
  private updateCheckTimerId: number = -1;

  /** One-shot automatic DIRECT standby pre-warm timer (-1 = disarmed). */
  private directPrewarmTimerId: number = -1;
  /**
   * Generation guard for the DIRECT pre-warm: every cancel / re-arm bumps it
   * so an in-flight paced loop exits at its next await boundary.
   */
  private directPrewarmGeneration: number = 0;
  /** True while the paced DIRECT pre-warm loop owns the probe kernel. */
  private directPrewarmRunning: boolean = false;
  private directPrewarmQueued: boolean = false;
  private directPrewarmDueAt: number = 0;

  private listeners: Array<(snap: AppUiSnapshot) => void> = [];

  /** Register a snapshot listener; returns an unsubscribe function. */
  subscribe(listener: (snap: AppUiSnapshot) => void): () => void {
    this.listeners.push(listener);
    listener(this.snapshot);
    const list: Array<(snap: AppUiSnapshot) => void> = this.listeners;
    return (): void => {
      const index: number = list.indexOf(listener);
      if (index >= 0) {
        list.splice(index, 1);
      }
    };
  }

  /** Latest snapshot (never null). */
  getSnapshot(): AppUiSnapshot {
    return this.snapshot;
  }

  /** Read the live network identity without running foreground recovery work. */
  getCurrentNetworkKey(): string {
    try {
      return this.proxyManager.getCurrentNetwork().networkKey;
    } catch (err) {
      CoreServices.logger.warn(TAG, 'current network read failed: ' + this.errText(err));
      return '';
    }
  }

  /**
   * Control Hub visibility (Index pushes this from its `hubVisible` watch).
   *
   * Closing the hub stops UI polling. Its surface-appeared callback refreshes
   * the projection and counters when the sheet is next opened.
   */
  setHubVisible(visible: boolean): void {
    const wasVisible: boolean = this.hubVisible;
    this.hubVisible = visible;
    // P1-1: closing the hub stops the 5 s `/connections` poll on the same tap
    // frame; opening it (re)starts the poll before the catch-up tick below.
    this.syncTrafficRefresh(this.proxySnapshot.state);
    if (!visible || wasVisible) {
      return;
    }
    this.refreshProxyData();
    this.refreshGateView();
    this.publish();
    // Pick up the counters that changed while the hub was closed.
    this.refreshTrafficTick();
  }

  // --------------------------------------------------------------------------
  // bootstrap
  // --------------------------------------------------------------------------

  /**
   * Late-bind the ArkUI context as soon as `Index.aboutToAppear()` exists.
   *
   * The EntryAbility preload starts the bootstrap with `uiContext === null`
   * because no UIContext exists before `loadContent`; every consumer
   * (`toast`, permission dialogs) already null-checks and simply no-ops until
   * this binding lands. Binding is therefore safe before OR after init.
   */
  bindUiContext(uiContext: UIContext): void {
    this.uiContext = uiContext;
  }

  /**
   * Bootstrap core services, profile repository and the proxy runtime.
   *
   * Iter 42B single-flight/idempotent: `EntryAbility.onCreate()` starts it
   * via `preloadForAbility()`, and `Index.aboutToAppear()` calls it again.
   * The second call joins the SAME in-flight promise (or the resolved one
   * after success) instead of restarting anything, so `CoreServices.init`,
   * `ProfileRepository.init` and the startup proxy boot each run EXACTLY
   * once. A failed attempt releases the gate for the P1-APP-14 retry.
   */
  init(context: common.UIAbilityContext, uiContext: UIContext | null,
    launchAnchorMs: number = -1): Promise<void> {
    if (uiContext !== null) {
      this.uiContext = uiContext;
    }
    if (this.disposed) {
      return Promise.resolve();
    }
    if (shouldJoinInFlightInit(this.initialized, this.initPromise !== null)) {
      const existing: Promise<void> | null = this.initPromise;
      return existing !== null ? existing : Promise.resolve();
    }
    if (!this.initGate.tryBegin()) {
      // Defensive: a RUNNING gate always has a promise to join above.
      return Promise.resolve();
    }
    this.initPromise = this.runInit(context, launchAnchorMs);
    return this.initPromise;
  }

  /** The one real bootstrap body behind the single-flight `init()` gate. */
  private async runInit(context: common.UIAbilityContext,
    launchAnchorMs: number): Promise<void> {
    // Iter 35C: each (re)try decides the early boot afresh; a failed attempt's
    // flag must not suppress the retry's post-init startup boot.
    this.earlyStartupTriggered = false;
    // Iter 39/42B: one fresh monotonic timeline + one script-byte audit per
    // cold start. The anchor prefers the explicit AbilityStage timestamp
    // passed by EntryAbility.onCreate(), then its AppStorage copy, then now.
    let stageAtMs: number = -1;
    try {
      const stageRaw: number | undefined = AppStorage.get<number>(STAGE_STARTED_AT_MS);
      if (stageRaw !== undefined) {
        stageAtMs = stageRaw;
      }
    } catch (err) {
      // Non-UI harness: the explicit anchor / local clock below wins.
    }
    const anchorMs: number = resolveStartupAnchorMs(launchAnchorMs, stageAtMs, Date.now());
    // Reuse the SAME tracker instance: MuseWebHost holds it as a plain member
    // (not @Prop), so replacing the object would leave the host marking a
    // detached timeline. reset() gives a retry a clean slate in place.
    this.startupTimeline.reset();
    this.startupTimeline.markLaunch(anchorMs);
    this.startupTimeline.mark(StartupPhase.STAGE, anchorMs);
    this.startupTimeline.mark(StartupPhase.COORDINATOR_INIT, Date.now());
    this.scriptByteReport = null;
    this.startupLogEmitted = false;
    // Iter 42B: NO `setTimeout(0)` yield here. The bootstrap now starts in
    // EntryAbility.onCreate(), BEFORE loadContent/window chrome, so the first
    // ArkUI frame is no longer waiting behind this work — the old yield only
    // added an extra event-loop tick to every cold start. The remaining long
    // poles (HUKS restore, settings, core load) are already async and overlap
    // page inflation.
    // AbilityStage/UIAbility memory callbacks → this coordinator. Registered before the
    // long async init so a pressure spike during boot is still handled; the
    // policy is pure and every trim helper tolerates a null controller.
    let sink: ((level: AbilityConstant.MemoryLevel) => void) | null = this.ownMemoryLevelSink;
    if (sink === null) {
      sink = (level: AbilityConstant.MemoryLevel): void => {
        this.handleMemoryLevel(level);
      };
      this.ownMemoryLevelSink = sink;
    }
    MemoryPressureBridge.attach(sink);
    this.context = context;
    // `uiContext` may still be null during the preload; Index binds it via
    // bindUiContext() (and its init() call passes it too).
    // Notification permission is requested from Index.onPageShow() through
    // ensureNotificationPermissionOnFirstShow(), i.e. only after the UI is
    // loaded (requestEnableNotification fails before loadContent).
    try {
      const initStartMs: number = Date.now();
      await CoreServices.init(context);
      if (this.disposed) {
        return;
      }
      await applyPendingCapsuleRestore(context);
      if (this.disposed) {
        return;
      }
      await migrateLegacySubscriptions(context, CoreServices.vault);
      if (this.disposed) {
        return;
      }
      const coreDoneMs: number = Date.now();
      const logger: ILogger = CoreServices.logger;
      const prefs: IPreferencesStore = CoreServices.prefs;
      const vault: ISecureVault = CoreServices.vault;
      // Iter 51: load the last-exit memory BEFORE either cold-start branch can
      // evaluate the proxy requirement, so the mode/incognito memory restored
      // below is already in effect for the first fail-closed gate projection.
      this.loadLastExitMemory(prefs);
      SubscriptionUpdater.restoreLastCheckedAt(prefs.getNumber(SUBSCRIPTION_LAST_CHECKED_AT, 0));
      // GitHub update checker: restore dismissal/cooldown memory immediately;
      // installed metadata updates the fallback state without joining startup.
      this.updateDismissedTag = prefs.getString(UPDATE_DISMISSED_TAG, '');
      this.updateLastCheckedAt = prefs.getNumber(UPDATE_LAST_CHECKED_AT, 0);
      this.updateState = buildDefaultAppUpdateState(DEFAULT_APP_VERSION);
      this.updateState.dismissedTag = this.updateDismissedTag;
      this.updateState.lastCheckedAt = this.updateLastCheckedAt;
      this.readInstalledVersionNameAsync().then((versionName: string): void => {
        if (!this.disposed) {
          this.updateState.currentVersion = versionName;
        }
      });
      this.edgePillSide = prefs.getString(EDGE_PILL_SIDE, 'right') === 'left' ? 'left' : 'right';
      this.edgePillYRatio = this.clampEdgePillYRatio(
        prefs.getNumber(EDGE_PILL_Y_RATIO, 0.24));
      AppStorage.setOrCreate<string>(PILL_FADE_KEY, prefs.getString(PILL_FADE_KEY, ''));

      // Iter 16D Phase A: the two independent cold-start chains run in
      // PARALLEL. Branch 1 restores the profile identity + HUKS session;
      // branch 2 loads settings/subscriptions and dlopens the mihomo core.
      // Both are awaited to settlement before the document-start scripts /
      // web mount key are built (branch 1) and before the fail-closed gate
      // decision is computed (both), so no observable ordering changed.
      const repo: ProfileRepository = new ProfileRepository(vault, logger);
      const isolator: SessionIsolator = new SessionIsolator(repo, logger);
      const settings: ProxySettingsStore = new ProxySettingsStore(prefs, logger);
      const parallelStartMs: number = Date.now();
      const outcome: ColdStartBranchOutcome = new ColdStartBranchOutcome();
      const branches: Array<Promise<void>> = [
        AppCoordinator.settleColdStartBranch(
          this.initProfileBranch(context, repo, isolator), outcome),
        AppCoordinator.settleColdStartBranch(
          this.initRuntimeBranch(context, settings, prefs, vault, logger), outcome)
      ];
      await Promise.all(branches);
      if (this.disposed) {
        return;
      }
      const parallelDoneMs: number = Date.now();
      // Surface the first failure as a retryable init error (P1-APP-14) only
      // AFTER the sibling branch settled, so a retry can never overlap it.
      if (outcome.error !== null) {
        throw outcome.error;
      }

      this.settings = settings;
      this.refreshAfterSwitch = settings.getCached().refreshAfterSwitch;
      this.autoSelectOnStart = settings.getCached().autoSelectOnStart;
      try { this.proxyManager.setAutoSelectOnStart(this.autoSelectOnStart); } catch (err) { /* Legacy test seam. */ }
      this.chainConfig = settings.getCached().chainAdvanced;
      // Iter 51: the persisted autoSilentScreen toggle drives the live manager
      // from the first boot; the alive floor is clamped 1..60 on load.
      this.syncSilentScreenPolicy(this.filterConfig);

      // Identity + one-shot storage replay are final now: build the scripts
      // and bump the mount key BEFORE the first publish, so <Web> always
      // starts with the restored profile (never the placeholder).
      this.rebuildDocumentStartScripts();
      this.remountWebHost();

      if (!this.proxySubscribed) {
        this.proxyUnsubscribe = this.proxyManager.subscribe((snap: ProxySnapshot): void => {
          this.handleProxySnapshot(snap);
        });
        this.proxySubscribed = true;
      }
      // Fail-closed decision BEFORE the first publish: the UI must mount with
      // the gate CLOSED (or intentionally DIRECT), never with a half-known
      // runtime that could let ArkWeb connect.
      // Iter 39 dedup: initRuntimeBranch() -> startProxyEarlyIfReady() already
      // read this exact automation snapshot (and primed the enabled pool), so
      // the post-Promise.all pass reuses it instead of a second disk load.
      this.networkEnv = mapNetworkEnvironment(this.proxyManager.getCurrentNetwork());
      this.automationState =
        mapAutomationConfig(this.automationConfig, this.proxyManager.getLastAutomationDecision());
      this.evaluateProxyRequirement(settings.getCached(), this.networkEnv);
      // Iter 35C: an early boot fired from the runtime branch may already have
      // flipped the runtime to STARTING; its snapshot listeners updated
      // `proxySnapshot` but NOT the shell projection (the manager listener
      // only fires on `publish()`, which happens inside the manager's async
      // lifecycle). Re-project now so the first paint shows the live state.
      this.refreshProxyData();
      // `initialized` FIRST so the gate projection uses the real policy (not
      // the pre-init "initializing" placeholder) on the very first paint.
      this.initialized = true;
      // Iter 42B: the single-flight gate is DONE — every later init() caller
      // joins the resolved promise and receives the initialized snapshot.
      this.initGate.complete();
      this.refreshGateView();
      this.publish();
      // Non-blocking silent update check (once-per-day cooldown, ~3 s after
      // boot) so the first paint and the startup proxy acquisition are never
      // delayed. Manual taps bypass the cooldown (checkForAppUpdate(true)).
      this.scheduleSilentUpdateCheck();
      // Iter 54: automatic DIRECT (直连) standby pre-warm. ~2 s after
      // bootstrap, if the runtime is (and stays) IDLE with fewer than 12
      // confirmed-alive nodes, gently probe in the background until the
      // 12-alive target is met — ArkWeb is never pointed at the probe kernel.
      this.scheduleDirectPrewarm(DIRECT_PREWARM_STARTUP_DELAY_MS);
      // Boot the required proxy/chain now: the network watcher's initial
      // refreshNow() evaluates + applies automation (verified exit), while a
      // manual saved setting boots enable() directly. Either way the gate only
      // opens after verifiedExitReady === true.
      this.proxyManager.startNetworkWatcher();
      // Iter 35C: the runtime branch may already have fired the boot early.
      // Skip the duplicate when it did (enableForStartup is also guarded by
      // `busy`, but never issuing a second call keeps the logs unambiguous).
      if (!this.earlyStartupTriggered && this.proxyRequired && !this.automationBootsProxy &&
        !this.manualDirectIntent &&
        this.proxySnapshot.state !== ProxyRuntimeState.RUNNING) {
        // audit-1 P2-23: startup acquisition is NOT a user action — it must
        // never record manualOverrideNetworkKey and poison automation.
        this.enqueueStartupEnable();
      }
      // Compact numeric-only cold-start timing: no URLs, no profile names,
      // no secrets. `parallel` is the Phase A wall time (both branches).
      const totalMs: number = Date.now() - initStartMs;
      CoreServices.logger.info(TAG, 'init timing: core=' + (coreDoneMs - initStartMs).toString()
        + 'ms sub=' + this.initSubLoadMs.toString()
        + 'ms coreSo=' + this.initCoreLoadMs.toString()
        + 'ms parallel=' + (parallelDoneMs - parallelStartMs).toString()
        + 'ms total=' + totalMs.toString() + 'ms');
    } catch (err) {
      // P1-APP-14: keep the coordinator retryable. `initialized` stays false,
      // the single-flight gate is released and the failed promise dropped so
      // the gate overlay's 重试 can re-run init() from scratch instead of
      // being stuck on a permanent failure.
      if (this.disposed) {
        return;
      }
      const message: string = redactSensitiveText(this.errText(err));
      CoreServices.logger.error(TAG, 'init failed: ' + message);
      this.proxyGateError = '初始化失败：' + message;
      this.proxyGateStatusText = '';
      this.initGate.fail();
      this.initPromise = null;
      this.publish();
    }
    // A notification tapped during cold start is replayed only now that the
    // profile repository and controller wiring exist.
    this.replayPendingNotificationRoute().catch((): void => {
    });
  }

  /**
   * Iter 16D Phase A, branch 1: profile repository + HUKS session restore.
   * Runs concurrently with `initRuntimeBranch()`. The caller awaits BOTH
   * branches before rebuilding document-start scripts or remounting the web
   * host, so `pendingStorageRestoreScript` and `activeProfile` are always
   * fully restored before `<Web>` loads.
   */
  private async initProfileBranch(context: common.UIAbilityContext,
    repo: ProfileRepository, isolator: SessionIsolator): Promise<void> {
    await repo.init(context.filesDir);
    if (this.disposed) {
      return;
    }
    this.repo = repo;
    this.isolator = isolator;
    this.refreshProfiles();
    // CRITICAL SESSION PRESERVATION: on the very first boot of the default
    // GPT 1 profile there is no saved vault snapshot yet, while the live
    // ArkWeb jar already holds the user's ChatGPT login. This branch NEVER
    // clears cookies or localStorage: a missing vault restores nothing
    // (restoreProfileSession returns null without touching the sandbox), so
    // the existing WebView session simply becomes GPT 1's active session and
    // the user stays logged in.
    // Iter 39: restore this profile's persisted Blankless session epoch.
    // 0 keeps the first-ever session ineligible until a clean Muse page end.
    this.blanklessSessionEpoch = this.readBlanklessEpoch(this.activeProfile.id);
    // Iter 51 last-exit incognito memory: the user left in an incognito
    // session, so restore directly into a CLEAN ephemeral incognito profile
    // (never silently back to a normal account). Only the shared WebView
    // cookie/storage jar is wiped; every saved normal-account vault (HUKS)
    // stays untouched.
    if (parseLastSessionIncognito(
      CoreServices.prefs.getString(LAST_SESSION_INCOGNITO, ''))) {
      await this.restoreLastSessionIncognito(repo, isolator);
      if (this.disposed) {
        return;
      }
    }
    // P2-1 cold start: align the persistent cookie jar + document-start
    // storage replay with the ACTIVE profile. A previous process may have
    // been killed between capture and restore, so the jar cannot be trusted
    // unless the atomic two-phase marker proves it is clean.
    //
    // Iter 39 clean-jar fast-path: skip the redundant HUKS restore IFF the
    // marker is present, clean, owned by this exact profile and carries the
    // expected positive jar epoch (and this is not incognito). ArkWeb keeps
    // both cookies and localStorage on disk for the shared profile, and the
    // sandbox is only wiped behind a `clean:false` marker, so a clean
    // same-profile restart already has the freshest session on disk. Every
    // missing/corrupt/mismatched case fails CLOSED to the full restore.
    this.cookieJarEpoch = this.readCookieJarEpoch();
    if (!this.activeProfile.isIncognito) {
      const prefs: IPreferencesStore = CoreServices.prefs;
      const marker: CookieJarStateMarker | null = parseCookieJarMarker(
        prefs.getString(COOKIE_JAR_MARKER_JSON, ''));
      // Iter 44B P0: a clean marker is not proof the LIVE jar still holds the
      // session — an external wipe can empty it while the marker stays clean.
      // Probe the live jar (< 1 ms) BEFORE honouring `skip`: if the profile is
      // expected to store cookies but the jar is empty, fail CLOSED and run
      // the FULL HUKS restore so the session always self-heals.
      const expectedCookieCount: number = Number.isFinite(this.activeProfile.cookieCount)
        ? Math.max(0, Math.floor(this.activeProfile.cookieCount)) : 0;
      const decision: CookieRestoreDecision = evaluateColdCookieRestoreWithLiveJar(marker,
        this.activeProfile.id, this.activeProfile.isIncognito, this.cookieJarEpoch,
        expectedCookieCount, await this.hasLiveMuseCookiesSafe());
      if (decision.shouldSkipRestore) {
        this.cookieJarCleanCommitted = true;
        this.cookieJarRestoreHealthy = true;
        CoreServices.logger.info(TAG, 'cookieRestore=skip reason=' + decision.reason);
      } else {
        this.cookieJarRestoreHealthy = false;
        try {
          const payload = await isolator.restoreProfileSession(this.activeProfile.id);
          if (this.disposed) {
            return;
          }
          this.pendingStorageRestoreScript = payload !== null
            ? isolator.buildStorageRestoreScript(payload.storage) : '';
          this.cookieJarRestoreHealthy = isolator.isLastRestoreHealthy();
        } catch (err) {
          CoreServices.logger.warn(TAG,
            'cold-start session restore failed: ' + this.errText(err));
        }
        // NOT clean yet: the document-start localStorage replay must actually
        // run on the first Muse document before the marker may certify the
        // whole session (cookies + localStorage). A kill before that page end
        // leaves the marker dirty and the next boot restores again.
        this.cookieJarCleanCommitted = false;
        CoreServices.logger.info(TAG, 'cookieRestore=full reason=' + decision.reason);
      }
    }
  }

  /**
   * Iter 51: cold-start restore of a last-exit incognito session.
   *
   * Reuses the EXACT wipe contract of openIncognitoSession(): the shared jar
   * must be certified clean BEFORE the first document loads, otherwise the
   * previous normal account's cookies would leak into the incognito session.
   * A failed/uncertifiable wipe fails CLOSED to the persisted normal profile
   * (and records `'0'`), never to a pretend-incognito shell.
   */
  private async restoreLastSessionIncognito(repo: ProfileRepository,
    isolator: SessionIsolator): Promise<void> {
    const ephemeral: MuseAccountProfile = repo.createEphemeralIncognitoProfile();
    this.activeProfile = ephemeral;
    this.blanklessSessionEpoch = 0;
    this.pendingStorageRestoreScript = '';
    this.cookieJarEpoch = this.readCookieJarEpoch();
    await this.beginCookieJarTransition('incognito-restore');
    if (this.disposed) {
      return;
    }
    let clean: boolean = false;
    try {
      clean = await isolator.sanitizeWebSandbox(undefined, undefined, (): void => {
        this.markCookieJarDirtyNow('sanitize');
      });
    } catch (err) {
      CoreServices.logger.warn(TAG,
        'cold-start incognito wipe failed: ' + this.errText(err));
      clean = false;
    }
    if (this.disposed) {
      return;
    }
    this.lastSanitizeClean = clean;
    this.cookieJarRestoreHealthy = true;
    this.auditState = buildAuditState(ephemeral, clean);
    if (clean) {
      CoreServices.logger.info(TAG, 'lastExit incognito restore clean=1');
      return;
    }
    // Fail closed: an uncertified jar must never be presented as incognito.
    this.activeProfile = repo.getActiveProfile();
    this.blanklessSessionEpoch = this.readBlanklessEpoch(this.activeProfile.id);
    this.auditState = buildAuditState(this.activeProfile, false);
    await this.persistLastSessionIncognito(false);
    CoreServices.logger.warn(TAG, 'lastExit incognito fallback=normal (wipe not clean)');
  }

  /**
   * Iter 16D Phase A, branch 2: settings, proxy manager wiring, subscription
   * registry and the 68 MB `libmihomo_core.so` dlopen. Runs concurrently with
   * the HUKS profile restore, so the core load overlaps the vault work
   * instead of blocking the later `startCore()`.
   *
   * Iter 35C: once this branch's own prerequisites are ready, the startup
   * proxy boot is fired HERE (non-blocking) so the ~0.7 s `buildActiveConfig`
   * + `startCore` + `/version` readiness probe overlap the remaining cold
   * start (HUKS session restore, document-start script build, web-host
   * remount). The fail-closed gate is untouched: `initialized` stays false
   * and `proxyGateReady` only flips after a verified exit.
   */
  private async initRuntimeBranch(context: common.UIAbilityContext,
    settings: ProxySettingsStore, prefs: IPreferencesStore, vault: ISecureVault,
    logger: ILogger): Promise<void> {
    await Promise.all([settings.loadAll(), this.proxyManager.init(context, context.filesDir, context.bundleCodeDir)]);
    if (this.disposed) {
      return;
    }
    this.proxyManager.wireDependencies(prefs, vault, logger, settings);
    this.proxyManager.setChainInjectionBuilder((): Promise<ChainConfigInjection | null> =>
      this.buildChainInjection());
    const coreStartMs: number = Date.now();
    const coreReady: Promise<void> = this.proxyManager.ensureCoreLoadedAsync().then((): void => {
      this.initCoreLoadMs = Date.now() - coreStartMs;
    }).catch((): void => {
      // startCore owns the retry and will surface a persistent failure through the gate.
    });
    this.subs = this.proxyManager.getSubscriptions();
    if (this.subs !== null) {
      await this.subs.init();
      if (this.disposed) {
        return;
      }
      // P1-6: the provider read and the core dlopen are the two long poles of
      // this branch; time them separately so the `init timing:` line shows
      // which one dominates a slow cold start.
      const subStartMs: number = Date.now();
      if (settings.getCached().chainAdvanced.enabled) {
        await this.subs.getEnabledPooledData();
      } else {
        await this.subs.getActiveData();
      }
      if (this.disposed) {
        return;
      }
      this.initSubLoadMs = Date.now() - subStartMs;
    }
    if (this.disposed) { return; }
    await coreReady;
    if (this.disposed) { return; }
    await this.startProxyEarlyIfReady(settings);
  }

  /**
   * Iter 35C: overlap the startup proxy boot with the rest of cold start.
   *
   * Runs after this branch's prerequisites settled (settings loaded, manager
   * wired, pool primed, core loaded). Publishes the real settings projection
   * and the fail-closed requirement BEFORE firing, so any snapshot the
   * manager emits from now on is projected against the true policy. The boot
   * itself is fire-and-forget; `shouldStartProxyEarlyDuringInit()` keeps the
   * intentional-DIRECT / automation-owned / non-IDLE cases exactly on the
   * original post-init path.
   */
  private async startProxyEarlyIfReady(settings: ProxySettingsStore): Promise<void> {
    if (this.disposed) {
      return;
    }
    const snap: ProxySettingsSnapshot = settings.getCached();
    this.settings = settings;
    this.refreshAfterSwitch = snap.refreshAfterSwitch;
    this.autoSelectOnStart = snap.autoSelectOnStart;
    try { this.proxyManager.setAutoSelectOnStart(this.autoSelectOnStart); } catch (err) { /* Legacy test seam. */ }
    this.chainConfig = snap.chainAdvanced;
    this.filterConfig = this.loadFilterConfig();
    this.filterDraft = this.cloneFilterConfig(this.filterConfig);
    this.syncSilentScreenPolicy(this.filterConfig);
    if (!this.proxySubscribed) {
      this.proxyUnsubscribe = this.proxyManager.subscribe((snapshot: ProxySnapshot): void => {
        this.handleProxySnapshot(snapshot);
      });
      this.proxySubscribed = true;
    }
    this.automationConfig = await this.proxyManager.getAutomationConfig();
    if (this.disposed) {
      return;
    }
    this.networkEnv = mapNetworkEnvironment(this.proxyManager.getCurrentNetwork());
    this.automationState =
      mapAutomationConfig(this.automationConfig, this.proxyManager.getLastAutomationDecision());
    this.evaluateProxyRequirement(snap, this.networkEnv);
    if (this.automationBootsProxy && this.proxyRequired && !this.manualDirectIntent) {
      // Dispatch the real policy once while the profile branch is still finishing.
      this.earlyStartupTriggered = true;
      this.proxyManager.startNetworkWatcher();
      return;
    }
    if (!shouldStartProxyEarlyDuringInit(this.proxyRequired, this.automationBootsProxy,
      this.manualDirectIntent, this.proxyManager.getSnapshot().state)) {
      return;
    }
    this.earlyStartupTriggered = true;
    CoreServices.logger.info(TAG, 'startup proxy boot fired early (overlapping cold-start work)');
    // audit-1 P2-23: startup acquisition is NOT a user action — it must
    // never record manualOverrideNetworkKey and poison automation.
    this.enqueueStartupEnable();
  }

  /**
   * Serialize the startup acquisition behind every earlier/later transition.
   * Non-manual (`enableForStartup`) so automation stays in control.
   */
  private enqueueStartupEnable(): void {
    this.lifecycleQueue.enqueue(PROXY_LANE_STARTUP, 'startup-enable',
      async (seq: number): Promise<ProxyTransitionResult> =>
        this.runStartupEnableTransition(seq));
  }

  private async runStartupEnableTransition(seq: number): Promise<ProxyTransitionResult> {
    if (this.disposed) {
      return proxyTransitionDone();
    }
    const outcome: EnableTransitionOutcome = await this.enableKernelWithRecovery(false);
    if (this.disposed) {
      return proxyTransitionDone();
    }
    if (outcome.busy) {
      return proxyTransitionBusy();
    }
    this.refreshProxyData();
    this.refreshGateView();
    this.publish();
    if (!outcome.ok) {
      CoreServices.logger.warn(TAG, 'startup proxy enable failed: '
        + redactSensitiveText(this.proxySnapshot.lastError));
    }
    return proxyTransitionDone();
  }

  /** Awaits one cold-start branch without rejecting; keeps the first error. */
  private static async settleColdStartBranch(branch: Promise<void>,
    outcome: ColdStartBranchOutcome): Promise<void> {
    try {
      await branch;
    } catch (err) {
      if (outcome.error === null) {
        outcome.error = err;
      }
    }
  }

  private handleProxySnapshot(snap: ProxySnapshot): void {
    const previousState: ProxyRuntimeState = this.proxySnapshot.state;
    const previousActiveNode: string = this.proxySnapshot.activeNode;
    const wasChanging: boolean = this.proxySnapshot.networkTransitionPending === true;
    const previousSub: string = this.proxySnapshot.activeSubscriptionId;
    const previousTick: number = this.proxySnapshot.pipelinedSwitchTick ?? 0;
    this.proxySnapshot = this.withActiveSubscription(snap);
    const currentTick: number = this.proxySnapshot.pipelinedSwitchTick ?? 0;
    const newRouteCommit: boolean = previousState === ProxyRuntimeState.RUNNING &&
      previousActiveNode.length > 0 && this.proxySnapshot.activeNode.length > 0 &&
      previousActiveNode !== this.proxySnapshot.activeNode;
    if (currentTick > this.lastHandledPipelinedSwitchTick && !newRouteCommit) {
      this.lastHandledPipelinedSwitchTick = currentTick;
    }
    if (this.refreshAfterSwitch && WebEgressGate.isOpen() && newRouteCommit &&
      currentTick > previousTick && currentTick !== this.lastHandledPipelinedSwitchTick && !this.switching) {
      this.lastHandledPipelinedSwitchTick = currentTick;
      const controller: webview.WebviewController | null = this.controller;
      if (controller !== null && this.currentUrl.length > 0) {
        this.loadUrl(this.currentUrl);
      }
    }
    if (wasChanging && !this.proxySnapshot.networkTransitionPending) { this.finishTransientTail(); }
    if (snap.networkTransitionPending || previousSub !== this.proxySnapshot.activeSubscriptionId) {
      this.screeningToken?.cancel();
      this.cancelScreeningProbes();
      if (this.screeningReport) { this.clearScreeningReport(); }
    }
    if (snap.state === ProxyRuntimeState.RUNNING &&
      previousState !== ProxyRuntimeState.RUNNING) {
      // A fresh kernel boot just completed: remember exactly which chain
      // config it was built from, so an identical save can skip the restart
      // while a retry after a failed/BUSY apply still reloads.
      this.markAppliedChainConfig();
    }
    this.networkEnv = mapNetworkEnvironment(this.proxyManager.getCurrentNetwork());
    // P0-APP-1: a network handoff can happen while the app is backgrounded /
    // frozen. Re-arm the fail-closed requirement for the NEW network BEFORE
    // projection, so a stale `proxyRequired === false` from the previous
    // network can never open the gate on a mid-handoff snapshot.
    const settings: ProxySettingsStore | null = this.settings;
    if (settings !== null && this.networkEnv.networkKey !== this.lastEvaluatedNetworkKey) {
      this.evaluateProxyRequirement(settings.getCached(), this.networkEnv);
      this.lastEvaluatedNetworkKey = this.networkEnv.networkKey;
    }
    this.automationState =
      mapAutomationConfig(this.automationConfig, this.proxyManager.getLastAutomationDecision());
    this.autoSelecting = this.proxyManager.isAutoSelecting();
    this.refreshProxyData();
    // Iter 54: keep the automatic DIRECT pre-warm aligned with the runtime.
    // Leaving IDLE (enable / mode transition / stop) invalidates any pending
    // or in-flight pre-warm IMMEDIATELY; entering IDLE re-arms it once the
    // runtime has settled (short delay, latest state re-read at fire time).
    if (snap.state !== ProxyRuntimeState.IDLE) {
      this.cancelDirectPrewarm();
    } else if (previousState !== ProxyRuntimeState.IDLE || (wasChanging && !snap.networkTransitionPending)) {
      this.scheduleDirectPrewarm(DIRECT_PREWARM_TRANSITION_DELAY_MS);
    }
    this.syncProxyRequirementFromRuntime();
    this.refreshGateView();
    this.syncBackgroundKeeper(snap.state);
    this.syncTrafficRefresh(snap.state);
    // Hub closed: only a change the edge pill / web host actually paints is
    // worth a full ArkUI publish. A traffic-only counter tick never is.
    if (this.hubVisible
      || shouldPublishWhileHubHidden(this.publishedSignals(), this.liveSignals())) {
      this.publish();
    }
  }

  /**
   * Snapshot the chain config the freshly booted kernel was built from.
   * Config saves are themselves serialized through the lifecycle queue, so the
   * settings cache cannot move under a queue-owned boot.
   */
  private markAppliedChainConfig(): void {
    const settings: ProxySettingsStore | null = this.settings;
    if (settings !== null) {
      this.appliedChainConfigSignature = JSON.stringify(settings.getCached().chainAdvanced);
    }
  }

  /** Idle proxy runtime never qualifies as user-visible DATA_TRANSFER. */
  private syncBackgroundKeeper(state: ProxyRuntimeState): void {
    if (this.disposed || this.context === null) { return; }
    const hasUserVisibleTransfer: boolean = this.downloadState.visible && this.downloadState.isDownloading;
    // SDK 26.0.0: no real progress Live View publisher is wired. Fail closed.
    BackgroundKeeper.acquire(this.context, hasUserVisibleTransfer, false).catch((): void => {});
  }

  hasTransientTailWork(): boolean {
    return !this.disposed && this.proxySnapshot.networkTransitionPending === true;
  }

  canCaptureContinuitySnapshot(profileId: string): boolean {
    return !this.disposed && !this.switching && this.cookieJarRestoreHealthy &&
      !this.activeProfile.isIncognito && this.activeProfile.id === profileId;
  }

  private finishTransientTail(): void {
    this.context?.eventHub.emit(TRANSIENT_TAIL_COMPLETED_EVENT);
  }

  private withActiveSubscription(snap: ProxySnapshot): ProxySnapshot {
    const activeId: string = this.subs !== null ? this.subs.getActiveId() : snap.activeSubscriptionId;
    return copyProxySnapshot(this.proxySnapshot, snap, activeId);
  }

  /**
   * Re-read the manager snapshot into the shell projection.
   *
   * STABLE REFERENCES (120 Hz guard): the live-traffic poller runs every 5 s.
   * A traffic-only tick changes neither the loaded pool reference nor any
   * measured delay, so `nodes` (and `subscriptions` / `chainedEligibleNames`)
   * keep their EXACT previous array identities. NodeExplorerView's
   * `@Watch('nodes')` therefore never fires, and its 228-row filter/sort pass
   * stays off the scrolling/tapping critical path.
   */
  private refreshProxyData(): void {
    this.proxySnapshot = this.withActiveSubscription(this.proxyManager.getSnapshot());
    const schedule: AutoScheduleSnapshot = this.proxyManager.getAutoSchedule();
    this.autoProbeIntervalSec = schedule.probeIntervalSec;
    this.autoSwitchCooldownSec = schedule.switchCooldownSec;
    this.autoSwitchEnabled = schedule.autoSwitchEnabled;
    this.autoSwitchGainMs = schedule.minGainMs;
    const loadedNodes: Array<ProxyNode> = this.proxyManager.getLoadedNodes();
    // Preserve measured latencies across every refresh: the raw subscription
    // nodes carry delayMs=0, which would otherwise wipe the speed-test column
    // right after the user tested it.
    const measured: Map<string, number> = this.proxyManager.getMeasuredDelays();
    this.nodes = reuseOrRebuildNodeList(this.nodes, this.lastLoadedNodesRef,
      this.lastMeasuredDelays, loadedNodes, measured);
    this.lastLoadedNodesRef = loadedNodes;
    this.lastMeasuredDelays = measured;
    // P1-APP-2/P1-UI-10: live chained-pool membership for row badges and the
    // single-ping eligibility gate. Empty outside CHAINED (fail closed).
    this.chainedEligibleNames = stabilizeNames(this.chainedEligibleNames,
      this.proxyManager.getLiveChainedPlainNames());
    const subs: Subscriptions | null = this.subs;
    if (subs !== null) {
      const active: SubscriptionRecord | null = subs.getActive();
      const stable: StableSubscriptionList = stabilizeSubscriptions(this.subscriptions,
        this.lastSubscriptionsSignature, subs.list(), subs.getActiveId());
      this.subscriptions = stable.records;
      this.lastSubscriptionsSignature = stable.signature;
      const enabledIds: Array<string> = [];
      for (let i = 0; i < stable.records.length; i++) {
        if (isSubscriptionEnabled(stable.records[i])) {
          enabledIds.push(stable.records[i].id);
        }
      }
      if (!stringArraysEqual(this.enabledSubscriptionIds, enabledIds)) {
        this.enabledSubscriptionIds = enabledIds;
      }
      this.activeSubName = active !== null ? active.name : '';
      // The pool can aggregate nodes from several subscriptions (chained
      // fallback pool), so prefer the real loaded node count when present.
      this.activeSubNodeCount = loadedNodes.length > 0
        ? loadedNodes.length
        : (active !== null ? active.nodeCount : 0);
    }
  }

  /**
   * Recompute whether a proxy/chain is REQUIRED for the current network and
   * which mode it should run, then project the fail-closed gate view.
   *
   * Intentional DIRECT is the ONLY case that opens the gate without a
   * verified exit: an automation DISABLE_PROXY decision (dorm router
   * `out world`) or a saved manual setting that is off/direct.
   */
  private evaluateProxyRequirement(settings: ProxySettingsSnapshot,
    env: UiNetworkEnv): void {
    this.automationBootsProxy = false;
    // A manual DIRECT intent is scoped to the network it was made on: leaving
    // that network (Wi-Fi -> cellular) re-arms automation for the new one.
    if (this.manualDirectIntent && (this.manualDirectNetworkKey !== this.networkEnv.networkKey ||
      !this.proxyManager.hasCurrentManualOverride(this.manualDirectNetworkKey))) {
      this.manualDirectIntent = false;
      this.manualDirectNetworkKey = '';
    }
    if (this.manualDirectIntent) {
      // The user explicitly turned the proxy off: intentional DIRECT.
      this.proxyRequired = false;
      this.targetMode = ProxyMode.DIRECT;
      return;
    }
    if (this.automationConfig.enabled) {
      const currentEnv = this.proxyManager.getCurrentNetwork();
      const decision = evaluateNetworkPolicy(this.automationConfig, currentEnv, '');
      const liveDecision = this.proxyManager.getLastAutomationDecision();
      const manualOverrideActive: boolean = liveDecision !== null &&
        liveDecision.suppressedByManualOverride &&
        liveDecision.networkKey === currentEnv.networkKey;
      // Only the currently committed rule can authorize automatic DIRECT.
      // The previous decision can describe a rule which has just been removed.
      if (!manualOverrideActive && decision.action === NetworkAutoAction.DISABLE_PROXY) {
        this.proxyRequired = false;
        this.targetMode = ProxyMode.DIRECT;
        return;
      }
      const automationOverridesLastExit: boolean = shouldAutomationOverrideLastExit(
        this.lastExitMode, true, decision.matched, this.lastExitNetworkKey,
        this.networkEnv.networkKey);
      if (!automationOverridesLastExit) {
        if (this.applyLastExitMode()) {
          return;
        }
      }
      if (decision.action === NetworkAutoAction.ENABLE_CHAINED) {
        this.proxyRequired = true;
        this.targetMode = ProxyMode.CHAINED;
        this.automationBootsProxy = true;
        return;
      }
      if (decision.action === NetworkAutoAction.ENABLE_STANDARD) {
        this.proxyRequired = true;
        // STRICT chained exit: automation can never boot plain 1-hop nodes
        // while the chain is enabled.
        this.targetMode = settings.chainAdvanced.enabled
          ? ProxyMode.CHAINED : ProxyMode.STANDARD;
        this.automationBootsProxy = true;
        return;
      }
      if (decision.action === NetworkAutoAction.DISABLE_PROXY) {
        this.proxyRequired = false;
        this.targetMode = ProxyMode.DIRECT;
        return;
      }
      // KEEP: "leave the proxy as the user last left it" — the last-exit
      // memory is exactly that baseline.
      if (this.applyLastExitMode()) {
        return;
      }
    }
    // Automation disabled: the last-exit mode always wins when it exists.
    if (this.applyLastExitMode()) {
      return;
    }
    // KEEP / no memory: the saved manual setting decides. P1-APP-12:
    // an enabled proxy with a legacy DIRECT mode still requires a proxy
    // (healing to STANDARD), and an enabled chain ALWAYS requires CHAINED —
    // the old disableInternal bug must never boot plain 1-hop nodes.
    const manual: ManualProxyRequirement = resolveManualProxyRequirement(settings.enabled,
      settings.mode, settings.chainAdvanced.enabled);
    this.proxyRequired = manual.required;
    this.targetMode = manual.targetMode;
    // Offline with no saved intent: nothing to acquire.
    if (!env.online && !settings.enabled) {
      this.proxyRequired = false;
    }
  }

  // --------------------------------------------------------------------------
  // last-exit memory (Iter 51) — mode + incognito session persistence
  // --------------------------------------------------------------------------

  /** Read the persisted mode / network / incognito memory exactly once. */
  private loadLastExitMemory(prefs: IPreferencesStore): void {
    this.lastExitMode = parseLastProxyMode(prefs.getString(LAST_PROXY_MODE, ''));
    this.lastExitNetworkKey = prefs.getString(LAST_PROXY_NETWORK_KEY, '');
    CoreServices.logger.info(TAG, 'lastExit mode=' + this.lastExitMode.toString()
      + ' networkKnown=' + (this.lastExitNetworkKey.length > 0 ? '1' : '0'));
  }

  /**
   * Project the remembered mode onto the fail-closed gate policy.
   * Returns false for UNKNOWN so legacy installs keep the old behavior.
   */
  private applyLastExitMode(): boolean {
    const requirement: LastExitRequirement = resolveLastExitRequirement(this.lastExitMode);
    if (!requirement.recognized) {
      return false;
    }
    if (requirement.targetMode === ProxyMode.DIRECT) {
      // A persisted preference is not a user action on this network. The
      // manager still has to approve DIRECT after resolving current policy.
      this.manualDirectIntent = false;
      this.manualDirectNetworkKey = '';
      this.proxyRequired = false;
      this.targetMode = ProxyMode.DIRECT;
      return true;
    }
    // STANDARD / CHAINED: the user exited with the proxy ON in that exact
    // mode, so acquisition is required and the projected mode is fixed.
    this.manualDirectIntent = false;
    this.manualDirectNetworkKey = '';
    this.proxyRequired = requirement.required;
    this.targetMode = requirement.targetMode;
    return true;
  }

  /** Persist an explicit user mode choice plus the network it was made on. */
  private async persistLastProxyMode(rawMode: string): Promise<void> {
    if (rawMode.length === 0) {
      return;
    }
    this.lastExitMode = parseLastProxyMode(rawMode);
    this.lastExitNetworkKey = this.networkEnv.networkKey;
    try {
      const prefs: IPreferencesStore = CoreServices.prefs;
      await prefs.putString(LAST_PROXY_MODE, rawMode);
      await prefs.putString(LAST_PROXY_NETWORK_KEY, this.lastExitNetworkKey);
    } catch (err) {
      CoreServices.logger.warn(TAG, 'persist last proxy mode failed');
    }
  }

  /** Persist the incognito/normal session memory ('1' / '0'). */
  private async persistLastSessionIncognito(incognito: boolean): Promise<void> {
    try {
      await CoreServices.prefs.putString(LAST_SESSION_INCOGNITO,
        serializeLastSessionIncognito(incognito));
    } catch (err) {
      CoreServices.logger.warn(TAG, 'persist incognito memory failed');
    }
  }

  // --------------------------------------------------------------------------
  // GitHub app update (GitHub Release update checker)
  // --------------------------------------------------------------------------

  /** Latest update-checker state (also published inside AppUiSnapshot). */
  getUpdateState(): AppUpdateState {
    return this.updateState;
  }

  /** True while one GitHub request is in flight (UI disables 检查更新). */
  isUpdateChecking(): boolean {
    return this.updateChecking;
  }

  /** Resolve installed metadata without blocking the ArkUI bootstrap thread. */
  private async readInstalledVersionNameAsync(): Promise<string> {
    try {
      const info: bundleManager.BundleInfo = await bundleManager.getBundleInfoForSelf(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      const versionName: string = info.versionName;
      return versionName.length > 0 ? versionName : DEFAULT_APP_VERSION;
    } catch (err) {
      return DEFAULT_APP_VERSION;
    }
  }

  /**
   * Arm the one-shot silent check. Fully non-blocking: the timer fires ~3 s
   * after bootstrap, only while the persisted 24-hour (once-per-day) cooldown
   * allows it, and a disposed coordinator is a no-op. A manual 检查更新 tap
   * goes through `checkForAppUpdate(true)` and bypasses this cooldown.
   */
  private scheduleSilentUpdateCheck(): void {
    this.clearUpdateCheckTimer();
    if (!shouldAutoCheckUpdate(this.updateLastCheckedAt, Date.now(),
      UPDATE_CHECK_COOLDOWN_MS)) {
      return;
    }
    this.updateCheckTimerId = setTimeout((): void => {
      this.updateCheckTimerId = -1;
      if (this.disposed || this.updateChecking || !this.isAppForeground() ||
        (this.proxyRequired && (!WebEgressGate.isOpen() ||
          this.proxySnapshot.state !== ProxyRuntimeState.RUNNING))) {
        return;
      }
      this.checkForAppUpdate(false);
    }, UPDATE_SILENT_CHECK_DELAY_MS);
  }

  private clearUpdateCheckTimer(): void {
    if (this.updateCheckTimerId !== -1) {
      clearTimeout(this.updateCheckTimerId);
      this.updateCheckTimerId = -1;
    }
  }

  /**
   * Check GitHub Releases for a newer build.
   *
   * Single-flight: a second tap joins the in-flight check (manual taps get a
   * short toast). Required-proxy checks wait for an open egress gate and a
   * RUNNING runtime; intentional DIRECT mode is passed explicitly. A manual
   * check always reports the outcome via toast; the silent startup check stays
   * quiet.
   */
  checkForAppUpdate(manual: boolean): void {
    if (!this.initialized) {
      return;
    }
    if (!manual && this.proxyRequired && (!WebEgressGate.isOpen() ||
      this.proxySnapshot.state !== ProxyRuntimeState.RUNNING)) {
      return;
    }
    if (this.updateChecking) {
      if (manual) {
        this.toast('正在检查更新，请稍候');
      }
      return;
    }
    this.updateChecking = true;
    const currentVersion: string = this.updateState.currentVersion.length > 0
      ? this.updateState.currentVersion : DEFAULT_APP_VERSION;
    // Immediate visible feedback: the hub swaps the button into its checking
    // state on the tap frame instead of after the network round-trip.
    this.updateState.status = UpdateCheckStatus.CHECKING;
    this.updateState.errorMessage = '';
    this.publish();
    const proxyPort: number = this.proxySnapshot.state === ProxyRuntimeState.RUNNING
      ? this.proxySnapshot.mixedPort : 0;
    fetchLatestGitHubRelease(currentVersion, proxyPort, this.proxyRequired,
      WebEgressGate.isOpen())
      .then((result: AppUpdateState): void => {
        this.updateChecking = false;
        this.applyUpdateResult(result, manual);
      })
      .catch((): void => {
        // fetchLatestGitHubRelease is designed never to reject; this is a
        // belt-and-braces path that still leaves the UI in a terminal state.
        this.updateChecking = false;
        const failed: AppUpdateState = buildDefaultAppUpdateState(currentVersion);
        failed.status = UpdateCheckStatus.ERROR;
        failed.errorMessage = '网络连接失败，请检查网络后重试';
        this.applyUpdateResult(failed, manual);
      });
  }

  /** Merge one fetched result into the published state + persistence. */
  private applyUpdateResult(result: AppUpdateState, manual: boolean): void {
    result.dismissedTag = this.updateDismissedTag;
    if (result.currentVersion.length === 0) {
      result.currentVersion = this.updateState.currentVersion;
    }
    const success: boolean = result.status === UpdateCheckStatus.AVAILABLE
      || result.status === UpdateCheckStatus.UP_TO_DATE;
    if (success) {
      // The fetcher stamps a successful exchange; a defensive local stamp
      // keeps a 200-with-ERROR body from advancing the cooldown.
      if (result.lastCheckedAt <= 0) {
        result.lastCheckedAt = Date.now();
      }
      this.updateLastCheckedAt = result.lastCheckedAt;
      CoreServices.prefs.putNumber(UPDATE_LAST_CHECKED_AT, this.updateLastCheckedAt)
        .catch((): void => {
          CoreServices.logger.warn(TAG, 'persist update lastCheckedAt failed');
        });
    } else {
      // A failed check must not suppress the next silent retry.
      result.lastCheckedAt = this.updateLastCheckedAt;
    }
    this.updateState = result;
    this.publish();
    if (!manual) {
      return;
    }
    if (result.status === UpdateCheckStatus.AVAILABLE && result.release !== null) {
      this.toast('发现新版本 ' + result.release.tagName);
    } else if (result.status === UpdateCheckStatus.UP_TO_DATE) {
      this.toast('当前已是最新版本');
    } else {
      this.toast(result.errorMessage.length > 0
        ? result.errorMessage : '检查更新失败，请稍后重试');
    }
  }

  /** Persist "ignore this release": hides the badge for that exact tag. */
  dismissAppUpdate(tagName: string): void {
    const tag: string = tagName.trim();
    if (tag.length === 0 || !this.initialized) {
      return;
    }
    this.updateDismissedTag = tag;
    this.updateState.dismissedTag = tag;
    this.publish();
    CoreServices.prefs.putString(UPDATE_DISMISSED_TAG, tag).catch((): void => {
      CoreServices.logger.warn(TAG, 'persist update dismissal failed');
    });
    this.toast('已忽略 ' + tag + ' 的更新提醒');
  }

  /**
   * Open a GitHub release/download page in the system browser.
   *
   * Allowlist only: `https://github.com/` and
   * `https://objects.githubusercontent.com/` targets may leave the app.
   * Anything else (http, lookalike hosts, foreign schemes) is refused.
   */
  openAppUpdateUrl(url: string): void {
    const target: string = url.trim();
    if (!target.startsWith('https://github.com/')
      && !target.startsWith('https://objects.githubusercontent.com/')) {
      this.toast('更新链接无效，已阻止打开');
      return;
    }
    const abilityContext: common.UIAbilityContext | null = this.context;
    if (abilityContext === null) {
      this.toast('暂时无法打开链接，请稍后重试');
      return;
    }
    abilityContext.openLink(target).catch((): void => {
      this.toast('打开链接失败，请稍后重试');
    });
  }

  /** Clamp the silent-screen alive floor into the shipped 1..60 range. */
  private clampMinAliveThreshold(value: number | undefined): number {
    return normalizePoolTargetCount(value);
  }

  /** Push the filter's silent-screen policy into the live ProxyManager. */
  private syncSilentScreenPolicy(config: NodeFilterConfig): void {
    this.proxyManager.setAutoSelectScoreWeights(config.autoSelectWeights);
    this.proxyManager.setAutoSilentScreenEnabled(config.autoSilentScreen !== false,
      this.clampMinAliveThreshold(config.minAliveThreshold));
    if (!this.initialized || this.disposed) { return; }
    if (config.autoSilentScreen === false) {
      this.cancelDirectPrewarm();
    } else if (this.pageVisible && this.proxySnapshot.state === ProxyRuntimeState.IDLE) {
      this.scheduleDirectPrewarm(120);
    }
  }

  /** Apply saved policy values without starting or cancelling probe work. */
  private syncSavedFilterPolicy(config: NodeFilterConfig): void {
    this.proxyManager.setAutoSelectScoreWeights(config.autoSelectWeights);
    this.proxyManager.updateAutoSilentScreenPolicy(config.autoSilentScreen !== false,
      this.clampMinAliveThreshold(config.minAliveThreshold));
  }

  private updateFilterSavingState(): void {
    this.filterSaving = this.filterPersistPending || this.filterApplyPendingCount > 0;
  }

  /** Recompute the gate projection from the live snapshot + policy. */
  private refreshGateView(): void {
    if (this.disposed) {
      return;
    }
    const wasGateOpen: boolean = this.proxyGateReady && WebEgressGate.isOpen();
    const view: ProxyGateView = computeProxyGateView(this.initialized, this.proxyRequired,
      this.proxySnapshot, this.targetMode, !this.proxyRequired && this.proxySnapshot.directGrant !== undefined
        ? WebEgressGate.currentDirectGrant() : undefined);
    if (view.ready) {
      if (!WebEgressGate.open(this.proxyRequired, this.proxySnapshot.mixedPort,
        this.proxySnapshot.approvedDirectNetworkId !== undefined
          ? this.proxySnapshot.approvedDirectNetworkId : 0, this.proxyManager.protectedRouteKey(), (): void => {
            if (this.disposed || !this.initialized) { return; }
            this.refreshGateView();
            this.publish();
          }, this.proxySnapshot.directGrant)) {
        view.ready = false;
        view.statusText = '网络保护入口尚未就绪';
        view.errorText = '已保持阻断，请重试连接';
      }
    } else if (resolveGateHoldAction(this.proxySnapshot.networkTransitionPending === true,
      this.proxySnapshot.state, WebEgressGate.isWaitingForRoute()) === GateHoldAction.HOLD) {
      // A live handoff / boot still owns the route: keep the ingress PAUSED
      // (fail-closed, zero IP leak) instead of a hard block. `block()` would
      // clear the waiting state, emit a bogus offline signal and force the
      // retained document to reload. `beginHandoff()` is idempotent here: an
      // already-waiting gate is left untouched (no extra epoch bump / cut).
      if (!WebEgressGate.isWaitingForRoute()) {
        WebEgressGate.beginHandoff();
      }
    } else {
      WebEgressGate.block();
    }
    if (view.ready && !wasGateOpen) { Wave3Telemetry.gateOpened(); }
    this.proxyGateReady = view.ready;
    this.proxyGateStatusText = view.statusText;
    // P2-APP-9: the runtime error may embed a subscription URL / secret token;
    // redact it before it reaches the overlay text (and any toast).
    this.proxyGateError = redactSensitiveText(view.errorText);
    // Iter 39: first verified gate-open of this launch is the FAST_GATE_OPEN
    // anchor (later re-verifications never overwrite it).
    if (view.ready && !this.startupTimeline.hasPhase(StartupPhase.FAST_GATE_OPEN)) {
      this.startupTimeline.mark(StartupPhase.FAST_GATE_OPEN, Date.now());
    }
    // A cold-start notification tap was held closed-gate; the moment the gate
    // opens this navigates the web host to the exact `chatgpt.com` target.
    this.flushPendingNotificationUrl();
  }

  /**
   * Gate-aware notification navigation: load the target immediately when the
   * proxy gate is open, otherwise hold the sanitized URL until it opens.
   */
  private applyPendingNotificationUrl(url: string): void {
    this.pendingNotificationUrl = url;
    this.flushPendingNotificationUrl();
  }

  /**
   * Release the held notification URL if (and only if) the gate is now open.
   * Unsafe targets are dropped outright by resolvePendingNotificationUrl so a
   * held value can never spin in a retry loop. No-op when nothing is held.
   */
  private flushPendingNotificationUrl(): void {
    if (this.pendingNotificationUrl.length === 0) {
      return;
    }
    const resolution: PendingNotificationResolution =
      resolvePendingNotificationUrl(this.pendingNotificationUrl, this.proxyGateReady);
    this.pendingNotificationUrl = resolution.remainingPendingUrl;
    if (resolution.navigateUrl.length > 0) {
      // P1-2: the flush owns this navigation. Mark it BEFORE issuing loadUrl
      // so a concurrent host-side gate-open reload can never race it.
      this.gateOpenNavigationOwned = true;
      this.loadUrl(resolution.navigateUrl);
    }
  }

  /**
   * P1-2: true while the navigation in flight was issued by the notification
   * flush (see `flushPendingNotificationUrl`). The web host consults this so
   * its own gate-open reload does not issue a second, competing navigation
   * that would lose the notification target.
   */
  ownsGateOpenNavigation(): boolean {
    return this.gateOpenNavigationOwned;
  }

  /** Gate overlay "重试连接": re-run automation or enable the manual proxy. */
  async retryProxyGate(): Promise<void> {
    // P1-APP-14: a failed init() left the coordinator uninitialized (services
    // / settings / proxy runtime missing). Re-run the whole bootstrap first;
    // init() publishes the fresh state (and can itself fail retryably).
    if (!this.initialized) {
      const context: common.UIAbilityContext | null = this.context;
      // Iter 42B: a retry may legitimately run before Index bound the
      // UIContext (preload started from EntryAbility); init() tolerates null.
      if (context !== null) {
        await this.init(context, this.uiContext);
      }
      return;
    }
    // An explicit retry is a fresh acquisition request: the manual DIRECT
    // intent no longer applies, so the gate must be re-armed and verified.
    this.manualDirectIntent = false;
    this.manualDirectNetworkKey = '';
    this.proxyRequired = true;
    this.proxyGateError = '';
    this.proxyGateStatusText = this.targetMode === ProxyMode.CHAINED
      ? '正在建立链式代理并验证出口…' : '正在建立安全代理并验证节点…';
    this.proxyGateReady = false;
    this.publish();
    // Serialize the explicit retry with every other transition: a burst of
    // 重试连接 taps can no longer overlap automation/enable calls.
    const completion: ProxyTransitionCompletion = await this.lifecycleQueue.enqueue(
      PROXY_LANE_RECOVERY, 'gate-retry',
      async (seq: number): Promise<ProxyTransitionResult> =>
        this.runGateRetryTransition(seq));
    this.refreshProxyData();
    this.refreshGateView();
    this.publish();
    if (completion.result.outcome === ProxyTransitionOutcome.BUSY &&
      !this.lifecycleQueue.isSupersededInLane(PROXY_LANE_RECOVERY, completion.seq)) {
      this.toast('代理切换繁忙，请稍后重试');
    }
  }

  private async runGateRetryTransition(seq: number): Promise<ProxyTransitionResult> {
    if (this.disposed) {
      return proxyTransitionDone();
    }
    if (this.proxyManager.isBusy()) {
      return proxyTransitionBusy();
    }
    try {
      if (this.automationConfig.enabled || this.proxyManager.getSnapshot().networkTransitionPending === true) {
        try {
          await this.proxyManager.applyAutomationNow();
        } catch (err) {
          // A failed automation pass must not swallow the explicit retry: the
          // enable() fallback below still re-acquires a verified exit.
          CoreServices.logger.warn(TAG,
            'proxy gate retry automation failed: ' + this.errText(err));
        }
      }
      // P2-22: automation may decide KEEP (the default Wi-Fi action) and
      // therefore leave a dead/idle runtime untouched. When the proxy is
      // still required but nothing is RUNNING, fall back to a direct enable()
      // so 重试连接 ALWAYS triggers a real recovery attempt.
      if (shouldFallbackEnableOnRetry(this.proxyRequired,
        this.proxyManager.getSnapshot().state)) {
        const outcome: EnableTransitionOutcome = await this.enableKernelWithRecovery(true);
        if (outcome.busy) {
          return proxyTransitionBusy();
        }
      }
    } catch (err) {
      CoreServices.logger.warn(TAG, 'proxy gate retry failed: ' + this.errText(err));
      return proxyTransitionFailed(redactSensitiveText(this.errText(err)));
    }
    this.refreshProxyData();
    this.refreshGateView();
    this.publish();
    return proxyTransitionDone();
  }

  /**
   * Keep `proxyRequired` in sync with the live runtime after a manual toggle
   * or mode change.
   *
   * An IDLE runtime opens the gate ONLY when the effective policy does not
   * demand a proxy. If automation still requires one (e.g. the kernel dropped
   * before the automation boot ran), the gate stays CLOSED — an idle runtime
   * must never be mistaken for an intentional DIRECT.
   */
  private syncProxyRequirementFromRuntime(): void {
    const state: ProxyRuntimeState = this.proxySnapshot.state;
    const mode: ProxyMode = this.proxySnapshot.mode;
    if (state === ProxyRuntimeState.RUNNING && mode !== ProxyMode.DIRECT) {
      this.proxyRequired = true;
      this.targetMode = mode;
      return;
    }
    if (state === ProxyRuntimeState.IDLE) {
      const settings: ProxySettingsStore | null = this.settings;
      if (settings !== null) {
        this.evaluateProxyRequirement(settings.getCached(), this.networkEnv);
      }
      return;
    }
    // STARTING / STOPPING / ERROR: P0-APP-1 — never preserve a stale `false`.
    // Any non-DIRECT mode keeps the gate CLOSED unless the user explicitly
    // chose DIRECT (manualDirectIntent), so a boot/retry can never leak.
    if (mode !== ProxyMode.DIRECT) {
      this.targetMode = mode;
      this.proxyRequired = transitionKeepsProxyRequired(mode, this.manualDirectIntent);
    }
  }

  /**
   * Reload the profile list. P1-APP-5: a live incognito session is NOT in the
   * repository and must never be clobbered by a routine refresh — only an
   * explicit switch (`forceActive`) re-adopts the repository's active id.
   */
  private refreshProfiles(forceActive: boolean = false): void {
    const repo: ProfileRepository | null = this.repo;
    if (repo === null) {
      return;
    }
    try {
      this.profiles = repo.listProfiles();
      if (forceActive || !this.activeProfile.isIncognito) {
        this.activeProfile = repo.getActiveProfile();
      }
      this.auditState = buildAuditState(this.activeProfile, this.lastSanitizeClean);
    } catch (err) {
      CoreServices.logger.error(TAG, 'refreshProfiles failed: ' + this.errText(err));
    }
  }

  /**
   * P2-7: strict, field-by-field load of the persisted filter config.
   *
   * Malformed-but-valid JSON (`{}`, `{"weights":null}`, `"preferredRegions":
   * "US"`) used to be cast straight to NodeFilterConfig and later crashed
   * SmartFilterPanel on the first `.length` / numeric read. Every field is now
   * validated against defaultFilterConfig(); an invalid field falls back to
   * its default while valid siblings survive.
   */
  private loadFilterConfig(): NodeFilterConfig {
    const defaults: NodeFilterConfig = defaultFilterConfig();
    const raw: string = CoreServices.prefs.getString(FILTER_CONFIG_JSON, '');
    if (raw.length === 0) {
      return defaults;
    }
    let parsed: NodeFilterConfig | null = null;
    try {
      parsed = JSON.parse(raw) as NodeFilterConfig;
    } catch (err) {
      // Corrupt config is reset to defaults, but never silently: the log
      // carries no payload (the raw JSON may hold user rules), only a marker.
      CoreServices.logger.warn(TAG, 'filter config corrupt; using defaults');
      return defaults;
    }
    if (parsed === null || typeof parsed !== 'object') {
      return defaults;
    }
    return this.mergeFilterConfig(parsed, defaults);
  }

  /** Validates one parsed record field-by-field against the defaults. */
  private mergeFilterConfig(parsed: NodeFilterConfig, defaults: NodeFilterConfig): NodeFilterConfig {
    const weights: ScoreWeights = this.mergeScoreWeights(parsed.weights, defaults.weights);
    const config: NodeFilterConfig = {
      excludeMetadataNodes: this.readBoolOr(parsed.excludeMetadataNodes,
        defaults.excludeMetadataNodes),
      allowedProtocols: this.readStringArrayOr(parsed.allowedProtocols, defaults.allowedProtocols),
      blockedRegions: this.readStringArrayOr(parsed.blockedRegions, defaults.blockedRegions),
      preferredRegions: this.readStringArrayOr(parsed.preferredRegions, defaults.preferredRegions),
      dedupeMode: this.readStringOr(parsed.dedupeMode, defaults.dedupeMode),
      maxMultiplier: this.readNumberOr(parsed.maxMultiplier, defaults.maxMultiplier),
      ispFilter: this.readStringOr(parsed.ispFilter, defaults.ispFilter),
      nativeOnly: this.readBoolOr(parsed.nativeOnly, defaults.nativeOnly),
      requireStrictUnknownNotClean: this.readBoolOr(parsed.requireStrictUnknownNotClean,
        defaults.requireStrictUnknownNotClean),
      weights: weights,
      autoSelectWeights: normalizeAutoSelectScoreWeights(parsed.autoSelectWeights),
      minSamples: this.readNumberOr(parsed.minSamples, defaults.minSamples),
      minSuccessRate: this.readNumberOr(parsed.minSuccessRate, defaults.minSuccessRate),
      maxEwmaFail: this.readNumberOr(parsed.maxEwmaFail, defaults.maxEwmaFail),
      dwellSeconds: this.readNumberOr(parsed.dwellSeconds, defaults.dwellSeconds),
      replacePointDelta: this.readNumberOr(parsed.replacePointDelta, defaults.replacePointDelta),
      replaceRatio: this.readNumberOr(parsed.replaceRatio, defaults.replaceRatio),
      // Iter 51 additive toggles. Missing / invalid fields resolve to the
      // shipped defaults; the alive floor is clamped into 1..60 so a corrupt
      // persisted value can never starve or storm the silent screen.
      autoSilentScreen: this.readBoolOr(parsed.autoSilentScreen,
        defaults.autoSilentScreen !== false),
      minAliveThreshold: this.clampMinAliveThreshold(
        this.readNumberOr(parsed.minAliveThreshold,
          defaults.minAliveThreshold !== undefined
            ? defaults.minAliveThreshold : MIN_ALIVE_AUTO_SCREEN_THRESHOLD)),
      enableMultiVerify: this.readBoolOr(parsed.enableMultiVerify,
        defaults.enableMultiVerify === true),
      enableScoring: this.readBoolOr(parsed.enableScoring,
        defaults.enableScoring === true),
      // TRI-STATE, matching FilterEngine.strictRulesActive(): an ABSENT field
      // (a config persisted before the toggle existed) keeps the historical
      // STRICT behavior; only an explicit `false` relaxes it. Fresh installs
      // still ship `false` because defaultFilterConfig() writes it verbatim.
      enableAdvancedRules: resolveAdvancedRulesOnLoad(parsed.enableAdvancedRules)
    };
    return config;
  }

  /** Every score weight must be a finite number; invalid ones use defaults. */
  private mergeScoreWeights(parsed: ScoreWeights | undefined,
    defaults: ScoreWeights): ScoreWeights {
    if (parsed === undefined || parsed === null || typeof parsed !== 'object') {
      return defaults;
    }
    const weights: ScoreWeights = {
      ai: this.readNumberOr(parsed.ai, defaults.ai),
      ipure: this.readNumberOr(parsed.ipure, defaults.ipure),
      quality: this.readNumberOr(parsed.quality, defaults.quality),
      ipcece: this.readNumberOr(parsed.ipcece, defaults.ipcece),
      social: this.readNumberOr(parsed.social, defaults.social),
      streaming: this.readNumberOr(parsed.streaming, defaults.streaming),
      gaming: this.readNumberOr(parsed.gaming, defaults.gaming),
      ecommerce: this.readNumberOr(parsed.ecommerce, defaults.ecommerce),
      email: this.readNumberOr(parsed.email, defaults.email)
    };
    return weights;
  }

  private readBoolOr(value: boolean | undefined, fallback: boolean): boolean {
    return typeof value === 'boolean' ? value : fallback;
  }

  private readStringOr(value: string | undefined, fallback: string): string {
    return typeof value === 'string' ? value : fallback;
  }

  private readNumberOr(value: number | undefined, fallback: number): number {
    return typeof value === 'number' && Number.isFinite(value) ? value : fallback;
  }

  /** Keeps only string entries; a non-array value falls back wholesale. */
  private readStringArrayOr(value: Array<string> | undefined,
    fallback: Array<string>): Array<string> {
    if (!Array.isArray(value)) {
      return fallback;
    }
    const out: Array<string> = [];
    for (let i = 0; i < value.length; i++) {
      if (typeof value[i] === 'string') {
        out.push(value[i]);
      }
    }
    return out;
  }

  /** Deep copy of a filter config (draft and committed never alias). */
  private cloneFilterConfig(config: NodeFilterConfig): NodeFilterConfig {
    return JSON.parse(JSON.stringify(config)) as NodeFilterConfig;
  }

  private buildMountKey(): string {
    return this.activeProfile.id + '_' + this.activeProfile.fingerprint.fingerprintHash
      + '_' + Date.now().toString();
  }

  /**
   * Remount invariant (Iteration 8B).
   *
   * The <Web> host is remounted ONLY when the web identity/session actually
   * changes:
   *   (a) cold boot (init),
   *   (b) a real account switch,
   *   (c) opening an incognito session,
   *   (d) saving an edited fingerprint,
   *   (e) regenerating a fingerprint,
   *   (f) clearing the ACTIVE profile's session.
   *
   * Proxy mode toggles, node switches, traffic ticks, subscription refreshes
   * and renames MUST NEVER bump the key: a remount destroys BFCache, in-flight
   * requests, scroll position and live WebSockets. Every assignment to
   * `webMountKey` goes through this single method so the invariant stays
   * auditable.
   */
  private remountWebHost(): void {
    // Iter 16D: a remount is a NEW web session — cancel any pending idle
    // prefetch timer and allow exactly one fresh post-load pass per mount.
    this.clearIdlePrefetch();
    this.idlePrefetchDone = false;
    this.idlePrefetchRoutes = [];
    this.idlePrefetchIndex = 0;
    // P1-2: the controller that owned the gate-open navigation is gone.
    this.gateOpenNavigationOwned = false;
    this.webMountKey = this.buildMountKey();
  }

  private rebuildDocumentStartScripts(): void {
    // Keep the engine-level application language in lockstep with the active
    // fingerprint (primary enforcement is the injected script + the explicit
    // Accept-Language header; this covers anything ArkWeb derives itself).
    this.syncApplicationLanguage();
    const scripts: Array<ScriptItem> = [];
    const fingerprintScript: ScriptItem = {
      script: buildFingerprintDocumentStartScript(this.activeProfile.fingerprint),
      scriptRules: ['*']
    };
    scripts.push(fingerprintScript);
    if (this.pendingStorageRestoreScript.length > 0) {
      const restoreScript: ScriptItem = {
        script: this.pendingStorageRestoreScript,
        scriptRules: ['*']
      };
      scripts.push(restoreScript);
    }
    const defaults: Array<ScriptItem> = buildDefaultEnhancementScripts();
    for (let i = 0; i < defaults.length; i++) {
      scripts.push(defaults[i]);
    }
    this.documentStartScripts = scripts;
    // Iter 39: exact UTF-8 byte audit, measured ONCE per cold start. Labels
    // and byte counts only; the script bodies never leave this loop.
    if (this.scriptByteReport === null) {
      const entries: Array<ScriptSourceEntry> = [];
      let enhancementIndex: number = 0;
      for (let i = 0; i < scripts.length; i++) {
        let label: string = '';
        if (i === 0) {
          label = 'FINGERPRINT';
        } else if (i === 1 && this.pendingStorageRestoreScript.length > 0) {
          label = 'STORAGE';
        } else {
          enhancementIndex++;
          label = 'ENH_' + enhancementIndex.toString();
        }
        const entry: ScriptSourceEntry = {
          label: label,
          script: scripts[i].script
        };
        entries.push(entry);
      }
      this.scriptByteReport = measureScriptBundleBytes(entries);
    }
  }

  /**
   * Align the ArkWeb engine language with the ACTIVE profile's fingerprint
   * locale (en-US / zh-CN / zh-TW). The document-start script and the
   * explicit Accept-Language request header are the primary enforcement;
   * `ApplicationContext.setLanguage` additionally keeps any engine-derived
   * sub-resource header / Intl default consistent with the chosen language.
   *
   * Runs only when the target locale actually changes (a fingerprint save or
   * account switch, never on a hot path) and is fully best-effort: a missing
   * ApplicationContext or a rejected language must never break a switch.
   */
  private syncApplicationLanguage(): void {
    const context: common.UIAbilityContext | null = this.context;
    if (context === null) {
      return;
    }
    const locale: string = this.activeProfile.fingerprint.locale;
    if (locale.length === 0 || locale === this.appliedFingerprintLocale) {
      return;
    }
    try {
      context.getApplicationContext().setLanguage(locale);
      this.appliedFingerprintLocale = locale;
    } catch (err) {
      CoreServices.logger.warn(TAG, 'setLanguage failed: ' + this.errText(err));
    }
  }

  /**
   * Resolve the chained-mode injection for ProxyManager.startCore():
   * persisted chain + filter config, in-memory HUKS decryption of the landing
   * secret (never logged), static filtering/enrichment, then ChainBuilder.
   */
  private async buildChainInjection(): Promise<ChainConfigInjection | null> {
    const settings: ProxySettingsStore | null = this.settings;
    if (settings === null) {
      return null;
    }
    await settings.loadAll();
    // Work on a defensive copy: the landing username is normalized for the
    // kernel WITHOUT mutating the cached settings object.
    const chain: ChainAdvancedConfig = this.cloneChainConfig(settings.getCached().chainAdvanced);
    chain.landing.username = normalizeLandingUsername(chain.landing.username);
    // P0-PROXY-2: fail closed unless the chain AND the landing endpoint are
    // complete. A half-configured landing can never ship a broken pool.
    if (!chain.enabled) {
      return null;
    }
    const landing: LandingExitConfig = chain.landing;
    if (!landing.enabled || landing.server.trim().length === 0
      || landing.port < 1 || landing.port > 65535) {
      CoreServices.logger.warn(TAG,
        'chain landing incomplete; refusing to build a chain injection');
      return null;
    }
    // P1-PROXY-9: VLESS/Trojan ALWAYS need their protocol secret; HTTP/SOCKS5
    // need one only when a username is configured. An empty credential would
    // produce a silently broken landing, so refuse to boot it.
    // Field mapping is shared with saveChainConfig() through
    // chainSecretFieldFor(): VLESS carries its UUID in uuidOrSecretEncrypted;
    // Trojan/HTTP/SOCKS5 carry the password in passwordEncrypted.
    const secretRequired: boolean =
      chainLandingSecretRequired(landing.protocol, landing.username);
    const cipher: string = chainSecretFieldFor(landing.protocol) === ChainSecretField.UUID
      ? landing.uuidOrSecretEncrypted : landing.passwordEncrypted;
    let secret: string = '';
    if (cipher.length > 0) {
      try {
        secret = await CoreServices.vault.decryptString(cipher);
      } catch (err) {
        // Never log the cipher payload or any secret material.
        CoreServices.logger.warn(TAG,
          'landing secret decrypt failed; refusing to boot the chain');
        return null;
      }
    }
    if (secretRequired && secret.length === 0) {
      CoreServices.logger.warn(TAG,
        'landing secret missing for protocol ' + landing.protocol.toString());
      return null;
    }
    const filter: NodeFilterConfig = this.filterConfig;
    // The requested number of usable routes is a lower bound on the
    // automatic candidate pool. An explicit single transit stays pinned.
    if (filter.autoSilentScreen !== false && chain.transitMode !== TransitSelectionMode.SINGLE_NODE) {
      chain.fallbackPoolSize = Math.max(chain.fallbackPoolSize,
        this.clampMinAliveThreshold(filter.minAliveThreshold));
    }
    const rawNodes: Array<ProxyNode> = this.proxyManager.getLoadedNodes();
    const candidates: Array<ProxyNode> = [];
    for (let i = 0; i < rawNodes.length; i++) {
      candidates.push(copyProxyNode(rawNodes[i]));
    }
    // Explicit native/residential restrictions must not be silently relaxed
    // just because no currently loaded route matches them.
    const staticReport: StaticFilterReport = filter.nativeOnly
      ? applyStaticFilters(candidates, filter) : applyStaticFiltersNeverEmpty(candidates, filter);
    // A user tap on a node outside the normal 60-slot pool sets a temporary
    // preferred transit. The static filter may have dropped that row, so add
    // it back explicitly; ChainBuilder then guarantees its 2-hop chain.
    const preferredNodeName: string = chain.transitMode === TransitSelectionMode.SINGLE_NODE
      ? chain.pinnedTransitNode : this.proxyManager.getPreferredChainNode();
    if (preferredNodeName.length > 0) {
      const preferredDecoded: string = decodeYamlUnicodeEscapes(preferredNodeName);
      let preferred: ProxyNode | null = null;
      let alreadyKept: boolean = false;
      for (let i = 0; i < rawNodes.length; i++) {
        if (rawNodes[i].name === preferredNodeName ||
          decodeYamlUnicodeEscapes(rawNodes[i].name) === preferredDecoded) {
          preferred = rawNodes[i];
          break;
        }
      }
      for (let i = 0; i < staticReport.kept.length; i++) {
        if (staticReport.kept[i].name === preferredNodeName ||
          decodeYamlUnicodeEscapes(staticReport.kept[i].name) === preferredDecoded) {
          alreadyKept = true;
          break;
        }
      }
      if (preferred !== null && !alreadyKept && !filter.nativeOnly) {
        staticReport.kept.push(enrichNodeMetadata(copyProxyNode(preferred), filter));
      }
    }
    // P2-PROXY-3: real live health scores + degraded hosts feed the composer,
    // so the fallback order reflects measured latency instead of defaults.
    const healthScores: Map<string, number> = this.proxyManager.getMeasuredDelays();
    const degradedHosts: Set<string> = new Set<string>();
    const output: ChainBuildOutput = buildChainedPool(staticReport.kept, chain, secret,
      healthScores, degradedHosts, this.proxySnapshot.activeNode, preferredNodeName,
      undefined, this.proxyManager.historicalProbeCosts(ProxyMode.CHAINED));
    // P0-PROXY-2: structural chain errors fail closed (ProxyManager must never
    // boot a partially valid chain pool).
    const fatalErrors: Array<string> = [];
    for (let i = 0; i < output.validationIssues.length; i++) {
      const issue: ChainValidationIssue = output.validationIssues[i];
      if (issue.severity === 'error') {
        fatalErrors.push(issue.message);
      }
    }
    if (fatalErrors.length > 0) {
      for (let i = 0; i < fatalErrors.length; i++) {
        CoreServices.logger.warn(TAG, 'chain validation error: ' + fatalErrors[i]);
      }
      return null;
    }
    const injection: ChainConfigInjection = {
      enabled: true,
      extraProxiesYaml: output.extraProxiesYaml,
      extraGroupsYaml: output.extraGroupsYaml,
      primaryExitGroupName: output.primaryExitGroupName,
      airportBypassDomains: output.airportBypassDomains,
      rejectOverseasQuic: chain.rejectOverseasQuic,
      bypassAirportDomains: chain.bypassAirportDomains,
      validationErrors: fatalErrors
    };
    return injection;
  }

  // --------------------------------------------------------------------------
  // Iter 39: clean-jar marker, Blankless epochs & startup timeline
  // --------------------------------------------------------------------------

  /** Persisted cookie-jar epoch (0 = never cleanly persisted). */
  private readCookieJarEpoch(): number {
    const raw: number = CoreServices.prefs.getNumber(COOKIE_JAR_EPOCH, 0);
    if (!Number.isFinite(raw) || raw <= 0) {
      return 0;
    }
    return Math.floor(raw);
  }

  /**
   * Iter 44B: async live-jar probe. True when the SHARED ArkWeb jar
   * currently holds at least one cookie for the Muse origin. Cookie VALUES are
   * never read out or logged — only the string length is observed. A throw
   * (detached engine / uninitialised stub) fails CLOSED to `false`, so a clean
   * marker can NEVER skip the HUKS restore while the live jar is unproven.
   */
  private async hasLiveMuseCookiesSafe(): Promise<boolean> {
    try {
      const raw: string = await webview.WebCookieManager.fetchCookie('https://chatgpt.com');
      return raw.length > 0;
    } catch (err) {
      return false;
    }
  }

  /**
   * Iter 44B defense-in-depth: persist the jar marker as `clean:false`
   * immediately when a wipe begins, WITHOUT bumping the epoch (the switch
   * transition already bumped it). Best-effort: a persistence failure is
   * swallowed, and nothing cookie-related is written.
   */
  private markCookieJarDirtyNow(reason: string): void {
    this.cookieJarCleanCommitted = false;
    this.cookieJarRestoreHealthy = false;
    if (this.cookieJarEpoch <= 0) {
      this.cookieJarEpoch = 1;
      CoreServices.prefs.putNumber(COOKIE_JAR_EPOCH, this.cookieJarEpoch).catch((): void => {
      });
    }
    const marker: CookieJarStateMarker = {
      ownerProfileId: '',
      clean: false,
      jarEpoch: this.cookieJarEpoch,
      updatedAtMs: Date.now()
    };
    CoreServices.prefs.putString(COOKIE_JAR_MARKER_JSON, serializeCookieJarMarker(marker))
      .catch((): void => {
      });
    CoreServices.logger.info(TAG, 'cookieJar dirty reason=' + reason
      + ' epoch=' + this.cookieJarEpoch.toString());
  }

  /**
   * Atomic two-phase marker, phase 1: bump the monotonic epoch and persist
   * `clean:false` BEFORE any cookie mutation. A crash at ANY later point
   * leaves a dirty marker, so the next cold start performs the full restore.
   */
  private async beginCookieJarTransition(reason: string): Promise<void> {
    continuitySnapshot.invalidate();
    this.finishTransientTail();
    this.cookieJarEpoch = this.cookieJarEpoch > 0 ? this.cookieJarEpoch + 1 : 1;
    this.cookieJarCleanCommitted = false;
    this.cookieJarRestoreHealthy = false;
    const marker: CookieJarStateMarker = {
      ownerProfileId: '',
      clean: false,
      jarEpoch: this.cookieJarEpoch,
      updatedAtMs: Date.now()
    };
    const prefs: IPreferencesStore = CoreServices.prefs;
    await prefs.putNumber(COOKIE_JAR_EPOCH, this.cookieJarEpoch);
    await prefs.putString(COOKIE_JAR_MARKER_JSON, serializeCookieJarMarker(marker));
    CoreServices.logger.info(TAG, 'cookieJar dirty reason=' + reason
      + ' epoch=' + this.cookieJarEpoch.toString());
  }

  /**
   * Atomic two-phase marker, phase 2: only AFTER a full restore + save
   * completed cleanly for a non-incognito profile may the jar be declared
   * clean and owned by that profile at the current epoch.
   */
  private async commitCookieJarClean(profileId: string): Promise<void> {
    if (this.cookieJarEpoch <= 0) {
      this.cookieJarEpoch = 1;
    }
    const marker: CookieJarStateMarker = {
      ownerProfileId: profileId,
      clean: true,
      jarEpoch: this.cookieJarEpoch,
      updatedAtMs: Date.now()
    };
    const prefs: IPreferencesStore = CoreServices.prefs;
    await prefs.putNumber(COOKIE_JAR_EPOCH, this.cookieJarEpoch);
    await prefs.putString(COOKIE_JAR_MARKER_JSON, serializeCookieJarMarker(marker));
  }

  /**
   * First clean Muse page end certifies the CURRENT session as clean on disk:
   * cookies were saved by the restore and the document-start localStorage
   * replay ran on this document. Only then may the cold-start fast-path skip
   * the next redundant restore. No-op for incognito or when already clean.
   */
  private maybeCommitCookieJarClean(state: WebLoadState): void {
    // A switch/incognito transition owns the jar: a late page event from the
    // OUTGOING host must never certify the jar clean while it is being wiped.
    if (this.switching || this.cookieJarCleanCommitted || this.activeProfile.isIncognito) {
      return;
    }
    if (!this.cookieJarRestoreHealthy) {
      return;
    }
    if (state.isLoading || state.hasError || !isChatGptOrigin(state.currentUrl)) {
      return;
    }
    if (this.cookieJarEpoch <= 0) {
      this.cookieJarEpoch = 1;
    }
    this.cookieJarCleanCommitted = true;
    this.commitCookieJarClean(this.activeProfile.id).catch((): void => {
    });
  }

  /** Persisted per-profile Blankless epoch (0 = first-ever session). */
  private readBlanklessEpoch(profileId: string): number {
    if (profileId.length === 0) {
      return 0;
    }
    const raw: number = CoreServices.prefs.getNumber(
      blanklessSessionEpochKey(profileId), 0);
    if (!Number.isFinite(raw) || raw <= 0) {
      return 0;
    }
    return Math.floor(raw);
  }

  /** Next monotonic epoch for a profile (never 0). */
  private nextBlanklessEpoch(profileId: string): number {
    return this.readBlanklessEpoch(profileId) + 1;
  }

  private async persistBlanklessEpoch(profileId: string, epoch: number): Promise<void> {
    if (profileId.length === 0) {
      return;
    }
    await CoreServices.prefs.putNumber(blanklessSessionEpochKey(profileId), epoch);
  }

  private async bumpBlanklessEpoch(profileId: string): Promise<number> {
    const next: number = this.nextBlanklessEpoch(profileId);
    await this.persistBlanklessEpoch(profileId, next);
    return next;
  }

  /**
   * Transition boundary for Blankless: bump the tick (host @Watch cancels any
   * in-flight enable) and clear the GLOBAL snapshot cache so pixels from the
   * previous account/incognito/theme/visual revision can never survive.
   */
  private clearBlanklessOnTransition(reason: string): void {
    continuitySnapshot.invalidate();
    this.finishTransientTail();
    this.blanklessTransitionTick = this.blanklessTransitionTick + 1;
    const cleared: boolean = clearAllBlanklessCacheSafe();
    CoreServices.logger.info(TAG, 'blankless transition reason=' + reason
      + ' epoch=' + this.blanklessSessionEpoch.toString()
      + ' tick=' + this.blanklessTransitionTick.toString()
      + ' cleared=' + (cleared ? '1' : '0'));
  }

  /**
   * First clean Muse page end for a non-incognito profile lifts the epoch
   * from 0 (first-ever session, ineligible) to 1. Later page ends never bump
   * it again — only privacy/visual transitions do.
   */
  private maybeAdvanceBlanklessEpoch(state: WebLoadState): void {
    if (this.switching || this.activeProfile.isIncognito || this.blanklessSessionEpoch > 0) {
      return;
    }
    if (state.isLoading || state.hasError || !isChatGptOrigin(state.currentUrl)) {
      return;
    }
    this.blanklessSessionEpoch = 1;
    this.persistBlanklessEpoch(this.activeProfile.id, 1).catch((): void => {
    });
    this.publish();
  }

  /**
   * One compact numeric/label-only startup line per cold start: monotonic
   * timeline deltas plus the exact UTF-8 document-start script byte audit.
   * Never contains a URL, profile id, node name or script text.
   */
  private maybeEmitStartupTimeline(state: WebLoadState): void {
    if (this.startupLogEmitted) {
      return;
    }
    if (state.isLoading || state.hasError || !isChatGptOrigin(state.currentUrl)) {
      return;
    }
    this.startupLogEmitted = true;
    let suffix: string = '';
    const report: ScriptBundleReport | null = this.scriptByteReport;
    if (report !== null) {
      suffix = ' scriptBytes=' + report.totalBytes.toString();
      for (let i = 0; i < report.entries.length; i++) {
        suffix += ' ' + report.entries[i].label + '='
          + report.entries[i].utf8Bytes.toString();
      }
    }
    CoreServices.logger.info(TAG, this.startupTimeline.formatLog() + suffix);
  }

  /** Shared monotonic startup timeline (MuseWebHost marks host-side phases). */
  getStartupTimeline(): StartupTimelineTracker {
    return this.startupTimeline;
  }

  /**
   * App theme changed (light <-> dark): the Blankless key carries a theme bit,
   * but the old-theme pixels are still cleared globally and the profile epoch
   * is bumped so no stale frame can ever be selected after the boundary.
   */
  noteBlanklessThemeChanged(): void {
    const profileId: string = this.activeProfile.id;
    if (profileId.length === 0) {
      return;
    }
    const next: number = this.nextBlanklessEpoch(profileId);
    this.blanklessSessionEpoch = next;
    this.persistBlanklessEpoch(profileId, next).catch((): void => {
    });
    this.clearBlanklessOnTransition('theme');
    this.publish();
  }

  // --------------------------------------------------------------------------
  // account switching & fingerprint editing
  // --------------------------------------------------------------------------

  private setSwitchProgress(stage: SwitchProgressStage, message: string,
    targetProfileId: string): void {
    const progress: ProfileSwitchProgress = {
      stage: stage,
      message: message,
      targetProfileId: targetProfileId
    };
    this.switchProgress = progress;
    this.publish();
  }

  private wipeSandbox(isolator: SessionIsolator): Promise<boolean> {
    // P1-4: pass the LIVE controller so the injected page-context purge also
    // deletes IndexedDB databases and CacheStorage entries — WebStorage /
    // cookie clearing alone leaves them readable by the next account.
    // P0-1: the HTTP cache wipe is FAIL-CLOSED. A throwing removeCache() is
    // retried once; a second throw (or no controller and thus no proof of a
    // wipe) makes sanitizeWebSandbox() return false and aborts the switch,
    // so cached M1 responses can never leak into M2. With no WebView mounted
    // yet there is no cache to leak, so that case succeeds.
    return isolator.sanitizeWebSandbox((): boolean => {
      const controller: webview.WebviewController | null = this.controller;
      if (controller === null) {
        return true;
      }
      try {
        controller.removeCache(true);
        return true;
      } catch (firstErr) {
        try {
          controller.removeCache(true);
          return true;
        } catch (retryErr) {
          appLogger.warn(TAG,
            'removeCache(true) failed twice; aborting account switch: ' + this.errText(retryErr));
          return false;
        }
      }
    }, (script: string): Promise<string> => this.runJs(script),
      // Iter 44B: fire the dirty marker the instant the wipe starts (the switch
      // transition already persisted it; this is defense-in-depth for any
      // direct sanitize path and a crash between marker write and wipe).
      (): void => {
        this.markCookieJarDirtyNow('sanitize');
      });
  }

  listBackupAccounts(): Array<BackupAccountOption> {
    const repo: ProfileRepository | null = this.repo;
    if (!repo || !this.initialized || this.disposed || this.switching || this.profileTransferBusy) { return []; }
    const result: Array<BackupAccountOption> = [];
    for (const profile of repo.listProfiles()) {
      if (profile.isIncognito) { continue; }
      result.push({ id: profile.id, name: profile.name, service: 'chatgpt' });
    }
    return result;
  }

  async exportBackupAccounts(ids: Array<string>, isCurrent: () => boolean): Promise<string> {
    const repo: ProfileRepository | null = this.repo;
    const isolator: SessionIsolator | null = this.isolator;
    const selected: Set<string> = new Set<string>(ids);
    const available: Array<BackupAccountOption> = this.listBackupAccounts();
    if (!repo || !isolator || !isCurrent() || !ids.length || selected.size !== ids.length ||
      available.filter((item: BackupAccountOption): boolean => selected.has(item.id)).length !== ids.length) {
      throw new Error('账号已变更，请重新选择');
    }
    this.profileTransferBusy = true;
    try {
      const active: MuseAccountProfile = this.activeProfile;
      if (!active.isIncognito && selected.has(active.id)) {
        if (repo.getActiveProfile().id !== active.id || !this.cookieJarRestoreHealthy) {
          throw new Error('当前账号正在恢复');
        }
        if (this.controller !== null && this.museLoadCompleted) {
          const url: string = this.currentUrl || active.lastUrl;
          await isolator.captureActiveProfile(active.id, url,
            (script: string): Promise<string> => this.runJs(script), true, true);
        } else if (await repo.loadVaultStrict(active.id) === null) {
          throw new Error('请等待所选账号的页面加载完成');
        }
      }
      if (this.disposed || !isCurrent() || this.repo !== repo || this.switching) { throw new Error('导出已取消'); }
      return await repo.exportPortableProfiles(ids);
    } finally { this.profileTransferBusy = false; }
  }

  async importBackupAccounts(source: CapsuleApp, raw: string): Promise<number> {
    const repo: ProfileRepository | null = this.repo;
    if (!repo || this.disposed || !this.initialized || this.switching || this.profileTransferBusy) {
      throw new Error('账号服务暂不可用');
    }
    this.profileTransferBusy = true;
    try {
      const added: number = await repo.importPortableProfiles(source, raw);
      if (added > 0 && !this.disposed && this.repo === repo) {
        this.refreshProfiles();
        this.publish();
      }
      return added;
    } finally { this.profileTransferBusy = false; }
  }

  private rejectConcurrentAccountSwitch(): boolean {
    if (!this.switching) { return false; }
    this.toast('正在切换账号，请稍候');
    return true;
  }

  async switchProfile(targetId: string): Promise<void> {
    if (this.profileTransferBusy) { this.toast('正在处理账号备份，请稍后重试'); return; }
    if (this.rejectConcurrentAccountSwitch()) { return; }
    const repo: ProfileRepository | null = this.repo;
    const isolator: SessionIsolator | null = this.isolator;
    if (repo === null || isolator === null) {
      return;
    }
    const target: MuseAccountProfile | null = repo.getProfileById(targetId);
    if (target === null) {
      return;
    }
    if (this.activeProfile.id === targetId && !this.activeProfile.isIncognito) {
      return;
    }
    this.switching = true;
    try {
      const current: MuseAccountProfile = this.activeProfile;
      // Iter 44B: snapshot whether the OUTGOING profile's Muse page actually
      // completed a load, so its capture can be rejected as a suspect empty
      // vault overwrite when the page never loaded.
      const outgoingMuseLoaded: boolean = this.museLoadCompleted;
      // Iter 39 atomic transition boundary, BEFORE any cookie mutation:
      // 1) persist `clean:false` + a bumped jar epoch (crash-safe);
      // 2) bump the TARGET's Blankless epoch and clear every cached snapshot
      //    so old-account pixels can never be selected after the switch.
      await this.beginCookieJarTransition('switch');
      this.blanklessSessionEpoch = await this.bumpBlanklessEpoch(targetId);
      this.clearBlanklessOnTransition('switch');
      this.setSwitchProgress(SwitchProgressStage.CAPTURING, '正在保存当前账号会话…', targetId);
      if (!current.isIncognito) {
        const url: string = this.currentUrl.length > 0 ? this.currentUrl : current.lastUrl;
        await isolator.captureActiveProfile(current.id, url,
          (script: string): Promise<string> => this.runJs(script), outgoingMuseLoaded);
      }
      this.setSwitchProgress(SwitchProgressStage.WIPING, '正在清理 Web 沙箱…', targetId);
      // P0-APP-3: a failed wipe ABORTS the switch BEFORE any target session
      // is restored — restoring into a dirty sandbox would cross-link accounts.
      const clean: boolean = await this.wipeSandbox(isolator);
      this.lastSanitizeClean = clean;
      if (!clean) {
        this.auditState = buildAuditState(current, false);
        this.setSwitchProgress(SwitchProgressStage.FAILED,
          '清理失败，已中止切换以防账号串联', targetId);
        this.toast('清理失败，已中止切换以防账号串联');
        this.publish();
        return;
      }
      this.permissionCoordinator.resetSessionGrants();
      // P1-3: the OUTGOING renderer must stop BEFORE the target account's
      // cookies are written into the shared jar. Otherwise a still-live page
      // (reconnect timers, in-flight XHR, service worker) can re-issue a
      // request that now carries the TARGET session — cross-linking accounts.
      // stop() halts the load; about:blank tears the document down.
      const activeCtrl: webview.WebviewController | null = this.controller;
      if (activeCtrl !== null) {
        try {
          activeCtrl.stop();
        } catch (err) {
          // Controller already idle — nothing to halt.
        }
        try {
          activeCtrl.loadUrl('about:blank');
        } catch (err) {
          // Controller detached; the remount replaces it anyway.
        }
      }
      // P1-APP-13: persist the new active id BEFORE restoring its vault. A
      // crash between the two then resumes on the target (never on an old
      // profile whose cookies were already wiped). On failure, re-wipe the
      // sandbox and restore the previous active id so a half-switch cannot
      // strand the app on a mismatched profile.
      try {
        await repo.setActiveProfileId(targetId);
      } catch (err) {
        await this.wipeSandbox(isolator);
        try {
          await repo.setActiveProfileId(current.id);
        } catch (restoreErr) {
          CoreServices.logger.error(TAG,
            'failed to restore previous active profile: ' + this.errText(restoreErr));
        }
        // arkts-limited-throw: rethrow a typed Error, never the raw catch value.
        throw err as Error;
      }
      this.setSwitchProgress(SwitchProgressStage.RESTORING, '正在恢复目标账号会话…', targetId);
      const payload = await isolator.restoreProfileSession(targetId);
      this.pendingStorageRestoreScript = payload !== null
        ? isolator.buildStorageRestoreScript(payload.storage) : '';
      this.cookieJarRestoreHealthy = isolator.isLastRestoreHealthy();
      // The TARGET profile has not loaded a Muse document in this process yet.
      this.museLoadCompleted = false;
      // Iter 39 phase 2 is deferred to the first clean Muse page end (see
      // maybeCommitCookieJarClean): the localStorage replay must have run
      // before the marker may certify the whole session.
      this.setSwitchProgress(SwitchProgressStage.REMOUNTING, '正在切换美区指纹并重载…', targetId);
      this.refreshProfiles(true);
      // New account: per-session throttles and the title baseline must not
      // leak across profiles.
      this.notificationThrottle.reset();
      this.titleBaseline = '';
      this.titleBaselineAt = 0;
      this.rebuildDocumentStartScripts();
      this.remountWebHost();
      this.setSwitchProgress(SwitchProgressStage.DONE, '账号切换完成', targetId);
      this.toast('已切换到 ' + target.name);
      // Last-exit memory: the user is now on a NORMAL account, so a cold
      // start must not silently jump back into incognito.
      await this.persistLastSessionIncognito(false);
    } catch (err) {
      this.setSwitchProgress(SwitchProgressStage.FAILED,
        '账号切换失败：' + this.errText(err), targetId);
      this.toast('账号切换失败');
    } finally {
      this.switching = false;
      this.publish();
    }
    // A notification tap that arrived mid-remount was stashed (never dropped):
    // replay it now that the switch lock is released.
    this.replayPendingNotificationRoute().catch((): void => {
    });
  }

  async createProfile(): Promise<void> {
    if (this.profileTransferBusy) { this.toast('正在处理账号备份，请稍后重试'); return; }
    const repo: ProfileRepository | null = this.repo;
    if (repo === null) {
      return;
    }
    try {
      const created: MuseAccountProfile = await repo.createProfile();
      this.refreshProfiles();
      this.publish();
      await this.switchProfile(created.id);
    } catch (err) {
      this.toast('新建账号失败：' + this.errText(err));
    }
  }

  async openIncognitoSession(): Promise<void> {
    if (this.profileTransferBusy) { this.toast('正在处理账号备份，请稍后重试'); return; }
    if (this.rejectConcurrentAccountSwitch()) { return; }
    const repo: ProfileRepository | null = this.repo;
    const isolator: SessionIsolator | null = this.isolator;
    if (repo === null || isolator === null) {
      return;
    }
    this.switching = true;
    try {
      const current: MuseAccountProfile = this.activeProfile;
      // Iter 44B: same suspect-capture guard as switchProfile().
      const outgoingMuseLoaded: boolean = this.museLoadCompleted;
      // Iter 39 transition boundary BEFORE the sandbox wipe: the dirty cookie
      // marker + bumped jar epoch are persisted first (crash-safe).
      await this.beginCookieJarTransition('incognito');
      this.setSwitchProgress(SwitchProgressStage.CAPTURING, '正在保存当前账号会话…', 'incognito');
      if (!current.isIncognito) {
        const url: string = this.currentUrl.length > 0 ? this.currentUrl : current.lastUrl;
        await isolator.captureActiveProfile(current.id, url,
          (script: string): Promise<string> => this.runJs(script), outgoingMuseLoaded);
      }
      this.setSwitchProgress(SwitchProgressStage.WIPING, '正在清理 Web 沙箱…', 'incognito');
      // P0-APP-3: never open an incognito session on top of a dirty sandbox
      // (its whole promise is that nothing of the previous account survives).
      const clean: boolean = await this.wipeSandbox(isolator);
      this.lastSanitizeClean = clean;
      if (!clean) {
        this.auditState = buildAuditState(current, false);
        this.setSwitchProgress(SwitchProgressStage.FAILED,
          '清理失败，已中止切换以防账号串联', 'incognito');
        this.toast('清理失败，已中止无痕会话以防账号串联');
        this.publish();
        return;
      }
      this.permissionCoordinator.resetSessionGrants();
      // Iter 39 Blankless boundary (only after the wipe actually succeeded):
      // bump the outgoing profile's epoch so its old frames can never be
      // selected when the user returns, force the incognito session
      // ineligible (epoch 0), and clear every cached snapshot globally.
      if (!current.isIncognito) {
        await this.bumpBlanklessEpoch(current.id);
      }
      this.blanklessSessionEpoch = 0;
      this.clearBlanklessOnTransition('incognito');
      const ephemeral: MuseAccountProfile = repo.createEphemeralIncognitoProfile();
      this.activeProfile = ephemeral;
      // A fresh incognito document has not loaded yet in this process.
      this.museLoadCompleted = false;
      this.auditState = buildAuditState(ephemeral, this.lastSanitizeClean);
      this.pendingStorageRestoreScript = '';
      this.rebuildDocumentStartScripts();
      this.remountWebHost();
      this.setSwitchProgress(SwitchProgressStage.DONE, '无痕会话已开启', ephemeral.id);
      this.toast('无痕会话已开启');
      // Last-exit memory: a cold start restores directly into a CLEAN
      // incognito session (never silently back to a normal account).
      await this.persistLastSessionIncognito(true);
    } catch (err) {
      this.setSwitchProgress(SwitchProgressStage.FAILED,
        '无痕会话失败：' + this.errText(err), 'incognito');
    } finally {
      this.switching = false;
      this.publish();
    }
    // Same rule as switchProfile(): a tap stashed mid-remount is replayed.
    this.replayPendingNotificationRoute().catch((): void => {
    });
  }

  async saveEditedFingerprint(profileId: string, updatedFp: MobileUsFingerprint): Promise<void> {
    const repo: ProfileRepository | null = this.repo;
    if (repo === null) {
      return;
    }
    // CRITICAL: mobile-US only — never persist a desktop fingerprint.
    updatedFp.isMobile = true;
    // P2-6: a vault/IO failure must surface as a toast, never as an unhandled
    // rejection from the fire-and-forget UI wiring.
    try {
      const updated: MuseAccountProfile | null =
        await repo.updateProfileFingerprint(profileId, updatedFp);
      if (updated === null) {
        return;
      }
      // Iter 39: a new visual revision invalidates every cached snapshot.
      const nextBlanklessEpoch: number = await this.bumpBlanklessEpoch(profileId);
      if (this.activeProfile.id === profileId) {
        this.blanklessSessionEpoch = nextBlanklessEpoch;
      }
      this.clearBlanklessOnTransition('fingerprint');
      this.refreshProfiles();
      if (this.activeProfile.id === profileId) {
        this.activeProfile = updated;
        this.auditState = buildAuditState(updated, this.lastSanitizeClean);
        // P1-APP-3 follow-up: a remount for a NEW fingerprint must never replay
        // a storage snapshot captured during a previous account switch.
        this.pendingStorageRestoreScript = '';
        this.rebuildDocumentStartScripts();
        this.remountWebHost();
      }
      this.toast('美区指纹已保存并应用');
      this.publish();
    } catch (err) {
      CoreServices.logger.error(TAG, 'save fingerprint failed: '
        + redactSensitiveText(this.errText(err)));
      this.toast('指纹保存失败，请重试');
    }
  }

  async regenerateFingerprint(profileId: string): Promise<void> {
    const repo: ProfileRepository | null = this.repo;
    if (repo === null) {
      return;
    }
    try {
      const updated: MuseAccountProfile | null = await repo.regenerateFingerprint(profileId);
      if (updated === null) {
        return;
      }
      // Iter 39: a regenerated fingerprint is a new visual revision.
      const nextBlanklessEpoch: number = await this.bumpBlanklessEpoch(profileId);
      if (this.activeProfile.id === profileId) {
        this.blanklessSessionEpoch = nextBlanklessEpoch;
      }
      this.clearBlanklessOnTransition('fingerprint');
      this.refreshProfiles();
      if (this.activeProfile.id === profileId) {
        this.activeProfile = updated;
        this.auditState = buildAuditState(updated, this.lastSanitizeClean);
        // P1-APP-3 follow-up: a remount for a NEW fingerprint must never replay
        // a storage snapshot captured during a previous account switch.
        this.pendingStorageRestoreScript = '';
        this.rebuildDocumentStartScripts();
        this.remountWebHost();
      }
      this.toast('已生成新的美区移动指纹');
      this.publish();
    } catch (err) {
      CoreServices.logger.error(TAG, 'regenerate fingerprint failed: '
        + redactSensitiveText(this.errText(err)));
      this.toast('指纹保存失败，请重试');
    }
  }

  async renameProfile(profileId: string, name: string): Promise<void> {
    if (this.profileTransferBusy) { this.toast('正在处理账号备份，请稍后重试'); return; }
    const repo: ProfileRepository | null = this.repo;
    if (repo === null || name.trim().length === 0) {
      return;
    }
    await repo.updateProfileMeta(profileId, name.trim(), '');
    this.refreshProfiles();
    this.publish();
  }

  async clearProfileSession(profileId: string): Promise<void> {
    if (this.profileTransferBusy) { this.toast('正在处理账号备份，请稍后重试'); return; }
    const repo: ProfileRepository | null = this.repo;
    if (repo === null) {
      return;
    }
    const isActive: boolean = this.activeProfile.id === profileId;
    const isolator: SessionIsolator | null = this.isolator;
    // Iter 39: clearing the ACTIVE session mutates the live jar — persist the
    // dirty marker BEFORE the wipe. A non-active clear never touches cookies.
    if (isActive) {
      await this.beginCookieJarTransition('clear');
    }
    const nextBlanklessEpoch: number = await this.bumpBlanklessEpoch(profileId);
    if (isActive) {
      this.blanklessSessionEpoch = nextBlanklessEpoch;
    }
    this.clearBlanklessOnTransition('clear');
    // P1-APP-4: clearing the ACTIVE profile's session must also wipe the live
    // Web sandbox — otherwise the cleared cookies/vault would still be live
    // in the running web host. A failed wipe aborts the clear.
    if (isActive && isolator !== null) {
      const clean: boolean = await this.wipeSandbox(isolator);
      this.lastSanitizeClean = clean;
      if (!clean) {
        this.auditState = buildAuditState(this.activeProfile, false);
        this.toast('清理失败，已中止清空会话');
        this.publish();
        return;
      }
    }
    await repo.clearVault(profileId);
    if (isActive) {
      // The jar was intentionally wiped and its vault removed: an empty,
      // owner-consistent jar is a healthy state, certifiable at page end.
      this.cookieJarRestoreHealthy = true;
      // The wipe tore the loaded document down; nothing has loaded since.
      this.museLoadCompleted = false;
      // Nothing may re-seed the wiped session: drop the switch-time storage
      // replay, rebuild the document-start scripts and remount the web host.
      this.pendingStorageRestoreScript = '';
      this.rebuildDocumentStartScripts();
      this.remountWebHost();
    }
    this.refreshProfiles();
    this.toast('账号会话已清空');
    this.publish();
  }

  async deleteProfile(profileId: string): Promise<void> {
    if (this.profileTransferBusy) { this.toast('正在处理账号备份，请稍后重试'); return; }
    const repo: ProfileRepository | null = this.repo;
    if (repo === null) {
      return;
    }
    if (this.profiles.length <= 1) {
      this.toast('至少保留一个账号');
      return;
    }
    const deletingActive: boolean = this.activeProfile.id === profileId;
    if (deletingActive) {
      let nextId: string = '';
      for (let i = 0; i < this.profiles.length; i++) {
        if (this.profiles[i].id !== profileId) {
          nextId = this.profiles[i].id;
          break;
        }
      }
      if (nextId.length === 0) {
        return;
      }
      await this.switchProfile(nextId);
    }
    // Iter 39: deleting a profile is a privacy boundary too — invalidate its
    // snapshots. The cookie jar is only touched when the ACTIVE profile is
    // deleted (switchProfile() already wrote the fail-closed marker there).
    if (deletingActive) {
      await this.beginCookieJarTransition('delete');
    }
    await this.bumpBlanklessEpoch(profileId);
    this.clearBlanklessOnTransition('delete');
    const ok: boolean = await repo.deleteProfile(profileId);
    this.refreshProfiles();
    if (ok) {
      this.toast('账号已删除');
    } else {
      this.toast('删除失败');
    }
    this.publish();
  }

  // --------------------------------------------------------------------------
  // proxy runtime
  // --------------------------------------------------------------------------

  async toggleProxy(enable: boolean): Promise<void> {
    // Enabling closes the gate IMMEDIATELY, so ArkWeb can never connect while
    // the async boot runs. Disabling NEVER changes the policy up front: the
    // fail-closed requirement stays armed until disable() has actually driven
    // the runtime to IDLE (P1-12).
    if (enable) {
      // Iter 54: a real proxy boot preempts the DIRECT standby pre-warm at
      // once — never let a probe batch race the live tunnel's kernel/ports.
      this.cancelDirectPrewarm();
      this.manualDirectIntent = false;
      this.manualDirectNetworkKey = '';
      this.proxyRequired = true;
      // Show the mode that will actually boot while the async enable() reads
      // its settings. STRICT chained exit: an enabled chain ALWAYS boots
      // chained, even when a legacy persisted mode says DIRECT/STANDARD.
      const settings: ProxySettingsStore | null = this.settings;
      if (settings !== null && settings.getCached().chainAdvanced.enabled) {
        this.targetMode = ProxyMode.CHAINED;
      } else if (settings !== null && settings.getCached().mode !== ProxyMode.DIRECT) {
        this.targetMode = settings.getCached().mode;
      }
      this.proxyGateReady = false;
      WebEgressGate.block();
      this.proxyGateStatusText = this.targetMode === ProxyMode.CHAINED
        ? '正在建立链式代理并验证出口…' : '正在建立安全代理并验证节点…';
      this.proxyGateError = '';
      this.publish();
    }
    // ONE serialized intent per tap. Rapid ON→OFF→ON bursts coalesce to the
    // latest desired state; a running transition and the next one never
    // overlap, so ProxyManager can no longer reject the follow-up as busy.
    const completion: ProxyTransitionCompletion = await this.lifecycleQueue.enqueue(
      PROXY_LANE_TOGGLE, enable ? 'toggle-enable' : 'toggle-disable',
      async (seq: number): Promise<ProxyTransitionResult> =>
        this.runToggleTransition(enable, seq));
    if (this.lifecycleQueue.isSupersededInLane(PROXY_LANE_TOGGLE, completion.seq)) {
      // A newer tap already owns the final state and will report its result.
      return;
    }
    if (completion.result.outcome === ProxyTransitionOutcome.BUSY) {
      this.toast('代理切换繁忙，请稍后重试');
    } else if (completion.result.outcome === ProxyTransitionOutcome.FAILED) {
      this.toast('代理切换失败，请稍后重试');
    }
  }

  /**
   * One serialized proxy on/off transition. The desired state is re-asserted
   * HERE (not only at tap time): a disable queued behind an enable may commit
   * the manual-DIRECT intent after the enable tap optimistically cleared it.
   */
  private async runToggleTransition(enable: boolean,
    seq: number): Promise<ProxyTransitionResult> {
    if (this.disposed) {
      return proxyTransitionDone();
    }
    if (this.proxyManager.isBusy()) {
      return proxyTransitionBusy();
    }
    if (enable) {
      // Re-assert the user's enable intent at execution time.
      this.manualDirectIntent = false;
      this.manualDirectNetworkKey = '';
      this.proxyRequired = true;
      const outcome: EnableTransitionOutcome = await this.enableKernelWithRecovery(true);
      if (outcome.busy) {
        return proxyTransitionBusy();
      }
      // Last-exit memory: the user explicitly turned the proxy ON in this
      // mode. Persist it (and the network) so the next cold start restores
      // exactly this mode instead of re-deriving one.
      const runtimeMode: ProxyMode = this.proxyManager.getSnapshot().mode;
      const effectiveMode: ProxyMode = runtimeMode === ProxyMode.DIRECT
        ? this.targetMode : runtimeMode;
      if (outcome.ok) {
        await this.persistLastProxyMode(serializeLastProxyMode(effectiveMode));
      }
      this.refreshProxyData();
      this.syncProxyRequirementFromRuntime();
      this.refreshGateView();
      this.syncBackgroundKeeper(this.proxySnapshot.state);
      this.publish();
      if (!outcome.ok && !this.lifecycleQueue.isSupersededInLane(PROXY_LANE_TOGGLE, seq)) {
        // P2-APP-9: runtime errors may embed URLs / tokens — redact first.
        this.toast('代理启动失败：' + redactSensitiveText(this.proxySnapshot.lastError));
      }
      return proxyTransitionDone();
    }
    // P1-12: a background op may have grabbed the kernel between the queue's
    // idle-wait and this call. Report BUSY so the queue waits it out and
    // retries instead of recording a failed 关闭代理.
    if (this.proxyManager.isBusy()) {
      return proxyTransitionBusy();
    }
    await this.proxyManager.disable();
    this.refreshProxyData();
    // P1-12: intentional DIRECT is committed ONLY after disable() was
    // admitted AND the runtime genuinely reached IDLE. A failed stop keeps
    // the requirement armed and shows an honest toast.
    const outcome: ManualDirectDisableOutcome =
      resolveManualDirectDisable(this.proxySnapshot.state, false);
    if (!outcome.commitDirectIntent) {
      this.manualDirectIntent = false;
      this.manualDirectNetworkKey = '';
      this.proxyRequired = outcome.proxyRequired;
      this.syncProxyRequirementFromRuntime();
      this.refreshGateView();
      this.syncBackgroundKeeper(this.proxySnapshot.state);
      this.publish();
      if (!this.lifecycleQueue.isSupersededInLane(PROXY_LANE_TOGGLE, seq)) {
        this.toast(outcome.toast);
      }
      return proxyTransitionDone();
    }
    this.manualDirectIntent = true;
    this.manualDirectNetworkKey = this.networkEnv.networkKey;
    this.proxyRequired = outcome.proxyRequired;
    // Last-exit memory: an admitted 关闭代理 is an explicit DIRECT exit.
    await this.persistLastProxyMode(serializeLastProxyMode(ProxyMode.DIRECT));
    this.syncProxyRequirementFromRuntime();
    this.refreshGateView();
    this.syncBackgroundKeeper(this.proxySnapshot.state);
    this.publish();
    return proxyTransitionDone();
  }

  /**
   * Boot the kernel with ONE clean retry when the first attempt lands in
   * ERROR. `enableInternal()`/`startCore()` already stop a half-alive kernel
   * and retry a port conflict, so this second attempt recovers the remaining
   * rapid-switch transient without ever touching the persisted enabled flag
   * (a disable() here would persist `enabled=false` and could fail OPEN).
   */
  private async enableKernelWithRecovery(isManual: boolean): Promise<EnableTransitionOutcome> {
    if (this.disposed) {
      return buildEnableOutcome(false, false);
    }
    if (this.proxyManager.isBusy()) {
      return buildEnableOutcome(false, true);
    }
    let ok: boolean;
    if (isManual) {
      ok = await this.proxyManager.enable();
    } else {
      ok = await this.proxyManager.enableForStartup();
    }
    if (this.disposed) {
      return buildEnableOutcome(false, false);
    }
    if (!ok && this.proxyManager.isBusy()) {
      // A background heartbeat / auto-select grabbed the kernel between the
      // idle wait and the call: let the queue wait it out and retry, instead
      // of surfacing a spurious 代理启动失败.
      return buildEnableOutcome(false, true);
    }
    if (!ok && shouldRetryEnableAfterFailure(this.proxyManager.getSnapshot().state)) {
      await this.pauseProxyTransition(PROXY_ENABLE_RECOVERY_RETRY_MS);
      if (this.disposed) {
        return buildEnableOutcome(false, false);
      }
      if (this.proxyManager.isBusy()) {
        return buildEnableOutcome(false, true);
      }
      if (isManual) {
        ok = await this.proxyManager.enable();
      } else {
        ok = await this.proxyManager.enableForStartup();
      }
      if (this.disposed) {
        return buildEnableOutcome(false, false);
      }
      if (!ok && this.proxyManager.isBusy()) {
        return buildEnableOutcome(false, true);
      }
    }
    return buildEnableOutcome(ok, false);
  }

  private pauseProxyTransition(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void): void => {
      setTimeout((): void => {
        resolve();
      }, ms);
    });
  }

  async runSmartAutoSelect(): Promise<void> {
    if (this.disposed || this.pageVisible === false || this.screeningActive || this.batchTesting ||
      this.proxyManager.isAutoSelecting()) { return; }
    if (this.proxySnapshot.state !== ProxyRuntimeState.RUNNING) {
      this.toast('请先开启代理再选优');
      return;
    }
    if (this.autoSelecting) {
      return;
    }
    // Optimistic: the button flips to 选优中 before the async pass starts.
    const previousNode: string = this.proxySnapshot.activeNode;
    this.autoSelecting = true;
    this.publish();
    let ok: boolean = false;
    try {
      ok = await this.proxyManager.runAutoSelect();
    } finally {
      this.autoSelecting = false;
    }
    this.refreshProxyData();
    this.publish();
    if (ok) {
      const node: string = this.proxySnapshot.activeNode;
      const delay: number = this.proxySnapshot.activeDelayMs;
      if (node === previousNode) {
        this.toast('当前出口仍然可用，未发现达到切换阈值的更优节点');
        return;
      }
      this.toast(delay > 0 ? '已选择最优节点：' + node + ' · ' + delay.toString() + 'ms'
        : '已选择最优节点：' + node);
    } else {
      const diagnostic: string = this.proxySnapshot.lastError;
      this.toast(diagnostic.length > 0 ? '智能选优失败：' + diagnostic
        : '未找到通过出口验证的候选节点，当前出口保持不变');
    }
  }

  /**
   * Iter 53: DIRECT-mode standby probe admission.
   *
   * In DIRECT (直连) mode the runtime is IDLE with NO ArkWeb proxy override, so
   * probing used to be refused outright and the node list stayed stuck at
   * `暂无可用节点（尚未测速）`. Standby boots a probe-only mihomo kernel (the
   * ArkWeb override is NEVER applied) so real latencies can be measured and
   * the best route pre-warmed before the user switches to cellular.
   *
   * Returns true when the caller may proceed. `blockedMessage` is the honest
   * reason shown for a lifecycle transition / ERROR runtime; a DIRECT standby
   * failure gets its own explicit reason.
   */
  private async ensureProbeAdmission(blockedMessage: string,
    onBlocked?: (message: string) => void, cancelled?: () => boolean): Promise<boolean> {
    const reject = (message: string): boolean => {
      if (onBlocked) { onBlocked(message); }
      else { this.toast(message); }
      return false;
    };
    const state: ProxyRuntimeState = this.proxySnapshot.state;
    if (state === ProxyRuntimeState.RUNNING) {
      return true;
    }
    if (state !== ProxyRuntimeState.IDLE) {
      return reject(state === ProxyRuntimeState.ERROR ? '代理异常，请恢复后重试' : blockedMessage);
    }
    const ready: boolean = await this.proxyManager.ensureStandbyProbeKernelReady();
    if (cancelled?.()) { return false; }
    if (!ready) {
      return reject('暂无可测速订阅或内核启动失败');
    }
    // Only claim standby when the probe-only kernel is ACTUALLY the thing
    // that answered (a real boot may have won the race while we awaited).
    if (this.proxyManager.isStandbyProbeActive()) {
      this.toast('直连待机测速中（浏览仍保持直连）…');
    }
    return true;
  }

  async pingSingleNode(nodeName: string): Promise<void> {
    if (!this.proxyManager.acceptsTransitNode(nodeName)) {
      this.toast('固定中转只检测所选节点');
      return;
    }
    if (!await this.ensureProbeAdmission('请先开启代理再测速')) {
      return;
    }
    // Iter 51: EVERY loaded node is freely probeable. ProxyManager.pingNode
    // hot-admits an out-of-pool row as a real 2-hop chain with a
    // zero-disconnect config reload, then falls back to the plain 1-hop proxy;
    // a row outside the 60-slot pool is never refused unprobed.
    this.pingingNodeName = nodeName;
    this.publish();
    let delay: number = -1;
    try {
      delay = await this.proxyManager.pingNode(nodeName);
    } finally {
      this.pingingNodeName = '';
    }
    if (delay === PROBE_OFFLINE) {
      // Controller-offline is NOT a node verdict: never paint a fake 超时 row
      // or persist a 0, and say so honestly instead of 测速超时.
      this.publish();
      this.toast(this.proxyManager.screeningMode() === ProxyMode.CHAINED
        ? '完整链路暂不可测，请检查中转和落地配置' : '代理控制接口暂时无响应，请稍后重试');
      return;
    }
    // Sync back so background rotation + the node list both keep the value.
    this.proxyManager.syncDelayFromExternalProbe(nodeName, delay);
    this.applyNodeDelay(nodeName, delay);
    this.publish();
    this.toast(delay > 0 ? nodeName + ' · ' + delay.toString() + 'ms' : '测速超时');
  }

  /**
   * Iter 51: user-initiated silent pool screen (NodeExplorer empty-state
   * `立即筛查测速`). One gentle bounded pass through ProxyManager; the UI
   * refresh picks up every measured delay and the alive count.
   */
  async triggerSilentPoolScreenNow(): Promise<void> {
    // DIRECT mode: boot the probe-only standby kernel first, then run the
    // gentle ≤2-concurrency screen so the node list populates without ever
    // routing ArkWeb through the kernel.
    if (!await this.ensureProbeAdmission('请先开启代理再筛查')) {
      return;
    }
    this.proxyManager.triggerSilentPoolScreenNow().then((probes: number): void => {
      this.refreshProxyData();
      this.publish();
      if (probes > 0) {
        this.toast('已静默筛查 ' + probes.toString() + ' 个节点');
      }
    }).catch((err: Object): void => {
      CoreServices.logger.warn(TAG, 'manual silent screen failed: ' + this.errText(err));
    });
  }

  /**
   * Iter 53: after a subscription refresh in DIRECT mode, silently pre-warm a
   * bounded probe pass so measured latencies / the best route are remembered
   * even while browsing stays 100% direct. Best-effort: no toast storm.
   */
  private async kickStandbyPoolScreenQuiet(): Promise<void> {
    if (this.proxySnapshot.state !== ProxyRuntimeState.IDLE) {
      return;
    }
    const ready: boolean = await this.proxyManager.ensureStandbyProbeKernelReady();
    if (!ready) {
      return;
    }
    const probes: number = await this.proxyManager.triggerSilentPoolScreenNow();
    if (probes > 0) {
      this.refreshProxyData();
      this.publish();
    }
  }

  /**
   * Iter 54: pure trigger for the automatic DIRECT (直连) standby pre-warm.
   *
   * True only when the silent-screen toggle is ON, the runtime is genuinely
   * IDLE (never a STARTING/STOPPING/ERROR transition), a non-empty loaded
   * pool exists, and fewer than the configured number of nodes are
   * confirmed alive.
   */
  private shouldStartDirectPrewarm(): boolean {
    if (this.batchTesting) { return false; }
    const chain: ChainAdvancedConfig | undefined = this.settings?.getCached().chainAdvanced;
    const fixed: boolean = !!chain?.enabled && chain.transitMode === TransitSelectionMode.SINGLE_NODE;
    return shouldAutoPrewarmDirectStandby(
      this.filterConfig.autoSilentScreen !== false,
      this.proxySnapshot.state,
      this.proxyManager.getLoadedNodes().length,
      this.proxyManager.getLiveAliveNodeCount(),
      fixed ? 1 : this.clampMinAliveThreshold(this.filterConfig.minAliveThreshold));
  }

  /**
   * Arm ONE automatic DIRECT standby pre-warm. Non-blocking and idempotent:
   * a pending timer or a running loop absorbs the request, and every live
   * state read happens when the timer FIRES (never at arm time), so a fast
   * enable / mode change after scheduling simply makes it a no-op.
   */
  private scheduleDirectPrewarm(delayMs: number): void {
    if (this.batchTesting) { return; }
    if (this.disposed || !this.initialized || !this.pageVisible || this.screeningActive) {
      return;
    }
    if (this.directPrewarmRunning) {
      this.directPrewarmQueued = true;
      return;
    }
    const due: number = Date.now() + delayMs;
    if (this.directPrewarmTimerId !== -1) {
      if (this.directPrewarmDueAt <= due) { return; }
      clearTimeout(this.directPrewarmTimerId);
      this.directPrewarmTimerId = -1;
    }
    if (!this.shouldStartDirectPrewarm()) {
      return;
    }
    const generation: number = ++this.directPrewarmGeneration;
    const timer: number = setTimeout((): void => {
      if (generation !== this.directPrewarmGeneration || timer !== this.directPrewarmTimerId) { return; }
      this.directPrewarmTimerId = -1;
      this.runDirectStandbyPrewarm(generation).catch((err: Object): void => {
        CoreServices.logger.warn(TAG,
          'direct standby pre-warm failed: ' + this.errText(err));
      });
    }, delayMs);
    this.directPrewarmTimerId = timer;
    this.directPrewarmDueAt = due;
  }

  /**
   * Invalidate any pending / in-flight DIRECT pre-warm. Bumping the
   * generation makes the paced loop exit at its next await boundary; it never
   * touches the probe kernel itself (the manager's lifecycle entry points and
   * the 60 s standby idle timer own that teardown).
   */
  private cancelDirectPrewarm(): void {
    this.directPrewarmQueued = false;
    this.directPrewarmGeneration++;
    if (this.directPrewarmTimerId !== -1) {
      clearTimeout(this.directPrewarmTimerId);
      this.directPrewarmTimerId = -1;
    }
  }

  /**
   * Iter 54: automatic DIRECT (直连) standby pre-warm.
   *
   * Boots the probe-only mihomo kernel via `ensureStandbyProbeKernelReady()`
   * (ArkWeb is NEVER pointed at it — browsing stays 100% direct), then steps
   * bounded batches with a short yield between them until
   * the configured number of nodes are confirmed alive or the bounded
   * round budget is spent. Each batch re-projects `measuredDelays` and
   * publishes, so NodeExplorerView lights up live. Once the last batch
   * finishes, the 60 s standby idle timer tears the probe kernel down
   * automatically.
   *
   * Cancellation: the generation guard covers dispose / enable / mode changes
   * / backgrounding; every round re-checks the pure trigger (IDLE + toggle +
   * loaded pool + alive target) and `pageVisible`.
   */
  private async runDirectStandbyPrewarm(generation: number): Promise<void> {
    if (this.disposed || generation !== this.directPrewarmGeneration ||
      !this.pageVisible) {
      return;
    }
    if (!this.shouldStartDirectPrewarm()) {
      return;
    }
    this.directPrewarmRunning = true;
    let probed: number = 0;
    try {
      const ready: boolean = await this.proxyManager.ensureStandbyProbeKernelReady();
      if (!ready || this.disposed || generation !== this.directPrewarmGeneration) {
        return;
      }
      for (let round = 0; round < DIRECT_PREWARM_MAX_ROUNDS; round++) {
        if (this.disposed || generation !== this.directPrewarmGeneration ||
          !this.pageVisible) {
          return;
        }
        if (!shouldContinueDirectPrewarm(this.proxyManager.getLiveAliveNodeCount(),
          this.clampMinAliveThreshold(this.filterConfig.minAliveThreshold), round, DIRECT_PREWARM_MAX_ROUNDS)) {
          break;
        }
        if (!this.shouldStartDirectPrewarm()) {
          break;
        }
        if (round > 0) {
          // Yield between batches and re-read the target after the pause.
          await this.pauseProxyTransition(DIRECT_PREWARM_BATCH_GAP_MS);
          if (this.disposed || generation !== this.directPrewarmGeneration ||
            !this.pageVisible) {
            return;
          }
          if (!this.shouldStartDirectPrewarm()) {
            break;
          }
        }
        const probes: number = await this.proxyManager.runDirectPrewarmBatch(
          this.clampMinAliveThreshold(this.filterConfig.minAliveThreshold),
          (): boolean => !this.disposed && this.pageVisible && !this.screeningActive &&
            generation === this.directPrewarmGeneration && this.filterConfig.autoSilentScreen !== false);
        if (this.disposed || generation !== this.directPrewarmGeneration || !this.pageVisible) { return; }
        probed += probes;
        // Live refresh: the manager already mirrored every sample into
        // `measuredDelays`; re-project and publish so the node rows repaint
        // after EACH batch, not only when the whole pre-warm ends.
        this.refreshProxyData();
        this.publish();
        if (probes === 0) {
          // Cycle exhausted / offline / busy / policy drift: stop gently.
          break;
        }
      }
    } finally {
      this.directPrewarmRunning = false;
      if (this.directPrewarmQueued) {
        this.directPrewarmQueued = false;
        this.scheduleDirectPrewarm(DIRECT_PREWARM_BATCH_GAP_MS);
      } else if (!this.disposed && this.pageVisible && generation === this.directPrewarmGeneration &&
        this.shouldStartDirectPrewarm()) {
        const retryMs: number = this.proxyManager.directRefillRetryMs();
        if (retryMs > 0) { this.scheduleDirectPrewarm(retryMs); }
      }
    }
    if (probed > 0) {
      CoreServices.logger.info(TAG, 'direct standby pre-warm: probed=' +
        probed.toString() + ' alive=' +
        this.proxyManager.getLiveAliveNodeCount().toString() + '/' +
        this.clampMinAliveThreshold(this.filterConfig.minAliveThreshold).toString());
    }
  }

  async batchPingVisibleNodes(): Promise<void> {
    if (this.disposed) { return; }
    if (this.batchTesting) {
      this.cancelBatchScan?.();
      this.batchTestStatusText = '正在停止测速…';
      this.publish();
      return;
    }
    if (this.autoSelecting || this.screeningActive || this.pageVisible === false ||
      this.proxyManager.isAutoSelecting()) { return; }
    if (this.subs !== null && this.subs.list().length === 0) {
      this.toast('请先添加订阅');
      return;
    }
    this.batchTesting = true;
    this.cancelDirectPrewarm();
    this.batchStopRequested = false;
    this.batchTestStatusText = '正在准备测速…';
    // Only this pass owns these catalogue and delay GETs. The standby boot
    // can be shared, so detach the waiter and ignore its late result.
    const pending: Set<() => void> = new Set<() => void>();
    let cancelled: boolean = false;
    const stopped = (): boolean => this.disposed || cancelled || this.batchStopRequested;
    const interrupted: Promise<boolean> = new Promise<boolean>((resolve): void => {
      this.cancelBatchScan = (): void => {
        if (cancelled) { return; }
        cancelled = true;
        this.batchStopRequested = true;
        pending.forEach((cancel: () => void): void => { cancel(); });
        pending.clear();
        resolve(false);
      };
    });
    this.publish();
    try {
      if (stopped()) { return; }
      const admission: Promise<boolean> = this.ensureProbeAdmission('代理正在切换，请稍后重试',
        (message: string): void => {
          if (stopped()) { return; }
          this.batchTestStatusText = message;
          this.toast(message);
        }, stopped);
      const admitted: boolean = await Promise.race([admission, interrupted]);
      if (!admitted || stopped()) { return; }
      const plan: ManualProbeScan = await this.proxyManager.prepareManualProbeScan(stopped, pending);
      const names: Array<string> = plan.targets;
      const previous: number = names.length - plan.remaining.length;
      let finished: number = previous;
      let freshFinished: number = 0;
      let unavailable: number = 0;
      let alive: number = 0;
      let lastUpdate: number = 0;
      const collector: DelayBatchCollector = new DelayBatchCollector(plan.concurrency);
      try {
        if (!plan.current()) { this.batchTestStatusText = plan.stopReason(); return; }
        if (names.length === 0) {
          this.batchTestStatusText = '暂无可测速节点';
          this.toast(this.batchTestStatusText);
          return;
        }
        this.batchTestStatusText = '正在测速 (本轮新测 0/' + plan.remaining.length.toString() +
          ' · 已有记录 ' + previous.toString() + '/' + names.length.toString() + ')…';
        this.publish();
        await runBoundedBatch<string>(plan.remaining, plan.concurrency,
          async (name: string, _index: number): Promise<void> => {
            if (!plan.current()) { return; }
            let delay: number = PROBE_OFFLINE;
            try { delay = await plan.measure(name); } catch (_) { delay = PROBE_OFFLINE; }
            if (!plan.current()) { return; }
            if (delay === PROBE_OFFLINE) { unavailable++; }
            else {
              finished++;
              freshFinished++;
              if (delay > 0) { alive++; }
              collector.record(name, delay);
            }
            const now: number = Date.now();
            if (finished < names.length && now - lastUpdate >= 200) {
              lastUpdate = now;
              this.batchTestStatusText = '正在测速 (本轮新测 ' + freshFinished.toString() + '/' +
                plan.remaining.length.toString() + ' · 已有记录 ' + previous.toString() + '/' +
                names.length.toString() + ')…';
              if (collector.hasPending()) { this.flushPingBatch(collector); }
              else { this.publish(); }
            }
          });
        if (!plan.current()) {
          const reason: string = stopped() ? '测速已停止' : plan.stopReason();
          this.batchTestStatusText = stopped() && finished === 0 ? reason :
            reason + '，已测 ' + finished.toString() + '/' + names.length.toString();
          if (!this.disposed) { this.toast(this.batchTestStatusText); }
          return;
        }
        if (collector.hasPending()) { this.flushPingBatch(collector); }
        if (unavailable > 0) {
          this.batchTestStatusText = freshFinished === 0 && previous === 0 ? '控制接口暂不可用，请稍后重试' :
            '本轮新测 ' + freshFinished.toString() + '/' + plan.remaining.length.toString() +
            ' · 已有记录 ' + previous.toString() + '/' + names.length.toString() +
            ' · 未完成 ' + unavailable.toString();
        } else if (previous > 0) {
          this.batchTestStatusText = '本轮新测 ' + freshFinished.toString() + '/' +
            plan.remaining.length.toString() + ' · 累计已测 ' + finished.toString() + '/' +
            names.length.toString() + ' · 本次可用 ' + alive.toString() + '/' + freshFinished.toString();
        } else {
          this.batchTestStatusText = formatBatchPingSummary(alive, finished);
        }
      } finally {
        plan.finish();
      }
      if (stopped()) { return; }
      const replenished: boolean = previous === 0 && unavailable === 0 && alive > 0 &&
        await this.replenishChainedPoolAfterBatchPass(names, plan.concurrency);
      if (!replenished && !stopped()) { this.toast(this.batchTestStatusText); }
    } catch (_) {
      if (!stopped()) {
        this.batchTestStatusText = '测速未完成，请稍后重试';
        this.toast(this.batchTestStatusText);
      }
    } finally {
      this.cancelBatchScan = null;
      if (this.batchStopRequested) {
        const resume: string = this.proxyManager.manualProbeResumeText();
        this.batchTestStatusText = '测速已停止' + (resume ? '，' + resume : '');
      }
      this.batchTesting = false;
      this.batchStopRequested = false;
      if (!this.disposed) {
        this.refreshProxyData();
        this.publish();
        if (this.pageVisible && this.shouldStartDirectPrewarm()) {
          this.scheduleDirectPrewarm(DIRECT_PREWARM_BATCH_GAP_MS);
        }
      }
    }
  }

  /** Update the active pool once using the measurements just collected. */
  private async replenishChainedPoolAfterBatchPass(measured: Array<string>, concurrency: number = 8): Promise<boolean> {
    const current = (): boolean => !this.disposed && this.pageVisible && !this.batchStopRequested &&
      this.proxySnapshot.state === ProxyRuntimeState.RUNNING && this.proxySnapshot.mode === ProxyMode.CHAINED;
    if (!current()) { return false; }
    try {
      // Evaluate measured reserves once, including a fast path outside an
      // otherwise healthy pool. The manager preserves the verified incumbent.
      const hasReserves: boolean = measured.length > this.chainedEligibleNames.length;
      const result: PoolReplenishResult = await this.proxyManager.replenishDepletedChainedPool(
        undefined, hasReserves, current);
      if (!current() || !result.replenished || result.newlyAddedChains.length === 0) { return false; }
      const tested: Set<string> = new Set<string>(measured);
      const unseen: Array<string> = result.newlyAddedChains.filter((name: string): boolean => !tested.has(name));
      if (unseen.length > 0) {
        this.batchTestStatusText = '正在测速新补充节点…';
        this.publish();
        await runBoundedBatch<string>(unseen, concurrency,
          async (name: string, _index: number): Promise<void> => {
            if (current()) { await this.proxyManager.pingNode(name); }
          });
      }
      if (!current()) { return false; }
      this.refreshProxyData();
      const alive: number = Math.min(result.poolSize, this.proxyManager.getLiveAliveNodeCount());
      this.batchTestStatusText = '已按实测更新 ' + result.replacedCount.toString() +
        ' 个节点，当前可用 ' + alive.toString() + '/' + result.poolSize.toString();
      this.publish();
      this.toast(this.batchTestStatusText);
      return true;
    } catch (_err) {
      // A failed optional pool update does not invalidate the completed scan.
      return false;
    }
  }

  /** Merge one batch of probe delays into `nodes` and publish once. */
  private flushPingBatch(collector: DelayBatchCollector): void {
    const delays: Map<string, number> = collector.take();
    if (delays.size === 0) {
      return;
    }
    // refreshProxyData() projects the manager's measured-delay map to both
    // STANDARD and CHAINED rows. Applying this batch before refreshing would
    // duplicate the STANDARD merge and traverse the full node list twice.
    this.refreshProxyData();
    this.publish();
  }

  private findNodeByName(nodeName: string): ProxyNode | null {
    for (let i = 0; i < this.nodes.length; i++) {
      if (this.nodes[i].name === nodeName) {
        return this.nodes[i];
      }
    }
    return null;
  }

  private applyNodeDelay(nodeName: string, delayMs: number): void {
    const delays: Map<string, number> = new Map<string, number>();
    // Probe timeout (-1) is stored as 0 (超时), distinct from 未测速 (-1).
    delays.set(nodeName, delayMs < 0 ? 0 : delayMs);
    this.nodes = applyDelaysToNodes(this.nodes, delays);
  }

  async selectNode(group: string, node: string): Promise<void> {
    // Manual intent preempts scans synchronously; it never waits for them.
    this.cancelBatchScan?.();
    this.cancelSmartScreening();
    this.cancelDirectPrewarm();
    const ok: boolean = await this.proxyManager.selectNode(group, node);
    this.refreshProxyData();
    this.publish();
    if (!ok) {
      // ALWAYS explain WHY: the manager records a concrete Chinese reason
      // (busy wait, outside pool, controller rejection, …). Fall back only
      // when it is genuinely empty.
      const reason: string = this.proxyManager.getSnapshot().lastError;
      this.toast(reason.length > 0 ? toUserFacingProxyError(reason) : '节点切换失败');
    }
  }

  // --------------------------------------------------------------------------
  // subscriptions
  // --------------------------------------------------------------------------

  /**
   * Post-persist kernel apply for config / subscription changes.
   *
   *  - RUNNING  -> reload so the new config is embedded;
   *  - ERROR    -> actively boot (this is the `内核未重启` / stuck-ERROR fix:
   *                the old code skipped the restart because state !== RUNNING
   *                and left the runtime dead);
   *  - IDLE + proxy still required -> boot as well;
   *  - intentional DIRECT -> persist only.
   *
   * A failed restart lands in ERROR and is followed by ONE clean boot retry.
   */
  private async applyKernelConfigChange(): Promise<KernelReloadOutcome> {
    if (this.proxyManager.isBusy()) {
      return buildKernelReloadOutcome(false, true);
    }
    const action: ConfigApplyAction = resolveConfigApplyAction(
      this.proxyManager.getSnapshot().state, this.proxyRequired, this.manualDirectIntent);
    if (action === ConfigApplyAction.RESTART) {
      const restarted: boolean = await this.proxyManager.restartIfRunning();
      if (restarted) {
        return buildKernelReloadOutcome(true, false);
      }
      if (this.proxyManager.isBusy()) {
        // Refused because a lifecycle op still owns the kernel: the queue
        // retries once after it goes idle rather than reporting a false
        // 内核重启未完成.
        return buildKernelReloadOutcome(false, true);
      }
      if (this.proxyRequired && !this.manualDirectIntent) {
        const recovery: EnableTransitionOutcome = await this.enableKernelWithRecovery(false);
        return buildKernelReloadOutcome(recovery.ok, recovery.busy);
      }
      return buildKernelReloadOutcome(false, false);
    }
    if (action === ConfigApplyAction.ENABLE) {
      const recovery: EnableTransitionOutcome = await this.enableKernelWithRecovery(false);
      return buildKernelReloadOutcome(recovery.ok, recovery.busy);
    }
    return buildKernelReloadOutcome(true, false);
  }

  /**
   * Fire-and-forget live pool reload after a subscription mutation.
   *
   * The multi-airport mihomo config embeds every provider at start time, so
   * the running kernel only sees added/removed/refreshed nodes after a
   * restart. notifyPoolChanged() owns that decision (RUNNING + idle guard,
   * busy deferral) and runs through the lifecycle queue so it can never
   * overlap a user toggle/config save.
   */
  private notifyPoolChangedSafe(): void {
    this.lifecycleQueue.enqueue(PROXY_LANE_POOL, 'pool-changed',
      async (seq: number): Promise<ProxyTransitionResult> => {
        if (this.disposed) {
          return proxyTransitionDone();
        }
        try {
          await this.proxyManager.notifyPoolChanged();
        } catch (err) {
          CoreServices.logger.warn(TAG,
            'notifyPoolChanged failed; pool reload deferred to next lifecycle op');
        }
        return proxyTransitionDone();
      });
  }

  /**
   * Add a subscription. Returns '' on success or a concrete error string
   * (also toasted) so the sheet can surface it and reset its submitting state.
   * A URL import needs the mihomo kernel loaded before normalizeSubscription
   * runs; a direct paste (`isRaw`) parses through the pure-TS fallback (see
   * SubscriptionLoader.normalizeAndParse) and MUST stay importable while the
   * kernel is unavailable — requiring a dlopen here only blocked saving a
   * subscription the user already had in hand.
   */
  async addSubscription(name: string, urlOrRaw: string, isRaw: boolean): Promise<string> {
    const subs: Subscriptions | null = this.subs;
    if (subs === null) {
      return '服务未初始化';
    }
    if (!isRaw && !this.proxyManager.ensureCoreLoaded()) {
      const loadError: string = '内核加载失败';
      this.toast('添加订阅失败：' + loadError);
      return loadError;
    }
    const result: SubscriptionOpResult = isRaw
      ? await subs.addSubscriptionFromText(urlOrRaw, name)
      : await subs.addSubscriptionFromUrl(urlOrRaw, name);
    if (!result.ok) {
      // Provider errors may embed the failing subscription URL: redact before
      // the text reaches a toast or the sheet's inline error label.
      const error: string = redactUrlSecrets(
        result.error !== undefined ? result.error : '未知错误');
      this.toast('添加订阅失败：' + error);
      return error;
    }
    await subs.getActiveData();
    this.refreshProxyData();
    this.notifyPoolChangedSafe();
    this.refreshProxyData();
    this.toast('订阅已添加');
    this.publish();
    return '';
  }

  async refreshSubscription(id: string): Promise<void> {
    const subs: Subscriptions | null = this.subs;
    if (subs === null) {
      return;
    }
    this.proxyManager.ensureCoreLoaded();
    const result: SubscriptionOpResult = await subs.refreshSubscription(id);
    this.refreshProxyData();
    // P2-19: `ok` with an error means the provider fetch failed and the
    // last-known-good local cache was kept — the provider did NOT update.
    // Never claim 已更新, and never reload the kernel for a cache fallback.
    const errorText: string = result.error !== undefined ? result.error : '';
    const cacheFallback: boolean = isSubscriptionCacheFallback(result.ok, errorText);
    if (result.ok && !cacheFallback) {
      // The merged pool changes even when a NON-active provider is refreshed,
      // so the live kernel must reload for any successful refresh.
      this.notifyPoolChangedSafe();
    }
    // The error may embed a provider URL / token: redact before the toast.
    this.toast(formatSubscriptionRefreshToast(result.ok, redactUrlSecrets(errorText)));
    this.publish();
  }

  /**
   * Refresh subscriptions from the UI. With multiple saved airports every
   * URL-backed provider is refreshed as one fault-isolated batch (one final
   * pool rebuild, one toast); with at most one subscription the original
   * single-subscription path is unchanged.
   */
  async refreshActiveSubscription(): Promise<void> {
    const subs: Subscriptions | null = this.subs;
    if (subs === null) {
      return;
    }
    this.proxyManager.ensureCoreLoaded();
    const records: Array<SubscriptionRecord> = subs.list();
    if (records.length > 1) {
      const summary: BatchRefreshSummary =
        await subs.refreshAllSubscriptions(DEFAULT_REFRESH_CONCURRENCY);
      this.refreshProxyData();
      if (summary.succeeded > 0) {
        // Every airport feeds the merged pool, so any successful update
        // requires a live kernel reload.
        this.notifyPoolChangedSafe();
      }
      // P2-19: `summary.succeeded` counts ONLY fresh provider updates —
      // summarizeBatchResults() already classifies every `ok + error` cache
      // fallback as failed, so 已刷新全部 N 个订阅 can never be claimed for a
      // stale cache. A zero-success round stays the neutral 订阅刷新失败 (the
      // summary cannot prove that a cache exists for every provider).
      this.toast(formatBatchRefreshSummary(summary.succeeded, summary.total));
      this.publish();
      if (summary.succeeded > 0) {
        // Direct mode: pre-warm a bounded probe pass after fresh nodes arrive.
        this.kickStandbyPoolScreenQuiet().catch((err: Object): void => {
          CoreServices.logger.warn(TAG, 'standby pool pre-warm failed: ' + this.errText(err));
        });
      }
      return;
    }
    const active: SubscriptionRecord | null = subs.getActive();
    if (active !== null) {
      await this.refreshSubscription(active.id);
      // Direct mode: let a fresh subscription's nodes light up without the
      // user having to open the node list first.
      this.kickStandbyPoolScreenQuiet().catch((err: Object): void => {
        CoreServices.logger.warn(TAG, 'standby pool pre-warm failed: ' + this.errText(err));
      });
    }
  }

  async activateSubscription(id: string): Promise<void> {
    const subs: Subscriptions | null = this.subs;
    if (subs === null) {
      return;
    }
    let restarted: boolean = true;
    const completion: ProxyTransitionCompletion = await this.lifecycleQueue.enqueue(
      PROXY_LANE_SUBSCRIPTION_ACTIVE, 'activate-subscription',
      async (seq: number): Promise<ProxyTransitionResult> => {
        const outcome: SubscriptionTransitionOutcome =
          await this.runActivateSubscriptionTransition(subs, id, seq);
        restarted = outcome.restarted;
        return outcome.result;
      });
    if (completion.result.outcome === ProxyTransitionOutcome.SUPERSEDED ||
      this.lifecycleQueue.isSupersededInLane(PROXY_LANE_SUBSCRIPTION_ACTIVE,
        completion.seq)) {
      return;
    }
    // P2-21: the switch IS persisted; only the live kernel reload can be
    // refused (busy) or fail. Never toast a false live success.
    if (completion.result.outcome === ProxyTransitionOutcome.BUSY) {
      this.toast(formatSubscriptionActivatedToast(false));
    } else if (completion.result.outcome === ProxyTransitionOutcome.FAILED) {
      this.toast(formatSubscriptionActivatedToast(false));
    } else {
      this.toast(formatSubscriptionActivatedToast(restarted));
    }
  }

  private async runActivateSubscriptionTransition(subs: Subscriptions, id: string,
    seq: number): Promise<SubscriptionTransitionOutcome> {
    if (this.disposed) {
      return this.subscriptionTransitionOutcome(proxyTransitionDone(), true);
    }
    try {
      await subs.setActive(id);
      await subs.getActiveData();
      this.refreshProxyData();
      if (this.disposed) {
        return this.subscriptionTransitionOutcome(proxyTransitionDone(), true);
      }
      if (this.proxyManager.isBusy()) {
        return this.subscriptionTransitionOutcome(proxyTransitionBusy(), false);
      }
      // A newer activation is already queued: it will reload the final active
      // subscription. Do not drop live connections for a stale one.
      if (this.lifecycleQueue.isSupersededInLane(PROXY_LANE_SUBSCRIPTION_ACTIVE, seq) &&
        this.lifecycleQueue.hasPendingForLane(PROXY_LANE_SUBSCRIPTION_ACTIVE)) {
        this.publish();
        return this.subscriptionTransitionOutcome(proxyTransitionDone(), true);
      }
      // STANDARD can also keep a verified route when only its policy
      // changed. A different node inventory retains the full recovery path.
      let reload: KernelReloadOutcome;
      const runtimeNow: ProxySnapshot = this.proxyManager.getSnapshot();
      if (subscriptionActivationUsesPoolSignatureGuard(runtimeNow.mode, runtimeNow.state) ||
        (runtimeNow.state === ProxyRuntimeState.RUNNING && runtimeNow.mode === ProxyMode.STANDARD &&
          this.proxyManager.hasAppliedNodePool())) {
        const applied: boolean = await this.proxyManager.notifyPoolChanged();
        reload = buildKernelReloadOutcome(applied, false);
      } else {
        reload = await this.applyKernelConfigChange();
      }
      if (reload.busy) {
        return this.subscriptionTransitionOutcome(proxyTransitionBusy(), false);
      }
      this.refreshProxyData();
      this.refreshGateView();
      this.publish();
      return this.subscriptionTransitionOutcome(
        reload.restarted ? proxyTransitionDone() : proxyTransitionFailed(''),
        reload.restarted);
    } catch (err) {
      CoreServices.logger.warn(TAG, 'activate subscription failed: ' + this.errText(err));
      this.refreshProxyData();
      this.publish();
      return this.subscriptionTransitionOutcome(proxyTransitionFailed(''), false);
    }
  }

  private subscriptionTransitionOutcome(result: ProxyTransitionResult,
    restarted: boolean): SubscriptionTransitionOutcome {
    const outcome: SubscriptionTransitionOutcome = {
      result: result,
      restarted: restarted
    };
    return outcome;
  }

  async deleteSubscription(id: string): Promise<void> {
    const subs: Subscriptions | null = this.subs;
    if (subs === null) {
      return;
    }
    await subs.remove(id);
    this.refreshProxyData();
    this.notifyPoolChangedSafe();
    this.refreshProxyData();
    this.toast('订阅已删除');
    this.publish();
  }

  /**
   * Stage-2 chained-pool toggle: persist the per-subscription membership,
   * refresh the mode-aware node/subscription projection and publish at once.
   *
   * Disabling the LAST enabled subscription fails closed inside ProxyManager
   * (`请至少启用 1 个订阅作为链式前置机场`); that concrete Chinese reason is
   * surfaced here instead of leaving the user with an unexplained empty pool.
   */
  async setSubscriptionEnabled(id: string, enabled: boolean): Promise<void> {
    let errorText: string = '';
    let failed: boolean = false;
    const completion: ProxyTransitionCompletion = await this.lifecycleQueue.enqueue(
      PROXY_LANE_SUBSCRIPTION_ENABLED + id, 'subscription-enabled',
      async (seq: number): Promise<ProxyTransitionResult> => {
        if (this.disposed) {
          return proxyTransitionDone();
        }
        if (this.proxyManager.isBusy()) {
          return proxyTransitionBusy();
        }
        try {
          const before: string = this.proxyManager.getSnapshot().lastError;
          await this.proxyManager.setSubscriptionEnabled(id, enabled);
          this.refreshProxyData();
          const after: string = this.proxyManager.getSnapshot().lastError;
          if (after.length > 0 && after !== before) {
            errorText = after;
          }
          this.publish();
          return proxyTransitionDone();
        } catch (err) {
          // Persist / pool rebuild failures must surface as a sanitized toast,
          // never as an unhandled rejection from the fire-and-forget wiring.
          CoreServices.logger.warn(TAG, 'setSubscriptionEnabled failed');
          failed = true;
          return proxyTransitionFailed('切换订阅状态失败，请重试');
        }
      });
    if (completion.result.outcome === ProxyTransitionOutcome.SUPERSEDED ||
      this.lifecycleQueue.isSupersededInLane(PROXY_LANE_SUBSCRIPTION_ENABLED + id,
        completion.seq)) {
      return;
    }
    const rejected: boolean = failed ||
      completion.result.outcome === ProxyTransitionOutcome.BUSY ||
      completion.result.outcome === ProxyTransitionOutcome.FAILED;
    if (completion.result.outcome === ProxyTransitionOutcome.BUSY) {
      this.toast('订阅状态切换繁忙，请稍后重试');
    } else if (rejected) {
      this.toast('切换订阅状态失败，请重试');
    } else if (errorText.length > 0) {
      this.toast(toUserFacingProxyError(errorText));
    }
    if (rejected) {
      // The host list is unchanged, but the sheet's one-way @Prop only fires
      // @Watch on a new array identity. Re-publish a fresh copy so the
      // optimistic pool flip reverts to host truth immediately.
      this.enabledSubscriptionIds = this.enabledSubscriptionIds.slice();
    }
    this.publish();
  }

  // --------------------------------------------------------------------------
  // network automation
  // --------------------------------------------------------------------------

  async saveNetworkAutomation(uiState: UiNetworkAutomationState): Promise<void> {
    if (this.disposed) { return; }
    const revision: number = ++this.automationSaveRevision;
    const draft: UiNetworkAutomationState = this.cloneAutomationState(uiState);
    const config: NetworkAutomationConfig = mapUiAutomationState(draft);
    draft.lastDecisionText = '正在保存网络规则…';
    draft.suppressedByManualOverride = false;
    this.automationDraft = draft;
    this.publish();
    try {
      await this.proxyManager.saveAutomationConfig(config);
    } catch (err) {
      if (this.disposed || revision !== this.automationSaveRevision) { return; }
      this.automationDraft = null;
      if (this.settings !== null) { this.automationConfig = this.settings.getCached().automation; }
      this.automationState = mapAutomationConfig(this.automationConfig, null);
      this.automationState.lastDecisionText = '网络规则保存失败，请重试';
      this.refreshProxyData();
      this.refreshGateView();
      this.toast('网络规则保存失败，请重试');
      this.publish();
      return;
    }
    if (this.disposed || revision !== this.automationSaveRevision) { return; }
    this.automationConfig = config;
    this.automationDraft = null;
    this.automationState = mapAutomationConfig(config, null);
    this.automationState.lastDecisionText = '正在应用网络规则…';
    this.manualDirectIntent = false;
    this.manualDirectNetworkKey = '';
    this.publish();
    await this.applySavedAutomation(revision);
  }

  /** Re-evaluate on every saved edit, including RUNNING to DIRECT and rule removal. */
  private async applySavedAutomation(revision: number): Promise<void> {
    const completion: ProxyTransitionCompletion = await this.lifecycleQueue.enqueue(
      PROXY_LANE_AUTOMATION, 'automation-save',
      async (seq: number): Promise<ProxyTransitionResult> => {
        if (this.disposed || revision !== this.automationSaveRevision) { return proxyTransitionDone(); }
        const decision: AutomationDecision = await this.proxyManager.applyAutomationNow(true);
        if (this.disposed || revision !== this.automationSaveRevision ||
          this.lifecycleQueue.isSupersededInLane(PROXY_LANE_AUTOMATION, seq)) { return proxyTransitionDone(); }
        this.networkEnv = mapNetworkEnvironment(this.proxyManager.getCurrentNetwork());
        this.refreshProxyData();
        this.syncProxyRequirementFromRuntime();
        // A disabled policy or KEEP falls back to the saved protected mode.
        // A deferred handoff will rerun the newest policy when its owner exits.
        if (decision.action === NetworkAutoAction.KEEP && !decision.holdDirect &&
          !this.proxyManager.isAutomationPending() && this.networkEnv.online && this.proxyRequired &&
          this.proxyManager.getSnapshot().state === ProxyRuntimeState.IDLE) {
          const outcome: EnableTransitionOutcome = await this.enableKernelWithRecovery(false);
          if (outcome.busy) { return proxyTransitionBusy(); }
        }
        return proxyTransitionDone();
      });
    if (this.disposed || revision !== this.automationSaveRevision ||
      this.lifecycleQueue.isSupersededInLane(PROXY_LANE_AUTOMATION, completion.seq)) { return; }
    this.networkEnv = mapNetworkEnvironment(this.proxyManager.getCurrentNetwork());
    this.refreshProxyData();
    this.syncProxyRequirementFromRuntime();
    this.automationState = mapAutomationConfig(this.automationConfig, this.proxyManager.getLastAutomationDecision());
    if (completion.result.outcome === ProxyTransitionOutcome.FAILED ||
      this.proxyManager.getSnapshot().state === ProxyRuntimeState.ERROR) {
      this.automationState.lastDecisionText = '规则已保存，出口切换失败，请重试';
      this.toast(this.automationState.lastDecisionText);
    } else if (this.proxyManager.isAutomationPending() || completion.result.outcome === ProxyTransitionOutcome.BUSY) {
      this.automationState.lastDecisionText = '规则已保存，等待当前操作完成';
    }
    this.refreshGateView();
    this.publish();
  }

  private cloneAutomationState(state: UiNetworkAutomationState): UiNetworkAutomationState {
    const rules: Array<UiWifiSsidRule> = [];
    for (let i = 0; i < state.ssidRules.length; i++) {
      const rule: UiWifiSsidRule = state.ssidRules[i];
      const copy: UiWifiSsidRule = {
        id: rule.id,
        pattern: rule.pattern,
        matchMode: rule.matchMode,
        action: rule.action,
        enabled: rule.enabled,
        note: rule.note
      };
      rules.push(copy);
    }
    const copy: UiNetworkAutomationState = {
      enabled: state.enabled,
      respectManualOverrideUntilNetworkChanges: state.respectManualOverrideUntilNetworkChanges,
      cellularAction: state.cellularAction,
      defaultWifiAction: state.defaultWifiAction,
      ethernetAction: state.ethernetAction,
      offlineAction: state.offlineAction,
      ssidRules: rules,
      lastDecisionText: state.lastDecisionText,
      suppressedByManualOverride: state.suppressedByManualOverride
    };
    return copy;
  }

  async setAutomationEnabled(enabled: boolean): Promise<void> {
    const next: UiNetworkAutomationState = this.cloneAutomationState(this.automationDraft ?? this.automationState);
    next.enabled = enabled;
    // Pending edits compose on the draft while the committed policy stays unchanged.
    await this.saveNetworkAutomation(next);
  }
  async setManualOverride(enabled: boolean): Promise<void> {
    const next: UiNetworkAutomationState = this.cloneAutomationState(this.automationDraft ?? this.automationState);
    next.respectManualOverrideUntilNetworkChanges = enabled;
    await this.saveNetworkAutomation(next);
  }

  private parseUiAction(raw: string): UiNetworkAutoAction {
    if (raw === 'disable_proxy') {
      return 'disable_proxy';
    }
    if (raw === 'enable_standard') {
      return 'enable_standard';
    }
    if (raw === 'enable_chained') {
      return 'enable_chained';
    }
    return 'keep';
  }

  async setAutomationBaseAction(transport: string, action: string): Promise<void> {
    const next: UiNetworkAutomationState = this.cloneAutomationState(this.automationDraft ?? this.automationState);
    const parsed: UiNetworkAutoAction = this.parseUiAction(action);
    if (transport === 'cellular') {
      next.cellularAction = parsed;
    } else if (transport === 'wifi') {
      next.defaultWifiAction = parsed;
    } else if (transport === 'ethernet') {
      next.ethernetAction = parsed;
    } else if (transport === 'offline') {
      next.offlineAction = parsed;
    }
    await this.saveNetworkAutomation(next);
  }

  async upsertSsidRule(rule: UiWifiSsidRule): Promise<void> {
    const next: UiNetworkAutomationState = this.cloneAutomationState(this.automationDraft ?? this.automationState);
    let replaced: boolean = false;
    for (let i = 0; i < next.ssidRules.length; i++) {
      if (next.ssidRules[i].id === rule.id) {
        next.ssidRules[i] = rule;
        replaced = true;
        break;
      }
    }
    if (!replaced) {
      next.ssidRules.push(rule);
    }
    await this.saveNetworkAutomation(next);
  }

  async toggleSsidRule(ruleId: string, enabled: boolean): Promise<void> {
    const next: UiNetworkAutomationState = this.cloneAutomationState(this.automationDraft ?? this.automationState);
    for (let i = 0; i < next.ssidRules.length; i++) {
      if (next.ssidRules[i].id === ruleId) {
        next.ssidRules[i].enabled = enabled;
        break;
      }
    }
    await this.saveNetworkAutomation(next);
  }

  async deleteSsidRule(ruleId: string): Promise<void> {
    const next: UiNetworkAutomationState = this.cloneAutomationState(this.automationDraft ?? this.automationState);
    const kept: Array<UiWifiSsidRule> = [];
    for (let i = 0; i < next.ssidRules.length; i++) {
      if (next.ssidRules[i].id !== ruleId) {
        kept.push(next.ssidRules[i]);
      }
    }
    next.ssidRules = kept;
    await this.saveNetworkAutomation(next);
  }

  async runAutomationNow(): Promise<void> {
    if (this.disposed) { return; }
    if (this.automationDraft !== null) {
      this.toast('正在保存网络规则，完成后将自动应用');
      return;
    }
    let decisionText: string = '';
    const completion: ProxyTransitionCompletion = await this.lifecycleQueue.enqueue(
      PROXY_LANE_AUTOMATION, 'automation-now',
      async (seq: number): Promise<ProxyTransitionResult> => {
        if (this.disposed) {
          return proxyTransitionDone();
        }
        if (this.proxyManager.isBusy()) {
          return proxyTransitionBusy();
        }
        try {
          const decision: AutomationDecision =
            await this.proxyManager.applyAutomationNow();
          decisionText = this.proxyManager.isAutomationPending()
            ? '等待当前网络操作完成' : formatDecisionText(decision);
        } catch (err) {
          CoreServices.logger.warn(TAG, 'automation apply failed: ' + this.errText(err));
          return proxyTransitionFailed(redactSensitiveText(this.errText(err)));
        }
        this.networkEnv = mapNetworkEnvironment(this.proxyManager.getCurrentNetwork());
        this.automationState =
          mapAutomationConfig(this.automationConfig, this.proxyManager.getLastAutomationDecision());
        this.refreshProxyData();
        this.syncProxyRequirementFromRuntime();
        this.refreshGateView();
        this.publish();
        return proxyTransitionDone();
      });
    if (this.disposed) { return; }
    if (completion.result.outcome === ProxyTransitionOutcome.COMPLETED &&
      !this.lifecycleQueue.isSupersededInLane(PROXY_LANE_AUTOMATION, completion.seq)) {
      this.toast(this.proxyManager.getSnapshot().state === ProxyRuntimeState.ERROR
        ? '网络规则执行失败，请检查代理连接' : decisionText);
    } else if (completion.result.outcome === ProxyTransitionOutcome.FAILED &&
      !this.lifecycleQueue.isSupersededInLane(PROXY_LANE_AUTOMATION, completion.seq)) {
      this.toast('网络规则执行失败，请重试');
    } else if (completion.result.outcome === ProxyTransitionOutcome.BUSY &&
      !this.lifecycleQueue.isSupersededInLane(PROXY_LANE_AUTOMATION, completion.seq)) {
      this.toast('代理切换繁忙，请稍后重试');
    }
    this.publish();
  }

  // --------------------------------------------------------------------------
  // chained proxy
  // --------------------------------------------------------------------------

  private cloneChainConfig(config: ChainAdvancedConfig): ChainAdvancedConfig {
    const landing: LandingExitConfig = {
      enabled: config.landing.enabled,
      name: config.landing.name,
      protocol: config.landing.protocol,
      tls: config.landing.tls === true,
      server: config.landing.server,
      port: config.landing.port,
      username: config.landing.username,
      passwordEncrypted: config.landing.passwordEncrypted,
      uuidOrSecretEncrypted: config.landing.uuidOrSecretEncrypted,
      sni: config.landing.sni,
      skipCertVerify: config.landing.skipCertVerify
    };
    const copy: ChainAdvancedConfig = {
      enabled: config.enabled,
      transitMode: config.transitMode,
      pinnedTransitNode: config.pinnedTransitNode,
      landing: landing,
      probeTransitSeparately: config.probeTransitSeparately,
      consecutiveFailThreshold: config.consecutiveFailThreshold,
      switchCooldownSeconds: config.switchCooldownSeconds,
      fallbackPoolSize: config.fallbackPoolSize,
      maxSlotsPerSharedHost: config.maxSlotsPerSharedHost,
      strictProtocolGate: config.strictProtocolGate,
      rejectOverseasQuic: config.rejectOverseasQuic,
      bypassAirportDomains: config.bypassAirportDomains
    };
    return copy;
  }

  /** Draft-only update (Save persists); keeps the UI editor responsive. */
  updateChainConfigDraft(config: ChainAdvancedConfig): void {
    this.chainConfig = this.cloneChainConfig(config);
    if (this.settings !== null) { this.chainConfig.enabled = this.settings.getCached().chainAdvanced.enabled; }
    this.chainError = '';
    this.publish();
  }

  updateFilterConfigDraft(config: NodeFilterConfig): void {
    // P2-APP-2: draft only. The committed `filterConfig` (which feeds the
    // chain pool and screening) changes ONLY through saveFilterConfig().
    this.filterDraft = this.cloneFilterConfig(config);
    if (this.screeningReport || this.screeningActive) {
      this.screeningToken?.cancel();
      this.cancelScreeningProbes();
      this.clearScreeningReport();
    }
    this.publish();
  }

  /**
   * Iter 51: update ONE optional screening/rules toggle on the draft. The
   * SmartFilterPanel calls this for multi-verify / scoring / advanced rules;
   * persistence still happens through saveFilterConfig() (保存偏好), exactly
   * like every other draft field.
   */
  updateFilterToggle(key: string, enabled: boolean): void {
    const next: NodeFilterConfig = this.cloneFilterConfig(this.filterDraft);
    if (key === 'enableMultiVerify') {
      next.enableMultiVerify = enabled;
    } else if (key === 'enableScoring') {
      next.enableScoring = enabled;
    } else if (key === 'enableAdvancedRules') {
      next.enableAdvancedRules = enabled;
    } else {
      return;
    }
    this.filterDraft = next;
    this.screeningToken?.cancel();
    this.cancelScreeningProbes();
    if (this.screeningReport) { this.clearScreeningReport(); }
    this.publish();
  }

  /**
   * Iter 51: the auto-silent-screen switch is a live runtime policy, not just
   * a draft field. Apply it to the manager IMMEDIATELY and persist it, so a
   * toggle takes effect on the very next sticky tick instead of waiting for
   * 保存偏好. The kernel is untouched (zero disconnect).
   */
  async setAutoSilentScreenEnabled(enabled: boolean): Promise<void> {
    if (this.disposed || this.filterSaving) { return; }
    const committed: NodeFilterConfig = this.cloneFilterConfig(this.filterConfig);
    committed.autoSilentScreen = enabled;
    this.filterSaving = true;
    this.filterError = '';
    this.publish();
    try {
      await CoreServices.prefs.putStringDurable(FILTER_CONFIG_JSON, JSON.stringify(committed));
      if (this.disposed) { return; }
      this.filterConfig = committed;
      const draft: NodeFilterConfig = this.cloneFilterConfig(this.filterDraft);
      draft.autoSilentScreen = enabled;
      this.filterDraft = draft;
      this.syncSilentScreenPolicy(committed);
    } catch (err) {
      this.filterError = '自动补池设置未保存，请重试';
      this.toast(this.filterError);
    } finally {
      this.filterSaving = false;
      if (!this.disposed) { this.publish(); }
    }
  }

  /** Persist only the available-node target, then apply it without a kernel restart. */
  async setMinAliveThreshold(value: number): Promise<void> {
    if (this.disposed || this.filterSaving) {
      return;
    }
    const target: number = this.clampMinAliveThreshold(value);
    const committed: NodeFilterConfig = this.cloneFilterConfig(this.filterConfig);
    committed.minAliveThreshold = target;
    this.filterSaving = true;
    this.filterError = '';
    this.publish();
    try {
      await CoreServices.prefs.putStringDurable(FILTER_CONFIG_JSON, JSON.stringify(committed));
      if (this.disposed) { return; }
      this.filterConfig = committed;
      const draft: NodeFilterConfig = this.cloneFilterConfig(this.filterDraft);
      draft.minAliveThreshold = target;
      this.filterDraft = draft;
      this.syncSilentScreenPolicy(committed);
      this.toast('已保存：目标 ' + target.toString() + ' 个可用节点');
    } catch (err) {
      if (this.disposed) { return; }
      this.filterError = '可用节点数量保存失败，请重试';
      this.toast(this.filterError);
      CoreServices.logger.warn(TAG, 'persist pool target failed');
    } finally {
      this.filterSaving = false;
      if (!this.disposed) { this.publish(); }
    }
  }

  /** Save scoring independently, preserving unrelated filter drafts and the live route. */
  async setAutoSelectScoreWeights(weights: AutoSelectScoreWeights): Promise<void> {
    if (this.disposed || this.filterSaving) {
      return;
    }
    if (!hasAutoSelectScoreWeight(weights)) {
      this.filterError = '至少保留一项大于 0 的权重';
      this.publish();
      return;
    }
    const normalized: AutoSelectScoreWeights = normalizeAutoSelectScoreWeights(weights);
    const committed: NodeFilterConfig = this.cloneFilterConfig(this.filterConfig);
    committed.autoSelectWeights = normalized;
    this.filterSaving = true;
    this.filterError = '';
    this.publish();
    try {
      await CoreServices.prefs.putStringDurable(FILTER_CONFIG_JSON, JSON.stringify(committed));
      if (this.disposed) { return; }
      this.filterConfig = committed;
      const draft: NodeFilterConfig = this.cloneFilterConfig(this.filterDraft);
      draft.autoSelectWeights = normalizeAutoSelectScoreWeights(normalized);
      this.filterDraft = draft;
      this.proxyManager.setAutoSelectScoreWeights(normalized);
      this.toast('自动选优评分权重已保存');
    } catch (err) {
      if (this.disposed) { return; }
      this.filterError = '评分权重保存失败，请重试';
      this.toast(this.filterError);
      CoreServices.logger.warn(TAG, 'persist auto-select weights failed');
    } finally {
      this.filterSaving = false;
      if (!this.disposed) { this.publish(); }
    }
  }

  async setChainEnabled(enabled: boolean): Promise<void> {
    // A toggle must never persist unsubmitted credentials or abandon a
    // previously saved route just because another edit is incomplete.
    const next: ChainAdvancedConfig = this.cloneChainConfig(this.settings?.getCached().chainAdvanced ?? this.chainConfig);
    next.enabled = enabled;
    await this.saveChainConfig(next, '');
  }

  /**
   * Persist the chain config. A non-empty plaintext secret (or a draft field
   * that is not yet a HUKS envelope) is encrypted via the vault first; cipher
   * payloads are never logged. Applies the mode switch and restarts/recover
   * the kernel through the serialized lifecycle queue.
   */
  private fixedTransitIssue(next: ChainAdvancedConfig): string {
    if (!next.enabled || next.transitMode !== TransitSelectionMode.SINGLE_NODE) { return ''; }
    const pin: string = next.pinnedTransitNode.trim();
    if (!pin) { return '请选择固定中转节点'; }
    const nodes: Array<ProxyNode> = this.subs !== null
      ? this.subs.getEnabledLoadedNodes() : this.proxyManager.getLoadedNodes();
    const chosen: ProxyNode | undefined = nodes.find((node: ProxyNode): boolean => node.name === pin);
    if (!chosen) { return '固定中转不在已启用的订阅中，请重新选择'; }
    if (next.strictProtocolGate && !passesProtocolGate(chosen.lines)) { return '当前节点不符合严格协议要求，请更换中转'; }
    if (this.filterConfig.nativeOnly && applyStaticFilters([copyProxyNode(chosen)], this.filterConfig).kept.length === 0) {
      return '固定中转与筛选偏好冲突，请调整选择';
    }
    next.pinnedTransitNode = pin;
    return '';
  }

  async saveChainConfig(config: ChainAdvancedConfig, newPlainSecret: string): Promise<void> {
    if (this.disposed) { return; }
    if (this.settings === null) {
      this.chainError = '保存失败：链式配置存储尚未就绪，请重试';
      this.toast(this.chainError);
      this.publish();
      return;
    }
    const next: ChainAdvancedConfig = this.cloneChainConfig(config);
    // Landing HTTP credentials are routinely copy-pasted with a trailing
    // space/newline. Trim ONCE here so the persisted config, the mihomo
    // basic-auth header and buildChainInjection() all see the exact same
    // username; the secret itself is never trimmed (spaces are legal).
    next.landing.username = normalizeLandingUsername(next.landing.username);
    // P2-APP-3: an enabled chain with an incomplete landing endpoint can
    // never boot; reject the save instead of persisting a config that the
    // fail-closed injection gate will refuse later.
    if (!chainLandingComplete(next)) {
      this.chainError = '请填写有效的落地服务器和端口';
      this.toast(this.chainError);
      this.publish();
      return;
    }
    const transitIssue: string = this.fixedTransitIssue(next);
    if (transitIssue.length > 0) {
      this.chainError = transitIssue;
      this.toast(this.chainError);
      this.publish();
      return;
    }
    // Only project a pending state until the encrypted configuration
    // reaches storage. Never start a standby probe for an unsaved draft.
    this.cancelDirectPrewarm();
    const beforeEdit: ChainAdvancedConfig = this.chainConfig;
    const requestSeq: number = ++this.chainSaveRequestSeq;
    this.chainSaving = true;
    this.chainError = '';
    this.publish();
    let notice: string = '';
    const completion: ProxyTransitionCompletion = await this.lifecycleQueue.enqueue(
      PROXY_LANE_CHAIN, 'chain-config',
      async (seq: number): Promise<ProxyTransitionResult> => {
        const outcome: ChainConfigTransitionOutcome =
          await this.runChainConfigTransition(next, newPlainSecret, seq, beforeEdit);
        notice = outcome.notice;
        return outcome.result;
      });
    if (this.disposed || requestSeq !== this.chainSaveRequestSeq) {
      return;
    }
    this.chainSaving = false;
    if (completion.result.outcome === ProxyTransitionOutcome.FAILED) {
      this.chainError = notice.length > 0 ? notice : '保存失败，请重试';
      this.toast(this.chainError);
    } else if (completion.result.outcome !== ProxyTransitionOutcome.SUPERSEDED && notice.length > 0) {
      this.toast(notice);
    }
    if (this.initialized && this.pageVisible && this.proxySnapshot.state === ProxyRuntimeState.IDLE) {
      this.scheduleDirectPrewarm(DIRECT_PREWARM_TRANSITION_DELAY_MS);
    }
    this.publish();
  }

  /** One serialized chain-config persist + mode-switch + kernel-apply pass. */
  private async runChainConfigTransition(draft: ChainAdvancedConfig,
    newPlainSecret: string, seq: number, beforeEdit: ChainAdvancedConfig): Promise<ChainConfigTransitionOutcome> {
    const settings: ProxySettingsStore | null = this.settings;
    if (this.disposed) {
      return this.chainTransitionOutcome(proxyTransitionDone(), '');
    }
    if (settings === null) {
      const message: string = '保存失败：链式配置存储尚未就绪，请重试';
      return this.chainTransitionOutcome(proxyTransitionFailed(message), message);
    }
    // Encrypt a private copy. A failed flush or a later edit must leave
    // the visible, retryable draft intact.
    const next: ChainAdvancedConfig = this.cloneChainConfig(draft);
    // Capture the kernel baseline BEFORE persisting: a manager-internal boot
    // that reaches RUNNING during the disk write must not retroactively make
    // this save look like a no-op (that would leave the old config live).
    const appliedSignatureBefore: string = this.appliedChainConfigSignature;
    const savedBefore: string = JSON.stringify(settings.getCached().chainAdvanced);
    try {
      // Shared save plan (pure): an explicitly entered secret is ALWAYS
      // re-encrypted into the protocol-appropriate field; an untouched edit
      // (empty newPlainSecret) preserves the existing HUKS envelope 100%
      // intact. Field mapping is identical to buildChainInjection().
      const secretPlan: ChainSecretSavePlan = planChainSecretSave(next.landing.protocol,
        newPlainSecret, next.landing.passwordEncrypted,
        next.landing.uuidOrSecretEncrypted, HUKS_PAYLOAD_PREFIX);
      if (secretPlan.plaintextToEncrypt.length > 0) {
        const cipher: string = await CoreServices.vault.encryptString(secretPlan.plaintextToEncrypt);
        if (secretPlan.targetField === ChainSecretField.UUID) {
          next.landing.uuidOrSecretEncrypted = cipher;
          // The draft may have mirrored plaintext into the unused field.
          next.landing.passwordEncrypted = '';
        } else {
          next.landing.passwordEncrypted = cipher;
          next.landing.uuidOrSecretEncrypted = '';
        }
      } else if (secretPlan.clearUnusedPlaintextField) {
        // Preserve the active HUKS envelope byte-for-byte, but never persist
        // a plaintext secret in the field the active protocol does not read.
        if (secretPlan.targetField === ChainSecretField.UUID) {
          next.landing.passwordEncrypted = '';
        } else {
          next.landing.uuidOrSecretEncrypted = '';
        }
      }
      const issue: string = this.fixedTransitIssue(next);
      if (this.chainSaveObsolete(seq)) { return this.chainTransitionOutcome(proxyTransitionDone(), ''); }
      if (issue.length > 0) { return this.chainTransitionOutcome(proxyTransitionFailed(issue), issue); }
      await settings.saveChainAdvanced(next);
    } catch (err) {
      const message: string = '保存失败：' + this.chainFailureReason(err instanceof Error ? err.message : '', '请重试');
      return this.chainTransitionOutcome(proxyTransitionFailed(message), message);
    }
    if (this.chainSaveObsolete(seq)) {
      return this.chainTransitionOutcome(proxyTransitionDone(), '');
    }
    if (savedBefore !== JSON.stringify(next)) {
      this.proxyManager.invalidateStandbyChain();
    }
    if (this.chainConfig === beforeEdit) {
      this.chainConfig = this.cloneChainConfig(next);
    } else {
      const newer: ChainAdvancedConfig = this.cloneChainConfig(this.chainConfig);
      newer.enabled = next.enabled;
      this.chainConfig = newer;
    }
    // Editing the next launch's topology must not turn an intentional DIRECT
    // session into a remembered proxy-on choice, even on the next cold start.
    if (!this.chainApplyDeferred(this.proxyManager.getSnapshot())) {
      await this.persistLastProxyMode(lastProxyModeForChainEnabled(next.enabled));
    }
    let outcome: ChainConfigTransitionOutcome;
    try {
      outcome = await this.applySavedChain(next, appliedSignatureBefore, seq);
    } catch (err) {
      const reason: string = err instanceof Error ? err.message : this.proxyManager.getSnapshot().lastError;
      outcome = this.chainApplyFailure(this.chainFailureReason(reason, '请检查落地配置后重试'));
    }
    if (!this.chainSaveObsolete(seq)) {
      this.refreshProxyData();
      this.refreshGateView();
    }
    return outcome;
  }

  private chainSaveObsolete(seq: number): boolean {
    return this.disposed || this.lifecycleQueue.isSupersededInLane(PROXY_LANE_CHAIN, seq);
  }

  private chainApplyDeferred(snapshot: ProxySnapshot): boolean {
    return !this.proxyRequired || this.manualDirectIntent ||
      (snapshot.state === ProxyRuntimeState.IDLE && snapshot.mode === ProxyMode.DIRECT);
  }

  private hasChainInputNodes(): boolean {
    if (this.proxyManager.getLoadedNodes().length > 0) {
      return true;
    }
    // The current mode's pool can be cold or filtered. A known subscription
    // with nodes must still reach normal mode-specific admission checks.
    const records: Array<SubscriptionRecord> = this.subs !== null ? this.subs.list() : this.subscriptions;
    return records.some((record: SubscriptionRecord): boolean => record.nodeCount > 0);
  }

  private async applySavedChain(next: ChainAdvancedConfig, appliedSignatureBefore: string,
    seq: number): Promise<ChainConfigTransitionOutcome> {
    const deadline: number = Date.now() + CHAIN_APPLY_WAIT_MS;
    const nextMode: ProxyMode = next.enabled ? ProxyMode.CHAINED : ProxyMode.STANDARD;
    const unchanged: boolean = JSON.stringify(next) === appliedSignatureBefore;
    // Retry only the live operation. Never encrypt or persist the same draft
    // again when a probe acquires the manager during the disk write.
    while (!this.chainSaveObsolete(seq)) {
      const before: ProxySnapshot = this.proxyManager.getSnapshot();
      if (!this.hasChainInputNodes()) {
        return this.chainTransitionOutcome(proxyTransitionDone(), '链式配置已保存，请先添加订阅节点');
      }
      if (this.chainApplyDeferred(before)) {
        return this.chainTransitionOutcome(proxyTransitionDone(), '链式配置已保存，开启代理后生效');
      }
      if (!this.proxyManager.isBusy()) {
        const previousMode: ProxyMode = before.mode;
        await this.proxyManager.setMode(nextMode);
        if (this.chainSaveObsolete(seq)) {
          break;
        }
        const after: ProxySnapshot = this.proxyManager.getSnapshot();
        if (!this.proxyRequired || this.manualDirectIntent) {
          return this.chainTransitionOutcome(proxyTransitionDone(), '链式配置已保存，开启代理后生效');
        }
        // A mode switch restarts internally. Only reload a changed same-mode
        // config, or recover a stopped/failed required kernel.
        const switchError: string = after.lastError;
        const needsReload: boolean = after.state !== ProxyRuntimeState.RUNNING ||
          (previousMode === nextMode && !unchanged);
        const reload: KernelReloadOutcome = needsReload ? await this.applyKernelConfigChange()
          : buildKernelReloadOutcome(true, false);
        if (this.chainSaveObsolete(seq)) {
          break;
        }
        const live: ProxySnapshot = this.proxyManager.getSnapshot();
        if (!this.proxyRequired || this.manualDirectIntent) {
          return this.chainTransitionOutcome(proxyTransitionDone(), '链式配置已保存，开启代理后生效');
        }
        if (reload.restarted && live.state === ProxyRuntimeState.RUNNING && live.mode === nextMode) {
          return this.chainTransitionOutcome(proxyTransitionDone(), '链式配置已保存');
        }
        const refused: boolean = live.mode !== nextMode && this.proxyManager.isBusy();
        if (!reload.busy && !refused) {
          const reason: string = live.lastError.trim().length > 0 ? live.lastError : switchError;
          return this.chainApplyFailure(this.chainFailureReason(reason,
            live.mode !== nextMode ? '代理模式未切换，请重试' : '内核启动失败，请检查落地配置'));
        }
      }
      const remaining: number = deadline - Date.now();
      if (remaining <= 0) {
        return this.chainTransitionOutcome(proxyTransitionBusy(), '链式配置已保存，代理正忙，请稍后重新保存以应用');
      }
      await this.pauseProxyTransition(Math.min(CHAIN_APPLY_POLL_MS, remaining));
    }
    return this.chainTransitionOutcome(proxyTransitionDone(), '');
  }

  private chainFailureReason(raw: string, fallback: string): string {
    const reason: string = redactSensitiveText(raw).replace(/\s+/g, ' ').trim();
    return reason.length > 0 ? reason.slice(0, 96) : fallback;
  }

  private chainApplyFailure(reason: string): ChainConfigTransitionOutcome {
    const message: string = '链式配置已保存，应用失败：' + reason;
    return this.chainTransitionOutcome(proxyTransitionFailed(message), message);
  }

  private chainTransitionOutcome(result: ProxyTransitionResult, notice: string): ChainConfigTransitionOutcome {
    const outcome: ChainConfigTransitionOutcome = { result: result, notice: notice };
    return outcome;
  }

  async runHopAttributionProbe(): Promise<void> {
    if (this.disposed) { return; }
    if (this.proxyManager.getSnapshot().state !== ProxyRuntimeState.RUNNING) {
      this.toast('请先开启代理再诊断链路');
      return;
    }
    const probe: HopProbeContext = this.proxyManager.beginHopAttributionProbe();
    const valid = (): boolean => !this.disposed && this.proxyManager.isHopProbeCurrent(probe);
    if (!valid()) {
      this.toast('出口尚未验证，请在连接稳定后重试');
      return;
    }
    try {
      let result: HopAttributionResult;
      if (probe.mode === ProxyMode.STANDARD) {
        // A single-hop route has no separate transit or additional overhead.
        const delay: number = await this.proxyManager.measureHop(probe, probe.activeNode);
        result = {
          status: delay > 0 ? HopAttributionStatus.OK :
            (delay === PROBE_OFFLINE ? HopAttributionStatus.OFFLINE : HopAttributionStatus.TRANSIENT),
          chainDelayMs: delay,
          frontDelayMs: 0,
          overheadMs: 0,
          activeChainName: probe.activeNode,
          activeFrontName: '',
          checkedAt: Date.now()
        };
      } else {
        result = await attributeChainHealth(probe.activeNode, probe.frontNode,
          async (name: string): Promise<number> => {
            if (!valid()) { return PROBE_OFFLINE; }
            return this.proxyManager.measureHop(probe, name);
          });
      }
      if (!valid()) { return; }
      this.proxyManager.applyExternalAttribution(result, probe);
      this.proxySnapshot = this.withActiveSubscription(this.proxyManager.getSnapshot());
      this.publish();
    } catch (err) {
      if (valid()) { this.toast('链路检测失败，请稍后重试'); }
    }
  }

  // --------------------------------------------------------------------------
  // smart screening
  // --------------------------------------------------------------------------

  /**
   * Iter 51: the currently known-alive pool rows (positive measured delay).
   * Passed to ScreeningPipeline as `previousVetted` so a sweep that finds no
   * qualified node preserves the existing list instead of wiping it.
   */
  private collectPreviouslyVettedNodes(): Array<ProxyNode> {
    const out: Array<ProxyNode> = [];
    for (let i = 0; i < this.nodes.length; i++) {
      const node: ProxyNode = this.nodes[i];
      if (node.delayMs > 0) {
        out.push(copyProxyNode(node));
      }
    }
    return out;
  }

  /**
   * P1-APP-2: map live chain targets onto typed screening candidates.
   * Each candidate keeps its backing pool node's metadata (type / region /
   * airport) while carrying the chain name the kernel actually selects.
   * Targets without a backing pool node are dropped (fail closed).
   */
  private buildChainedScreeningInputs(targets: Array<string>): Array<ProxyNode> {
    const indexes = buildNodeLookupIndexes(this.proxyManager.getLoadedNodes());
    const out: Array<ProxyNode> = [];
    for (let i = 0; i < targets.length; i++) {
      const front: ProxyNode | undefined = resolveFrontNodeForCandidate(targets[i],
        indexes.byName, indexes.byAirportLabel, indexes.byLabel);
      if (front === undefined) {
        continue;
      }
      const candidate: ProxyNode = copyProxyNode(front);
      candidate.name = targets[i];
      candidate.delayMs = 0;
      candidate.alive = false;
      out.push(candidate);
    }
    return out;
  }

  private clearScreeningPublishTimer(): void {
    if (this.screeningPublishTimerId !== -1) {
      clearTimeout(this.screeningPublishTimerId);
      this.screeningPublishTimerId = -1;
    }
  }

  private updateScreeningProgress(progress: ScreeningProgress): void {
    const phaseChanged: boolean = progress.phase !== this.screeningProgress.phase;
    this.screeningProgress = progress;
    // SCREEN and PLANNING only emit start and result. Their final filtered count
    // can be smaller than the input total, so keep both updates immediate.
    const probing: boolean = progress.phase === ScreeningPhase.NETWORK || progress.phase === ScreeningPhase.VERIFY;
    if (phaseChanged || !probing || (progress.total > 0 && progress.completed >= progress.total)) {
      this.clearScreeningPublishTimer();
      this.publish();
      return;
    }
    // Keep the latest counters live without restarting the window on every probe.
    if (this.screeningPublishTimerId === -1) {
      this.screeningPublishTimerId = setTimeout((): void => {
        this.screeningPublishTimerId = -1;
        if (!this.disposed && this.screeningActive && this.snapshot.screeningProgress !== this.screeningProgress) {
          this.publish();
        }
      }, SCREENING_PUBLISH_INTERVAL_MS);
    }
  }

  private setScreeningError(message: string): void {
    this.filterError = message;
    this.screeningProgress = {
      phase: ScreeningPhase.ERROR,
      completed: this.screeningProgress.completed,
      total: this.screeningProgress.total,
      qualifiedCount: this.screeningProgress.qualifiedCount,
      message: message
    };
    // The enclosing finally publishes the error together with screeningActive=false.
  }

  async startSmartScreening(overrideConfig?: NodeFilterConfig): Promise<void> {
    if (this.disposed || this.pageVisible === false || this.screeningActive || this.autoSelecting || this.batchTesting ||
      this.proxyManager.isAutoSelecting() || this.filterSaving || this.applyingScreeningResult) { return; }
    const effectiveConfig: NodeFilterConfig = this.cloneFilterConfig(overrideConfig ?? this.filterDraft);
    effectiveConfig.autoSilentScreen = effectiveConfig.autoSilentScreen !== false;
    effectiveConfig.minAliveThreshold = this.clampMinAliveThreshold(effectiveConfig.minAliveThreshold);
    effectiveConfig.enableMultiVerify = effectiveConfig.enableMultiVerify === true;
    effectiveConfig.enableScoring = effectiveConfig.enableScoring === true;
    effectiveConfig.enableAdvancedRules = effectiveConfig.enableAdvancedRules === true;
    const token: CancellationToken = new CancellationToken();
    const pendingProbes: Set<() => void> = new Set<() => void>();
    this.cancelDirectPrewarm();
    this.screeningToken = token;
    this.screeningProbeCancels = pendingProbes;
    this.screeningActive = true;
    this.clearScreeningReport();
    this.filterError = '';
    this.screeningProgress = { phase: ScreeningPhase.SCREEN, completed: 0, total: 0, qualifiedCount: 0,
      message: '正在准备测速…' };
    this.publish();
    const owns = (): boolean => !this.disposed && this.pageVisible !== false && this.screeningToken === token &&
      !token.isCancelled();
    try {
      if (!await this.ensureProbeAdmission('代理正在切换，请稍后重试') || !owns()) {
        if (owns()) { this.screeningProgress = buildIdleScreeningProgress(); }
        return;
      }
      const key: string = this.proxyManager.screeningRunKey();
      const source: string = this.proxyManager.screeningSourceKey();
      const chained: boolean = this.proxyManager.screeningMode() === ProxyMode.CHAINED;
      const current = (): boolean => {
        if (!owns()) { return false; }
        if (!key || !source || key !== this.proxyManager.screeningRunKey()) {
          token.cancel();
          return false;
        }
        return true;
      };
      const previous: Array<ProxyNode> = this.collectPreviouslyVettedNodes();
      let inputs: Array<ProxyNode> = [];
      if (chained) {
        const targets: Array<string> = await this.proxyManager.getProbeTargets(true);
        if (!current()) { return; }
        inputs = this.buildChainedScreeningInputs(targets);
      } else {
        inputs = this.proxyManager.getLoadedNodes().map((node: ProxyNode): ProxyNode => copyProxyNode(node));
      }
      if (!current()) { return; }
      if (inputs.length === 0) {
        this.screeningProgress = buildIdleScreeningProgress();
        this.filterError = chained ? '暂无可测速的完整链路' : '请先导入可用订阅';
        return;
      }
      const measured: Map<string, number> = new Map<string, number>();
      const pipeline: ScreeningPipeline = new ScreeningPipeline(effectiveConfig,
        async (name: string, url: string, timeoutMs: number): Promise<number> => {
          if (!current()) { return PROBE_OFFLINE; }
          const delay: number = await this.proxyManager.probeDelay(name, url, timeoutMs, false, pendingProbes);
          if (!current()) { return PROBE_OFFLINE; }
          if (delay !== PROBE_OFFLINE && (delay > 0 || !measured.has(name))) { measured.set(name, delay); }
          return delay;
        }, token, undefined, undefined, (progress: ScreeningProgress): void => {
          if (!current()) { return; }
          this.updateScreeningProgress(progress);
        }, Math.max(SCREENING_SLOTS, this.clampMinAliveThreshold(effectiveConfig.minAliveThreshold)),
        DEFAULT_CONCURRENCY, PRIMARY_PROBE_URL);
      const report: ScreeningReport = await pipeline.run(inputs, previous);
      if (!current() || report.cancelled || source !== this.proxyManager.screeningSourceKey()) {
        token.cancel();
        return;
      }
      for (const verdict of report.evaluated) {
        measured.set(verdict.node.name, Math.max(1, verdict.node.delayMs));
      }
      if (!report.preservedPrevious && !this.proxyManager.commitScreeningMeasurements(key, measured)) {
        token.cancel();
        return;
      }
      this.refreshProxyData();
      this.screeningResultSource = source;
      this.screeningReport = report;
      this.hasPendingScreeningResult = report.evaluated.length > 0;
      // P2-24: in CHAINED mode the report carries STRUCTURED chain names
      // (`落地出口 | 机场 | 标签`) while NodeExplorer rows are PLAIN node
      // names. Emitting the raw names produced purity chips / score sort
      // that never lit up. Resolve every evaluated chain back to its plain
      // pool node through the shared lookup indexes, then let the pure
      // mapper keep unresolved names unchanged (fail-safe: the chip stays
      // hidden rather than lighting up an unrelated row).
      const indexes: NodeLookupIndexes | null = chained
        ? buildNodeLookupIndexes(this.proxyManager.getLoadedNodes()) : null;
      const evaluatedNames: Array<string> = [];
      const plainNameByChain: Map<string, string> = new Map<string, string>();
      for (let i = 0; i < report.evaluated.length; i++) {
        const evaluatedName: string = report.evaluated[i].node.name;
        evaluatedNames.push(evaluatedName);
        if (indexes === null) {
          continue;
        }
        const front: ProxyNode | undefined = resolveFrontNodeForCandidate(evaluatedName,
          indexes.byName, indexes.byAirportLabel, indexes.byLabel);
        if (front !== undefined && front.name.length > 0) {
          plainNameByChain.set(evaluatedName, front.name);
        }
      }
      const purityNames: Array<string> =
        mapPurityNamesToPlain(evaluatedNames, plainNameByChain);
      const entries: Array<NodePurityEntry> = [];
      for (let i = 0; i < purityNames.length; i++) {
        const entry: NodePurityEntry = {
          nodeName: purityNames[i],
          compositeScore: report.evaluated[i].compositeScore
        };
        entries.push(entry);
      }
      this.purityEntries = entries;
      // Actionable winners: the ranked report is already best-first.
      const top: Array<ScreenedNodeBrief> = [];
      const topLimit: number = report.evaluated.length < 3 ? report.evaluated.length : 3;
      for (let i = 0; i < topLimit; i++) {
        const verdict = report.evaluated[i];
        const label: string = verdict.node.regionLabel.length > 0
          ? verdict.node.regionLabel : verdict.node.regionCode;
        const brief: ScreenedNodeBrief = {
          name: verdict.node.name,
          delayMs: verdict.node.delayMs,
          score: verdict.compositeScore,
          regionLabel: label
        };
        top.push(brief);
      }
      this.screeningTopNodes = top;
      const done: ScreeningProgress = {
        phase: ScreeningPhase.EVALUATED,
        completed: inputs.length,
        total: inputs.length,
        qualifiedCount: report.evaluated.length,
        message: report.evaluated.length > 0 ? '' : report.preservedPrevious
          ? '没有匹配节点，已保留原名单' : '没有匹配节点'
      };
      this.screeningProgress = done;
      this.publishScreeningNotification(report.evaluated.length);
    } catch (err) {
      if (owns()) {
        this.setScreeningError('筛选未完成，请检查网络后重试');
      }
    } finally {
      if (!this.disposed && this.screeningToken === token) {
        if (token.isCancelled()) { this.screeningProgress = buildIdleScreeningProgress(); }
        this.clearScreeningPublishTimer();
        this.screeningActive = false;
        this.screeningToken = null;
        if (this.screeningProbeCancels === pendingProbes) {
          this.screeningProbeCancels = new Set<() => void>();
        }
        this.publish();
        if (!token.isCancelled() && this.pageVisible) {
          this.scheduleDirectPrewarm(DIRECT_PREWARM_TRANSITION_DELAY_MS);
        }
      }
    }
  }

  /** Concise completion alert; the stable tag updates one notification. */
  private publishScreeningNotification(qualifiedCount: number): void {
    const context: common.UIAbilityContext | null = this.context;
    if (context === null) {
      return;
    }
    const text: string = qualifiedCount > 0
      ? '共 ' + qualifiedCount.toString() + ' 个节点达标，点击查看最优节点'
      : '筛查完成，暂无达标节点';
    this.notificationService.publishNotification(context, '智能筛查完成', text, 'screening')
      .catch((): void => {
      });
  }

  private clearScreeningReport(): void {
    this.screeningReport = null;
    this.screeningResultSource = '';
    this.hasPendingScreeningResult = false;
    this.screeningTopNodes = [];
    this.purityEntries = [];
    this.screeningProgress = buildIdleScreeningProgress();
  }

  cancelSmartScreening(): void {
    if (!this.screeningToken || this.disposed) { return; }
    this.screeningToken.cancel();
    this.cancelScreeningProbes();
    this.clearScreeningPublishTimer();
    this.clearScreeningReport();
    this.publish();
  }

  /** Cancel only controller requests owned by screening, never route proofs. */
  private cancelScreeningProbes(): void {
    this.screeningProbeCancels.forEach((cancel: () => void): void => { cancel(); });
  }

  async applyScreeningResult(requested: string = ''): Promise<void> {
    const report: ScreeningReport | null = this.screeningReport;
    if (this.disposed || this.screeningActive || this.applyingScreeningResult) { return; }
    if (!report || report.evaluated.length === 0) {
      this.toast('暂无可应用的筛选结果');
      return;
    }
    if (!this.screeningResultSource || this.screeningResultSource !== this.proxyManager.screeningSourceKey()) {
      this.clearScreeningReport();
      this.toast('网络或订阅已变化，请重新筛选');
      this.publish();
      return;
    }
    let chosen: string = requested || report.evaluated[0].node.name;
    if (requested) {
      let found: boolean = false;
      for (const verdict of report.evaluated) { if (verdict.node.name === requested) { found = true; break; } }
      if (!found) { this.toast('候选节点已更新，请重新选择'); return; }
    }
    const idle: boolean = this.proxySnapshot.state === ProxyRuntimeState.IDLE;
    if (idle) {
      const indexes: NodeLookupIndexes = buildNodeLookupIndexes(this.proxyManager.getLoadedNodes());
      const node: ProxyNode | undefined = resolveFrontNodeForCandidate(chosen, indexes.byName,
        indexes.byAirportLabel, indexes.byLabel);
      if (!node) { this.toast('当前订阅中已没有此节点'); return; }
      chosen = node.name;
    }
    this.applyingScreeningResult = true;
    try {
      const ok: boolean = await this.proxyManager.selectNode(this.proxySnapshot.activeGroup, chosen);
      if (this.disposed) { return; }
      this.refreshProxyData();
      if (!ok) {
        this.toast('应用筛选结果失败，请稍后重试');
      } else if (this.screeningReport === report) {
        this.hasPendingScreeningResult = false;
        this.toast(idle ? '已保存，下次开启代理时优先使用' : '已切换到所选节点');
      }
    } catch (err) {
      if (!this.disposed) { this.toast('未能应用筛选结果，请重试'); }
    } finally {
      this.applyingScreeningResult = false;
      if (!this.disposed) { this.publish(); }
    }
  }

  saveFilterConfig(config: NodeFilterConfig): void {
    if (this.disposed || this.screeningActive) { return; }
    if (config.nativeOnly && this.proxySnapshot.mode === ProxyMode.CHAINED &&
      this.proxySnapshot.state === ProxyRuntimeState.RUNNING) {
      const candidates: Array<ProxyNode> = this.proxyManager.getLoadedNodes().map(
        (node: ProxyNode): ProxyNode => copyProxyNode(node));
      if (applyStaticFilters(candidates, config).kept.length === 0) {
        this.filterError = '当前没有匹配的原生或家宽节点，已保留原设置';
        this.publish();
        return;
      }
    }
    const previous: NodeFilterConfig = this.cloneFilterConfig(this.filterConfig);
    const committed: NodeFilterConfig = this.cloneFilterConfig(config);
    this.filterConfig = committed;
    this.filterDraft = this.cloneFilterConfig(committed);
    const requestSeq: number = ++this.filterSaveRequestSeq;
    const runtime: ProxySnapshot = this.proxyManager.getSnapshot();
    const applyToRunningChain: boolean = filterConfigChangesChainedRouting(previous, committed) &&
      filterSaveRequiresKernelRestart(runtime.mode, runtime.state);
    this.filterError = '';
    this.syncSavedFilterPolicy(committed);
    this.filterPersistPending = true;
    this.updateFilterSavingState();
    this.publish();
    this.scheduleFilterConfigPersist(committed, requestSeq);
    if (applyToRunningChain) {
      this.runFilterConfigTransition(requestSeq).catch((): void => {});
    }
  }

  /** Coalesce preference writes off the UI callback and serialize durable flushes. */
  private scheduleFilterConfigPersist(config: NodeFilterConfig, revision: number): void {
    this.filterPersistRevision = revision;
    this.filterPersistPayload = JSON.stringify(config);
    if (this.filterPersistTimerId >= 0) {
      clearTimeout(this.filterPersistTimerId);
    }
    this.filterPersistTimerId = setTimeout((): void => {
      this.filterPersistTimerId = -1;
      const writeRevision: number = this.filterPersistRevision;
      const payload: string = this.filterPersistPayload;
      const write: Promise<void> = this.filterPersistTail.then(async (): Promise<void> => {
        if (this.disposed || writeRevision !== this.filterPersistRevision) { return; }
        await CoreServices.prefs.putStringDurable(FILTER_CONFIG_JSON, payload);
      });
    this.filterPersistTail = write.then((): void => {
        if (this.disposed || writeRevision !== this.filterPersistRevision) { return; }
        this.filterPersistPending = false;
        this.updateFilterSavingState();
        this.toast('筛选配置已保存');
        this.publish();
      }, (): void => {
        if (this.disposed || writeRevision !== this.filterPersistRevision) { return; }
        this.filterPersistPending = false;
        this.updateFilterSavingState();
        this.filterError = '筛选配置保存失败，请重试';
        CoreServices.logger.warn(TAG, 'persist filter config failed');
        this.toast(this.filterError);
        this.publish();
      }).catch((): void => {});
    }, FILTER_PERSIST_DEBOUNCE_MS);
  }

  /** Apply only a changed routing filter to a running chained kernel. */
  private async runFilterConfigTransition(requestSeq: number): Promise<void> {
    this.filterApplyPendingCount++;
    this.updateFilterSavingState();
    this.publish();
    try {
      const completion: ProxyTransitionCompletion = await this.lifecycleQueue.enqueue(
        PROXY_LANE_FILTER, 'filter-config',
        async (): Promise<ProxyTransitionResult> => {
          if (this.disposed || requestSeq !== this.filterSaveRequestSeq) {
            return proxyTransitionDone();
          }
          const runtimeNow: ProxySnapshot = this.proxyManager.getSnapshot();
          if (!filterSaveRequiresKernelRestart(runtimeNow.mode, runtimeNow.state)) {
            return proxyTransitionDone();
          }
          if (this.proxyManager.isBusy()) { return proxyTransitionBusy(); }
          const reload: KernelReloadOutcome = await this.applyKernelConfigChange();
          if (reload.busy) { return proxyTransitionBusy(); }
          if (!reload.restarted) { return proxyTransitionFailed('筛选配置应用失败，请重试'); }
          this.refreshProxyData();
          this.publish();
          return proxyTransitionDone();
        });
      const stale: boolean = requestSeq !== this.filterSaveRequestSeq ||
        this.lifecycleQueue.isSupersededInLane(PROXY_LANE_FILTER, completion.seq);
      if (this.disposed || stale) { return; }
      if (completion.result.outcome === ProxyTransitionOutcome.BUSY) {
        this.toast(formatConfigSavedToast('筛选配置', true, false));
      } else if (completion.result.outcome === ProxyTransitionOutcome.FAILED) {
        this.filterError = completion.result.error.length > 0
          ? completion.result.error : '筛选配置应用失败，请重试';
        this.toast(this.filterError);
      }
    } catch (err) {
      if (!this.disposed && requestSeq === this.filterSaveRequestSeq) {
        this.filterError = '筛选配置应用失败，请重试';
        CoreServices.logger.warn(TAG, 'apply filter config failed');
        this.toast(this.filterError);
      }
    } finally {
      this.filterApplyPendingCount = Math.max(0, this.filterApplyPendingCount - 1);
      this.updateFilterSavingState();
      if (!this.disposed) { this.publish(); }
    }
  }

  /**
   * Live-tune the auto-probe / auto-switch schedule. The manager persists it,
   * pushes the cooldown + proactive gate into the sticky controller and
   * re-arms only the heartbeat timer (zero kernel restart / disconnect).
   */
  async updateAutoSchedule(probeIntervalSec: number, switchCooldownSec: number,
    autoSwitchEnabled: boolean, minGainMs: number = this.autoSwitchGainMs): Promise<void> {
    if (this.disposed || this.autoScheduleSaving) { return; }
    if (probeIntervalSec === this.autoProbeIntervalSec && switchCooldownSec === this.autoSwitchCooldownSec &&
      autoSwitchEnabled === this.autoSwitchEnabled && minGainMs === this.autoSwitchGainMs) { return; }
    this.autoScheduleSaving = true;
    this.publish();
    try {
      await this.proxyManager.updateAutoSchedule(probeIntervalSec, switchCooldownSec, autoSwitchEnabled, minGainMs);
      if (this.disposed) { return; }
      const schedule: AutoScheduleSnapshot = this.proxyManager.getAutoSchedule();
      this.autoProbeIntervalSec = schedule.probeIntervalSec;
      this.autoSwitchCooldownSec = schedule.switchCooldownSec;
      this.autoSwitchEnabled = schedule.autoSwitchEnabled;
      this.autoSwitchGainMs = schedule.minGainMs;
      this.chainConfig.switchCooldownSeconds = schedule.switchCooldownSec;
    } catch (err) {
      if (!this.disposed) { this.toast('自动切换设置未保存，请重试'); }
    } finally {
      this.autoScheduleSaving = false;
      if (!this.disposed) { this.publish(); }
    }
  }

  async saveRefreshAfterSwitch(value: boolean): Promise<void> {
    if (this.disposed || this.settings === null || value === this.refreshAfterSwitch) { return; }
    try {
      await this.settings.saveRefreshAfterSwitch(value);
      this.refreshAfterSwitch = value;
      this.publish();
    } catch (err) {
      if (!this.disposed) { this.toast('切换后刷新设置未保存，请重试'); }
    }
  }

  async saveAutoSelectOnStart(value: boolean): Promise<void> {
    if (this.disposed || this.settings === null || value === this.autoSelectOnStart) { return; }
    try {
      await this.settings.saveAutoSelectOnStart(value);
      this.autoSelectOnStart = value;
      this.publish();
    } catch (err) {
      if (!this.disposed) { this.toast('启动时自动选优设置未保存，请重试'); }
    }
  }

  // --------------------------------------------------------------------------
  // web host integration
  // --------------------------------------------------------------------------

  attachController(controller: webview.WebviewController): void {
    this.controller = controller;
    // Iter 39: monotonic ATTACH anchor for the cold-start timeline.
    this.startupTimeline.mark(StartupPhase.ATTACH, Date.now());
    // New document: the title baseline restarts with the 1500 ms grace.
    this.titleBaseline = '';
    this.titleBaselineAt = Date.now();
    // Each remount creates a new controller: detach the previous download
    // delegate so a stale session can never intercept the new one.
    const previous: WebDownloadCoordinator | null = this.downloadCoordinator;
    if (previous !== null) {
      previous.detach();
      this.downloadCoordinator = null;
    }
    if (this.context !== null) {
      const coordinator: WebDownloadCoordinator =
        createWebDownloadCoordinator(controller, this.context, (): boolean => this.proxyRequired,
          (): boolean => this.proxyGateReady);
      coordinator.attachToController();
      this.downloadCoordinator = coordinator;
      this.subscribeDownloadEvents();
    }
    // A notification tapped while a profile switch was remounting wins over
    // the generic pending navigation: it is the user's explicit intent. The
    // gate may still be closed, in which case flush() keeps holding it.
    if (this.pendingNotificationUrl.length > 0) {
      this.pendingRouteUrl = '';
      this.pendingUrl = '';
      this.flushPendingNotificationUrl();
      return;
    }
    if (this.pendingRouteUrl.length > 0) {
      const routeUrl: string = this.pendingRouteUrl;
      this.pendingRouteUrl = '';
      this.pendingUrl = '';
      this.loadUrl(routeUrl);
      return;
    }
    if (this.pendingUrl.length > 0) {
      const url: string = this.pendingUrl;
      this.pendingUrl = '';
      this.loadUrl(url);
    }
  }

  noteWebLoadState(state: WebLoadState): void {
    this.currentUrl = state.currentUrl;
    // P1-2: a real http(s) Muse document has begun loading — the notification
    // flush's navigation (if any) is now in flight on the live controller, so
    // the web host no longer needs to treat it as owned.
    if (state.isLoading && isChatGptOrigin(state.currentUrl)) {
      this.gateOpenNavigationOwned = false;
    }
    // Iter 44B: a clean Muse page end proves this profile's session actually
    // loaded, so a later capture is trustworthy. Guarded by `switching` so a
    // late event from the OUTGOING host can never certify the INCOMING one.
    if (!this.switching && !state.isLoading && !state.hasError
      && isChatGptOrigin(state.currentUrl)) {
      this.museLoadCompleted = true;
    }
    this.clearStorageRestoreAfterFirstMusePageEnd(state);
    // Iter 39: first clean Muse page end certifies the cookie jar (restore +
    // localStorage replay), lifts the Blankless epoch from 0 to 1, and emits
    // the ONE numeric startup timeline + script-byte audit line.
    this.maybeCommitCookieJarClean(state);
    this.maybeAdvanceBlanklessEpoch(state);
    this.maybeEmitStartupTimeline(state);
    this.maybeScheduleIdlePrefetch(state);
  }

  /**
   * Iter 16D: schedule the ONE post-load idle prefetch pass for the fixed
   * Muse tab routes. Strictly post-gate: `planIdlePrefetchRoutes` refuses a
   * closed gate, an incognito session, a non-Muse page and any repeat pass.
   * A page that has not fully completed (still loading / errored / progress
   * below 100) never schedules.
   *
   * Iter 48: DISABLED by default (`ENABLE_IDLE_TAB_PREFETCH_PAGE === false`).
   * Each `prefetchPage()` costs a full `web_render` child process in API 26
   * MULTIPLE mode and caused the cold-start bottom-tab icon blink (see the
   * flag's doc comment). The guard sits outermost so a cold start schedules
   * ZERO prefetch timers and spawns ZERO extra renderer processes; the pure
   * planner below is deliberately kept alive for future re-enablement.
   */
  private maybeScheduleIdlePrefetch(state: WebLoadState): void {
    if (!ENABLE_IDLE_TAB_PREFETCH_PAGE) {
      return;
    }
    if (this.disposed || !this.isAppForeground() || this.idlePrefetchDone || this.idlePrefetchTimerId !== -1) {
      return;
    }
    if (state.isLoading || state.hasError || state.progress < 100) {
      return;
    }
    if (!isChatGptOrigin(state.currentUrl)) {
      return;
    }
    const routes: Array<string> = planIdlePrefetchRoutes(state.currentUrl,
      this.proxyGateReady, this.activeProfile.isIncognito, this.idlePrefetchDone);
    if (routes.length === 0) {
      return;
    }
    this.idlePrefetchDone = true;
    this.idlePrefetchRoutes = routes;
    this.idlePrefetchIndex = 0;
    this.idlePrefetchTimerId = setTimeout((): void => {
      this.idlePrefetchTimerId = -1;
      this.prefetchNextIdleRoute();
    }, IDLE_PREFETCH_START_DELAY_MS);
  }

  /**
   * Warms the next planned route, then re-arms the stagger timer. Every call
   * re-checks disposal, the fail-closed gate and the live controller; a
   * `prefetchPage` failure is swallowed (best-effort by design).
   */
  private prefetchNextIdleRoute(): void {
    // Iter 48: defence in depth — a timer armed before the flag was disabled
    // (or a direct call) must still never spawn an extra renderer process.
    if (!ENABLE_IDLE_TAB_PREFETCH_PAGE) {
      return;
    }
    if (this.disposed || !this.isAppForeground() || !this.proxyGateReady) {
      return;
    }
    const controller: webview.WebviewController | null = this.controller;
    if (controller === null) {
      return;
    }
    if (this.idlePrefetchIndex >= this.idlePrefetchRoutes.length) {
      return;
    }
    const url: string = this.idlePrefetchRoutes[this.idlePrefetchIndex];
    this.idlePrefetchIndex++;
    try {
      controller.prefetchPage(url);
    } catch (err) {
      // Invalid URL / detached controller — prefetch is never fatal.
    }
    if (this.idlePrefetchIndex < this.idlePrefetchRoutes.length) {
      this.idlePrefetchTimerId = setTimeout((): void => {
        this.idlePrefetchTimerId = -1;
        this.prefetchNextIdleRoute();
      }, IDLE_PREFETCH_SPACING_MS);
    }
  }

  /** Cancels any pending idle prefetch timer (idempotent). */
  private clearIdlePrefetch(): void {
    if (this.idlePrefetchTimerId !== -1) {
      clearTimeout(this.idlePrefetchTimerId);
      this.idlePrefetchTimerId = -1;
    }
  }

  /**
   * Iteration 12D (blueprint finding #12): the document-start storage replay
   * is a ONE-SHOT bootstrap for the active profile — `buildStorageRestoreScript`
   * already no-ops on a non-matching origin and refuses to replay twice per
   * mount (sessionStorage sentinel). Keeping it in the document-start list
   * makes every later document (Level-2 / Level-3 navigations, SSO hops)
   * re-parse and re-evaluate the whole snapshot for nothing. The first
   * successful Muse page end proves the document-start pass already ran, so
   * drop the script from the injection set and republish the script list.
   *
   * `isLoading` flips to false ONLY in MuseWebHost.onPageEnd, and `hasError`
   * keeps failed loads from consuming the one-shot replay, so this fires
   * exactly once per restore.
   */
  private clearStorageRestoreAfterFirstMusePageEnd(state: WebLoadState): void {
    if (this.pendingStorageRestoreScript.length === 0) {
      return;
    }
    if (state.isLoading || state.hasError || !isChatGptOrigin(state.currentUrl)) {
      return;
    }
    this.pendingStorageRestoreScript = '';
    this.rebuildDocumentStartScripts();
    this.publish();
  }

  // --------------------------------------------------------------------------
  // notifications (Phase A)
  // --------------------------------------------------------------------------

  /**
   * Deferred notification permission UX. Called from Index.onPageShow();
   * the service persists that the user answered so we never nag, while a
   * "UI not ready" failure stays retryable on the next foreground.
   */
  ensureNotificationPermissionOnFirstShow(): void {
    if (this.permissionConfirmed) {
      return;
    }
    const context: common.UIAbilityContext | null = this.context;
    if (context === null) {
      // init() has not captured the context yet — retry on the next show.
      return;
    }
    // The service owns the "asked once" persistence: a denial is never
    // re-prompted, while a transient "UI not ready" failure stays retryable
    // on the next onPageShow().
    this.notificationService.ensurePermissionOnce(context, CoreServices.prefs)
      .then((enabled: boolean): void => {
        if (enabled) {
          this.permissionConfirmed = true;
        }
      })
      .catch((): void => {
      });
  }

  /** True only when the page is visible AND the ability is in foreground. */
  private isAppForeground(): boolean {
    if (!this.pageVisible) {
      return false;
    }
    const stored: boolean | undefined = AppStorage.get<boolean>(APP_FOREGROUND_KEY);
    // Before EntryAbility.onForeground publishes, trust page visibility.
    return stored === undefined ? true : stored;
  }

  /**
   * Synchronous capability probe for `museNotifyBridge.isEnabled()` /
   * `Notification.permission` (cached native permission snapshot).
   */
  isNotificationEnabled(): boolean {
    return this.notificationService.isPermissionEnabled();
  }

  /** Synchronous foreground probe for `museNotifyBridge.isForeground()`. */
  isAppForegroundForBridge(): boolean {
    return this.isAppForeground();
  }

  /** `window.Notification.close()` → withdraw the matching native entry. */
  handleWebNotificationCancel(tag: string): void {
    if (this.context === null) {
      return;
    }
    this.notificationService.cancelByTag(this.activeProfile.id, tag).catch((): void => {
    });
  }

  /**
   * A foreground user already sees the live page, so same-account events are
   * not worth a system notification. Events from another profile (stale page
   * or push bridge) still notify.
   */
  private shouldSuppressWebNotification(payload: NotificationPayload): boolean {
    if (!this.isAppForeground()) {
      return false;
    }
    return payload.profileId.length === 0 || payload.profileId === this.activeProfile.id;
  }

  /**
   * Web `window.Notification` → native HarmonyOS notification. The page
   * bridge (WEB_NOTIFICATION_BRIDGE_JS → museNotifyBridge → MuseWebHost)
   * forwards either a structured JSON payload (upgraded shim) or the legacy
   * (title, body, tag) triple; both are normalized by parseBridgePayload.
   */
  handleWebNotification(titleOrJson: string, body: string, tag: string): void {
    const context: common.UIAbilityContext | null = this.context;
    if (context === null) {
      return;
    }
    const payload: NotificationPayload =
      parseBridgePayload(titleOrJson, body, tag, this.activeProfile.id);
    // P2-5: the page bridge is untrusted input. A forged profileId must never
    // suppress the foreground notification or misroute it to another account's
    // group/badge, so the live active profile is authoritative.
    payload.profileId = this.activeProfile.id;
    if (this.shouldSuppressWebNotification(payload)) {
      return;
    }
    // P1-1 (audit-2): brand-only title noise is dropped BEFORE the throttle so
    // it can never burn a real notification's cooldown window.
    if (formatNotificationDisplay(payload).suppress) {
      return;
    }
    const now: number = Date.now();
    // P1-1 (audit-2): throttle on the REAL tag. The structured-payload
    // transport marker ('__payload__') is not a tag — using it as the key put
    // every structured event of every session into one shared cooldown.
    const throttleTag: string = resolveNotificationThrottleTag(payload, tag);
    if (!this.notificationThrottle.allow(throttleTag, payload.sessionId, payload.eventId, now)) {
      return;
    }
    this.notificationService.publishPayload(context, payload).catch((): void => {
    });
  }

  /**
   * Native `onTitleReceive` fallback. Only unread-marker changes survive
   * (badge appeared / count changed / cleared); plain page navigation and
   * the first 1500 ms after load are ignored.
   */
  handleTitleChange(title: string): void {
    const context: common.UIAbilityContext | null = this.context;
    if (context === null) {
      return;
    }
    const now: number = Date.now();
    if (this.titleBaselineAt === 0) {
      this.titleBaselineAt = now;
      this.titleBaseline = title;
      return;
    }
    const meaningful: boolean = this.notificationThrottle.isMeaningfulTitleChange(
      this.titleBaseline, title, now - this.titleBaselineAt);
    this.titleBaseline = title;
    if (!meaningful || this.isAppForeground()) {
      return;
    }
    const payload: NotificationPayload = {
      eventId: 'title:' + this.activeProfile.id + ':' + title + ':'
        + Math.floor(now / 60000).toString(),
      source: 'title',
      profileId: this.activeProfile.id,
      sessionId: 'page-title',
      messageId: '',
      title: title,
      body: '',
      url: '',
      kind: 'chat',
      silent: false,
      unreadCount: 0,
      timestamp: now
    };
    if (!this.notificationThrottle.allow('page-title', 'title:' + this.activeProfile.id,
      payload.eventId, now)) {
      return;
    }
    this.notificationService.publishPayload(context, payload).catch((): void => {
    });
  }

  /**
   * Notification click-through: switch to the target profile (if needed),
   * load the session URL once the remounted web host is ready, and clear the
   * profile's notifications/badge.
   */
  async handleNotificationRoute(routeJson: string): Promise<void> {
    if (!this.initialized) {
      // Cold-start race: EntryAbility writes the route before init() has
      // finished. Stash the LATEST tap and replay it at the end of init().
      this.pendingNotificationRouteJson = routeJson;
      return;
    }
    const route: NotificationRoute | null = parseNotificationRoute(routeJson);
    if (route === null) {
      return;
    }
    if (this.switching) {
      // A remount is already in flight: the live controller belongs to the
      // OLD profile and is about to be torn down, so any navigation here
      // would be lost. Stash the tap; the switch finally-block replays it.
      this.pendingNotificationRouteJson = routeJson;
      return;
    }
    const resolution: NotificationProfileResolution = resolveNotificationTargetProfile(
      this.profiles, this.activeProfile.id, route.profileId);
    if (resolution.missingTarget) {
      this.toast('目标账号已不存在，已保留当前账号');
      return;
    }
    if (!resolution.shouldSwitch && route.profileId.length > 0 &&
      this.activeProfile.id !== route.profileId) {
      return;
    }
    if (resolution.shouldSwitch) {
      // The current controller belongs to the OLD profile and is about to be
      // replaced by the remount; defer the URL until attachController(). It is
      // stored as a notification target so it is also held if the proxy gate
      // re-closes mid-switch (a closed gate would abort the load).
      this.pendingRouteUrl = '';
      this.pendingNotificationUrl = route.url;
      await this.switchProfile(resolution.targetProfileId);
      if (this.activeProfile.id !== resolution.targetProfileId) {
        // Switch failed (busy / deleted): never leave a stale route pending.
        this.pendingNotificationUrl = '';
        return;
      }
    } else if (route.url.length > 0) {
      // Gate-aware: load now on a warm start, or hold until the proxy gate
      // opens so a cold-start tap is never dropped by onLoadIntercept.
      this.applyPendingNotificationUrl(route.url);
    }
    const context: common.UIAbilityContext | null = this.context;
    if (context !== null) {
      this.notificationService.clearProfileNotifications(this.activeProfile.id)
        .catch((): void => {
        });
    }
  }

  /**
   * Replays a notification tap that arrived before init() finished. Runs
   * after profiles/controller are ready so the switch + navigation are real.
   */
  private async replayPendingNotificationRoute(): Promise<void> {
    const routeJson: string = this.pendingNotificationRouteJson;
    if (routeJson.length === 0) {
      return;
    }
    this.pendingNotificationRouteJson = '';
    await this.handleNotificationRoute(routeJson);
  }

  handlePermissionRequest(event: OnPermissionRequestEvent): void {
    const context: common.UIAbilityContext | null = this.context;
    const uiContext: UIContext | null = this.uiContext;
    if (context === null || uiContext === null) {
      try {
        event.request.deny();
      } catch (err) {
        // Denying an already-dead request is harmless.
      }
      return;
    }
    this.permissionCoordinator.handlePermissionRequest(event, context, uiContext)
      .catch((err: Error): void => {
        CoreServices.logger.error(TAG, 'permission request failed: ' + err.message);
      });
  }

  loadUrl(url: string): void {
    if (url.length === 0) {
      return;
    }
    // P2-APP-20: during a profile switch the live controller belongs to the
    // OLD profile and is about to be destroyed/remounted. Stash the URL; the
    // post-switch attachController() replays it on the NEW controller.
    if (this.switching) {
      this.pendingRouteUrl = url;
      return;
    }
    // P1-2 (audit-2): while the proxy gate is CLOSED, an http(s) load would be
    // aborted by MuseWebHost's onLoadIntercept and the target lost. Hold the
    // sanitized Muse URL as a notification target instead, released the
    // instant the gate opens. Non-Muse / non-http URLs (about:blank, error
    // pages) always pass through — they open no socket.
    if (!this.proxyGateReady && /^https?:/i.test(url.trim())) {
      const safeTarget: string = sanitizeNotificationTargetUrl(url);
      if (safeTarget.length > 0) {
        this.pendingNotificationUrl = safeTarget;
      }
      return;
    }
    const controller: webview.WebviewController | null = this.controller;
    if (controller === null) {
      // Deep link / context-menu navigation before attach: replay on attach.
      this.pendingUrl = url;
      return;
    }
    try {
      const headers: Array<Header> = [
        { headerKey: 'Accept-Language', headerValue: this.activeProfile.fingerprint.acceptLanguage }
      ];
      controller.loadUrl(url, headers);
    } catch (err) {
      CoreServices.logger.warn(TAG, 'loadUrl failed: ' + this.errText(err));
    }
  }

  private runJs(script: string, timeoutMs: number = RUN_JS_TIMEOUT_MAX_MS): Promise<string> {
    const controller: webview.WebviewController | null = this.controller;
    if (controller === null) {
      return Promise.resolve('');
    }
    return new Promise<string>((resolve: (value: string) => void): void => {
      let done: boolean = false;
      let timeoutId: number = -1;
      const boundedTimeoutMs: number = Math.min(Math.max(timeoutMs, 1), RUN_JS_TIMEOUT_MAX_MS);
      const finish = (value: string): void => {
        if (done) { return; }
        done = true;
        if (timeoutId >= 0) { clearTimeout(timeoutId); }
        resolve(value);
      };
      timeoutId = setTimeout((): void => finish(''), boundedTimeoutMs);
      try {
        controller.runJavaScript(script, (err: BusinessError, result: string): void => {
          finish(err ? '' : result);
        });
      } catch (err) {
        finish('');
      }
    });
  }

  private subscribeDownloadEvents(): void {
    if (this.downloadEventsBound || this.disposed) {
      return;
    }
    this.downloadEventsBound = true;
    const progressListener: Callback<emitter.GenericEventData<number>> =
      (eventData: emitter.GenericEventData<number>): void => {
        const raw: number | undefined = eventData.data;
        if (raw === undefined) {
          return;
        }
        const value: number = raw;
        if (value < 0 || value > 100) {
          return;
        }
        const next: DownloadTaskUiState = copyDownloadState(this.downloadState);
        next.percent = value;
        // P1-8: percent ticks can arrive ~100 times per file. The download
        // dialog paints the bar from its own emitter, so a full coordinator
        // publish (and its whole-tree ArkUI diff) per tick is pure waste —
        // the state listener below still publishes every real transition.
        this.downloadState = next;
      };
    emitter.on<number>(DOWNLOAD_PROGRESS_EVENT, progressListener);
    this.downloadProgressListener = progressListener;
    const stateListener: Callback<emitter.GenericEventData<number>> =
      (eventData: emitter.GenericEventData<number>): void => {
        const raw: number | undefined = eventData.data;
        if (raw === undefined) {
          return;
        }
        const value: number = raw;
        const next: DownloadTaskUiState = copyDownloadState(this.downloadState);
        if (value === DOWNLOAD_STATE_DOWNLOADING) {
          next.visible = true;
          next.isDownloading = true;
          next.completed = false;
          next.errorText = '';
          this.downloadCompleted = false;
        } else if (value === DOWNLOAD_STATE_SUCCESS) {
          next.visible = true;
          next.isDownloading = false;
          next.completed = true;
          next.percent = 100;
          this.downloadCompleted = true;
        } else if (value === DOWNLOAD_STATE_FAILED) {
          next.visible = true;
          next.isDownloading = false;
          next.completed = false;
          next.errorText = '下载失败，请重试';
          this.downloadCompleted = false;
        } else {
          next.visible = false;
          next.isDownloading = false;
          next.completed = false;
          next.errorText = '';
          this.downloadCompleted = false;
        }
        this.downloadState = next;
        this.syncDownloadKeeper(next.isDownloading);
        this.publish();
      };
    emitter.on<number>(DOWNLOAD_STATE_EVENT, stateListener);
    this.downloadStateListener = stateListener;
    // P2-20: the coordinator announces the resolved file name separately (a
    // string event, so it cannot ride the numeric state channel). Without
    // this the confirmation dialog always showed an empty file name.
    const nameListener: Callback<emitter.GenericEventData<string>> =
      (eventData: emitter.GenericEventData<string>): void => {
        const raw: string | undefined = eventData.data;
        if (raw === undefined || raw.length === 0) {
          return;
        }
        const next: DownloadTaskUiState = copyDownloadState(this.downloadState);
        next.fileName = raw;
        this.downloadState = next;
        this.publish();
      };
    emitter.on<string>(DOWNLOAD_NAME_EVENT, nameListener);
    this.downloadNameListener = nameListener;
  }

  private syncDownloadKeeper(downloading: boolean): void {
    this.syncBackgroundKeeper(this.proxySnapshot.state);
  }

  private releaseKeeperIfIdle(): void {
    this.syncBackgroundKeeper(this.proxySnapshot.state);
  }

  /** Dialog 保存 tap: true while the coordinator still owns the transfer. */
  confirmDownloadDialog(): boolean {
    const coordinator: WebDownloadCoordinator | null = this.downloadCoordinator;
    return coordinator !== null && coordinator.hasActiveDownload();
  }

  /**
   * Dialog close. `save=true` (completed 保存) runs the save picker for the
   * finished file. `save=false` (取消下载 / 丢弃 / back-press) cancels any
   * in-flight transfer, deletes the staged temp file and hides the dialog, so
   * a declined download never leaves an orphaned temp file or a stuck dialog.
   */
  async resolveDownloadDialog(save: boolean): Promise<void> {
    const coordinator: WebDownloadCoordinator | null = this.downloadCoordinator;
    const context: common.UIAbilityContext | null = this.context;
    if (save && this.downloadCompleted && context !== null && coordinator !== null) {
      // Close the current dialog before entering the system picker. Publishing
      // hidden state also lets a retriable failure reopen a fresh controller.
      this.downloadState = buildHiddenDownloadState();
      this.publish();
      const result: SaveCompletedFileResult = await coordinator.saveCompletedFile(context);
      if (!result.saved) {
        const next: DownloadTaskUiState = copyDownloadState(this.downloadState);
        next.visible = true;
        next.isDownloading = false;
        next.completed = true;
        next.errorText = result.errorText;
        this.downloadState = next;
        this.downloadCompleted = true;
        this.syncDownloadKeeper(false);
        this.publish();
        return;
      }
    } else if (coordinator !== null) {
      coordinator.cancelQuietly();
    }
    this.downloadCompleted = false;
    this.downloadState = buildHiddenDownloadState();
    this.syncDownloadKeeper(false);
    this.publish();
  }

  /** Clamp the persisted pill ratio into the safe `0.10..0.84` band. */
  private clampEdgePillYRatio(value: number): number {
    if (!Number.isFinite(value)) {
      return 0.24;
    }
    if (value < 0.10) {
      return 0.10;
    }
    if (value > 0.84) {
      return 0.84;
    }
    return value;
  }

  /**
   * Persist the floating capsule's dock side + vertical ratio so a cold start
   * restores the exact left/right edge position.
   */
  async persistEdgePillPosition(side: string, yRatio: number): Promise<void> {
    this.edgePillSide = side === 'left' ? 'left' : 'right';
    this.edgePillYRatio = this.clampEdgePillYRatio(yRatio);
    try {
      await CoreServices.prefs.putString(EDGE_PILL_SIDE, this.edgePillSide);
      await CoreServices.prefs.putNumber(EDGE_PILL_Y_RATIO, this.edgePillYRatio);
    } catch (err) {
      CoreServices.logger.warn(TAG, 'persistEdgePillPosition failed');
    }
    this.publish();
  }

  // --------------------------------------------------------------------------
  // foreground liveness & subscription freshness
  // --------------------------------------------------------------------------

  /**
   * P2-10 live traffic counters. The hero card's upload/download/connection
   * figures used to stay at 0 forever because `refreshTraffic()` had no
   * caller. While the kernel is RUNNING, the page is visible AND the Control
   * Hub is open, poll the local controller every 5 s; publish ONLY when a
   * counter actually moved so an idle tunnel costs zero ArkUI state churn.
   *
   * P1-1: the hub is the only consumer of these counters, so a closed hub
   * stops the poll entirely — zero `/connections` probes while the user is
   * browsing ArkWeb, and the one-shot refresh is re-armed by
   * `setHubVisible(true)` or by the previous request's completion.
   */
  private syncTrafficRefresh(state: ProxyRuntimeState): void {
    if (shouldPollLiveTraffic(this.disposed, this.isAppForeground(), this.hubVisible, state)) {
      this.startTrafficRefresh();
      return;
    }
    this.stopTrafficRefresh();
  }

  private startTrafficRefresh(): void {
    if (this.disposed || this.trafficRefreshInFlight || this.trafficRefreshTimerId !== -1) {
      return;
    }
    this.trafficRefreshTimerId = setTimeout((): void => {
      this.trafficRefreshTimerId = -1;
      this.refreshTrafficTick();
    }, TRAFFIC_REFRESH_INTERVAL_MS);
  }

  private stopTrafficRefresh(): void {
    this.trafficRefreshGeneration++;
    if (this.trafficRefreshTimerId !== -1) {
      clearTimeout(this.trafficRefreshTimerId);
      this.trafficRefreshTimerId = -1;
    }
  }

  private refreshTrafficTick(): void {
    if (!shouldPollLiveTraffic(this.disposed, this.isAppForeground(), this.hubVisible,
      this.proxySnapshot.state)) {
      this.stopTrafficRefresh();
      return;
    }
    if (this.trafficRefreshInFlight) {
      return;
    }
    if (this.trafficRefreshTimerId !== -1) {
      clearTimeout(this.trafficRefreshTimerId);
      this.trafficRefreshTimerId = -1;
    }
    const generation: number = this.trafficRefreshGeneration;
    this.trafficRefreshInFlight = true;
    this.proxyManager.refreshTraffic()
      .then((traffic: ProxyTraffic): void => {
        if (generation !== this.trafficRefreshGeneration ||
          !shouldPollLiveTraffic(this.disposed, this.isAppForeground(), this.hubVisible,
            this.proxySnapshot.state)) {
          return;
        }
        const current: ProxySnapshot = this.proxySnapshot;
        const next: ProxySnapshot = copyProxySnapshot(current, current, current.activeSubscriptionId, traffic);
        if (next === current) {
          return;
        }
        this.proxySnapshot = next;
        this.publish();
      })
      .catch((err: Object): void => {
        CoreServices.logger.warn(TAG, 'traffic refresh failed: ' + this.errText(err));
      }).finally((): void => {
        this.trafficRefreshInFlight = false;
        this.syncTrafficRefresh(this.proxySnapshot.state);
      });
  }

  /**
   * Wake-after-sleep kernel self-heal.
   *
   * HarmonyOS can freeze the app (and the native kernel socket) overnight
   * while the runtime still claims RUNNING. ProxyManager.ensureKernelAlive()
   * fast-paths a healthy wake (~2ms `/version` probe) and transparently
   * restarts a frozen kernel; if revival fails it drops the ArkWeb override
   * and publishes ERROR instead of leaving the web view pointed at a dead
   * 127.0.0.1 port. Fire-and-forget: page show never waits on a restart.
   */
  private healKernelOnForeground(): void {
    if (!this.initialized || this.proxySnapshot.state !== ProxyRuntimeState.RUNNING) {
      return;
    }
    // Dedicated lane: a foreground heal must never replace a pending explicit
    // 重试连接 (the heal intentionally no-ops on ERROR/IDLE).
    this.lifecycleQueue.enqueue(PROXY_LANE_HEAL, 'foreground-heal',
      async (seq: number): Promise<ProxyTransitionResult> => {
        if (this.disposed) {
          return proxyTransitionDone();
        }
        if (this.proxyManager.isBusy()) {
          return proxyTransitionBusy();
        }
        try {
          const alive: boolean = await this.proxyManager.ensureKernelAlive();
          // A revival replaces the kernel (STARTING -> RUNNING) and re-selects
          // the live node, so re-read both the proxy snapshot and node cache.
          this.refreshProxyData();
          this.syncBackgroundKeeper(this.proxySnapshot.state);
          this.publish();
          if (!alive) {
            CoreServices.logger.warn(TAG,
              'kernel liveness recovery failed; ArkWeb proxy override removed');
          }
        } catch (err) {
          CoreServices.logger.warn(TAG, 'kernel liveness check failed: ' + this.errText(err));
          return proxyTransitionFailed(redactSensitiveText(this.errText(err)));
        }
        return proxyTransitionDone();
      });
  }

  /** True while any kernel-owning operation or foreground batch is in flight. */
  private isKernelBusy(): boolean {
    if (this.batchTesting || this.screeningActive) {
      return true;
    }
    const state: ProxyRuntimeState = this.proxySnapshot.state;
    if (state === ProxyRuntimeState.STARTING || state === ProxyRuntimeState.STOPPING) {
      return true;
    }
    return this.proxyManager.isBusy();
  }

  /** Kernel reload hook for SubscriptionUpdater after an active-provider refresh. */
  private async reloadKernelAfterSubscriptionUpdate(): Promise<boolean> {
    let restarted: boolean = false;
    await this.lifecycleQueue.enqueue(PROXY_LANE_POOL, 'subscription-reload',
      async (seq: number): Promise<ProxyTransitionResult> => {
        if (this.disposed) {
          return proxyTransitionDone();
        }
        if (this.proxySnapshot.state === ProxyRuntimeState.RUNNING &&
          this.proxySnapshot.verifiedExitReady === true) {
          this.refreshProxyData();
          this.publish();
          return proxyTransitionDone();
        }
        restarted = await this.proxyManager.notifyPoolChanged();
        this.refreshProxyData();
        this.publish();
        return proxyTransitionDone();
      });
    return restarted;
  }

  /**
   * Throttled (30 min) foreground subscription auto-update. The updater skips
   * while the kernel is busy and, because every airport feeds the merged pool,
   * reloads the kernel after any successful provider refresh; a quiet
   * foreground return costs zero network and zero kernel restarts.
   */
  private maybeAutoUpdateSubscriptions(): void {
    const subs: Subscriptions | null = this.subs;
    if (!this.initialized || subs === null) {
      return;
    }
    SubscriptionUpdater.maybeUpdate(subs,
      (): boolean => this.isKernelBusy(),
      (): Promise<boolean> => this.reloadKernelAfterSubscriptionUpdate(),
      {
        computeSignature: (): string => this.proxyManager.getLoadedConfigDigest(),
        onPoolReload: (): Promise<boolean> => this.reloadKernelAfterSubscriptionUpdate(),
        onCheckedAt: (timestamp: number): void => {
          CoreServices.prefs.putNumber(SUBSCRIPTION_LAST_CHECKED_AT, timestamp).catch((): void => {
            CoreServices.logger.warn(TAG, 'persist subscription check time failed');
          });
        }
      })
      .then((outcome: UpdateOutcome | null): void => {
        if (outcome === null || !outcome.updated) {
          return;
        }
        // Provider node caches changed: refresh the visible list even when the
        // active provider (and therefore the kernel) was untouched.
        this.refreshProxyData();
        this.publish();
      })
      .catch((err: Object): void => {
        CoreServices.logger.warn(TAG, 'subscription auto-update failed: ' + this.errText(err));
      });
  }

  private lastNetworkResumeAt: number = 0;

  onPageShow(): void {
    if (this.disposed) {
      return;
    }
    const repeated: boolean = this.pageVisible && this.lastNetworkResumeAt > 0 && Date.now() - this.lastNetworkResumeAt < 500;
    Wave3Telemetry.resume();
    this.pageVisible = true;
    // A foreground resume ends the transient snapshot-capture pressure block.
    // Invalidated pixels stay cleared; only a fresh capture can repopulate it.
    continuitySnapshot.memoryPressure(false);
    // Background transitions cancel deferred update work; re-arm only while
    // the page is visible and the daily cooldown still allows it.
    if (this.initialized) {
      this.scheduleSilentUpdateCheck();
    }
    if (this.initialized) { this.proxyManager.reconcileNetwork(); }
    // Foreground cadence: 20 s sticky heartbeat (snappy failover).
    this.proxyManager.setAppForeground(true);
    this.refreshProxyData();
    this.refreshGateView();
    if (this.proxyGateReady) { Wave3Telemetry.gateReadyOnResume(); }
    // Resume the 5 s live traffic poll only while the kernel is running.
    this.syncTrafficRefresh(this.proxySnapshot.state);
    // Re-evaluate real transfer eligibility on returning to foreground.
    this.releaseKeeperIfIdle();
    // The user is looking at the app again: drop this profile's shade
    // entries and reset the badge.
    const context: common.UIAbilityContext | null = this.context;
    if (context !== null) {
      this.notificationService.clearProfileNotifications(this.activeProfile.id)
        .catch((): void => {
        });
    }
    this.publish();
    // Foreground self-heal: revive a kernel frozen by an overnight background
    // freeze, then let the 30-minute-throttled updater refresh stale
    // providers. Both are fire-and-forget and never block the page show.
    if (repeated && this.proxySnapshot.networkTransitionPending !== true) { return; }
    this.lastNetworkResumeAt = Date.now();
    if (this.initialized && this.proxySnapshot.state === ProxyRuntimeState.IDLE &&
      !this.proxySnapshot.networkTransitionPending) {
      this.scheduleDirectPrewarm(DIRECT_PREWARM_TRANSITION_DELAY_MS);
    }
    this.healKernelOnForeground();
    this.maybeAutoUpdateSubscriptions();
    // P0-APP-1: a network handoff that happened while the app was backgrounded
    // or frozen must be enforced IMMEDIATELY on foreground. applyAutomationNow
    // re-evaluates the CURRENT network and (re)boots the proxy/chain, then the
    // requirement is re-armed before any web request can leave.
    if (this.initialized && (this.automationConfig.enabled || this.proxySnapshot.networkTransitionPending === true)) {
      this.lifecycleQueue.enqueue(PROXY_LANE_AUTOMATION, 'foreground-automation',
        async (seq: number): Promise<ProxyTransitionResult> => {
          if (this.disposed) {
            return proxyTransitionDone();
          }
          if (this.proxyManager.isBusy()) {
            return proxyTransitionBusy();
          }
          try {
            await this.proxyManager.applyAutomationNow(false);
          } catch (err) {
            CoreServices.logger.warn(TAG,
              'foreground automation apply failed: ' + this.errText(err));
            return proxyTransitionFailed(redactSensitiveText(this.errText(err)));
          }
          this.networkEnv = mapNetworkEnvironment(this.proxyManager.getCurrentNetwork());
          this.automationState =
            mapAutomationConfig(this.automationConfig,
              this.proxyManager.getLastAutomationDecision());
          this.refreshProxyData();
          this.syncProxyRequirementFromRuntime();
          this.refreshGateView();
          this.publish();
          return proxyTransitionDone();
        });
    }
  }

  onPageHide(): void {
    if (this.disposed) {
      return;
    }
    this.pageVisible = false;
    this.cancelBatchScan?.();
    this.cancelSmartScreening();
    this.clearUpdateCheckTimer();
    this.clearBfCacheRelax();
    this.clearIdlePrefetch();
    // Iter 54: a backgrounded app stops the DIRECT standby pre-warm at once
    // (no probe traffic while hidden; the 60 s standby idle timer then tears
    // the probe-only kernel down).
    this.cancelDirectPrewarm();
    // Background cadence: 90 s sticky heartbeat (low battery/CPU load).
    this.proxyManager.setAppForeground(false);
    // A hidden page has no visible counters: stop polling the controller.
    this.stopTrafficRefresh();
    this.syncBackgroundKeeper(this.proxySnapshot.state);
  }

  // --------------------------------------------------------------------------
  // teardown
  // --------------------------------------------------------------------------

  /**
   * Lifecycle owners → the lightweight pressure bridge → live coordinator.
   * The bridge supplies a policy-driven fallback while no coordinator exists.
   */
  static dispatchMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    MemoryPressureBridge.dispatch(level);
  }

  /**
   * Applies one system memory-pressure level.
   *
   * The pure `MemoryPressurePolicy` decides WHAT may be trimmed (cooldown
   * gated; a severity escalation always bypasses it); this method only
   * executes the permitted work: the rebuildable fingerprint-script LRU and
   * ArkWeb's inactive engine caches. HARD INVARIANTS at every level: active
   * profile cookies are never cleared, the live chatgpt.com WebView is never
   * remounted or killed, and the fail-closed proxy gate is never weakened.
   */
  handleMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    if (this.disposed) {
      return;
    }
    if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW ||
      level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL ||
      level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW ||
      level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL) {
      continuitySnapshot.memoryPressure(true);
    }
    const plan: MemoryTrimPlan | null = this.memoryPressurePolicy.evaluate(level, Date.now());
    if (plan === null) {
      return;
    }
    appLogger.info(TAG, 'memory trim ' + plan.levelName);
    if (plan.trimUiCaches) {
      this.proxyManager.trimMemoryCaches();
      resetDocumentStartScriptCache();
    }
    if (plan.trimFingerprintCache) {
      // Rebuildable LRU of document-start scripts — profiles and UA untouched.
      resetFingerprintScriptCache();
    }
    if (plan.trimWebBackForwardCache || plan.purgeInactiveWebCaches) {
      applyWebMemoryTrim(plan, this.controller);
      if (plan.trimWebBackForwardCache) {
        this.armBfCacheRelax();
      }
    }
  }

  /** (Re-)arms the one-shot BFCache relaxation back to defaults. */
  private armBfCacheRelax(): void {
    this.clearBfCacheRelax();
    // Do not keep a wakeup solely for an invisible WebView. Memory pressure
    // still applies the compact policy immediately; visible work can re-arm
    // the relaxation after the next foreground pressure cycle.
    if (this.disposed || !this.isAppForeground()) {
      return;
    }
    this.bfCacheRelaxTimerId = setTimeout((): void => {
      this.bfCacheRelaxTimerId = -1;
      if (this.disposed || !this.isAppForeground()) {
        return;
      }
      const controller: webview.WebviewController | null = this.controller;
      if (controller !== null) {
        configureControllerPerformance(controller, BF_CACHE_DEFAULT_SIZE, BF_CACHE_DEFAULT_TTL_SEC);
      }
    }, BF_CACHE_RELAX_DELAY_MS);
  }

  private clearBfCacheRelax(): void {
    if (this.bfCacheRelaxTimerId !== -1) {
      clearTimeout(this.bfCacheRelaxTimerId);
      this.bfCacheRelaxTimerId = -1;
    }
  }

  /**
   * P2-6: unregister every global side effect this coordinator owns. The
   * download emitter ids are process-global strings, so a page rebuild (hot
   * reload / a second Index instance) would otherwise accumulate listeners
   * that keep publishing into a dead coordinator.
   */
  dispose(): void {
    if (this.disposed) {
      return;
    }
    this.disposed = true;
    if (this.filterPersistTimerId >= 0) {
      clearTimeout(this.filterPersistTimerId);
      this.filterPersistTimerId = -1;
    }
    continuitySnapshot.invalidate();
    this.finishTransientTail();
    this.cancelBatchScan?.();
    this.screeningToken?.cancel();
    this.cancelScreeningProbes();
    if (this.screeningPublishTimerId >= 0) {
      this.clearScreeningPublishTimer();
    }
    // A silent update check must never fire after teardown.
    this.clearUpdateCheckTimer();
    // No DIRECT standby pre-warm may outlive the coordinator either.
    this.cancelDirectPrewarm();
    // Memory pressure must never reach a dead coordinator.
    this.clearBfCacheRelax();
    // P2-6 / Iter 16D: no idle prefetch timer may outlive the coordinator.
    this.clearIdlePrefetch();
    this.idlePrefetchRoutes = [];
    this.idlePrefetchIndex = 0;
    const memorySink: ((level: AbilityConstant.MemoryLevel) => void) | null = this.ownMemoryLevelSink;
    if (memorySink !== null) {
      MemoryPressureBridge.detach(memorySink);
      this.ownMemoryLevelSink = null;
    }
    resetDocumentStartScriptCache();
    resetFingerprintScriptCache();
    // Unsubscribe the manager snapshot listener FIRST, so no in-flight
    // transition can re-enter a dead coordinator while teardown runs.
    const unsubscribe: (() => void) | null = this.proxyUnsubscribe;
    if (unsubscribe !== null) {
      unsubscribe();
      this.proxyUnsubscribe = null;
      this.proxySubscribed = false;
    }
    // Reject every queued transition before the manager is torn down, so no
    // stale intent can fire a lifecycle call against a discarded manager.
    this.lifecycleQueue.dispose();
    // P2-APP-19 / Iter 20A: release the global NetworkWatcher callback AND
    // stop the sticky heartbeat timer plus any manager listeners. A page
    // rebuild must never leave a dead coordinator reacting to network
    // changes, nor a zombie heartbeat probing under a discarded manager.
    this.proxyManager.shutdown();
    // Final Ability teardown stops even a running tunnel. Always queue the
    // matching release after any acquire already in flight. Normal page hide
    // still retains the tunnel and its continuous task.
    const context: common.UIAbilityContext | null = this.context;
    if (context !== null) {
      BackgroundKeeper.release(context).catch((): void => {
      });
    }
    if (this.downloadProgressListener !== null) {
      emitter.off<number>(DOWNLOAD_PROGRESS_EVENT, this.downloadProgressListener);
      this.downloadProgressListener = null;
    }
    if (this.downloadStateListener !== null) {
      emitter.off<number>(DOWNLOAD_STATE_EVENT, this.downloadStateListener);
      this.downloadStateListener = null;
    }
    if (this.downloadNameListener !== null) {
      emitter.off<string>(DOWNLOAD_NAME_EVENT, this.downloadNameListener);
      this.downloadNameListener = null;
    }
    this.downloadEventsBound = false;
    this.stopTrafficRefresh();
    const coordinator: WebDownloadCoordinator | null = this.downloadCoordinator;
    if (coordinator !== null) {
      coordinator.detach();
      this.downloadCoordinator = null;
    }
    this.listeners.splice(0, this.listeners.length);
  }

  // --------------------------------------------------------------------------
  // snapshot / toast plumbing
  // --------------------------------------------------------------------------

  private buildSnapshot(): AppUiSnapshot {
    const snap: AppUiSnapshot = {
      initialized: this.initialized,
      edgePillSide: this.edgePillSide,
      edgePillYRatio: this.edgePillYRatio,
      webMountKey: this.webMountKey,
      profiles: this.profiles,
      activeProfile: this.activeProfile,
      documentStartScripts: this.documentStartScripts,
      documentStartScriptsCacheable: this.pendingStorageRestoreScript.length === 0,
      auditState: this.auditState,
      switchProgress: this.switchProgress,
      proxySnapshot: this.proxySnapshot,
      subscriptions: this.subscriptions,
      enabledSubscriptionIds: this.enabledSubscriptionIds,
      activeSubName: this.activeSubName,
      activeSubNodeCount: this.activeSubNodeCount,
      nodes: this.nodes,
      purityEntries: this.purityEntries,
      batchTesting: this.batchTesting,
      batchTestStatusText: this.batchTestStatusText,
      batchResumeText: this.batchTesting ? '' : this.proxyManager.manualProbeResumeText(),
      automationState: this.automationDraft ?? this.automationState,
      networkEnv: this.networkEnv,
      chainConfig: this.chainConfig,
      filterConfig: this.filterConfig,
      filterDraft: this.filterDraft,
      chainedEligibleNames: this.chainedEligibleNames,
      screeningProgress: this.screeningProgress,
      screeningActive: this.screeningActive,
      screeningTopNodes: this.screeningTopNodes,
      hasPendingScreeningResult: this.hasPendingScreeningResult,
      autoProbeIntervalSec: this.autoProbeIntervalSec,
      autoSwitchCooldownSec: this.autoSwitchCooldownSec,
      autoSwitchEnabled: this.autoSwitchEnabled,
      autoSwitchGainMs: this.autoSwitchGainMs,
      refreshAfterSwitch: this.refreshAfterSwitch,
      autoSelectOnStart: this.autoSelectOnStart,
      autoScheduleSaving: this.autoScheduleSaving,
      chainSaving: this.chainSaving,
      filterSaving: this.filterSaving,
      chainError: this.chainError,
      filterError: this.filterError,
      downloadState: this.downloadState,
      autoSelecting: this.autoSelecting,
      pingingNodeName: this.pingingNodeName,
      proxyGateReady: this.proxyGateReady,
      proxyGateStatusText: this.proxyGateStatusText,
      proxyGateError: this.proxyGateError,
      proxyRequired: this.proxyRequired,
      blanklessSessionEpoch: this.blanklessSessionEpoch,
      blanklessTransitionTick: this.blanklessTransitionTick,
      updateState: this.updateState
    };
    return snap;
  }

  /** UI signals as of the last PUBLISHED snapshot (hub-closed comparison). */
  private publishedSignals(): ProxyUiPublishSignals {
    const snap: AppUiSnapshot = this.snapshot;
    return this.signalsOf(snap);
  }

  /** UI signals of the CURRENT live state. */
  private liveSignals(): ProxyUiPublishSignals {
    const signals: ProxyUiPublishSignals = {
      state: this.proxySnapshot.state,
      mode: this.proxySnapshot.mode,
      activeNode: this.proxySnapshot.activeNode,
      verifiedExitReady: this.proxySnapshot.verifiedExitReady === true,
      lastError: this.proxySnapshot.lastError,
      gateReady: this.proxyGateReady,
      gateStatusText: this.proxyGateStatusText,
      gateError: this.proxyGateError,
      screeningPhase: this.screeningProgress.phase,
      proxyRequired: this.proxyRequired,
      autoSelecting: this.autoSelecting,
      batchTesting: this.batchTesting,
      pingingNodeName: this.pingingNodeName
    };
    return signals;
  }

  private signalsOf(snap: AppUiSnapshot): ProxyUiPublishSignals {
    const signals: ProxyUiPublishSignals = {
      state: snap.proxySnapshot.state,
      mode: snap.proxySnapshot.mode,
      activeNode: snap.proxySnapshot.activeNode,
      verifiedExitReady: snap.proxySnapshot.verifiedExitReady === true,
      lastError: snap.proxySnapshot.lastError,
      gateReady: snap.proxyGateReady,
      gateStatusText: snap.proxyGateStatusText,
      gateError: snap.proxyGateError,
      screeningPhase: snap.screeningProgress.phase,
      proxyRequired: snap.proxyRequired,
      autoSelecting: snap.autoSelecting,
      batchTesting: snap.batchTesting,
      pingingNodeName: snap.pingingNodeName
    };
    return signals;
  }

  private publish(): void {
    if (this.disposed) {
      return;
    }
    const snap: AppUiSnapshot = this.buildSnapshot();
    this.snapshot = snap;
    for (let i = 0; i < this.listeners.length; i++) {
      try {
        this.listeners[i](snap);
      } catch (err) {
        CoreServices.logger.error(TAG, 'snapshot listener exception: ' + this.errText(err));
      }
    }
  }

  private toast(message: string): void {
    const uiContext: UIContext | null = this.uiContext;
    if (uiContext === null) {
      return;
    }
    try {
      uiContext.getPromptAction().showToast(systemToastOptions(message, 2000));
    } catch (err) {
      // Toasts are best-effort; never let them break a state transition.
    }
  }

  private errText(err: Object | null | undefined): string {
    return err instanceof Error ? err.message : JSON.stringify(err);
  }
}
