import { Wave3Telemetry, monotonicNowMs } from '../../core/performance/Wave3Telemetry';
/**
 * ProxyManager.ets — IProxyManager implementation: the single facade over the
 * mihomo kernel, controller API, ArkWeb proxy override, network automation,
 * and settings persistence.
 *
 * Dependency injection: init() receives ILogger / ISecureVault /
 * IPreferencesStore via CoreContracts, so this branch compiles with ZERO
 * dependency on core/* or proxy/chain/* implementations. Phase 2 wires real
 * implementations in; Phase 1D attaches a chainInjectionBuilder callback
 * (transit/landing YAML + bypass domains) without any circular imports.
 *
 * Proven async-resilience behavior (carried over from ArkWeb-ChatGPT):
 *  - per-process random controller secret (two UUIDs concatenated)
 *  - non-blocking kernel start + bounded /version readiness probe
 *    (120 x 25ms, 6s overall cap)
 *  - applyProxyOverride/removeProxyOverride with 8s timeout
 *  - every controller call sets usingProxy:false and a Bearer secret header
 *  - busy-flag serialization of lifecycle ops; listeners isolated per call
 *
 * Network automation integration:
 *  - manual enable()/disable()/setMode() record manualOverrideNetworkKey =
 *    current network key; the override is cleared automatically when the
 *    watcher reports a DIFFERENT network key (leaving that network).
 *  - on watcher changes: evaluateNetworkPolicy decides; the manager applies
 *    DISABLE_PROXY / ENABLE_STANDARD / ENABLE_CHAINED seamlessly.
 */

import {
  compareProbeWindow, rankLiveRoutes, LatencyHealthController, orderByLatencyHint,
  RouteSample, validLatency
} from './ProxyRankingPolicy';
import { ValidatedPoolCache, poolFingerprint, poolNodeIdentity } from './ValidatedPoolCache';
import { ManualProbeProgress } from './ManualProbeProgress';
import { normalizePoolTargetCount } from './PoolTargetPolicy';
import { ProxyDiagnostics, classifyControlRoute } from './ProxyDiagnostics';
import { HandoffProofDeadline } from './HandoffProofDeadline';
import {
  buildFastAutoSelectShortlist, confirmedAutoSelectUpgrade, AutoSelectConfirmRound
} from './FastAutoSelectPolicy';
import { AutoSwitchPolicy } from './AutoSwitchPolicy';
import { fileIo } from '@kit.CoreFileKit';
import { connection, http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import {
  ILogger,
  IPreferencesStore,
  ISecureVault
} from '../../contracts/CoreContracts';
import { appLogger } from '../../core/logging/SafeLogger';
import {
  AutoSelectScoreWeights,
  ChainAdvancedConfig,
  DirectNetworkGrant,
  TransitSelectionMode,
  HopAttributionResult,
  IProxyManager,
  HopAttributionStatus,
  LandingExitConfig,
  PoolReplenishResult,
  ProxyGroup,
  ProxyMode,
  ProxyNode,
  ProxyRuntimeState,
  ProxySnapshot,
  ProxyTraffic
} from '../../contracts/ProxyContracts';
import { CoreLoadResult, CoreOpResult, CoreStatusResult } from 'libmihomo.so';
import {
  AutomationDecision,
  NetworkAutoAction,
  NetworkAutomationConfig,
  NetworkEnvironmentSnapshot,
  NetworkTransportType
} from '../../contracts/NetworkAutomationContracts';
import { MihomoCore } from './MihomoCore';
import { WebEgressGate } from './WebEgressGate';
import { ListenerPair, proxyListeners } from './ProxyListenerPorts';
import { PROBE_BUSY, ProbePriority, ProxyProbeScheduler } from './ProxyProbeScheduler';
import {
  DEFAULT_CONTROLLER_PORT,
  DEFAULT_MIXED_PORT,
  DEFAULT_CANDIDATE_POOL_SIZE,
  BATCH_PROBE_TIMEOUT_MS,
  CHAIN_PROBE_BUDGET_MS,
  FALLBACK_PROBE_URL,
  FAST_PROBE_TIMEOUT_MS,
  MANUAL_PROBE_TIMEOUT_MS,
  PRIMARY_PROBE_URL,
  WEB_ROUTE_PROOF_URL,
  PROBE_READ_TIMEOUT_PAD_MS,
  PROBE_TIMEOUT_MS
} from './ProxyConstants';
import {
  computeEffectiveConfigDigest,
  computePoolSignature,
  formatBatchRefreshSummary,
  isEmergencyFailoverReason,
  isLifecycleKernelOwned,
  isPortConflictError,
  resetRouteProjection,
  shouldAutoRecoverKernel,
  shouldCloseConnectionsOnSwitch
} from './ProxyRecoveryPolicy';
import {
  AutoScheduleSnapshot,
  clampAutoProbeIntervalSec,
  clampAutoGainMs,
  DEFAULT_AUTO_GAIN_MS,
  clampAutoSwitchCooldownSec,
  DEFAULT_AUTO_PROBE_INTERVAL_SEC,
  DEFAULT_AUTO_SWITCH_COOLDOWN_SEC,
  ProxySettingsStore,
  ProxySettingsSnapshot
} from './ProxySettings';
import { NetworkWatcher } from './NetworkWatcher';
import {
  createDefaultAutomationConfig,
  evaluateNetworkPolicy,
  UNKNOWN_WIFI_HOLD_LABEL
} from './NetworkAutoRuleEngine';
import { Subscriptions } from '../subscription/Subscriptions';
import { BatchRefreshSummary } from '../subscription/Subscriptions';
import { ParsedSubscriptionData } from '../subscription/SubscriptionLoader';
import {
  AUTO_GROUP,
  BuildConfigInput,
  ChainConfigInjection,
  ConfigBuilder,
  isInfoOrJunkNode,
  isInfoOrJunkText,
  STANDARD_EXIT_GROUP
} from '../config/ConfigBuilder';
import {
  CHAIN_PREFIX,
  GROUP_FALLBACK,
  GROUP_NEAR,
  GROUP_PRIMARY,
  GROUP_REMOTE,
  GROUP_PROBE_ONLY,
  resolveTransitNameForChain
} from '../chain/ChainBuilder';
import {
  decodeYamlUnicodeEscapes,
  formatLandingChainName,
  formatTransitName,
  isNearRegionLabel,
  LANDING_ROLE,
  NAME_DELIMITER,
  normalizeLandingRoleName,
  parseStructuredName,
  StructuredNodeName,
  TRANSIT_ROLE
} from '../chain/ChainModel';
import {
  computeNextHeartbeatDelayMs,
  shouldUseFastBurst
} from '../chain/FastFailoverPolicy';
import {
  DEFAULT_MOBILE_STICKY_POLICY,
  NodeHealthStats,
  NodeTopologyMeta,
  PoolTier,
  resolveLastGoodInPool,
  STICKY_ACTION_ACTIVE_FAILING,
  STICKY_ACTION_FAILOVER_DEFERRED,
  STICKY_ACTION_FAILOVER_EXHAUSTED,
  STICKY_ACTION_KEEP,
  STICKY_ACTION_OFFLINE,
  STICKY_ACTION_RECOVERED,
  STICKY_ACTION_SWITCH_FAILED,
  STICKY_ATTRIBUTION_EXIT_OR_TRANSIT_FAIL,
  STICKY_ATTRIBUTION_FRONT_FAIL,
  STICKY_ATTRIBUTION_OFFLINE,
  STICKY_ATTRIBUTION_OK,
  STICKY_PROBE_FAIL,
  STICKY_PROBE_OFFLINE,
  StickyProbeFn,
  StickySwitchFn,
  StickyTickDecision
} from '../chain/StickyHealthController';

// Re-exported so callers that already depend on the manager module (e.g. the
// multi-subscription refresh glue) can reuse the pure toast formatter.
export { formatBatchRefreshSummary };

interface DelayResponse {
  delay: number;
  message?: string;
}

interface SelectionBody {
  name: string;
}

interface ConnectionsBody {
  downloadTotal: number;
  uploadTotal: number;
  connections: Array<Object> | null;
}

interface ControlResult {
  ok: boolean;
  body: string;
  error?: string;
  statusCode?: number;
}

interface EnableResult {
  ok: boolean;
  superseded?: boolean;
  error?: string;
}

/** Subset of mihomo's `GET /proxies/<name>` response we consume. */
interface MihomoProxyHistoryEntry {
  time: string;
  delay: number;
}

interface MihomoProxyInfo {
  name: string;
  type: string;
  now?: string;
  all?: Array<string>;
  history?: Array<MihomoProxyHistoryEntry>;
}

/** Subset of mihomo's `GET /proxies` response we consume. */
interface MihomoProxiesResponse {
  proxies: Record<string, MihomoProxyInfo>;
}

/** One concurrent probe result (input order kept for deterministic ties). */
export interface NodeProbeOutcome {
  name: string;
  delay: number;
  index: number;
}

/** Result of the bounded user-triggered auto-select confirmation race. */
interface FastManualAutoSelectResult {
  best: RouteSample | null;
  probed: number;
  keptIncumbent: boolean;
}

/** Auto-select probe candidates plus the group the winner is selected in. */
interface AutoSelectPlan {
  candidates: Array<string>;
  targetGroup: string;
  exhaustedHandoff?: HandoffProbeBatch;
}

/** Only the current boot plan can skip a completely spent first wave. */
interface HandoffProbeBatch {
  epoch: number;
  networkId: number;
  startedAt: number;
  names: Array<string>;
}

/**
 * Result of one live `GET /proxies/<group>` read.
 *
 * `ok === false` means the CONTROLLER read failed (transport error, HTTP
 * 5xx, malformed body) — a TRANSIENT condition that must never be conflated
 * with a genuinely empty group (`ok === true, members: []`). Callers use this
 * to (a) earn the bounded cold-boot retry, (b) avoid a full kernel restart on
 * a node tap, and (c) avoid recording a fake timeout for a node that was
 * never probed.
 */
export interface GroupMembersFetchResult {
  ok: boolean;
  members: Array<string>;
}

/**
 * Group membership captured while walking the live active-selection chain.
 * Reused by the boot plan so `startCore()` does not fetch the same
 * `/proxies/<group>` documents a second time.
 */
interface LiveGroupMembers {
  byGroup: Map<string, Array<string>>;
}

/** Live mihomo selection target resolved from a chained-mode node tap. */
interface ChainedSelectionTarget {
  /** Group that actually accepts the chain name (自动容灾优选 by default). */
  group: string;
  /** Structured chain name (`落地出口 | <airport> | <label>`). */
  node: string;
}

/**
 * Numeric-only sub-phase timings of ONE buildActiveConfig() pass (ms).
 *
 * Cold-start `config` used to be a single opaque number (462 ms median). The
 * split makes the remaining duplication visible in the boot log:
 *   - inputs: settings snapshot + subscription pool acquisition (a cache hit
 *     after the generation-validated enabled-pool cache),
 *   - chain:  the transit/landing chain injection builder (decrypt + YAML),
 *   - yaml:   ConfigBuilder.buildMihomoConfig(),
 *   - write:  open -> write -> close -> rename of the active config file.
 */
export interface ConfigBuildTiming {
  inputsMs: number;
  chainMs: number;
  yamlMs: number;
  writeMs: number;
}

/** All-zero timing for a build that failed before a phase could run. */
export function emptyConfigBuildTiming(): ConfigBuildTiming {
  const timing: ConfigBuildTiming = {
    inputsMs: 0,
    chainMs: 0,
    yamlMs: 0,
    writeMs: 0
  };
  return timing;
}

/**
 * One numeric-only boot telemetry sample. Rendered by formatBootTiming();
 * contains milliseconds/flags ONLY — never a node name, URL or secret.
 */
export interface BootTimingSample {
  configMs: number;
  kernelMs: number;
  readyMs: number;
  /** Residual wait on the web-proxy apply after the kernel became ready. */
  applyJoinMs: number;
  /** TOTAL applyWebProxy() callback latency (start -> resolved). */
  applyTotalMs: number;
  verifyMs: number;
  probeWallMs: number;
  fastGate: boolean;
  totalMs: number;
  slot0: boolean;
  cfgInputsMs: number;
  cfgChainMs: number;
  cfgYamlMs: number;
  cfgWriteMs: number;
  /** Boot-relative timestamp of the fail-closed gate opening (-1 = never). */
  fastGateOpenMs: number;
}

/**
 * Render the single-line `boot timing:` telemetry contract.
 *
 * `fastGateOpen` is the boot-relative moment the fail-closed gate opened
 * (an immediate `fastGateOpen at=…` line is logged at that instant too);
 * this line is emitted later and must never be used as the gate-release
 * timestamp. Pure + exported so the exact numeric-only shape is unit-tested.
 */
export function formatBootTiming(sample: BootTimingSample): string {
  return 'boot timing: config=' + sample.configMs.toString() + 'ms kernel=' +
    sample.kernelMs.toString() + 'ms ready=' + sample.readyMs.toString() +
    'ms applyTotal=' + sample.applyTotalMs.toString() + 'ms applyJoin=' +
    sample.applyJoinMs.toString() + 'ms verify=' + sample.verifyMs.toString() +
    'ms probeWall=' + sample.probeWallMs.toString() + 'ms fastGate=' +
    (sample.fastGate ? '1' : '0') + ' fastGateOpen=' +
    sample.fastGateOpenMs.toString() + 'ms cfgInputs=' +
    sample.cfgInputsMs.toString() + 'ms cfgChain=' + sample.cfgChainMs.toString() +
    'ms cfgYaml=' + sample.cfgYamlMs.toString() + 'ms cfgWrite=' +
    sample.cfgWriteMs.toString() + 'ms total=' + sample.totalMs.toString() +
    'ms slot0=' + (sample.slot0 ? '1' : '0');
}

/** Result of building + atomically writing the live mihomo config. */
interface ActiveConfigResult {
  candidateYaml?: string;
  candidateSettings?: ProxySettingsSnapshot;
  candidateNodes?: Array<ProxyNode>;
  candidateRevision?: number;
  ok: boolean;
  error?: string;
  configPath: string;
  exitGroup: string;
  mixedPort: number;
  controllerPort: number;
  /** Signature of the real candidate pool baked into this config. */
  signature: string;
  digest: string;
  standardYamlDigest: string;
  /**
   * CHAINED fast-boot seed: the exact strict 2-hop landing chains the chain
   * composer just baked into the `自动容灾优选` group. Empty unless EVERY
   * minted member is a strict landing chain — see
   * `extractPreseededFallbackChains()`.
   */
  preseededFallbackChains: Array<string>;
  /** Numeric-only sub-phase breakdown of this build. */
  timing: ConfigBuildTiming;
}

export interface HopProbeContext {
  request: number;
  generation: number;
  epoch: number;
  networkId: number;
  manualRevision: number;
  selectionRevision: number;
  activeNode: string;
  frontNode: string;
  mode: ProxyMode;
  topology: string;
}

/** Optional chain-injection provider wired by Phase 1D/Phase 2 (no import cycle). */
export type ChainInjectionBuilder = () => Promise<ChainConfigInjection | null>;

const TAG: string = 'ProxyManager';
/**
 * Readiness probe cadence (ms) and overall cap (ms). Iteration 32A tightened
 * 25 -> 15 ms; the handoff fast-boot pass now settles on 25 ms, which keeps
 * the first `/version` probe immediate while avoiding a tight IPC spin on the
 * main JS thread during a Wi-Fi -> cellular boot. The WALL-CLOCK cap
 * (READY_PROBE_CAP_MS) is unchanged and still bounds a frozen kernel without
 * stretching a healthy boot: the first `/version` probe fires immediately and
 * every retry sleeps one interval, so the deadline check alone decides.
 */
const READY_PROBE_INTERVAL_MS: number = 25;
const READY_PROBE_MAX_TRIES: number = 200;
const READY_PROBE_CAP_MS: number = 6000;
/** Foreground liveness: grace before the single re-probe after a failed /version (ms). */
const KERNEL_RECOVERY_RETRY_MS: number = 300;
/**
 * Hard cap on `MihomoCore.start()`. A frozen kernel parse/start must never
 * latch `busy` forever: on timeout the kernel is stopped and the lifecycle
 * fails closed so the next enable/restart can retry.
 */
const KERNEL_START_TIMEOUT_MS: number = 20000;
// The timeout handler already requested teardown. Never await a second stop
// on that path, even if the native worker cannot return.
const KERNEL_START_TIMEOUT_RESULT: CoreOpResult = {
  ok: false, error: 'kernel start timed out after 20000ms'
};
/** Port-conflict retry: socket release grace before the single kernel restart (ms). */
const PORT_CONFLICT_RETRY_MS: number = 250;
/**
 * Fast verified boot race sizing. Stage 1 probes a single primary URL in
 * bounded waves so a working airport reaches RUNNING in ~1.5-2.5 s instead of
 * scanning all 60 candidates with dual-URL 4 s budgets.
 *
 * Race six candidates concurrently. Keep the dial budget above the observed
 * 1.45-2.20 s two-hop dial time and collect competing samples before selection.
 * A separate web proof gates egress.
 */
const STARTUP_PROBE_CONCURRENCY: number = 8;
/**
 * Per-probe wall-clock budget (ms). MUST stay well above the measured
 * 1.45-2.20 s 2-hop dial + TLS wall-clock: `unified-delay` under-reports the
 * real cost by ~5x, and a budget near the reported ~300 ms (or the old
 * 1800 ms) 504s healthy chains right as they are about to answer.
 */
const STARTUP_PROBE_TIMEOUT_MS: number = CHAIN_PROBE_BUDGET_MS;
/**
 * Collect competing samples during the remembered-route proof, before
 * releasing the first document load through the verified exit.
 */
export const PIPELINED_BG_VERIFY_HEADSTART_MS: number = 350;
/**
 * Iter 44C: hard wall-clock health bar for the ONE pipelined slot-0 probe (ms).
 *
 * Mihomo's `unified-delay` reports only ~300 ms for a healthy 2-hop chain,
 * while the REAL dial+TLS wall clock is 1.45-2.20 s. A degraded/retrying
 * chain (the iter43 flaky-route defect: `slot0` returned a plausible ~300 ms
 * unified delay while real page loads hit `ERR_CONNECTION_CLOSED` /
 * `NetworkTransactionTimeout` in 5/7 runs) exceeds 3.2 s of wall clock even
 * though `/delay` still answers with a positive number. The slot-0 fast path
 * must therefore never trust the reported delay alone.
 */
export const PIPELINED_SLOT0_MAX_WALL_MS: number = 3200;

/**
 * Hard wall-clock cap for the ONE pipelined remembered-route web probe (ms).
 *
 * The remembered route is a HINT from the previous network, not a proof. On
 * cellular a stale remembered exit can hang far longer than the healthy
 * 1.45-2.20 s window, so this probe is capped tightly: on timeout the boot
 * falls straight into the parallel Wave-1 race (`fastBootRaceConfig(true)`)
 * instead of serializing another multi-second wait in front of it.
 */
const REMEMBERED_BOOT_PROBE_TIMEOUT_MS: number = 2200;
const REMEMBERED_BOOT_CHAINED_PROBE_TIMEOUT_MS: number = CHAIN_PROBE_BUDGET_MS;

// On a bearer change the first real web proof owns the link. A still-pending
// proof gets a bounded parallel reserve, never a second concurrent group write.
const HANDOFF_RESERVE_DELAY_MS: number = 250;
const CROSS_BEARER_RESERVE_DELAY_MS: number = 250;
const HANDOFF_RESERVE_MAX_PROBES: number = 3;
const HANDOFF_RESERVE_FAIL_FAST_MS: number = 1500;
const HANDOFF_SETTLE_MS: number = 500;
const STANDBY_REUSE_VERSION_TIMEOUT_MS: number = 150;
const STANDBY_REUSE_CONNECTION_CLEAR_TIMEOUT_MS: number = 100;
// Several apps can be listening to the same bearer. Keep a full proof in
// each but let the visible one have priority over speculative measurements.
const HIDDEN_HANDOFF_RESERVE_DELAY_MS: number = 1000;
const HIDDEN_HANDOFF_PROBES: number = 2;
const HANDOFF_RANKING_RECHECK_MS: number = 5000;

/**
 * Iter 44C: pure wall-clock health predicate for the pipelined slot-0 probe.
 *
 * Healthy requires BOTH a positive `/delay` verdict AND a positive wall-clock
 * duration no longer than `PIPELINED_SLOT0_MAX_WALL_MS` (inclusive: exactly
 * 3200 ms is still healthy, 3201 ms is degraded). `delayMs <= 0` covers a
 * timeout / HTTP failure; `STICKY_PROBE_OFFLINE` (-2) is not a node verdict
 * and fails this predicate too, but its caller keeps the offline semantics
 * (no synthetic failure is recorded for it). Non-finite inputs fail closed.
 */
export function isPipelinedSlot0Healthy(delayMs: number, probeWallMs: number): boolean {
  if (!Number.isFinite(delayMs) || !Number.isFinite(probeWallMs)) {
    return false;
  }
  return delayMs > 0 && probeWallMs > 0 && probeWallMs <= PIPELINED_SLOT0_MAX_WALL_MS;
}
/**
 * Keep the public fast-boot settings compatible. The manager also applies a
 * minimum comparison window and never stops on the success count alone.
 */
const STARTUP_TARGET_SUCCESSES: number = 1;
const STARTUP_GRACE_AFTER_FIRST_MS: number = 50;
/**
 * Wave 1 size: 6 boot candidates — the persisted fast pack / remembered
 * route first, then the most diverse proven nodes. A failed wave immediately
 * expands to the next 6, so coverage stays complete without 12-way 2-hop dial
 * contention.
 */
const STARTUP_WAVE_SIZE: number = 8;
/**
 * Shared wall-clock cap for the primary and fallback comparisons across
 * both regions. Two-hop probes can take about 2 s of wall-clock time.
 */
export const STARTUP_TOTAL_BUDGET_MS: number = 10000;
/** Manual auto-select retains its own shorter selection deadline. */
const MANUAL_TOTAL_BUDGET_MS: number = 7500;
const MANUAL_ROUTE_SWITCH_BUDGET_MS: number = 4000;
/** User auto-select pre-screens a small shortlist, then confirms its best two. */
const MANUAL_PROBE_CONCURRENCY: number = 8;
const MANUAL_AUTO_SELECT_PROBE_TIMEOUT_MS: number = FAST_PROBE_TIMEOUT_MS;
const MANUAL_TARGET_SUCCESSES: number = 2;
const MANUAL_GRACE_AFTER_FIRST_MS: number = 250;
const MANUAL_WAVE_SIZE: number = 12;

/**
 * Fast-boot race tuning (pure data, unit-tested by ProxyGatePolicy.test.ets).
 * Exported so the EMPIRICAL fail-closed contract is pinned: a regression back
 * to 12-way contention or an 1800 ms 2-hop probe budget fails the suite
 * instead of the device.
 */
export interface FastBootRaceConfig {
  concurrency: number;
  probeTimeoutMs: number;
  targetSuccesses: number;
  graceAfterFirstMs: number;
  firstWaveSize: number;
}

/** Race config for a boot (`initial`) or manual `"自动选优"` pass. */
export function fastBootRaceConfig(initial: boolean): FastBootRaceConfig {
  if (initial) {
    const boot: FastBootRaceConfig = {
      concurrency: STARTUP_PROBE_CONCURRENCY,
      probeTimeoutMs: STARTUP_PROBE_TIMEOUT_MS,
      targetSuccesses: STARTUP_TARGET_SUCCESSES,
      graceAfterFirstMs: STARTUP_GRACE_AFTER_FIRST_MS,
      firstWaveSize: STARTUP_WAVE_SIZE
    };
    return boot;
  }
  const manual: FastBootRaceConfig = {
    concurrency: MANUAL_PROBE_CONCURRENCY,
    probeTimeoutMs: MANUAL_AUTO_SELECT_PROBE_TIMEOUT_MS,
    targetSuccesses: MANUAL_TARGET_SUCCESSES,
    graceAfterFirstMs: MANUAL_GRACE_AFTER_FIRST_MS,
    firstWaveSize: MANUAL_WAVE_SIZE
  };
  return manual;
}

/**
 * Probe candidate cap: the FULL 60-slot pool (DEFAULT_CANDIDATE_POOL_SIZE) so
 * every imported airport participates in auto-select / warm-reserve rotation.
 */
const AUTO_PROBE_MAX_CANDIDATES: number = DEFAULT_CANDIDATE_POOL_SIZE;

/**
 * Cold-boot exit-verification retry policy (pure, unit-tested by
 * ProxyGatePolicy.test.ets).
 *
 * A cold boot can hit ONE transient controller hiccup — e.g. a single 504 on
 * the chained-exit group probe while the raw chained egress is healthy — and
 * used to fail the whole boot closed. Exactly ONE bounded re-probe is now
 * allowed. The gate stays 100% fail-closed: a second failure, an offline
 * device, or a non-transient failure ends verification immediately, so the
 * caller keeps `verifiedExitReady = false`, publishes ERROR and never opens
 * the ArkWeb gate, never falls back to direct traffic and never falls back
 * to plain 1-hop transit nodes in chained mode.
 */
export function shouldRetryColdBootVerification(attempt: number, maxRetries: number,
  timedOutOrTransient: boolean, isOffline: boolean): boolean {
  if (isOffline || !timedOutOrTransient) {
    return false;
  }
  if (!Number.isFinite(attempt) || !Number.isFinite(maxRetries)) {
    return false;
  }
  return attempt >= 0 && attempt < maxRetries;
}

/** Exactly ONE bounded cold-boot re-probe (any second failure fails closed). */
export const COLD_BOOT_VERIFY_MAX_RETRIES: number = 1;
/** Short backoff before the single cold-boot re-probe (ms). */
export const COLD_BOOT_VERIFY_RETRY_BACKOFF_MS: number = 250;
/**
 * Wall-clock cap for the single retry race (ms). The retry must fit a FULL
 * 2-hop probe: measured 1.45-2.20 s dial + TLS wall-clock while
 * `unified-delay` under-reports it as ~300 ms, so 5500 ms matches the boot
 * probe budget. Backoff + retry adds at most 5750 ms (250 + 5500) past the
 * normal fast-boot budget, while a healthy boot still succeeds on attempt #1
 * with 0 ms added overhead.
 */
export const COLD_BOOT_VERIFY_RETRY_BUDGET_MS: number = 5500;
/** On-disk filename of the live kernel config (controller secret inside). */
const ACTIVE_CONFIG_FILENAME: string = '/mihomo_active.yaml';

/**
 * Best-effort unlink of the generated active mihomo config. The file carries
 * the runtime controller secret and node credentials, so it must not linger
 * at rest in the app sandbox after the proxy stops. Removing an already
 * absent file is harmless (disable/shutdown may race a failed build).
 */
export function removeActiveConfigFile(path: string): void {
  if (path.length === 0) {
    return;
  }
  try {
    fileIo.unlinkSync(path);
  } catch (err) {
    // Already absent or unlink refused: nothing else to clean up.
  }
  // A crash mid-atomic-write can leave the sibling `.tmp` copy behind; it
  // carries the same secrets, so remove it too (best effort).
  try {
    fileIo.unlinkSync(path + '.tmp');
  } catch (err) {
    // No temp file present.
  }
}
/** Max nested-group depth followed when resolving the live leaf proxy. */
const LIVE_GROUP_MAX_DEPTH: number = 4;
/** Sticky health background floor and proactive cadence. */
const STICKY_HEARTBEAT_BG_MS: number = 90000;
const PATROL_BATCH_SIZE: number = 4;
/** Rolling warm-reserve probes per healthy tick (60-pool refresh). */
const WARM_RESERVE_BATCH_SIZE: number = 8;
const VALIDATED_POOL_KEY: string = 'chatgpt.proxy.validated_pool_v1';
const POOL_PERSIST_DEBOUNCE_MS: number = 1000;
const STICKY_PERSIST_MIN_GAP_MS: number = 60000;
/** Silent 30-minute timed subscription/pool refresh while running. */
const TIMED_POOL_REFRESH_MS: number = 30 * 60 * 1000;
/** Timed refresh fetch concurrency (low load: 2 airports at a time). */
const TIMED_REFRESH_CONCURRENCY: number = 2;
/** Preferences key for the persisted sticky reputation (schema v3). */
const STICKY_STATE_KEY: string = 'chatgpt.proxy.sticky_health_v3';

/** Shared cursor for the bounded probe worker pool. */
class ProbeState {
  cursor: number = 0;
}

async function probeWorker(names: Array<string>,
  probeFn: (name: string) => Promise<number>, state: ProbeState,
  out: Array<NodeProbeOutcome>): Promise<void> {
  while (true) {
    const index: number = state.cursor;
    if (index >= names.length) {
      return;
    }
    state.cursor = index + 1;
    let delay: number = -1;
    try {
      delay = await probeFn(names[index]);
    } catch (err) {
      delay = -1;
    }
    const outcome: NodeProbeOutcome = {
      name: names[index],
      delay: delay,
      index: index
    };
    out.push(outcome);
  }
}

/**
 * Probe node/chain names with BOUNDED concurrency (a worker pool of
 * `concurrency` async workers). Total wall time is ~ceil(n / concurrency)
 * probe rounds instead of n sequential probes.
 */
export async function probeConcurrently(names: Array<string>,
  probeFn: (name: string) => Promise<number>, concurrency: number): Promise<Array<NodeProbeOutcome>> {
  const out: Array<NodeProbeOutcome> = [];
  if (names.length === 0) {
    return out;
  }
  const limit: number = concurrency > 0 ? concurrency : 1;
  const workerCount: number = Math.min(limit, names.length);
  const state: ProbeState = new ProbeState();
  const workers: Array<Promise<void>> = [];
  for (let i = 0; i < workerCount; i++) {
    workers.push(probeWorker(names, probeFn, state, out));
  }
  await Promise.all(workers);
  return out;
}

/**
 * Lowest positive delay wins; ties break on input order. Returns null when
 * every probe failed (delay <= 0).
 */
export function pickFastestProbe(outcomes: Array<NodeProbeOutcome>): NodeProbeOutcome | null {
  let best: NodeProbeOutcome | null = null;
  for (let i = 0; i < outcomes.length; i++) {
    const o: NodeProbeOutcome = outcomes[i];
    if (!validLatency(o.delay)) {
      continue;
    }
    if (best === null || o.delay < best.delay ||
      (o.delay === best.delay && o.index < best.index)) {
      best = o;
    }
  }
  return best;
}

/** True for mihomo built-in targets that must never be probed as proxies. */
function isBuiltinProxyName(name: string): boolean {
  // Trim so ` DIRECT ` cannot sneak past the check while the kernel resolves
  // it to the builtin outbound.
  const upper: string = name.trim().toUpperCase();
  return upper === 'DIRECT' || upper === 'REJECT' || upper === 'REJECT-DROP' ||
    upper === 'PASS' || upper === 'COMPATIBLE' || upper === 'GLOBAL';
}

/**
 * True for groups generated by ConfigBuilder/ChainBuilder (not selectable
 * leaves). Kept in lock-step with the exported group-name constants so a
 * rename can never drift between the builder, subscriptions and the UI.
 */
function isGeneratedGroupName(name: string): boolean {
  return name === STANDARD_EXIT_GROUP || name === GROUP_PRIMARY ||
    name === AUTO_GROUP || name === GROUP_FALLBACK ||
    name === GROUP_NEAR || name === GROUP_REMOTE || name === GROUP_PROBE_ONLY;
}

/**
 * Junk-test text for a live member name. Structured chain names carry the
 * subscription display name in the airport slot, so only the LABEL is tested
 * (an airport literally named "…交流群…" must not drop its real chains).
 */
function junkTextOfProbeCandidate(name: string): string {
  const parsed = parseStructuredName(name);
  return parsed.role === 'plain' ? name : parsed.label;
}

function isProbePlaceholderText(text: string): boolean {
  const lower: string = text.toLowerCase();
  return lower.indexOf('客户端') >= 0 || lower.indexOf('若无') >= 0 ||
    lower.indexOf('更换客户端') >= 0 || lower.indexOf('更新节点') >= 0;
}

/** Filter a live group member list down to real, probeable proxy names. */
function filterProbeCandidates(members: Array<string>, landingOnly: boolean = false,
  fullSweep: boolean = true): Array<string> {
  const out: Array<string> = [];
  const seen: Set<string> = new Set<string>();
  for (const name of members) {
    if (typeof name !== 'string' || name.length === 0 || seen.has(name) ||
      (landingOnly && !isStrictLandingChainName(name)) || isBuiltinProxyName(name) ||
      isGeneratedGroupName(name) || isInfoOrJunkText(junkTextOfProbeCandidate(name)) ||
      isProbePlaceholderText(junkTextOfProbeCandidate(name))) {
      continue;
    }
    seen.add(name);
    out.push(name);
    if (!fullSweep && out.length >= AUTO_PROBE_MAX_CANDIDATES) { break; }
  }
  return out;
}

function isAsciiAlnum(ch: string): boolean {
  const c: number = ch.charCodeAt(0);
  return (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122);
}

/** Word-boundary aware ASCII token test (so "RUS" never matches "US"). */
function hasAsciiToken(text: string, token: string): boolean {
  let from: number = 0;
  while (from <= text.length - token.length) {
    const idx: number = text.indexOf(token, from);
    if (idx < 0) {
      return false;
    }
    const beforeOk: boolean = idx === 0 || !isAsciiAlnum(text.charAt(idx - 1));
    const end: number = idx + token.length;
    const afterOk: boolean = end >= text.length || !isAsciiAlnum(text.charAt(end));
    if (beforeOk && afterOk) {
      return true;
    }
    from = idx + 1;
  }
  return false;
}

/** A foreground, manually requested measurement pass. No selection or routing mutations. */
export interface ManualProbeScan {
  targets: Array<string>;
  remaining: Array<string>;
  concurrency: number;
  stopReason: () => string;
  current: () => boolean;
  measure: (name: string) => Promise<number>;
  finish: () => void;
}

/** Probe nearby regions first. These values determine work order, never the live winner. */
export function autoSelectRegionRank(name: string): number {
  const lower: string = name.toLowerCase();
  if (lower.indexOf('美国') >= 0 || lower.indexOf('united states') >= 0 ||
    lower.indexOf('🇺🇸') >= 0 || hasAsciiToken(lower, 'us') ||
    lower.indexOf('洛杉矶') >= 0 || lower.indexOf('los angeles') >= 0 ||
    lower.indexOf('圣何塞') >= 0 || lower.indexOf('san jose') >= 0 ||
    lower.indexOf('西雅图') >= 0 || lower.indexOf('seattle') >= 0) {
    return 5;
  }
  if (lower.indexOf('日本') >= 0 || lower.indexOf('东京') >= 0 ||
    lower.indexOf('東京') >= 0 || lower.indexOf('大阪') >= 0 ||
    lower.indexOf('🇯🇵') >= 0 || lower.indexOf('japan') >= 0 ||
    lower.indexOf('tokyo') >= 0 || lower.indexOf('osaka') >= 0 ||
    hasAsciiToken(lower, 'jp')) {
    return 2;
  }
  if (lower.indexOf('新加坡') >= 0 || lower.indexOf('狮城') >= 0 ||
    lower.indexOf('獅城') >= 0 || lower.indexOf('🇸🇬') >= 0 ||
    lower.indexOf('singapore') >= 0 || hasAsciiToken(lower, 'sg')) {
    return 4;
  }
  if (lower.indexOf('台湾') >= 0 || lower.indexOf('台灣') >= 0 ||
    lower.indexOf('台北') >= 0 || lower.indexOf('🇹🇼') >= 0 ||
    lower.indexOf('taiwan') >= 0 || lower.indexOf('taipei') >= 0 ||
    hasAsciiToken(lower, 'tw')) {
    return 1;
  }
  if (lower.indexOf('香港') >= 0 || lower.indexOf('🇭🇰') >= 0 ||
    lower.indexOf('hong kong') >= 0 || lower.indexOf('hongkong') >= 0 ||
    hasAsciiToken(lower, 'hk')) {
    return 0;
  }
  return isNearRegionLabel(name) ? 3 : 6;
}

/** Fair turns within a region/provider pair keep a long first provider from taking every slot.
 * Order is only a probe hint. Winners still require a fresh successful delay measurement. */
function drainProbeBuckets(buckets: Map<string, Array<string>>, out: Array<string>, limit: number): void {
  const keys: Array<string> = [];
  buckets.forEach((_rows: Array<string>, key: string): void => { keys.push(key); });
  keys.sort();
  let active: Array<Array<string>> = [];
  for (const key of keys) {
    const rows: Array<string> | undefined = buckets.get(key);
    if (rows !== undefined) { active.push(rows); }
  }
  for (let offset: number = 0; active.length > 0 && out.length < limit; offset++) {
    const remaining: Array<Array<string>> = [];
    for (const rows of active) {
      out.push(rows[offset]);
      if (out.length >= limit) { return; }
      if (offset + 1 < rows.length) { remaining.push(rows); }
    }
    active = remaining;
  }
}

export function prioritizeAutoSelectNodes(nodes: Array<ProxyNode>, cap: number): Array<string> {
  const near: Map<string, Array<string>> = new Map<string, Array<string>>();
  const far: Map<string, Array<string>> = new Map<string, Array<string>>();
  const seen: Set<string> = new Set<string>();
  for (const node of nodes) {
    if (!node.name || seen.has(node.name) || isInfoOrJunkNode(node) || isBuiltinProxyName(node.name) ||
      isGeneratedGroupName(node.name)) { continue; }
    seen.add(node.name);
    const region: string = node.regionCode || '';
    const rank: number = autoSelectRegionRank(region.length > 0 && region !== 'ZZ' && region !== 'OTHER'
      ? region : node.name);
    const key: string = rank.toString() + '\n' + (node.airport || '').trim();
    const buckets: Map<string, Array<string>> = rank <= 4 ? near : far;
    let bucket: Array<string> | undefined = buckets.get(key);
    if (bucket === undefined) {
      bucket = [];
      buckets.set(key, bucket);
    }
    bucket.push(node.name);
  }
  const out: Array<string> = [];
  const size: number = cap > 0 ? cap : AUTO_PROBE_MAX_CANDIDATES;
  drainProbeBuckets(near, out, size);
  drainProbeBuckets(far, out, size);
  return out;
}

/** Preserve the real names minted by the kernel config, including collision
 * suffixes. Interleave nearby regions and subscriptions before distant paths. */
function orderedChainSweep(members: Array<string>, nodes: Array<ProxyNode>): Array<string> {
  const indexes: NodeLookupIndexes = buildNodeLookupIndexes(nodes);
  const near: Map<string, Array<string>> = new Map<string, Array<string>>();
  const far: Map<string, Array<string>> = new Map<string, Array<string>>();
  for (const name of filterProbeCandidates(members, true, true)) {
    const parsed: StructuredNodeName = parseStructuredName(name);
    const node: ProxyNode | undefined = resolveFrontNodeForCandidate(name,
      indexes.byName, indexes.byAirportLabel, indexes.byLabel);
    const region: string = node?.regionCode ?? '';
    const rank: number = autoSelectRegionRank(region && region !== 'ZZ' && region !== 'OTHER'
      ? region : parsed.label);
    const key: string = rank.toString() + '\n' + parsed.airport;
    const buckets: Map<string, Array<string>> = rank <= 4 ? near : far;
    let bucket: Array<string> | undefined = buckets.get(key);
    if (bucket === undefined) {
      bucket = [];
      buckets.set(key, bucket);
    }
    bucket.push(name);
  }
  const out: Array<string> = [];
  drainProbeBuckets(near, out, members.length);
  drainProbeBuckets(far, out, members.length);
  return out;
}

/**
 * Move the last-known-good route to the FRONT of a fresh auto-select plan.
 *
 * The verified boot race front-loads the previous active node so a still-alive
 * route is re-verified with a single probe (~250 ms) instead of waiting behind
 * a dozen unrelated candidates. Order-stable (only the preferred name moves),
 * and a preferred name outside the plan leaves the list untouched.
 */
export function frontLoadAutoSelectCandidate(candidates: Array<string>,
  preferred: string): Array<string> {
  if (preferred.length === 0) {
    return candidates;
  }
  const index: number = candidates.indexOf(preferred);
  if (index <= 0) {
    return candidates;
  }
  const out: Array<string> = candidates.slice();
  out.splice(index, 1);
  out.unshift(preferred);
  return out;
}

/**
 * Effective runtime mode for a config build.
 *
 * STRICT chained exit: when `chainAdvanced.enabled` is true the runtime is
 * ALWAYS chained, regardless of any legacy persisted mode. The old
 * `disableInternal()` used to overwrite `settings.mode = DIRECT`, which made
 * the next 开启代理 silently boot plain 1-hop airport nodes with no landing
 * chain configured. A DIRECT mode without the chain is normalized to STANDARD
 * (a running proxy must always have a real routing mode).
 *
 * P1-3: a persisted CHAINED mode with `chainAdvanced.enabled === false` is
 * ALSO healed to STANDARD. A partial write / kill between `saveChainConfig`
 * (which persists `enabled = false` first) and `setMode(STANDARD)` used to
 * leave exactly that combination, and the next enable then failed closed with
 * `链式出口（链式）未就绪` on every retry while the UI showed the chain off.
 */
export function resolveEffectiveProxyMode(snapshotMode: ProxyMode, chainEnabled: boolean,
  applyModeFromSettings: boolean, currentMode: ProxyMode): ProxyMode {
  if (chainEnabled) {
    return ProxyMode.CHAINED;
  }
  const mode: ProxyMode = applyModeFromSettings ? snapshotMode : currentMode;
  if (mode === ProxyMode.DIRECT || mode === ProxyMode.CHAINED) {
    return ProxyMode.STANDARD;
  }
  return mode;
}

/**
 * Fail-closed error when CHAINED mode has no enabled subscription at all.
 * Exported so the UI/tests share the exact user-facing Chinese wording.
 */
export const CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR: string =
  '请至少启用 1 个订阅作为链式前置机场';

/** Empty string when at least one subscription is enabled, else the error. */
export function chainedPoolStartError(enabledSubscriptionCount: number): string {
  return enabledSubscriptionCount > 0 ? '' : CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR;
}

/**
 * User-facing reason a manual tap cannot start because another lifecycle op
 * (heartbeat probe, quick ping, batch test) still owns the kernel.
 */
export const SELECTION_BUSY_ERROR: string = '正在测速或切换中，请稍候再试';
/** Cooldown after a failed hot reload before background callers retry (ms). */
export const HOT_RELOAD_FAILURE_COOLDOWN_MS: number = 180000;
/** Cooperative wait before a tap gives up on a busy kernel (ms). */
export const SELECTION_BUSY_WAIT_MS: number = 10000;
/** Busy-flag poll cadence during that wait (ms). */
export const SELECTION_BUSY_POLL_MS: number = 150;

/**
 * Pure: must a manual node tap wait/refuse before it may own the kernel?
 *
 * A tap supersedes probes and maintenance preparation. Only a lifecycle
 * owner or an actual route write can delay it.
 */
export function shouldWaitForSelectionIdle(busy: boolean, autoSelecting: boolean,
  maintenanceRunning: boolean): boolean {
  // Background probing and pool preparation are cancellable. A manual tap
  // supersedes them, while a lifecycle owner remains serialized.
  return busy;
}

/** Auto-select results are stale as soon as the user taps a specific node. */
export function shouldCommitAutoSelection(initial: boolean, startedRevision: number,
  currentRevision: number): boolean {
  return initial || startedRevision === currentRevision;
}

/**
 * A tapped 池外 node that times out during the chained rebuild must NEVER
 * strand the runtime in ERROR: the one-shot preference is dropped and the
 * last VERIFIED 2-hop chain stays live. Exported so the UI/tests share the
 * exact user-facing Chinese wording.
 */
export const OUT_OF_POOL_TIMEOUT_ERROR: string = '该节点当前超时，已保持原可用链式线路';

/**
 * P1-7: user-facing reason the live route is dead and NO verified replacement
 * exists (an emergency failover ran out of candidates). Exported so the UI and
 * tests share the exact wording.
 */
export const FAILOVER_EXHAUSTED_ERROR: string = '当前线路不可用，暂无可用备用线路';

/**
 * Delay until the next sticky heartbeat after one tick.
 *
 * Healthy (`failStreak === 0`) keeps the user's normal interval; the first
 * failed active probe (and only while online) switches the very next delay to
 * the 10 s fast-retry burst, so a dead node is confirmed in ~15–20 s. Offline
 * is a transport handoff, not a node failure, so it never bursts.
 */
export function computeStickyRescheduleDelayMs(normalIntervalSec: number, failStreak: number,
  online: boolean): number {
  const streak: number = shouldUseFastBurst(failStreak, online) ? failStreak : 0;
  return computeNextHeartbeatDelayMs(normalIntervalSec, streak);
}

/**
 * One live controller group considered for a standard-mode selection.
 * Built from `GET /proxies`; only `type === 'Selector'` groups accept PUT.
 */
export interface SelectorGroupInfo {
  name: string;
  type: string;
  members: Array<string>;
}

/**
 * Find the REAL Selector group + exact live member name for a tapped node.
 *
 * This is the standard-mode fallback when the remembered `activeGroup` is
 * stale (mode toggle, config rebuild) or empty: the controller is the only
 * source of truth for which Selector currently lists the node. Matching is
 * exact OR YAML-Unicode-decoded, because airports ship the same label both
 * raw and escaped. `preferredGroup` wins when it is itself a matching
 * Selector; otherwise the first matching Selector is returned.
 */
export function pickSelectorGroupForNode(groups: Array<SelectorGroupInfo>, requested: string,
  preferredGroup: string): ChainedSelectionTarget | null {
  if (requested.length === 0) {
    return null;
  }
  const decoded: string = decodeYamlUnicodeEscapes(requested);
  let fallback: ChainedSelectionTarget | null = null;
  for (let i = 0; i < groups.length; i++) {
    const group: SelectorGroupInfo = groups[i];
    if (group.type !== 'Selector') {
      continue;
    }
    for (let j = 0; j < group.members.length; j++) {
      const member: string = group.members[j];
      if (member === requested || decodeYamlUnicodeEscapes(member) === decoded) {
        const hit: ChainedSelectionTarget = { group: group.name, node: member };
        if (group.name === preferredGroup) {
          return hit;
        }
        if (fallback === null) {
          fallback = hit;
        }
        break;
      }
    }
  }
  return fallback;
}

/**
 * STRICT CHAIN invariant: a selection target must be a 2-hop landing chain
 * (`<landing> | <airport> | <label>`), never a plain 1-hop subscription name.
 */
export function isStrictLandingChainName(raw: string): boolean {
  const parsed: StructuredNodeName | null = parseChainNameParts(raw);
  return parsed !== null && parsed.role === 'landing';
}

/**
 * Decision for the pipelined remembered-route fast gate (iter35a).
 *
 * Eligibility for trying a remembered route before the full race. The caller
 * must select it and pass a fresh probe before opening the gate. All of the
 * following conditions must hold:
 *  - ArkWeb is already locked to `127.0.0.1:<mixedPort>` (`webProxyApplied`)
 *    and the mihomo kernel answered `/version` (`kernelReady`), so no socket
 *    can ever escape directly while the gate is open;
 *  - the route a REAL probe verified last session (`lastGoodNode`, already
 *    resolved against the live pool by `resolveLastGoodInPool`) is still a
 *    live pool member — a renamed landing prefix is tolerated, a vanished
 *    route is not;
 *  - the route is not a builtin target (`DIRECT` / `REJECT` / …);
 *  - CHAINED mode requires a strict 2-hop landing chain name — NEVER a plain
 *    1-hop airport name, a transit-only name, `DIRECT` or any builtin. The
 *    exit group is DIRECT-free by construction, so even a dead remembered
 *    chain can only fail closed, never leak.
 *
 * DIRECT mode never pipelines (there is no proxy leg to verify). The focused
 * verified race still runs in the background; if EVERY candidate fails it
 * closes the gate exactly like the synchronous path.
 */
export function canUsePipelinedRememberedBoot(mode: ProxyMode,
  rememberedChain: string, livePool: Array<string>, webProxyApplied: boolean,
  kernelReady: boolean): boolean {
  if (!webProxyApplied || !kernelReady) {
    return false;
  }
  if (rememberedChain.length === 0 || livePool.indexOf(rememberedChain) < 0) {
    return false;
  }
  if (isBuiltinProxyName(rememberedChain)) {
    return false;
  }
  if (mode === ProxyMode.DIRECT) {
    return false;
  }
  if (mode === ProxyMode.CHAINED) {
    // STRICT 2-hop invariant: a plain 1-hop airport name or a transit-only
    // name must never be trusted by the fast gate.
    return isStrictLandingChainName(rememberedChain);
  }
  return true;
}

/**
 * Decision for a user-tapped preferred (池外) chain whose post-rebuild probe
 * came back dead/timed-out.
 */
export interface DeadPreferredTapDecision {
  /** True when the tap must fall back to the verified pool chain. */
  fallback: boolean;
  /** True when the one-shot preferred transit must be cleared. */
  clearPreferred: boolean;
  /** Runtime state to publish after the fallback. */
  state: ProxyRuntimeState;
  /** ArkWeb gate: only a VERIFIED strict landing chain may keep it open. */
  verifiedExitReady: boolean;
  /** Exact user-facing reason ('' while the tapped node is alive). */
  lastError: string;
}

/**
 * Decide what a dead/timed-out preferred (池外) chain probe means.
 *
 * `delayMs <= 0` covers a probe timeout, an HTTP failure and a controller-
 * offline transport error. The tap is refused, the temporary preference is
 * dropped, and the runtime keeps RUNNING with the ArkWeb gate open ONLY when
 * the fallback is a VERIFIED strict landing chain
 * (`<landing> | <airport> | <label>`). A plain 1-hop name, a transit-only
 * name, an unverified race, or no chain at all fails closed to ERROR: the
 * strict 2-hop invariant is never weakened just to recover one tap.
 */
export function resolveDeadPreferredTap(delayMs: number, fallbackChain: string,
  fallbackVerified: boolean): DeadPreferredTapDecision {
  if (delayMs > 0) {
    const alive: DeadPreferredTapDecision = {
      fallback: false,
      clearPreferred: false,
      state: ProxyRuntimeState.RUNNING,
      verifiedExitReady: true,
      lastError: ''
    };
    return alive;
  }
  const usableFallback: boolean = fallbackVerified && isStrictLandingChainName(fallbackChain);
  const dead: DeadPreferredTapDecision = {
    fallback: true,
    clearPreferred: true,
    state: usableFallback ? ProxyRuntimeState.RUNNING : ProxyRuntimeState.ERROR,
    verifiedExitReady: usableFallback,
    lastError: OUT_OF_POOL_TIMEOUT_ERROR
  };
  return dead;
}

/**
 * A tap while ERROR is a RECOVERY request, not a preference-only write: the
 * kernel may be dead (outage) or alive with no verified exit (failed race).
 * Both must restart/re-verify instead of silently saving the tap.
 */
export function shouldRecoverSelectionFromError(state: ProxyRuntimeState): boolean {
  return state === ProxyRuntimeState.ERROR;
}

/**
 * Which subscription view a given runtime state renders.
 *
 * STANDARD always shows ONLY the single active subscription. CHAINED always
 * shows the enabled-only merged pool. While idle (DIRECT, proxy off) the
 * saved chain configuration decides, so the node list matches the mode the
 * next 开启代理 will boot.
 */
export function resolvePoolViewMode(mode: ProxyMode, chainConfigured: boolean): ProxyMode {
  if (mode === ProxyMode.STANDARD) {
    return ProxyMode.STANDARD;
  }
  if (mode === ProxyMode.CHAINED) {
    return ProxyMode.CHAINED;
  }
  return chainConfigured ? ProxyMode.CHAINED : ProxyMode.STANDARD;
}

/**
 * Automation must never start plain 1-hop nodes while the chained exit is
 * enabled: an ENABLE_STANDARD verdict is upgraded to ENABLE_CHAINED.
 */
export function upgradeAutomationActionForChain(action: NetworkAutoAction,
  chainEnabled: boolean): NetworkAutoAction {
  if (chainEnabled && action === NetworkAutoAction.ENABLE_STANDARD) {
    return NetworkAutoAction.ENABLE_CHAINED;
  }
  return action;
}

/**
 * A chain injection is usable only when it is enabled, carries at least one
 * pre-rendered proxy block, AND has no structural validation errors. Anything
 * else (null, disabled, empty pool, dangling refs, protocol-gate failures)
 * cannot produce a safe 2-hop route and must FAIL CLOSED instead of silently
 * degrading to plain 1-hop airport nodes.
 */
export function isUsableChainInjection(chain: ChainConfigInjection | null): boolean {
  if (chain === null || !chain.enabled || chain.extraProxiesYaml.length === 0) {
    return false;
  }
  return chain.validationErrors === undefined || chain.validationErrors.length === 0;
}

/**
 * A 60-slot pool is considered depleted once fewer than this many members are
 * confirmed alive (80% of the default target), OR 6+ members are confirmed
 * dead, OR the live pool shrank below its configured target.
 */
export const POOL_REPLENISH_HEALTHY_FLOOR: number = 48;
/** Dead-slot count that always justifies a replenishment pass. */
export const POOL_REPLENISH_DEAD_TRIGGER: number = 6;
/**
 * Minimum gap between automatic chained-pool rebuilds (ms). A rebuild rewrites
 * the live config and hot-reloads the kernel, so the anti-loop guard must be
 * generous enough that probe results can actually settle in between.
 */
export const POOL_REPLENISH_COOLDOWN_MS: number = 15000;
/**
 * Post-boot self-heal delay (ms). Once a chained cold boot has verified its
 * exit and opened the ArkWeb gate, ONE background dead-slot check runs after
 * this grace period — long enough that boot-wave probe stragglers have
 * settled into `measuredDelays`, short enough that a pool depleted during
 * boot refills while the user is still on the first page.
 */
const POST_BOOT_POOL_REPLENISH_DELAY_MS: number = 6500;
/** Max freshly admitted replacement chains probed after one replenish pass. */
const REPLENISH_PROBE_MAX_CHAINS: number = 12;

/**
 * Pure decision policy for automatic chained-pool replenishment (iter31d).
 *
 * The pool is replenished ONLY when all of the following hold:
 *  - the runtime is CHAINED (standard/direct pools are never rebuilt here);
 *  - at least one ELIGIBLE spare node exists outside the live pool that is not
 *    itself confirmed dead (`unusedSpareCount > 0`);
 *  - at least one live pool member is confirmed dead (`deadCount > 0`) AND
 *    (fewer than `min(poolTarget, 48)` members are alive, OR 6+ are dead, OR
 *    the live pool is smaller than its configured target).
 *
 * With 30 alive / 30 dead / 121 spares this returns TRUE, which is exactly the
 * user-reported "only 30 usable nodes left but nothing refilled" case.
 */
export function shouldReplenishChainedPool(mode: ProxyMode, poolTarget: number,
  currentPoolCount: number, aliveCount: number, deadCount: number,
  unusedSpareCount: number): boolean {
  if (mode !== ProxyMode.CHAINED) {
    return false;
  }
  if (!Number.isFinite(poolTarget) || !Number.isFinite(currentPoolCount) ||
    !Number.isFinite(aliveCount) || !Number.isFinite(deadCount) ||
    !Number.isFinite(unusedSpareCount)) {
    return false;
  }
  // A fresh node outside the pool is the whole point: without one there is
  // nothing to replenish WITH, so never churn the kernel for zero gain.
  if (unusedSpareCount <= 0) {
    return false;
  }
  if (deadCount <= 0) {
    return false;
  }
  const target: number = poolTarget > 0
    ? Math.round(poolTarget) : DEFAULT_CANDIDATE_POOL_SIZE;
  const healthyFloor: number = Math.min(target, POOL_REPLENISH_HEALTHY_FLOOR);
  return aliveCount < healthyFloor || deadCount >= POOL_REPLENISH_DEAD_TRIGGER ||
    currentPoolCount < target;
}

/** Live chained-pool health counters consumed by the replenish policy. */
interface ChainedPoolHealth {
  /** Live `自动容灾优选` landing-chain members (old pool order preserved). */
  members: Array<string>;
  aliveCount: number;
  deadCount: number;
  /** Eligible loaded transit nodes outside the pool that are not dead. */
  unusedSpareCount: number;
}

/**
 * Keep only live landing-chain members (`落地出口 | ...`, legacy `落地 | ...`)
 * from a group member list. Plain 1-hop subscription names are dropped, so
 * chained auto-select can never probe or select a plain node.
 */
export function filterLandingChainCandidates(members: Array<string>): Array<string> {
  return filterProbeCandidates(members, true).slice(0, AUTO_PROBE_MAX_CANDIDATES);
}

/** Decode a YAML scalar quote pair (same rules as ConfigBuilder's `q()`). */
function unquoteGroupYamlScalar(value: string): string {
  const v: string = value.trim();
  if (v.length < 2) {
    return v;
  }
  const first: string = v.charAt(0);
  const last: string = v.charAt(v.length - 1);
  if (first === "'" && last === "'") {
    return v.substring(1, v.length - 1).replace(/''/g, "'");
  }
  if (first !== '"' || last !== '"') {
    return v;
  }
  const body: string = v.substring(1, v.length - 1);
  let out: string = '';
  let i: number = 0;
  while (i < body.length) {
    const ch: string = body.charAt(i);
    if (ch !== '\\' || i + 1 >= body.length) {
      out += ch;
      i++;
      continue;
    }
    const esc: string = body.charAt(i + 1);
    if (esc === 'n') {
      out += '\n';
    } else if (esc === 'r') {
      out += '\r';
    } else if (esc === 't') {
      out += '\t';
    } else {
      // Covers `\\`, `\"` and unknown escapes (identity).
      out += esc;
    }
    i += 2;
  }
  return out;
}

/**
 * Split an inline YAML flow list body (`"a", "b"`) quote-aware.
 *
 * Chain names carry commas, `#`, `[`, `]` and quotes, so a naive
 * `split(',')` would cut a member in half and seed a bogus chain.
 */
function splitInlineGroupMembers(body: string): Array<string> {
  const out: Array<string> = [];
  let current: string = '';
  let inDouble: boolean = false;
  let inSingle: boolean = false;
  let i: number = 0;
  while (i < body.length) {
    const ch: string = body.charAt(i);
    if (inDouble) {
      if (ch === '\\' && i + 1 < body.length) {
        current += ch + body.charAt(i + 1);
        i += 2;
        continue;
      }
      if (ch === '"') {
        inDouble = false;
      }
      current += ch;
      i++;
      continue;
    }
    if (inSingle) {
      if (ch === "'") {
        inSingle = false;
      }
      current += ch;
      i++;
      continue;
    }
    // A quote only OPENS a scalar at the start of a member; an apostrophe or
    // quote in the middle of a bare name is plain data.
    if (ch === '"' && current.trim().length === 0) {
      inDouble = true;
      current += ch;
      i++;
      continue;
    }
    if (ch === "'" && current.trim().length === 0) {
      inSingle = true;
      current += ch;
      i++;
      continue;
    }
    if (ch === ',') {
      const name: string = unquoteGroupYamlScalar(current);
      if (name.length > 0) {
        out.push(name);
      }
      current = '';
      i++;
      continue;
    }
    current += ch;
    i++;
  }
  const tail: string = unquoteGroupYamlScalar(current);
  if (tail.length > 0) {
    out.push(tail);
  }
  return out;
}

/**
 * Extract the `自动容灾优选` (GROUP_FALLBACK) member list from the chain
 * injection's pre-rendered group YAML (iter32a cold-boot fast path).
 *
 * The chain composer already minted the exact strict 2-hop landing chains the
 * kernel will report from `GET /proxies/自动容灾优选`, so a chained cold boot
 * can seed `prepareStickyRuntime()` / `bootPlanCache` directly from the config
 * it JUST wrote — skipping 2-3 serial localhost group round-trips before the
 * first probe. Pure and fail-closed:
 *  - the block is located by its `- name:` line and the inline
 *    `proxies: [...]` flow list is split quote-aware;
 *  - the exit group must actually delegate to GROUP_FALLBACK (otherwise the
 *    seeded pool would be unreachable and the live walk must decide);
 *  - a list is returned ONLY when EVERY member is a strict 2-hop landing
 *    chain (`filterLandingChainCandidates` keeps all of them). DIRECT /
 *    REJECT / plain 1-hop names / group references / junk invalidate the
 *    WHOLE seed, and the caller falls back to the live controller walk —
 *    never to a weaker pool.
 */
export function extractPreseededFallbackChains(extraGroupsYaml: Array<string>,
  exitGroupName: string): Array<string> {
  const none: Array<string> = [];
  if (extraGroupsYaml.length === 0 || exitGroupName.length === 0) {
    return none;
  }
  let fallbackMembers: Array<string> | null = null;
  let exitDelegatesToFallback: boolean = false;
  let currentName: string = '';
  for (let i = 0; i < extraGroupsYaml.length; i++) {
    const entry: string = extraGroupsYaml[i];
    // ChainBuilder emits a flat array of single lines; legacy/test callers
    // may pass one multi-line block per entry — normalize both shapes.
    const lines: Array<string> = entry.indexOf('\n') >= 0 ? entry.split('\n') : [entry];
    for (let j = 0; j < lines.length; j++) {
      const line: string = lines[j].trim();
      if (line.length === 0) {
        continue;
      }
      if (line.startsWith('- name:')) {
        currentName = unquoteGroupYamlScalar(line.substring('- name:'.length));
        continue;
      }
      if (currentName.length === 0 || !line.startsWith('proxies:')) {
        continue;
      }
      const open: number = line.indexOf('[');
      const close: number = line.lastIndexOf(']');
      if (open < 0 || close <= open) {
        // Block-style / malformed list: no seed (live walk owns it).
        continue;
      }
      const members: Array<string> = splitInlineGroupMembers(
        line.substring(open + 1, close));
      if (currentName === GROUP_FALLBACK) {
        fallbackMembers = members;
      } else if (currentName === exitGroupName &&
        members.indexOf(GROUP_FALLBACK) >= 0) {
        exitDelegatesToFallback = true;
      }
    }
  }
  if (fallbackMembers === null || !exitDelegatesToFallback) {
    return none;
  }
  const chains: Array<string> = filterLandingChainCandidates(fallbackMembers);
  if (chains.length === 0 || chains.length !== fallbackMembers.length) {
    return none;
  }
  return chains;
}

/** Last positive cached delay from a mihomo proxy `history` array. */
function lastHistoryDelay(history: Array<MihomoProxyHistoryEntry> | undefined): number {
  if (history === undefined || history === null) {
    return 0;
  }
  for (let i = history.length - 1; i >= 0; i--) {
    if (history[i].delay > 0) {
      return history[i].delay;
    }
  }
  return 0;
}

// --------------------------------------------------------------------------
// chained-topology name resolution (pure, unit-tested)
// --------------------------------------------------------------------------

/** Three lookup indexes over the loaded subscription pool nodes. */
export interface NodeLookupIndexes {
  /** Exact loaded node name -> node (plain subscription names). */
  byName: Map<string, ProxyNode>;
  /** `airport + '\u0000' + label` -> node (structured chain/transit names). */
  byAirportLabel: Map<string, ProxyNode>;
  /** Plain label -> node (airport-drift fallback). */
  byLabel: Map<string, ProxyNode>;
}

/**
 * Airport tag `ChainBuilder.buildChainedPool` mints into a structured name:
 * a structured node carries its own airport slot; a plain subscription node
 * carries its provider tag (`'airport'` placeholder when untagged).
 */
function chainAirportOfNode(node: ProxyNode): string {
  const parsed: StructuredNodeName = parseStructuredName(node.name);
  if (parsed.role !== 'plain') {
    return parsed.airport;
  }
  return node.airport.length > 0 ? node.airport : 'airport';
}

/** Label `ChainBuilder.buildChainedPool` mints into a structured name. */
function chainLabelOfNode(node: ProxyNode): string {
  const parsed: StructuredNodeName = parseStructuredName(node.name);
  return parsed.role === 'plain' ? node.name : parsed.label;
}

/**
 * Parse a LIVE chain/transit member name, tolerating labels that themselves
 * contain the ` | ` delimiter (`落地出口 | 机场A | US | 01`).
 *
 * `parseStructuredName` requires exactly three parts; `resolveTransitNameForChain`
 * already splits left-to-right for the same reason. Returns null for names
 * that are not structured (plain subscription names).
 */
function parseChainNameParts(raw: string): StructuredNodeName | null {
  const parsed: StructuredNodeName = parseStructuredName(raw);
  if (parsed.role !== 'plain') {
    return parsed;
  }
  const first: number = raw.indexOf(NAME_DELIMITER);
  if (first <= 0) {
    return null;
  }
  const role: string = raw.substring(0, first);
  if (role !== LANDING_ROLE && role !== TRANSIT_ROLE && role !== CHAIN_PREFIX) {
    return null;
  }
  const rest: string = raw.substring(first + NAME_DELIMITER.length);
  const second: number = rest.indexOf(NAME_DELIMITER);
  if (second <= 0) {
    return null;
  }
  const label: string = rest.substring(second + NAME_DELIMITER.length);
  if (label.length === 0) {
    return null;
  }
  const parts: StructuredNodeName = {
    role: role === TRANSIT_ROLE ? 'transit' : 'landing',
    airport: rest.substring(0, second),
    label: label,
    raw: raw
  };
  return parts;
}

/**
 * Build the three lookup indexes ONCE per topology/UI pass. The loaded pool
 * carries PLAIN subscription node names, while mihomo groups carry structured
 * chain names (`落地出口 | <airport> | <label>`); these indexes bridge the
 * two without any O(n) scan per candidate.
 */
export function buildNodeLookupIndexes(nodes: Array<ProxyNode>): NodeLookupIndexes {
  const byName: Map<string, ProxyNode> = new Map<string, ProxyNode>();
  const byAirportLabel: Map<string, ProxyNode> = new Map<string, ProxyNode>();
  const byLabel: Map<string, ProxyNode> = new Map<string, ProxyNode>();
  for (let i = 0; i < nodes.length; i++) {
    const node: ProxyNode = nodes[i];
    if (node.name.length === 0) {
      continue;
    }
    byName.set(node.name, node);
    const airport: string = chainAirportOfNode(node);
    const label: string = chainLabelOfNode(node);
    byAirportLabel.set(airport + '\u0000' + label, node);
    byLabel.set(label, node);
  }
  const indexes: NodeLookupIndexes = {
    byName: byName,
    byAirportLabel: byAirportLabel,
    byLabel: byLabel
  };
  return indexes;
}

/**
 * Resolve a candidate chain/transit name back to its loaded pool node so the
 * topology metadata can recover the REAL front host (`node.server`) and the
 * provider (`node.airport`) instead of degrading to `'unknown'`.
 *
 * Lookup order for structured names: exact `airport\0label`, then plain
 * `label` (airport tag drifted after a re-import), then the raw name.
 */
export function resolveFrontNodeForCandidate(candidateName: string,
  byName: Map<string, ProxyNode>, byAirportLabel: Map<string, ProxyNode>,
  byLabel: Map<string, ProxyNode>): ProxyNode | undefined {
  if (candidateName.length === 0) {
    return undefined;
  }
  const parsed: StructuredNodeName | null = parseChainNameParts(candidateName);
  if (parsed === null) {
    return byName.get(candidateName);
  }
  const exact: ProxyNode | undefined =
    byAirportLabel.get(parsed.airport + '\u0000' + parsed.label);
  if (exact !== undefined) {
    return exact;
  }
  const labelMatch: ProxyNode | undefined = byLabel.get(parsed.label);
  if (labelMatch !== undefined) {
    return labelMatch;
  }
  return byName.get(candidateName);
}

/**
 * Map a tapped NodeExplorer row (a PLAIN subscription node name) to the
 * structured chain name that `自动容灾优选` actually contains.
 *
 * Returns the requested name when it already is a fallback member, the minted
 * `<landing> | <airport> | <label>` name when it resolves, or `''` when the
 * node is outside the live 60-slot chain pool (the caller must NOT send an
 * invalid `PUT` to `ChatGPT · 链式出口`).
 *
 * `landingName` is the resolved landing role (custom `landing.name`, else the
 * landing server IP); it only mints a candidate when the pool carries no
 * member with the same airport+label under a different role.
 */
export function resolveChainedSelectionTarget(requestedNode: string,
  fallbackMembers: Array<string>, loadedNodes: Array<ProxyNode>,
  landingName: string = ''): string {
  if (requestedNode.length === 0 || fallbackMembers.length === 0) {
    return '';
  }
  if (fallbackMembers.indexOf(requestedNode) >= 0) {
    return requestedNode;
  }
  const requested: StructuredNodeName | null = parseChainNameParts(requestedNode);
  let node: ProxyNode | undefined = undefined;
  for (let i = 0; i < loadedNodes.length; i++) {
    if (loadedNodes[i].name === requestedNode) {
      node = loadedNodes[i];
      break;
    }
  }
  let label: string = requested !== null ? requested.label : requestedNode;
  // EXACT airport+label match FIRST, independent of the landing role prefix:
  // the pool may have been minted under any role (a custom name, a server IP,
  // or the legacy `落地出口`), and re-minting under today's role must not lose
  // a member that already exists verbatim.
  const wantedAirport: string = node !== undefined ? chainAirportOfNode(node)
    : (requested !== null ? requested.airport : '');
  if (node !== undefined) {
    label = chainLabelOfNode(node);
  }
  if (wantedAirport.length > 0 && label.length > 0) {
    for (let i = 0; i < fallbackMembers.length; i++) {
      const candidate: StructuredNodeName | null = parseChainNameParts(fallbackMembers[i]);
      if (candidate !== null && candidate.role === 'landing' &&
        candidate.airport === wantedAirport && candidate.label === label) {
        return fallbackMembers[i];
      }
    }
  }
  let chainName: string = '';
  if (node !== undefined) {
    chainName = formatLandingChainName(chainAirportOfNode(node), label, landingName);
  } else if (requested !== null) {
    chainName = formatLandingChainName(requested.airport, requested.label, landingName);
  }
  if (chainName.length > 0 && fallbackMembers.indexOf(chainName) >= 0) {
    return chainName;
  }
  // The pool may have been composed under a different airport tag (a
  // re-imported / renamed subscription): fall back to the chain LABEL.
  if (wantedAirport.length > 0) { return ''; }
  let match: string = '';
  for (let i = 0; i < fallbackMembers.length; i++) {
    const member: string = fallbackMembers[i];
    const parsedMember: StructuredNodeName | null = parseChainNameParts(member);
    if (parsedMember !== null && parsedMember.role === 'landing' &&
      parsedMember.label === label) {
      if (match.length > 0) { return ''; }
      match = member;
    }
  }
  return match;
}

// --------------------------------------------------------------------------
// silent low-concurrency pool screening (iter51)
// --------------------------------------------------------------------------

/**
 * Confirmed-alive floor that triggers the silent background pool screen.
 *
 * The runtime must always keep at least this many VERIFIED-alive nodes in the
 * live pool; below it, `stickyTick()` (and the staggered post-boot warm-up)
 * run a gentle 204 screening pass until the floor is restored or every
 * candidate of the cycle has been probed.
 */
export const MIN_ALIVE_AUTO_SCREEN_THRESHOLD: number = 10;
// All automatic paths use the committed target. Keep a shared default only
// for callers without a loaded configuration.
export const AUTO_SCREEN_TARGET_ALIVE: number = MIN_ALIVE_AUTO_SCREEN_THRESHOLD;
export const DIRECT_PREWARM_BATCH_GAP_MS: number = 400;
export const DIRECT_PREWARM_MAX_ROUNDS: number = 60;
// Match the existing startup comparison limit. Never probe more nodes than
// are missing, and allow only one background probe at a time.
export const SILENT_SCREEN_MAX_CONCURRENCY: number = 6;
/** Per-probe budget for silent screening (real 2-hop dial + TLS wall clock). */
const SILENT_SCREEN_PROBE_TIMEOUT_MS: number = PROBE_TIMEOUT_MS;
/** Minimum gap between two automatic silent screening passes (ms). */
export const SILENT_SCREEN_MIN_GAP_MS: number = 1500;
/** Delay before the first staggered post-boot warm-up pass (ms). */
export const POST_BOOT_SILENT_WARMUP_DELAY_MS: number = 5500;
/** Gap between staggered post-boot warm-up passes (ms). */
export const POST_BOOT_SILENT_WARMUP_INTERVAL_MS: number = 2500;
/** Base pass budget; a depleted pool scales it up, bounded by 60 candidates. */
export const POST_BOOT_SILENT_WARMUP_MAX_PASSES: number = 4;
/**
 * Max freshly admitted replacement chains probed in ONE silent pass. The
 * remaining new members are picked up by the next pass through the normal
 * unprobed-first ordering, so a 12-chain replenish never stretches one
 * heartbeat into a minute-long probe round.
 */
const SILENT_SCREEN_REPLENISH_PROBE_MAX: number = 4;
/**
 * Cooldown before an EXHAUSTED screening cycle may start over (ms). Without
 * it a pool whose every candidate is confirmed dead would be re-probed on
 * every heartbeat forever; a manual `triggerSilentPoolScreenNow()` bypasses it.
 */
export const SILENT_SCREEN_CYCLE_RESTART_MS: number = 5 * 60 * 1000;
/**
 * HARD cap on the bounded passes ONE manual screen tap (including the
 * DIRECT-mode standby entry point) may chain together to chase the alive
 * floor. At most six passes, so a single tap populates the list
 * without ever becoming a probe storm.
 */
const SILENT_SCREEN_MANUAL_MAX_PASSES: number = 6;

// --------------------------------------------------------------------------
// DIRECT-mode standby probe kernel (iter53)
// --------------------------------------------------------------------------

/**
 * Idle window after the LAST standby probe before the probe-only kernel is
 * torn down. Users stay in DIRECT (直连) mode on home/dorm Wi-Fi; a standby
 * kernel lets the node list be speed-tested / pre-warmed while browsing stays
 * 100% direct, and this idle teardown guarantees ZERO battery/routing cost
 * once the user stops probing.
 */
export const STANDBY_PROBE_IDLE_TIMEOUT_MS: number = 60000;

/**
 * Pure: may a node probe (`pingNode` / `probeDelay`) run right now?
 *
 * A real RUNNING kernel always probes. A standby (probe-only) kernel probes
 * only while `standbyActive` AND the runtime is genuinely IDLE — the state
 * deliberately stays IDLE so the UI keeps showing `直连 / 未开启` and ArkWeb
 * is never pointed at it. Requiring IDLE is a fail-closed guard: a stale
 * standby flag must never let a probe race a STARTING/STOPPING/ERROR
 * transition that owns the kernel and its ports.
 */
export function canProbeInCurrentState(state: ProxyRuntimeState,
  standbyActive: boolean): boolean {
  if (state === ProxyRuntimeState.RUNNING) {
    return true;
  }
  return standbyActive && state === ProxyRuntimeState.IDLE;
}

/**
 * Pure: must the standby probe kernel be torn down after `idleMs` of silence?
 *
 * Teardown is ONLY ever eligible while the standby kernel is active: a real
 * running tunnel (`standbyActive === false`) is never auto-stopped by this
 * policy. Non-finite / negative idle samples fail closed (no teardown), and a
 * malformed timeout falls back to the pinned 60 s window.
 */
export function shouldAutoStopStandbyKernel(standbyActive: boolean, idleMs: number,
  timeoutMs: number = STANDBY_PROBE_IDLE_TIMEOUT_MS): boolean {
  if (!standbyActive) {
    return false;
  }
  if (!Number.isFinite(idleMs) || idleMs < 0) {
    return false;
  }
  const limit: number = Number.isFinite(timeoutMs) && timeoutMs > 0
    ? timeoutMs : STANDBY_PROBE_IDLE_TIMEOUT_MS;
  return idleMs >= limit;
}

/**
 * Pure: whether the confirmed-alive count is below the auto-screen floor.
 * Non-finite inputs fail closed (no screening) so a malformed counter can
 * never launch a probe pass.
 */
export function isSilentScreenBelowThreshold(aliveCount: number,
  threshold: number = MIN_ALIVE_AUTO_SCREEN_THRESHOLD): boolean {
  if (!Number.isFinite(aliveCount) || !Number.isFinite(threshold)) {
    return false;
  }
  const floor: number = Math.max(1, Math.floor(threshold));
  return aliveCount < floor;
}

/**
 * Pure: may the automatic DIRECT (直连) standby pre-warm start or continue?
 *
 * Fail-closed: the user toggle must be ON, the runtime must be genuinely IDLE
 * (standby never shadows a STARTING/STOPPING/ERROR transition that owns the
 * kernel), a non-empty loaded pool must exist, and the confirmed-alive count
 * must be below the target. Malformed counters never launch a probe pass.
 */
export function shouldAutoPrewarmDirectStandby(autoSilentScreen: boolean,
  state: ProxyRuntimeState, loadedNodeCount: number, aliveCount: number,
  targetAlive: number = AUTO_SCREEN_TARGET_ALIVE): boolean {
  if (!autoSilentScreen || state !== ProxyRuntimeState.IDLE) {
    return false;
  }
  if (!Number.isFinite(loadedNodeCount) || loadedNodeCount <= 0) {
    return false;
  }
  if (!Number.isFinite(aliveCount)) {
    return false;
  }
  const target: number = Number.isFinite(targetAlive) && targetAlive > 0
    ? Math.floor(targetAlive) : AUTO_SCREEN_TARGET_ALIVE;
  return aliveCount < target;
}

/**
 * Pure: must the automatic DIRECT pre-warm keep stepping probe batches?
 *
 * Stops the moment the confirmed-alive count reaches the configured target, when the bounded round budget is spent, or on a malformed
 * counter — a broken sample must never keep a probe loop alive.
 */
export function shouldContinueDirectPrewarm(aliveCount: number,
  targetAlive: number, roundsDone: number, maxRounds: number): boolean {
  if (!Number.isFinite(aliveCount) || !Number.isFinite(roundsDone) ||
    roundsDone < 0) {
    return false;
  }
  const target: number = Number.isFinite(targetAlive) && targetAlive > 0
    ? Math.floor(targetAlive) : AUTO_SCREEN_TARGET_ALIVE;
  if (aliveCount >= target) {
    return false;
  }
  const max: number = Number.isFinite(maxRounds) && maxRounds > 0
    ? Math.floor(maxRounds) : DIRECT_PREWARM_MAX_ROUNDS;
  return roundsDone < max;
}

/**
 * Pure: how many probes ONE silent screening pass may issue.
 * Foreground ≤ `SILENT_SCREEN_MAX_CONCURRENCY`, background exactly 1, and
 * never more than the remaining candidate count.
 */
export function silentScreenBatchSize(candidateCount: number, background: boolean,
  maxConcurrency: number = SILENT_SCREEN_MAX_CONCURRENCY): number {
  if (!Number.isFinite(candidateCount) || candidateCount <= 0) {
    return 0;
  }
  const requested: number = Number.isFinite(maxConcurrency)
    ? Math.floor(maxConcurrency) : SILENT_SCREEN_MAX_CONCURRENCY;
  const cap: number = background
    ? 1 : Math.max(1, Math.min(SILENT_SCREEN_MAX_CONCURRENCY, requested));
  return Math.min(Math.floor(candidateCount), cap);
}

/**
 * Pure: OFFLINE safety gate for silent screening. A transport handoff
 * (Wi-Fi <-> cellular, tunnel, airplane mode) makes every probe fail for
 * reasons unrelated to the nodes, so a pass must never run while either the
 * device or the sticky controller reports offline — otherwise it would record
 * false timeouts and quarantine healthy chains.
 */
export function shouldSkipSilentScreenForOffline(networkOffline: boolean,
  stickyOffline: boolean): boolean {
  return networkOffline || stickyOffline;
}

/**
 * Pure: silent screening order — never-probed candidates first (they are the
 * only ones that can grow the alive count), then confirmed-dead (0), then
 * already-alive samples last. Candidates probed in the current cycle are
 * skipped entirely so one cycle never re-probes the same node.
 */
export function orderSilentScreenCandidates(candidates: Array<string>,
  measured: Map<string, number>, exclude: Set<string>): Array<string> {
  const unprobed: Array<string> = [];
  const dead: Array<string> = [];
  const alive: Array<string> = [];
  const seen: Set<string> = new Set<string>();
  for (let i = 0; i < candidates.length; i++) {
    const name: string = candidates[i];
    if (name.length === 0 || seen.has(name) || exclude.has(name) ||
      isBuiltinProxyName(name)) {
      continue;
    }
    seen.add(name);
    const delay: number | undefined = measured.get(name);
    if (delay === undefined) {
      unprobed.push(name);
    } else if (delay > 0) {
      alive.push(name);
    } else {
      dead.push(name);
    }
  }
  return unprobed.concat(dead, alive);
}

/**
 * Pure: confirmed-alive members of a live CHAINED pool. A member counts when
 * its chain name, its 1-hop transit name, or its plain pool-node mirror has a
 * positive measured delay — the exact resolution used by
 * `inspectChainedPoolHealth()`.
 */
export function countAliveChainMembers(members: Array<string>,
  measured: Map<string, number>, indexes: NodeLookupIndexes): number {
  let alive: number = 0;
  const seen: Set<string> = new Set<string>();
  for (let i = 0; i < members.length; i++) {
    const member: string = members[i];
    if (member.length === 0 || seen.has(member)) {
      continue;
    }
    seen.add(member);
    const front: string = resolveTransitNameForChain(member);
    const node: ProxyNode | undefined = resolveFrontNodeForCandidate(member,
      indexes.byName, indexes.byAirportLabel, indexes.byLabel);
    let delay: number | undefined = measured.get(member);
    if (delay === undefined && front.length > 0) {
      delay = measured.get(front);
    }
    if (delay === undefined && node !== undefined) {
      delay = measured.get(node.name);
    }
    if (delay !== undefined && delay > 0) {
      alive++;
    }
  }
  return alive;
}

/** Pure: confirmed-alive real nodes of a STANDARD loaded pool (delay > 0). */
export function countAliveLoadedNodes(nodes: Array<ProxyNode>,
  measured: Map<string, number>): number {
  let alive: number = 0;
  const seen: Set<string> = new Set<string>();
  for (let i = 0; i < nodes.length; i++) {
    const node: ProxyNode = nodes[i];
    if (node.name.length === 0 || seen.has(node.name) ||
      isBuiltinProxyName(node.name) || isInfoOrJunkNode(node)) {
      continue;
    }
    seen.add(node.name);
    const delay: number | undefined = measured.get(node.name);
    if (delay !== undefined && delay > 0) {
      alive++;
    }
  }
  return alive;
}

/**
 * Pure: CHAINED silent-screen top-up decision. A depleted pool is topped up
 * only when confirmed-dead slots can actually be replaced by a fresh spare;
 * an unprobed-but-not-dead pool is screened instead (never churned).
 */
export function shouldTopUpChainedPoolForSilentScreen(aliveCount: number,
  threshold: number, unusedSpareCount: number): boolean {
  if (!Number.isFinite(unusedSpareCount) || unusedSpareCount <= 0) {
    return false;
  }
  return isSilentScreenBelowThreshold(aliveCount, threshold);
}

/**
 * Canonical loaded-node name for a requested row (exact match first, then a
 * YAML-Unicode-decoded match). '' when the name is not in the loaded pool.
 * Pure so the tap/ping resolution paths share ONE definition.
 */
export function resolveLoadedNodeName(requested: string,
  nodes: Array<ProxyNode>): string {
  if (requested.length === 0) {
    return '';
  }
  for (let i = 0; i < nodes.length; i++) {
    if (nodes[i].name === requested) {
      return nodes[i].name;
    }
  }
  const decoded: string = decodeYamlUnicodeEscapes(requested);
  for (let i = 0; i < nodes.length; i++) {
    if (decodeYamlUnicodeEscapes(nodes[i].name) === decoded) {
      return nodes[i].name;
    }
  }
  return '';
}

/**
 * P2-18: resolve an explicit preferred PLAIN pool node to its minted strict
 * 2-hop landing chain inside a boot candidate pool.
 *
 * Returns `''` when there is no preference or the node cannot be mapped — and
 * NEVER returns a plain 1-hop / transit-only name (`isStrictLandingChainName`
 * is the hard guard), so a persisted idle tap can never weaken the fail-closed
 * CHAINED invariant. The caller re-verifies the chain with a live probe before
 * it may become the initial selection.
 */
export function resolvePreferredBootChain(preferredPlainNode: string,
  bootCandidates: Array<string>, loadedNodes: Array<ProxyNode>,
  landingName: string): string {
  if (preferredPlainNode.length === 0 || bootCandidates.length === 0) {
    return '';
  }
  const chain: string = resolveChainedSelectionTarget(preferredPlainNode,
    bootCandidates, loadedNodes, landingName);
  return isStrictLandingChainName(chain) ? chain : '';
}

/**
 * Pure: map one raw probe result to the `pingNode()` public verdict.
 *
 * - a positive delay is the verdict itself;
 * - the controller-offline sentinel (`-2`) is PROPAGATED unchanged, because it
 *   is not a node verdict: callers that re-record the public value must not
 *   turn "the local controller never answered" into a stored `0` timeout;
 * - every other non-positive result (timeout / HTTP failure / `0`) is `-1`.
 */
export function resolvePingVerdict(rawDelayMs: number): number {
  if (rawDelayMs === STICKY_PROBE_OFFLINE) {
    return STICKY_PROBE_OFFLINE;
  }
  return rawDelayMs > 0 ? rawDelayMs : -1;
}

/**
 * P2-15: whether a sticky decision is a FRESH heartbeat-confirmed death of the
 * live route.
 *
 * Such a death must be written into `measuredDelays` as `0`: an older positive
 * sample (boot race / manual auto-select) would otherwise overwrite the sticky
 * failure in `getMeasuredDelays()` and a confirmed-dead chain could stay
 * counted alive by `inspectChainedPoolHealth` and pinned as champion by the
 * next ChainBuilder rebuild. Controller-offline (`-2`) is not a node verdict
 * and a positive sample is not a death.
 */
export function shouldRecordStickyFailure(action: string, delayMs: number): boolean {
  return action === STICKY_ACTION_ACTIVE_FAILING && delayMs <= 0 &&
    delayMs !== STICKY_PROBE_OFFLINE;
}

/**
 * Pure: must the PREVIOUSLY live route be written into `measuredDelays` as `0`
 * when an EMERGENCY failover decision settles?
 *
 * `shouldRecordStickyFailure()` only covers `STICKY_ACTION_ACTIVE_FAILING`; the
 * threshold-reaching round returns a FAILOVER_* decision instead, and the
 * switched branch returns early. With a 1-round fail threshold that leaves a
 * stale positive sample masking the confirmed death. Only an emergency
 * failover (not a proactive/promotion decision, whose delay is positive) may
 * record a death, and controller-offline (`-2`) is never a node verdict.
 */
export function shouldRecordDeadRouteOnFailover(isEmergencyFailover: boolean,
  delayMs: number): boolean {
  if (!isEmergencyFailover) {
    return false;
  }
  return delayMs <= 0 && delayMs !== STICKY_PROBE_OFFLINE;
}

/**
 * Pure: the active latency to publish after a switch.
 *
 * `Decision.delayMs` is the measured delay of the decision's SUBJECT: for a
 * proactive/promotion switch that is the NEW candidate (positive). For an
 * emergency failover it is the OLD route's failed delay (`<= 0`), while
 * `stickySwitch()` has ALREADY probed the new route and set a fresh
 * `activeDelayMs`. Adopting the non-positive value would reset the hero / node
 * list to 未测速 right after the failover proved the new route, so a
 * non-positive decision delay keeps the snapshot's existing measurement.
 */
export function resolveSwitchedActiveDelayMs(snapshotDelayMs: number,
  decisionDelayMs: number): number {
  if (decisionDelayMs > 0) {
    return decisionDelayMs;
  }
  return snapshotDelayMs > 0 ? snapshotDelayMs : 0;
}

/**
 * Mirror every measured chain/transit delay onto its matching PLAIN pool node
 * name. `NodeExplorerView` renders `ProxyNode.name`, while background probes
 * and auto-select measure structured chain names, so without this mirror the
 * whole list shows `未测速` in chained mode. An explicit measurement for the
 * plain name always wins over a mirrored chain estimate.
 */
export function mirrorDelaysToNodeNames(delays: Map<string, number>,
  indexes: NodeLookupIndexes): Map<string, number> {
  const merged: Map<string, number> = new Map<string, number>();
  delays.forEach((delay: number, name: string): void => {
    merged.set(name, delay);
  });
  const names: Array<string> = [];
  merged.forEach((_delay: number, name: string): void => {
    names.push(name);
  });
  for (let i = 0; i < names.length; i++) {
    const name: string = names[i];
    const delay: number = merged.get(name)!;
    // Chained mode: the 1-hop front transit name is the same route's estimate.
    const front: string = resolveTransitNameForChain(name);
    if (front.length > 0 && front !== name && !merged.has(front)) {
      merged.set(front, delay);
    }
    const frontNode: ProxyNode | undefined =
      resolveFrontNodeForCandidate(name, indexes.byName, indexes.byAirportLabel, indexes.byLabel);
    if (frontNode !== undefined && frontNode.name !== name && !merged.has(frontNode.name)) {
      merged.set(frontNode.name, delay);
    }
  }
  return merged;
}

/**
 * Counters to publish after one `/connections` probe.
 *
 * A transient probe failure (`sample === null`) must NOT reset the visible
 * upload/download/connection figures to zero: the 5 s poll would otherwise
 * flash `0 B` while the tunnel is still up. The previous sample is kept; a
 * successful probe (including a genuine zeroed counter) always wins.
 */
export function trafficAfterProbe(previous: ProxyTraffic,
  sample: ProxyTraffic | null): ProxyTraffic {
  return sample === null ? previous : sample;
}

export class ProxyManagerImpl implements IProxyManager {
  /**
   * P0-2: the controller secret MUST be process-scoped, never per-instance.
   *
   * The native bridge's embedded mihomo controller (`cshared_main.go`
   * `controllerStarted`) is created ONCE per process and keeps the secret it
   * was started with for the life of the process. A page/coordinator rebuild
   * used to construct a NEW `ProxyManagerImpl` with a NEW random secret, so
   * every `/version` poll against the still-running kernel returned 401, the
   * 6 s readiness loop timed out, and `startCore()` stopped a perfectly
   * healthy shared kernel (and the controller was never recreated with the new
   * secret — the proxy stayed unusable until the process died). A static
   * process-wide secret (still random, zero hardcoded values) matches the
   * native lifetime exactly.
   */
  private static readonly PROCESS_SECRET: string =
    util.generateRandomUUID(true) + util.generateRandomUUID(true);

  // ---- injected dependencies ----
  private logger: ILogger | null = null;
  private settings: ProxySettingsStore | null = null;
  private listenerPrefs: IPreferencesStore | null = null;
  private subs: Subscriptions | null = null;
  private filesDir: string = '';
  private bundleCodeDir: string = '';
  private chainInjectionBuilder: ChainInjectionBuilder | null = null;

  // ---- runtime state ----
  private state: ProxyRuntimeState = ProxyRuntimeState.IDLE;
  private lastError: string = '';
  private failureRevision: number = 0;
  private busy: boolean = false;
  private listeners: Array<(snap: ProxySnapshot) => void> = [];
  private secret: string = ProxyManagerImpl.PROCESS_SECRET;
  private mode: ProxyMode = ProxyMode.DIRECT;
  private snapshot: ProxySnapshot = ProxyManagerImpl.emptySnapshot();
  /** Generation counter invalidating in-flight lifecycle ops after shutdown. */
  private lifecycleGeneration: number = 0;
  /** Final Ability teardown is terminal for this manager instance. */
  private shutDown: boolean = false;
  /** True while a probe-and-select pass is in flight (prevents overlap). */
  private autoSelecting: boolean = false;
  /** Monotonic intent token: a user tap invalidates uncommitted auto-picks. */
  private hopProbeSequence: number = 0;
  private manualSelectionRevision: number = 0;
  /** Suppresses speculative background hot reloads right after a reload failure. */
  private hotReloadCooldownUntil: number = 0;
  /** False once embedded mihomo controller reports HTTP 405/501 on PUT /configs. */
  private hotReloadSupported: boolean = true;
  /** Capability result belongs only to the lifecycle generation that probed it. */
  private hotReloadCapabilityGeneration: number = -1;
  private hotReloadCapabilityChecked: boolean = false;
  private lastHotReloadRejectReason: string = '';
  private lastApplyKernelStatusCode: number = 0;
  /** Network automation: last decision + manual override protection. */
  private lastDecision: AutomationDecision | null = null;
  private lastDecisionNetworkId: number = 0;
  /** Last seen automation config (cache for live manual-override projection). */
  private lastAutomationConfig: NetworkAutomationConfig | null = null;
  private static readonly HANDOFF_RECHECK_MS: number = 600;
  private networkHandoffEpoch: number = 0;
  private lastVerifiedRememberedNetworkKey: string = '';
  // Only read-only latency requests and web proofs can be discarded on a
  // network cut. Controller writes and their readbacks keep their own locks.
  private pendingNetworkProbes: Set<() => void> = new Set<() => void>();
  private verifiedNetworkEpoch: number = -1;
  private networkObservationSettled: boolean = true;
  private networkRetryTimer: number = -1;
  private networkRetryEpoch: number = -1;
  private watcherGeneration: number = 0;
  private networkEvaluationTail: Promise<void> = Promise.resolve();
  private pendingNetworkEvaluation: Promise<AutomationDecision> | null = null;
  private trafficRequest: Promise<ProxyTraffic> | null = null;
  private manualOverrideNetworkKey: string = '';
  private manualOverrideNetworkId: number = 0;
  private manualOverrideObservation: number = -1;
  private watcherStarted: boolean = false;

  // ---- sticky health (OpenWrt v3.1 mobile port) ----
  /** Dual-URL probing, 3-round anti-flap, cooldown/quarantine, diversity. */
  private stickyHealth: LatencyHealthController = new LatencyHealthController();
  /** Pending heartbeat timeout id (-1 = none scheduled). */
  private stickyTimerId: number = -1;
  /** Absolute deadline of the pending health check; zero while it is running. */
  private stickyHeartbeatDueAt: number = 0;
  /** Pending one-shot post-boot pool self-heal timer id (-1 = none). */
  private postBootReplenishTimerId: number = -1;
  /** True while the adaptive heartbeat loop owns scheduling. */
  private stickyHeartbeatActive: boolean = false;
  private stickyHeartbeatGeneration: number = 0;
  /** Cursor of the rotating patrol slots. */
  private stickyTickCount: number = 0;
  /** Group the sticky switch callback selects inside. */
  private stickyTargetGroup: string = '';
  private stickyPersistencePrefs: IPreferencesStore | null = null;
  private stickyLastPersistAt: number = 0;
  /** Measured node/chain delays for the UI (survive refreshProxyData). */
  private measuredDelays: Map<string, number> = new Map<string, number>();
  /** Real end-to-end TLS wall time, separate from mihomo unified delay. */
  private routeWallTimes: Map<string, number> = new Map<string, number>();
  private readonly validatedPool: ValidatedPoolCache = new ValidatedPoolCache();
  private poolPersistTimer: number = -1;
  private poolPersistTail: Promise<void> = Promise.resolve();
  private poolPersistRevision: number = 0;
  private poolTasksStopped: boolean = false;
  private readonly restoredPoolNames: Set<string> = new Set<string>();
  private poolRestoreContext: string = '';
  private poolMaintenanceAt: number = 0;
  private poolMaintenanceCursor: number = 0;
  private manualPoolAdmissionPending: boolean = false;
  private manualPoolAdmissionRevision: number = 0;
  /** Bumped on every `measuredDelays` write; invalidates the mirrored cache. */
  private measuredDelaysVersion: number = 0;
  /**
   * Mirrored-delay cache for `getMeasuredDelays()`. Rebuilding the lookup
   * indexes + mirroring every chain sample is O(pool) per call, and
   * `refreshProxyData()` runs on every snapshot publish even when zero new
   * latency samples arrived. Only manager-owned, scoped route measurements
   * contribute. Rolling health samples can span networks and probe URLs.
   */
  private cachedMirroredDelays: Map<string, number> | null = null;
  private cachedMirroredVersion: number = -1;
  private cachedMirroredNodesRef: Array<ProxyNode> | null = null;
  /** Foreground drives the heartbeat cadence (configured FG / >=90 s BG). */
  private appForeground: boolean = true;
  private expediteHandoff: (() => void) | null = null;
  /** Persisted foreground interval, cooldown, switch and minimum improvement. */
  private autoProbeIntervalSec: number = DEFAULT_AUTO_PROBE_INTERVAL_SEC;
  private autoSwitchCooldownSec: number = DEFAULT_AUTO_SWITCH_COOLDOWN_SEC;
  private autoSwitchEnabled: boolean = true;
  private autoSelectOnStart: boolean = true;
  private autoSwitchGainMs: number = DEFAULT_AUTO_GAIN_MS;
  /** Last silent timed pool refresh (30 min cadence). */
  private lastTimedPoolRefreshAt: number = 0;
  /** Signature of the pool last written into the live kernel config. */
  private lastPoolSignature: string = '';
  private appliedConfigDigest: string = '';
  private appliedStandardYamlDigest: string = '';
  // Downloads can finish during a manual switch or network handoff. Only
  // the newest outstanding revision needs to be rebuilt from local caches.
  private downloadedPoolVersion: number = 0;
  private pendingPoolVersion: number = 0;
  /** Single-flight guard for the silent timed pool refresh. */
  private timedRefreshRunning: boolean = false;
  /** Foreground liveness heal deferred behind an already-running refresh. */
  private foregroundKernelHealPending: boolean = false;
  /** Consecutive local-controller-offline heartbeat decisions. */
  private controllerOfflineStreak: number = 0;
  /** Single-flight cached-kernel pre-arm started by Wi-Fi DISABLING. */
  private prearmPromise: Promise<void> | null = null;
  /** Re-entrancy guard: one sticky heartbeat at a time (P1-PROXY-5). */
  private stickyTickRunning: boolean = false;
  /** Shared heartbeat promise: foreground/background transitions never start a second tick. */
  private stickyTickPromise: Promise<void> | null = null;
  /** Network epoch observed when the last heartbeat began. */
  private stickyHeartbeatNetworkEpoch: number = 0;
  /** Foreground resume requests one prompt active-route probe after an in-flight tick settles. */
  private stickyResumeProbePending: boolean = false;
  /** Shared admission, generation cancellation and dedupe for all /delay work. */
  private readonly probeScheduler: ProxyProbeScheduler = new ProxyProbeScheduler();
  /** Transit-first results are scoped by poolProbeContext and cleared on handoff. */
  private transitProbeCache: Map<string, number> = new Map<string, number>();
  /** Candidate names currently registered with the sticky controller. */
  private stickyTopologyNames: Set<string> = new Set<string>();
  /** Last live `自动容灾优选` landing-chain members (60-chain pool snapshot). */
  private liveChainMembers: Array<string> = [];
  /** Single-flight guard for automatic dead-slot pool replenishment. */
  private replenishingPool: boolean = false;
  /** Last automatic pool rebuild attempt (anti-loop cooldown anchor). */
  private lastPoolReplenishAt: number = 0;
  /**
   * Boot-cycle auto-select plan cache: `prepareStickyRuntime()` builds the
   * plan from the fresh live groups, and the verified initial race reuses it
   * instead of issuing the same `/proxies` walks twice.
   */
  private bootPlanCache: AutoSelectPlan | null = null;
  /**
   * D2-5: true when the LAST `runAutoSelectInternal` pass actually had
   * probeable candidates and a target group. A failure with an empty/invalid
   * pool is a permanent misconfiguration, so the cold-boot re-probe is
   * skipped and the gate fails closed immediately; a failure with candidates
   * (504 / timeout / rejected PUT) is transient and earns the single retry.
   */
  private lastAutoSelectHadCandidates: boolean = false;
  /**
   * P1-4: true when the LAST `buildAutoSelectPlan()` live group read FAILED
   * (transport / HTTP error), as opposed to returning a genuinely empty
   * group. A transient `/proxies/<group>` 500/timeout used to collapse to
   * `[]`, be recorded as `lastAutoSelectHadCandidates = false`, and be
   * misread as permanent misconfiguration — skipping the ONE bounded
   * cold-boot retry exactly when it was needed.
   */
  private lastAutoSelectPlanFetchFailed: boolean = false;
  /**
   * P1-5: true when the LAST `resolveChainedSelection()` could not read the
   * live fallback group (transient controller error). A node tap must then
   * return a retryable error instead of treating the node as "outside the
   * pool" and triggering a full kernel rebuild/restart.
   */
  private lastResolveWasTransientError: boolean = false;
  /**
   * P1-11: a subscription pool change arrived while a lifecycle op held the
   * kernel. Drained once `busy` clears so a disabled provider is never left
   * routing until the next manual enable/restart.
   */
  private pendingPoolChanged: boolean = false;
  /**
   * P1-11: a network-automation evaluation arrived while a lifecycle op held
   * the kernel. Drained once `busy` clears so a Wi-Fi<->cellular handoff
   * decision (DISABLE / mode change) is never silently dropped.
   */
  private pendingAutomationEval: boolean = false;
  private automationRevision: number = 0;
  private automationSaving: boolean = false;
  private automationWriteTail: Promise<void> = Promise.resolve();
  /**
   * One-shot flag: `enableInternal()` has JUST loaded the full settings
   * snapshot, so the boot `buildActiveConfig()` may reuse
   * `settings.getCached()` instead of re-reading every preference. Cleared
   * after the boot build so restarts / timed refreshes reload as before.
   */
  private settingsCacheFresh: boolean = false;
  /**
   * Boot telemetry: true when the verified startup pick was slot 0 of the
   * first NEAR wave (the remembered last-known-good route). Logged as the
   * numeric `slot0=1` marker on the `boot timing:` line — never a node name,
   * URL or secret — so v8 benchmarks can prove head-start effectiveness.
   */
  private lastBootSlot0Hit: boolean = false;
  /**
   * Boot telemetry (iter32a): cumulative wall-clock spent inside
   * `selectInitialBestFast` during this boot cycle (initial attempt + the
   * single bounded retry). Logged as the numeric `probeWall=<ms>ms` field on
   * the `boot timing:` line so the REAL 2-hop dial cost can be compared with
   * mihomo's optimistic `unified-delay` without logging any node name.
   */
  private lastBootProbeWallMs: number = 0;
  /**
   * Boot telemetry (iter38b): monotonic start of the CURRENT startCore() pass
   * and the boot-relative moment the fail-closed gate first opened (-1 until
   * then). The immediate `fastGateOpen at=…ms` log line is emitted at that
   * moment — BEFORE the gate-carrying state publish — because the old
   * `boot timing` line is logged later and cannot be used as the gate-release
   * timestamp (historical LoadUrlWithHeaders precedes it by ~1 s).
   */
  private bootStartedAtMs: number = 0;
  private fastGateOpenAtMs: number = -1;
  private optimisticVerificationRunning: boolean = false;
  /**
   * Iter 40B: monotonic count of pipelined-background-verification MID-LOAD
   * route switches. Exposed on `ProxySnapshot.pipelinedSwitchTick` so the web
   * host can tear down an initial load still stuck on a dead remembered route
   * the moment a verified replacement is selected.
   */
  private pipelinedRouteSwitchTick: number = 0;
  /**
   * User-tapped transit that must stay inside the chained build even when it
   * is outside the normal 60-slot pool (temporary preferred override).
   */
  private preferredChainNode: string = '';

  // ---- silent low-concurrency pool screening (iter51) ----
  /** Master switch for automatic silent screening (default ON). */
  private autoSilentScreenEnabled: boolean = true;
  /** Confirmed-alive floor that triggers a silent screening pass. */
  private autoSilentScreenMinAlive: number = MIN_ALIVE_AUTO_SCREEN_THRESHOLD;
  /** Single-flight guard: one silent screening pass at a time. */
  private silentScreenRunning: boolean = false;
  // A full manual scan reads the live and passive catalogues together. Do
  // not rotate its probe kernel. Never use this flag to delay a network cut.
  private manualProbePasses: number = 0;
  private readonly manualProgress: ManualProbeProgress = new ManualProbeProgress();
  /** Last automatic silent screening pass start (anti-storm anchor). */
  private lastSilentScreenAt: number = 0;
  /** Candidates already probed in the CURRENT screening cycle. */
  private silentScreenCycleProbed: Set<string> = new Set<string>();
  /** Signature of the candidate pool the current cycle screens. */
  private silentScreenCycleSignature: string = '';
  /** When the current cycle exhausted every candidate (0 = not exhausted). */
  private silentScreenCycleDoneAt: number = 0;
  private standbyRotationKey: string = '';
  private standbyRotationAt: number = 0;
  private silentPolicyRevision: number = 0;
  /** Pending staggered post-boot warm-up timer id (-1 = none). */
  private postBootWarmupTimerId: number = -1;
  /** Post-boot warm-up passes already run this boot cycle. */
  private postBootWarmupPass: number = 0;
  private postBootWarmupPassLimit: number = POST_BOOT_SILENT_WARMUP_MAX_PASSES;
  private yamlWriteTail: Promise<void> = Promise.resolve();
  private activeYamlContent: string = '';
  /** Digest of the manager-owned active YAML file, when it is present. */
  private activeYamlDigest: string = '';
  private candidateYamlContent: string = '';
  /** Serialize catalogue reads with selection and config replacement. */
  private probeAdmissionRunning: boolean = false;
  /** Owner generation for the probe-admission guard. */
  private probeAdmissionToken: number = 0;

  // ---- DIRECT-mode standby probe kernel (iter53) ----
  /**
   * True while a probe-only mihomo kernel is up WITHOUT the ArkWeb proxy
   * override. Invariant: `this.state` stays IDLE and `verifiedExitReady`
   * stays false, so the UI honestly shows 直连 / 未开启 and browsing is 100%
   * direct. The kernel exists purely so real node latencies can be measured
   * and the best route pre-warmed before the user switches to cellular.
   */
  private standbyProbeActive: boolean = false;
  /** Pending idle-teardown timer id (-1 = none armed). */
  private standbyIdleTimerId: number = -1;
  /** Single-flight boot guard: concurrent ensure calls join ONE kernel start. */
  private standbyProbeStartPromise: Promise<boolean> | null = null;
  /** Cancellation generation: bumped by every teardown / lifecycle preempt. */
  private standbyProbeGeneration: number = 0;
  /** Exact config and runtime inputs currently loaded by the probe kernel. */
  private standbyProbeConfig: ActiveConfigResult | null = null;
  private standbyProbeFingerprint: string = '';
  private standbyProbeNetworkKey: string = '';
  private standbyProbeNetworkId: number = 0;
  private standbyProbeTransport: NetworkTransportType = NetworkTransportType.UNKNOWN;
  private standbyPromotionPending: boolean = false;
  /** Target mode the standby kernel was built for (STANDARD or CHAINED). */
  private standbyProbeMode: ProxyMode = ProxyMode.DIRECT;
  /** Monotonic Date.now() of the LAST standby probe (drives idle teardown). */
  private standbyLastProbeAt: number = 0;
  /** Snapshot ports captured before standby so teardown restores them. */
  private standbyPrevMixedPort: number = DEFAULT_MIXED_PORT;
  private standbyPrevControllerPort: number = DEFAULT_CONTROLLER_PORT;

  constructor(logger: ILogger | null) {
    this.logger = logger;
  }

  // --------------------------------------------------------------------------
  // init / wiring
  // --------------------------------------------------------------------------

  async init(context: Object, filesDir: string, bundleCodeDir: string): Promise<void> {
    if (this.shutDown) {
      return;
    }
    this.poolTasksStopped = false;
    this.filesDir = filesDir;
    ProxyDiagnostics.configure(filesDir);
    removeActiveConfigFile(filesDir + ACTIVE_CONFIG_FILENAME + '.candidate');
    this.candidateYamlContent = '';
    this.bundleCodeDir = bundleCodeDir;
    // Phase 2 passes concrete implementations; this branch compiles against
    // the contracts only. Casts through Object are the documented DI seam.
    this.settings = null;
    this.subs = null;
    this.logInfo('init: filesDir=' + filesDir + ' bundleCodeDir=' + bundleCodeDir);
    // Initialization precedes policy loading. Only a settled decision or a
    // confirmed manual stop on this exact network can authorize DIRECT.
    this.clearNetworkApproval();
    await WebEgressGate.initialize();
  }

  /**
   * Wire dependencies (Phase 2). Kept separate from init() so this branch's
   * compile stays contract-only while remaining runtime-complete.
   */
  wireDependencies(prefs: IPreferencesStore, vault: ISecureVault, logger: ILogger | null,
    sharedSettings?: ProxySettingsStore): void {
    if (this.shutDown) {
      return;
    }
    this.logger = logger;
    // Idle probes and pin checks must see a successful coordinator save
    // before they choose a mode, even before the next loadAll() call.
    this.settings = sharedSettings ?? new ProxySettingsStore(prefs, logger);
    this.listenerPrefs = prefs;
    // Overlap the loopback-only check with provider load. The first config
    // awaits the same result, including the direct standby probe kernel.
    proxyListeners.prepare(prefs);
    // P2-18: an idle-tap preference persisted by a previous session must be
    // live BEFORE the first config build. CHAINED mints it as a real 2-hop
    // landing chain through the chain composer; STANDARD re-probes the plain
    // row in the verified boot race. It is a one-shot preference, never a
    // 1-hop fallback for CHAINED.
    this.preferredChainNode = this.settings.getPendingPreferredNodeSync();
    // Pass the vault so subscription URLs are encrypted at rest (HUKS).
    this.subs = new Subscriptions(prefs, this.filesDir, logger, vault);
    this.stickyPersistencePrefs = prefs;
    this.validatedPool.importJson(prefs.getString(VALIDATED_POOL_KEY, '{}'));
    this.manualProgress.attach(prefs);
    // Restore the sticky reputation (EWMA/streak/abandon/quarantine). The
    // controller tolerates malformed/legacy JSON by design; guard anyway so a
    // broken preference file can never block proxy startup.
    try {
      const saved: string = prefs.getString(STICKY_STATE_KEY, '');
      if (saved.length > 0) {
        this.stickyHealth.importStateJson(saved);
      }
    } catch (err) {
      this.logWarn('sticky state restore failed: ' + this.errText(err));
    }
  }

  /** Attach the Phase 1D chain provider (transit/landing YAML builder). */
  setChainInjectionBuilder(builder: ChainInjectionBuilder | null): void {
    this.chainInjectionBuilder = builder;
  }

  /** Start the network watcher with automation handling (Phase 2 calls this). */
  startNetworkWatcher(): void {
    if (this.shutDown || this.watcherStarted) {
      return;
    }
    this.watcherStarted = true;
    NetworkWatcher.start((env: NetworkEnvironmentSnapshot) => {
      this.handleNetworkChange(env).catch((err: Object) => {
        this.logWarn('network change handling failed: ' + this.errText(err));
      });
    }, (): void => {
      // Cut transport before debounce, policy I/O or any ArkUI render.
      this.beginNetworkChange(false);
    }, (): void => {
      this.prearmMihomoOnWifiDisabling();
    });
    // Manual override protection keys off the CURRENT network; seed it.
    NetworkWatcher.refreshNow();
  }

  stopNetworkWatcher(): void {
    this.cancelNetworkProbes();
    if (!this.watcherStarted && !this.snapshot.networkTransitionPending && !this.pendingNetworkEvaluation) {
      return;
    }
    if (this.watcherStarted) {
      this.watcherStarted = false;
      NetworkWatcher.stop();
    }
    this.watcherGeneration++;
    this.pendingNetworkEvaluation = null;
    this.pendingAutomationEval = false;
    if (!this.shutDown) { this.networkHandoffEpoch++; }
    if (this.snapshot.networkTransitionPending === true || this.snapshot.directGrant !== undefined) {
      this.blockNetworkTransition();
      this.publish(this.state);
    }
  }

  /** Start the cached kernel before cellular DHCP finishes; never opens the web gate. */
  private prearmMihomoOnWifiDisabling(): void {
    if (this.shutDown || this.poolTasksStopped || this.busy || this.prearmPromise !== null ||
      this.activeYamlContent.length === 0 || this.isKernelLifecycleBusy() || this.replenishingPool) {
      return;
    }
    const generation: number = this.lifecycleGeneration;
    const task: Promise<void> = (async (): Promise<void> => {
      const status: CoreStatusResult = await MihomoCore.statusAsync();
      if (this.shutDown || this.poolTasksStopped || this.busy || generation !== this.lifecycleGeneration ||
        (status.ok && status.running === 1)) {
        return;
      }
      const configPath: string = this.filesDir + ACTIVE_CONFIG_FILENAME;
      await this.writeYamlAtomically(configPath + '.tmp', configPath, this.activeYamlContent, false);
      if (this.shutDown || this.poolTasksStopped || this.busy || generation !== this.lifecycleGeneration) {
        return;
      }
      const started: CoreOpResult = await ProxyManagerImpl.startKernelBounded(configPath);
      if (started.ok) {
        this.logInfo('Wi-Fi disabling pre-armed cached Mihomo config');
      } else {
        this.logWarn('Wi-Fi disabling Mihomo pre-arm failed');
      }
    })().catch((err: Object): void => {
      this.logWarn('Wi-Fi disabling Mihomo pre-arm exception: ' + this.errText(err));
    });
    this.prearmPromise = task;
    task.then((): void => {
      if (this.prearmPromise === task) {
        this.prearmPromise = null;
      }
    });
  }

  /**
   * Idempotent teardown of every background side effect this manager owns:
   * the adaptive sticky heartbeat timer, the process-wide network watcher
   * callback and the snapshot listener list.
   *
   * The coordinator calls this during the owning UIAbility's final
   * `onDestroy()`. Close the transport barrier before stopping mihomo so no
   * late WebView request can reach a half-torn-down listener. Keep the
   * override installed, but require a fresh acknowledgement on recreation.
   */
  shutdown(): void {
    if (this.shutDown) {
      return;
    }
    this.shutDown = true;
    this.lastError = '';
    this.snapshot.lastError = '';
    this.lifecycleGeneration++;
    this.networkHandoffEpoch++;
    this.stopStickyHeartbeat();
    this.pendingAutomationEval = false;
    this.pendingPoolChanged = false;
    this.pendingPoolVersion = 0;
    this.networkObservationSettled = false;
    if (this.networkRetryTimer >= 0) {
      clearTimeout(this.networkRetryTimer);
      this.networkRetryTimer = -1;
    }
    this.snapshot.networkTransitionPending = false;
    this.snapshot.verifiedExitReady = false;
    this.clearNetworkApproval();
    // Invalidate awaits before releasing any process-global resource.
    WebEgressGate.block(true);
    this.poolTasksStopped = true;
    this.cancelNetworkProbes();
    this.manualProgress.flush();
    this.persistValidatedPool();
    // A DIRECT-mode standby PROBE kernel is disposable (it never carried
    // ArkWeb traffic): tear it down with the shell so a page rebuild cannot
    // leak a probe-only mihomo process. Standby cleanup leaves a real tunnel
    // for the unconditional final stop below.
    this.stopStandbyProbeKernel();
    this.stopStickyHeartbeat();
    this.clearPostBootPoolReplenish();
    this.clearPostBootSilentWarmup();
    this.stopNetworkWatcher();
    this.listeners.splice(0, this.listeners.length);
    // Final ability teardown must release the live tunnel as well. Previously
    // shutdown only stopped background bookkeeping, leaving the kernel and
    // loopback route alive after the last window had gone away.
    MihomoCore.stop();
    this.state = ProxyRuntimeState.IDLE;
    this.snapshot.state = ProxyRuntimeState.IDLE;
    // P0-2: the shell/page is being torn down; the on-disk config (controller
    // secret + node credentials) must not survive in the app sandbox.
    removeActiveConfigFile(this.filesDir + ACTIVE_CONFIG_FILENAME);
    this.activeYamlContent = '';
    this.activeYamlDigest = '';
  }

  // --------------------------------------------------------------------------
  // IProxyManager surface
  // --------------------------------------------------------------------------

  private configRevision: number = 0;

  protectedRouteKey(): string {
    if (this.state !== ProxyRuntimeState.RUNNING || !this.snapshot.verifiedExitReady ||
      this.snapshot.activeNode.length === 0) { return ''; }
    // The ingress identity is stable across leaf changes; a verified selector
    // update changes only where new upstream connections are routed.
    return this.routeKeyForNetwork(this.approvedNetworkKey);
  }

  private routeKeyForNetwork(networkKey: string): string {
    return JSON.stringify([this.mode.toString(), this.snapshot.mixedPort.toString(),
      this.networkHandoffEpoch.toString(), networkKey, this.snapshot.activeGroup,
      'proxy-required', 'verified']);
  }

  getSnapshot(): ProxySnapshot {
    return this.snapshot;
  }

  /** Capture the installed route, never an unsaved pin or a stale UI snapshot. */
  beginHopAttributionProbe(): HopProbeContext {
    // A newer diagnostic owns the shared probe keys. Cancel an older
    // attribution flight before it can be re-used by the scheduler's
    // single-flight map; the old coordinator still fails its context check.
    this.probeScheduler.invalidateFlights();
    const active: string = this.snapshot.activeNode;
    const parsed: StructuredNodeName | null = parseChainNameParts(active);
    const front: string = this.mode === ProxyMode.CHAINED && parsed !== null && parsed.role === 'landing'
      ? formatTransitName(parsed.airport, parsed.label) : '';
    return {
      request: ++this.hopProbeSequence,
      generation: this.lifecycleGeneration,
      epoch: this.networkHandoffEpoch,
      networkId: NetworkWatcher.currentNetId(),
      manualRevision: this.manualSelectionRevision,
      selectionRevision: this.selectionRevision,
      activeNode: active,
      frontNode: front,
      mode: this.mode,
      topology: this.poolProbeContext()
    };
  }

  isHopProbeCurrent(probe: HopProbeContext): boolean {
    return probe.request === this.hopProbeSequence && probe.mode === this.mode &&
      probe.manualRevision === this.manualSelectionRevision && probe.selectionRevision === this.selectionRevision &&
      this.routeCurrent(probe.generation, probe.epoch, probe.networkId) &&
      this.networkObservationSettled && !this.snapshot.networkTransitionPending && !this.routeWriting &&
      this.snapshot.verifiedExitReady === true && probe.activeNode.length > 0 &&
      probe.activeNode === this.snapshot.activeNode && !isBuiltinProxyName(probe.activeNode) &&
      (probe.mode === ProxyMode.STANDARD || (probe.mode === ProxyMode.CHAINED && probe.frontNode.length > 0)) &&
      probe.topology === this.poolProbeContext();
  }

  /** Sample the two installed outbounds against one URL without changing selection history. */
  async measureHop(probe: HopProbeContext, name: string): Promise<number> {
    if (name.length === 0 || (name !== probe.activeNode && name !== probe.frontNode) ||
      !this.isHopProbeCurrent(probe)) { return STICKY_PROBE_OFFLINE; }
    const delay: number = await this.probeDelay(name, PRIMARY_PROBE_URL, PROBE_TIMEOUT_MS, false);
    return this.isHopProbeCurrent(probe) ? resolvePingVerdict(delay) : STICKY_PROBE_OFFLINE;
  }

  /**
   * Publish a hop-attribution verdict produced OUTSIDE the manager
   * (`AppCoordinator.runHopAttributionProbe`).
   *
   * The coordinator used to keep that result only on its own snapshot copy,
   * so the very next manager publish (traffic tick / heartbeat / any state
   * change) overwrote it with the manager's older attribution and the
   * 链路检测 verdict silently reverted in the UI. Writing it through the
   * manager makes the manager snapshot the single source of truth again.
   * Values are copied (never aliased) and non-finite delays are clamped to 0
   * so a malformed probe result can never poison the projection.
   */
  applyExternalAttribution(result: HopAttributionResult, probe: HopProbeContext): void {
    if (probe === undefined || !this.isHopProbeCurrent(probe) || probe.activeNode !== result.activeChainName ||
      probe.frontNode !== result.activeFrontName) { return; }
    const delayOf = (value: number): number => Number.isFinite(value) ? value : 0;
    this.snapshot.attribution.status = result.status;
    this.snapshot.attribution.chainDelayMs = delayOf(result.chainDelayMs);
    this.snapshot.attribution.frontDelayMs = delayOf(result.frontDelayMs);
    this.snapshot.attribution.overheadMs = this.snapshot.attribution.frontDelayMs > 0
      ? Math.max(0, this.snapshot.attribution.chainDelayMs - this.snapshot.attribution.frontDelayMs) : 0;
    this.snapshot.attribution.activeChainName = result.activeChainName;
    this.snapshot.attribution.activeFrontName = result.activeFrontName;
    this.snapshot.attribution.checkedAt = Number.isFinite(result.checkedAt)
      ? result.checkedAt : Date.now();
    this.publish(this.state);
  }

  async enable(): Promise<boolean> {
    return this.enableInternal(true);
  }

  /**
   * P2-23: boot-time acquisition (the saved `enabled` setting at app start).
   *
   * This is NOT a user action, so it must not record `manualOverrideNetworkKey`
   * — otherwise a fresh launch on an SSID suppresses every later automation
   * evaluation for that network until it changes, even though the user did
   * nothing this session. `isManual === false` keeps automation in control.
   */
  async enableForStartup(): Promise<boolean> {
    return this.enableInternal(false);
  }

  /**
   * P1-11: schedule a microtask that drains work requested while `busy`.
   * Never blocks the caller; every lifecycle `finally` calls this after it
   * releases `busy`.
   */
  private schedulePendingLifecycleDrain(): void {
    Promise.resolve().then((): void => {
      this.drainPendingLifecycleWork();
    }).catch((err: Object): void => {
      this.logWarn('pending lifecycle drain failed: ' + this.errText(err));
    });
  }

  /**
   * P1-11: apply a subscription pool change / network-automation decision
   * that arrived while another lifecycle op owned the kernel.
   *
   * Without this, `notifyPoolChanged()` logged "deferred to next lifecycle
   * op" and returned (the disabled airport kept routing until a manual
   * enable/restart), and a Wi-Fi<->cellular handoff decision (DISABLE / mode
   * change) was dropped while the boot completed on the wrong network. The
   * pending flags stay set until the kernel is genuinely idle.
   */
  private isKernelLifecycleBusy(includeTimedRefresh: boolean = true): boolean {
    return this.prearmPromise !== null || this.routeWriting || this.probeAdmissionRunning ||
      isLifecycleKernelOwned(this.busy, this.autoSelecting, this.replenishingPool,
        includeTimedRefresh && this.timedRefreshRunning, this.silentScreenRunning);
  }

  private drainPendingLifecycleWork(): void {
    if (this.automationSaving) { return; }
    if (this.shutDown) {
      return;
    }
    if (this.isKernelLifecycleBusy()) {
      // Still owned: keep the flags and retry from the next owner's finally.
      // Every owner (including the auto-select race and the silent timed
      // refresh) now schedules this drain when it settles.
      return;
    }
    if (this.pendingAutomationEval && this.networkObservationSettled) {
      this.pendingAutomationEval = false;
      const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
      this.logInfo('draining deferred automation evaluation key=' + env.networkKey);
      this.handleNetworkChange(env).then((): void => {
        // A pool change may also be pending; drain it after automation.
        this.schedulePendingLifecycleDrain();
      }).catch((err: Object): void => {
        this.logWarn('deferred automation evaluation failed: ' + this.errText(err));
      });
      return;
    }
    if (this.pendingPoolChanged) {
      if (this.state === ProxyRuntimeState.RUNNING && (!this.networkObservationSettled ||
        this.snapshot.networkTransitionPending || this.snapshot.verifiedExitReady !== true)) { return; }
      this.pendingPoolChanged = false;
      this.logInfo('draining deferred pool-change notification');
      this.notifyPoolChanged().catch((err: Object): void => {
        this.logWarn('deferred pool-change notification failed: ' + this.errText(err));
      });
      return;
    }
    if (this.pendingPoolVersion !== 0) {
      this.applyPendingPoolRefresh().catch((err: Object): void => {
        this.logWarn('deferred pool refresh failed: ' + this.errText(err));
      });
    }
  }

  /**
   * Enable with explicit manual/automation provenance.
   *
   * `isManual === false` is used by `evaluateAndApply()` so automation NEVER
   * records a manual override: doing so used to mark the automation's own
   * enable/disable/mode change as a user decision on that network, which then
   * suppressed every subsequent rule evaluation until the network changed.
   */
  private async enableInternal(isManual: boolean): Promise<boolean> {
    if (this.poolTasksStopped) { return false; }
    if (this.shutDown) {
      return false;
    }
    const prearm: Promise<void> | null = this.prearmPromise;
    if (prearm !== null) {
      await prearm;
      if (this.poolTasksStopped || this.shutDown) { return false; }
    }
    if (this.busy) {
      // P1-11: an automation ENABLE that lands while a lifecycle op owns the
      // kernel must not be lost — re-evaluate once `busy` clears.
      if (!isManual) {
        this.pendingAutomationEval = true;
      }
      this.logWarn('enable rejected: busy');
      return false;
    }
    if (this.state === ProxyRuntimeState.RUNNING) {
      this.lastError = '';
      this.snapshot.lastError = '';
      this.publish(this.state);
      return true;
    }
    if (this.settings === null || this.subs === null) {
      return this.failBool('proxy runtime not wired (wireDependencies missing)');
    }
    // Keep a matching probe kernel available for direct promotion; an
    // in-progress or untracked standby is still torn down before the boot.
    this.prepareStandbyPromotion();
    this.busy = true;
    this.lastError = '';
    this.snapshot.lastError = '';
    this.snapshot.verifiedExitReady = false;
    this.clearNetworkApproval();
    // Invalidate any in-flight background auto-select from a previous run.
    this.lifecycleGeneration++;
    // The cancelled pass may still be unwinding; its `finally` is generation-
    // guarded, so clear the flag HERE for the fresh lifecycle.
    this.autoSelecting = false;
    this.publish(ProxyRuntimeState.STARTING);
    const generation: number = this.lifecycleGeneration;
    try {
      const snap: ProxySettingsSnapshot = await this.settings.loadAll();
      if (this.shutDown || generation !== this.lifecycleGeneration) {
        return false;
      }
      // The cache is now fully loaded and every save*() keeps it in lock-step:
      // let the boot `buildActiveConfig()` skip a duplicate preference read.
      this.settingsCacheFresh = true;
      // FAIL CLOSED before any kernel work: a chained boot with ZERO enabled
      // subscriptions has no valid transit pool at all, so refuse it outright
      // with the exact user-facing Chinese error (never fall back to direct).
      // The check also fires for an EXPLICIT in-session chained mode
      // (`poolViewMode() === CHAINED`, e.g. a zero-enabled chained runtime),
      // so this fail-closed guarantee is independent of the persisted mode.
      const effectiveMode: ProxyMode = resolveEffectiveProxyMode(snap.mode,
        snap.chainAdvanced.enabled, true, this.mode);
      const chainedRuntime: boolean = effectiveMode === ProxyMode.CHAINED ||
        this.poolViewMode() === ProxyMode.CHAINED;
      if (chainedRuntime && this.subs !== null) {
        await this.subs.init();
        if (this.shutDown || generation !== this.lifecycleGeneration) {
          return false;
        }
        if (chainedPoolStartError(this.subs.getEnabledSubscriptionIds().length).length > 0) {
          return this.failBool(CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR);
        }
      }
      // Manual action on this network: protect it from automation.
      if (isManual) {
        this.recordManualOverride();
      }
      const result: EnableResult = await this.startCore(generation);
      if (this.shutDown || generation !== this.lifecycleGeneration) {
        return false;
      }
      // The new bearer owns the next decision. Do not persist false or
      // publish a failure for an otherwise healthy local kernel.
      if (result.superseded) { return false; }
      if (result.ok) {
        if (this.snapshot.networkTransitionPending === true) { this.pendingAutomationEval = true; }
        await this.settings.saveEnabled(true);
        if (this.shutDown || generation !== this.lifecycleGeneration) {
          return false;
        }
        this.publish(ProxyRuntimeState.RUNNING, true);
        // NO second startup race here. startCore() already ran the verified
        // initial auto-select (and logged `sticky topology: …` once); kicking
        // another pass used to duplicate applyStickyTopology() and re-probe a
        // route that had just failed closed. Recovery belongs to the sticky
        // heartbeat, which keeps probing on its own cadence.
        return true;
      }
      await this.settings.saveEnabled(false);
      return false;
    } catch (err) {
      if (this.shutDown || generation !== this.lifecycleGeneration) {
        return false;
      }
      await this.settings.saveEnabled(false);
      await this.cleanupAfterFailure();
      if (this.shutDown || generation !== this.lifecycleGeneration) {
        return false;
      }
      return this.failBool(this.errText(err));
    } finally {
      this.busy = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  async disable(): Promise<void> {
    await this.disableInternal(true);
  }

  /** Disable with explicit manual/automation provenance (see enableInternal). */
  private async disableInternal(isManual: boolean): Promise<void> {
    if (this.shutDown) {
      return;
    }
    const prearm: Promise<void> | null = this.prearmPromise;
    if (prearm !== null) {
      await prearm;
      if (this.shutDown) { return; }
    }
    if (this.busy) {
      // P1-11: an automation DISABLE that lands while a lifecycle op owns the
      // kernel must not be lost — re-evaluate once `busy` clears.
      if (!isManual) {
        this.pendingAutomationEval = true;
      }
      this.logWarn('disable rejected: busy');
      return;
    }
    // A standby PROBE kernel is disposable: stop it so a disable can never
    // leave a probe-only mihomo process behind (a real RUNNING tunnel is left
    // for the fail-closed teardown below).
    this.stopStandbyProbeKernel();
    this.busy = true;
    if (isManual) { this.networkHandoffEpoch++; }
    this.pendingPoolVersion = 0;
    const stopEpoch: number = this.networkHandoffEpoch;
    const stopId: number = NetworkWatcher.currentNetId();
    const stopEnv: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    const stopKey: string = stopEnv.networkKey;
    const stopObservation: number = isManual ? NetworkWatcher.observeIdentity(stopId, stopKey) : -1;
    if (this.watcherStarted) { NetworkWatcher.deferReusedWifi(stopEnv); }
    this.clearNetworkApproval();
    // Stop the sticky heartbeat before tearing the kernel down.
    this.stopStickyHeartbeat();
    // A pending post-boot self-heal must not outlive the kernel it heals.
    this.clearPostBootPoolReplenish();
    this.clearPostBootSilentWarmup();
    this.lastError = '';
    this.snapshot.lastError = '';
    // Invalidate any in-flight start/auto-select pass before tearing down.
    this.lifecycleGeneration++;
    // Generation-guarded stale `finally` blocks will not clear this; reset it
    // now so a fresh enable after this disable never sees a phantom pass.
    this.autoSelecting = false;
    this.publish(ProxyRuntimeState.STOPPING);
    try {
      if (this.settings !== null) {
        await this.settings.saveEnabled(false);
      }
      if (this.shutDown) {
        return;
      }
      // Fail-closed teardown: the exit is no longer verified.
      this.snapshot.verifiedExitReady = false;
      this.snapshot.gateReason = '';
      // FAIL-CLOSED ORDER: stop the kernel BEFORE removing the ArkWeb proxy
      // override. The old order removed the override first, so a FAILED stop
      // left ArkWeb pointed directly at the network while the runtime still
      // held a non-DIRECT mode (and the coordinator re-armed proxyRequired) —
      // a fail-open hole. While the override is still applied every socket
      // stays pinned to 127.0.0.1:<mixedPort>; only a CONFIRMED stop may open
      // the intentional DIRECT path.
      const stopped: CoreOpResult = typeof MihomoCore.stopAsync === 'function'
        ? await MihomoCore.stopAsync() : MihomoCore.stop();
      if (this.shutDown) {
        return;
      }
      if (!stopped.ok) {
        // The kernel may still be running: restore the enabled flag so the
        // next launch reattaches instead of assuming a clean stop, and KEEP
        // the override (the runtime stays fail-closed in ERROR).
        if (this.settings !== null) {
          await this.settings.saveEnabled(true);
        }
        this.fail('kernel stop failed');
        return;
      }
      // Kernel is confirmed down: now the override may be removed.
      await this.removeWebProxy();
      if (this.shutDown) {
        return;
      }
      // Live UI mode only: STOPPING the proxy must NEVER overwrite the
      // user's persisted mode. The old `saveMode(DIRECT)` here made the next
      // 开启代理 boot plain 1-hop airport nodes instead of the chained exit.
      this.mode = ProxyMode.DIRECT;
      // P0-2: the kernel has stopped and will never re-read the file this
      // session — unlink it so the controller secret + node credentials do
      // not linger at rest in the app sandbox.
      removeActiveConfigFile(this.filesDir + ACTIVE_CONFIG_FILENAME);
      this.activeYamlContent = '';
      this.activeYamlDigest = '';
      // Only a confirmed teardown supersedes errors from the previous route.
      this.lastError = '';
      this.snapshot.lastError = '';
      // A manual stop authorizes DIRECT only on the same settled network.
      // Automation grants its route after the enclosing policy pass commits.
      if (isManual && stopId > 0 && this.networkObservationSettled &&
        this.sameNetwork(stopEpoch, stopId, stopKey) && NetworkWatcher.queryCurrentEnvironment().online &&
        stopObservation === NetworkWatcher.observeIdentity(stopId, stopKey)) {
        this.manualOverrideNetworkKey = stopKey;
        this.manualOverrideNetworkId = stopId;
        this.manualOverrideObservation = stopObservation;
        this.approveDirectNetwork(stopEpoch, stopId, stopKey, stopObservation);
      }
      this.publish(ProxyRuntimeState.IDLE, true);
    } catch (err) {
      if (this.shutDown) {
        return;
      }
      // Mid-stop exceptions can leave the kernel alive: stop again so the
      // "stopped" report is trustworthy.
      if (typeof MihomoCore.stopAsync === 'function') {
        await MihomoCore.stopAsync();
      } else {
        MihomoCore.stop();
      }
      if (this.shutDown) {
        return;
      }
      // Best-effort cleanup on the same teardown path: the kernel was asked
      // to stop, so the on-disk config must not outlive the disable.
      removeActiveConfigFile(this.filesDir + ACTIVE_CONFIG_FILENAME);
      this.activeYamlContent = '';
      this.activeYamlDigest = '';
      this.fail(this.errText(err));
    } finally {
      this.busy = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  async restartIfRunning(): Promise<boolean> {
    if (this.shutDown) {
      return false;
    }
    if (this.poolTasksStopped || this.isKernelLifecycleBusy()) {
      return false;
    }
    if (this.state !== ProxyRuntimeState.RUNNING) {
      // No real tunnel to restart: a standby PROBE kernel must not survive a
      // restart request either — its config is about to be rebuilt.
      this.stopStandbyProbeKernel();
      return true;
    }
    this.busy = true;
    // The old kernel is about to die: stop probing before the restart.
    this.stopStickyHeartbeat();
    this.clearPostBootSilentWarmup();
    this.lastError = '';
    this.snapshot.lastError = '';
    // Invalidate any in-flight background auto-select from the old kernel.
    this.lifecycleGeneration++;
    // Reset the in-flight marker for the new lifecycle; the stale pass cannot
    // clear a fresh pass because its `finally` is generation-guarded.
    this.autoSelecting = false;
    // FAIL-CLOSED restart: close the ArkWeb gate FIRST (verifiedExitReady =
    // false) but KEEP `ProxyController` pointed at 127.0.0.1:<mixedPort> so no
    // background socket can escape directly while the kernel reboots.
    this.snapshot.verifiedExitReady = false;
    this.snapshot.gateReason = '正在重启安全代理…';
    this.publish(ProxyRuntimeState.STARTING);
    const generation: number = this.lifecycleGeneration;
    let ok: boolean = false;
    try {
      // NEVER removeWebProxy() before the stop: that would open a direct hole.
      const stopped: CoreOpResult = await MihomoCore.stopAsync();
      if (this.shutDown || generation !== this.lifecycleGeneration) {
        return false;
      }
      if (!stopped.ok) {
        this.fail('cannot stop previous kernel instance');
        return false;
      }
      const result: EnableResult = await this.startCore(generation);
      if (this.shutDown || generation !== this.lifecycleGeneration) {
        return false;
      }
      ok = result.ok;
      if (result.ok) {
        this.publish(ProxyRuntimeState.RUNNING, true);
        // Verified initial select already ran inside startCore(); a second
        // startup pass would duplicate applyStickyTopology() and the
        // `sticky topology:` log line. The sticky heartbeat owns recovery.
      }
      return ok;
    } catch (err) {
      await this.cleanupAfterFailure();
      if (this.shutDown || generation !== this.lifecycleGeneration) {
        return false;
      }
      this.fail(this.errText(err));
      return false;
    } finally {
      this.busy = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  /**
   * True while a lifecycle op (enable/disable/restart/select) or a background
   * auto-select owns the kernel. Foreground helpers use this to skip work
   * instead of interleaving with an in-flight transition.
   */
  isBusy(): boolean {
    return this.busy || this.autoSelecting;
  }

  /**
   * True while a BACKGROUND pool mutator owns the live config: a dead-slot
   * replenish (build + `PUT /configs?force=false`) or the silent 30-minute
   * subscription refresh. Both rewrite the kernel config and re-assert the
   * previous leaf, so a manual select / auto-select racing one could have its
   * `PUT /proxies/<group>` silently reverted. They do not set `busy` (they run
   * from the heartbeat), so manual entry points treat this as busy too.
   */
  isPoolMaintenanceRunning(): boolean {
    return this.replenishingPool || this.timedRefreshRunning;
  }

  // --------------------------------------------------------------------------
  // DIRECT-mode standby probe kernel (iter53)
  // --------------------------------------------------------------------------

  /** True while a probe-only standby kernel is up (ArkWeb stays direct). */
  isStandbyProbeActive(): boolean {
    return this.standbyProbeActive;
  }

  /**
   * The mode probes actually target: the standby target mode while the probe
   * kernel is up, otherwise the live runtime mode. `this.mode` itself is kept
   * at DIRECT during standby so the UI never claims a proxy is on.
   */
  private effectiveProbeMode(): ProxyMode {
    return this.standbyProbeActive ? this.standbyProbeMode : this.mode;
  }

  private async isKernelRunning(): Promise<boolean> {
    const status: CoreStatusResult = await MihomoCore.statusAsync();
    return status.ok && status.running === 1;
  }

  /**
   * Ensure a probe-capable mihomo kernel is available WITHOUT ever pointing
   * ArkWeb at it.
   *
   *  - RUNNING: the real kernel already owns the ports/routes → true.
   *  - standby already up and healthy: reset the idle timer → true.
   *  - otherwise: single-flight boot of the SAME real config (STANDARD /
   *    CHAINED target mode) so the actual 1-hop / 2-hop candidates are
   *    probeable, wait for `/version`, seed the live chain pool, arm the 60 s
   *    idle teardown → true. Any failure stops the kernel cleanly → false.
   *
   * `applyWebProxy()` is NEVER called here: ArkWeb browsing stays 100%
   * direct. `this.state` and `snapshot.state` stay IDLE, and
   * `verifiedExitReady` stays false, so the UI honestly shows 直连 / 未开启.
   */
  async ensureStandbyProbeKernelReady(): Promise<boolean> {
    if (this.shutDown || !this.appForeground || this.poolTasksStopped) {
      return false;
    }
    if (this.state === ProxyRuntimeState.RUNNING) {
      return true;
    }
    // A lifecycle transition (STARTING/STOPPING/ERROR) owns the kernel and
    // its ports: never shadow it with a probe kernel.
    if (this.state !== ProxyRuntimeState.IDLE) {
      return false;
    }
    if (this.busy || this.autoSelecting || this.replenishingPool ||
      this.timedRefreshRunning) {
      return false;
    }
    if (this.standbyProbeActive) {
      const generation: number = this.standbyProbeGeneration;
      const running: boolean = await this.isKernelRunning();
      if (this.standbyStartStale(generation) || !this.appForeground || this.poolTasksStopped) {
        return false;
      }
      if (running) {
        this.noteStandbyProbeActivity();
        return true;
      }
      // The kernel died under us (frozen overnight / native crash): drop the
      // stale flags and rebuild below.
      this.logWarn('standby probe kernel died; rebuilding for the next probe');
      this.stopStandbyProbeKernel();
      if (this.state !== ProxyRuntimeState.IDLE) {
        return false;
      }
    }
    const inFlight: Promise<boolean> | null = this.standbyProbeStartPromise;
    if (inFlight !== null) {
      return await inFlight;
    }
    if (this.settings === null || this.subs === null) {
      return false;
    }
    const start: Promise<boolean> = this.startStandbyProbeKernelInternal();
    this.standbyProbeStartPromise = start;
    try {
      return await start;
    } finally {
      if (this.standbyProbeStartPromise === start) {
        this.standbyProbeStartPromise = null;
      }
    }
  }

  /**
   * Boot the probe-only kernel. Owned by `ensureStandbyProbeKernelReady()`;
   * never call directly. Restores `this.mode` and the snapshot ports on every
   * failure path so a half-started standby kernel can never masquerade as a
   * live proxy.
   */
  private async startStandbyProbeKernelInternal(): Promise<boolean> {
    const settings: ProxySettingsStore | null = this.settings;
    if (settings === null || this.subs === null) {
      return false;
    }
    if (this.busy || this.state !== ProxyRuntimeState.IDLE || !this.appForeground) {
      return false;
    }
    const generation: number = ++this.standbyProbeGeneration;
    const prevMode: ProxyMode = this.mode;
    const prevMixedPort: number = this.snapshot.mixedPort;
    const prevControllerPort: number = this.snapshot.controllerPort;
    try {
      const load: CoreLoadResult | null = await this.ensureCoreLoadedAsync();
      if (this.standbyStartStale(generation)) {
        return false;
      }
      if (load === null || !load.ok) {
        this.logWarn('standby probe kernel: core load failed');
        return false;
      }
      // Build a probe-only configuration without publishing a temporary
      // running mode or changing the saved mode during a direct session.
      const snap: ProxySettingsSnapshot = settings.getCached();
      const targetMode: ProxyMode = resolveEffectiveProxyMode(snap.mode,
        snap.chainAdvanced.enabled, false, prevMode);
      const cfg: ActiveConfigResult = await this.buildActiveConfig(false, false, generation);
      if (this.standbyStartStale(generation)) {
        // A lifecycle op / teardown now owns the kernel and snapshot: it also
        // owns stopping whatever it started. Never stop it from here.
        return false;
      }
      if (cfg === null || !cfg.ok) {
        const reason: string = cfg !== null && cfg.error !== undefined
          ? cfg.error : 'unknown';
        this.logWarn('standby probe kernel: config build failed: ' + reason);
        return false;
      }
      this.standbyPrevMixedPort = prevMixedPort;
      this.standbyPrevControllerPort = prevControllerPort;
      this.snapshot.mixedPort = cfg.mixedPort;
      this.snapshot.controllerPort = cfg.controllerPort;
      this.standbyProbeMode = targetMode;
      // P0-1 parity: `MihomoCore.start` returns 0 WITHOUT applying the config
      // when a stale kernel is still marked running (a failed stop earlier).
      // Stop it first so the freshly built probe config is the one that boots.
      const running: boolean = await this.isKernelRunning();
      if (this.standbyStartStale(generation)) {
        return false;
      }
      if (running) {
        this.logInfo('standby probe: stopping stale idle kernel before boot');
        const stopped: CoreOpResult = await MihomoCore.stopAsync();
        if (this.standbyStartStale(generation)) {
          return false;
        }
        if (!stopped.ok) {
          this.logWarn('standby probe: cannot stop previous kernel instance');
          this.restoreStandbyPorts();
          return false;
        }
      }
      // NEVER applyWebProxy(): the kernel listens on 127.0.0.1 but ArkWeb is
      // deliberately left untouched, so every page request stays direct.
      const started: CoreOpResult = await ProxyManagerImpl.startKernelBounded(cfg.configPath);
      if (this.standbyStartStale(generation)) {
        // Preempted by a real lifecycle: it owns the kernel/ports from here.
        return false;
      }
      if (!started.ok) {
        this.logWarn('standby probe kernel: start failed: ' +
          (started.lastError !== undefined ? started.lastError
            : (started.error !== undefined ? started.error : 'unknown')));
        if (started !== KERNEL_START_TIMEOUT_RESULT) {
          await MihomoCore.stopAsync();
        }
        if (this.standbyStartStale(generation)) {
          return false;
        }
        this.restoreStandbyPorts();
        return false;
      }
      // Bounded readiness probe (same double bound as a real boot).
      const ready: boolean = await this.waitForControllerReady((): boolean =>
        this.appForeground && !this.standbyStartStale(generation));
      if (this.standbyStartStale(generation)) { return false; }
      if (!ready) {
        this.logWarn('standby probe kernel: controller not ready');
        await MihomoCore.stopAsync();
        if (this.standbyStartStale(generation)) {
          return false;
        }
        this.restoreStandbyPorts();
        return false;
      }
      // CHAINED: seed the live landing-chain pool from the config we JUST
      // wrote (all-or-nothing, strict 2-hop names) so probes target the real
      // routes; STANDARD probes the plain loaded pool.
      if (targetMode === ProxyMode.CHAINED) {
        let chains: Array<string> = cfg.preseededFallbackChains.slice();
        if (chains.length === 0) {
          chains = filterLandingChainCandidates(
            await this.fetchGroupMembers(GROUP_FALLBACK));
        }
        if (this.standbyStartStale(generation)) {
          // Preempted while reading the chain pool: leave teardown to the
          // lifecycle op that now owns the kernel.
          return false;
        }
        this.liveChainMembers = chains.slice();
      } else {
        this.liveChainMembers = [];
      }
      if (this.listenerPrefs !== null) {
        proxyListeners.confirm(this.listenerPrefs, { mixedPort: cfg.mixedPort, controllerPort: cfg.controllerPort });
      }
      this.standbyProbeConfig = cfg;
      this.standbyProbeFingerprint = this.standbyFingerprint(targetMode, snap,
        cfg.mixedPort, cfg.controllerPort, cfg.digest, cfg.signature,
        this.subscriptionRevision(targetMode));
      const standbyEnvironment: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
      this.standbyProbeNetworkKey = standbyEnvironment.networkKey;
      this.standbyProbeNetworkId = NetworkWatcher.currentNetId();
      this.standbyProbeTransport = standbyEnvironment.transport;
      this.standbyProbeActive = true;
      this.standbyPromotionPending = false;
      this.standbyLastProbeAt = Date.now();
      this.rearmStandbyIdleTimer();
      this.logInfo('standby probe kernel ready (mode=' + targetMode.toString() +
        '; ArkWeb stays direct; idle teardown=' +
        Math.floor(STANDBY_PROBE_IDLE_TIMEOUT_MS / 1000).toString() + 's)');
      // Publish so listeners refresh the node list even though state is IDLE.
      this.publish(this.state);
      return true;
    } catch (err) {
      this.logWarn('standby probe kernel start failed: ' + this.errText(err));
      // Only clean up what THIS boot still owns. If a lifecycle op preempted
      // it, that op owns the kernel, the ports and the runtime mode now.
      if (generation === this.standbyProbeGeneration &&
        this.state === ProxyRuntimeState.IDLE && !this.busy) {
        await MihomoCore.stopAsync();
        if (this.standbyStartStale(generation)) {
          return false;
        }
        this.standbyProbeActive = false;
        this.restoreStandbyPorts();
      }
      return false;
    }
  }

  /** True once a teardown / lifecycle op invalidated this standby boot. */
  private standbyStartStale(generation: number): boolean {
    return this.shutDown || !this.appForeground || generation !== this.standbyProbeGeneration ||
      this.state !== ProxyRuntimeState.IDLE || this.busy;
  }

  /**
   * Tear down the DIRECT-mode standby probe kernel. Synchronous and
   * idempotent. It NEVER touches the ArkWeb proxy override (it was never
   * applied) and NEVER stops a REAL running tunnel.
   *
   * Called FIRST by every lifecycle entry point (enable / disable / restart /
   * shutdown) so a standby kernel can never collide with a real boot or leak
   * a running mihomo process.
   */
  stopStandbyProbeKernel(): void {
    this.clearStandbyIdleTimer();
    const hadStandby: boolean = this.standbyProbeActive ||
      this.standbyProbeStartPromise !== null;
    // Invalidate every in-flight standby boot (its awaits check this).
    this.standbyProbeGeneration++;
    this.standbyProbeStartPromise = null;
    const wasActive: boolean = this.standbyProbeActive;
    this.standbyProbeActive = false;
    this.standbyPromotionPending = false;
    this.standbyProbeMode = ProxyMode.DIRECT;
    this.standbyProbeConfig = null;
    this.standbyProbeFingerprint = '';
    this.standbyProbeNetworkKey = '';
    this.standbyProbeNetworkId = 0;
    this.standbyLastProbeAt = 0;
    this.standbyRotationKey = '';
    if (this.state === ProxyRuntimeState.RUNNING) {
      // A real tunnel owns the kernel and the live chain pool: leave both.
      return;
    }
    if (hadStandby) {
      MihomoCore.stop();
      // The probe-only config holds node credentials + the controller secret;
      // never leave it at rest once the probe kernel is gone.
      removeActiveConfigFile(this.filesDir + ACTIVE_CONFIG_FILENAME);
      this.activeYamlContent = '';
      this.activeYamlDigest = '';
      this.restoreStandbyPorts();
    }
    // Standby probes never seed a REAL chained runtime; a stale pool would
    // misreport alive counts before the next boot rebuilds it.
    this.liveChainMembers = [];
    if (wasActive) {
      this.logInfo('standby probe kernel stopped (ArkWeb remains direct)');
    }
  }

  /** Re-publish the port values a standby kernel temporarily overrode. */
  private restoreStandbyPorts(): void {
    this.snapshot.mixedPort = this.standbyPrevMixedPort;
    this.snapshot.controllerPort = this.standbyPrevControllerPort;
  }

  /** Reset the idle window on every standby probe, then re-arm teardown. */
  private noteStandbyProbeActivity(): void {
    if (!this.standbyProbeActive) {
      return;
    }
    this.standbyLastProbeAt = Date.now();
    this.rearmStandbyIdleTimer();
  }

  /** (Re)arm the single idle-teardown timer for the standby kernel. */
  private rearmStandbyIdleTimer(): void {
    this.clearStandbyIdleTimer();
    if (!this.standbyProbeActive) {
      return;
    }
    const timer: number = setTimeout((): void => {
      this.standbyIdleTimerId = -1;
      const idleMs: number = Date.now() - this.standbyLastProbeAt;
      if (!shouldAutoStopStandbyKernel(this.standbyProbeActive, idleMs)) {
        // A probe landed after this timer was armed: re-arm for the rest.
        this.rearmStandbyIdleTimer();
        return;
      }
      this.logInfo('standby probe kernel idle for ' +
        Math.floor(idleMs / 1000).toString() + 's; tearing down (ArkWeb stays direct)');
      this.stopStandbyProbeKernel();
      this.publish(this.state);
    }, STANDBY_PROBE_IDLE_TIMEOUT_MS);
    this.standbyIdleTimerId = timer;
  }

  private clearStandbyIdleTimer(): void {
    if (this.standbyIdleTimerId !== -1) {
      clearTimeout(this.standbyIdleTimerId);
      this.standbyIdleTimerId = -1;
    }
  }

  private prepareStandbyPromotion(): void {
    if (!this.standbyProbeActive) {
      this.stopStandbyProbeKernel();
      return;
    }
    const currentEnvironment: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    if (this.isStandbyCrossBearerHandoff(currentEnvironment)) {
      this.logInfo('standby promotion skipped across ' + this.standbyProbeTransport.toString() +
        ' -> ' + currentEnvironment.transport.toString() + '; starting a fresh kernel');
      this.stopStandbyProbeKernel();
      return;
    }
    this.clearStandbyIdleTimer();
    this.standbyProbeGeneration++;
    this.standbyPromotionPending = true;
  }

  private isStandbyCrossBearerHandoff(env: NetworkEnvironmentSnapshot): boolean {
    return this.standbyProbeActive && this.standbyProbeTransport !== NetworkTransportType.UNKNOWN &&
      env.transport !== NetworkTransportType.UNKNOWN && this.standbyProbeTransport !== env.transport;
  }

  private subscriptionRevision(mode: ProxyMode): string {
    const subs: Subscriptions | null = this.subs;
    if (subs === null) { return ''; }
    const generation: number = subs.getPoolCacheStats().generation;
    if (mode === ProxyMode.CHAINED) {
      return generation.toString() + '|' + subs.getEnabledSubscriptionIds().join(',');
    }
    return generation.toString() + '|' + subs.getActiveId();
  }

  private standbyFingerprint(mode: ProxyMode, settings: ProxySettingsSnapshot,
    mixedPort: number, controllerPort: number, digest: string, signature: string,
    subscriptions: string): string {
    return JSON.stringify([mode.toString(), mixedPort, controllerPort,
      this.configRevision, this.selectionRevision, this.silentPolicyRevision,
      subscriptions, digest, signature, JSON.stringify(settings), this.autoSelectOnStart,
      this.autoSwitchEnabled, this.autoProbeIntervalSec, this.autoSwitchCooldownSec,
      this.autoSwitchGainMs, this.autoSilentScreenEnabled, this.autoSilentScreenMinAlive]);
  }

  private standbyPromotionCurrent(generation: number, epoch: number, networkId: number,
    networkKey: string): boolean {
    return !this.shutDown && generation === this.lifecycleGeneration &&
      epoch === this.networkHandoffEpoch && networkId > 0 &&
      NetworkWatcher.currentNetId() === networkId &&
      NetworkWatcher.queryCurrentEnvironment().networkKey === networkKey;
  }

  private async promoteMatchingStandbyKernel(generation: number, epoch: number,
    networkId: number, networkKey: string): Promise<ActiveConfigResult | null> {
    const cfg: ActiveConfigResult | null = this.standbyProbeConfig;
    const settingsStore: ProxySettingsStore | null = this.settings;
    const subs: Subscriptions | null = this.subs;
    if (!this.standbyPromotionPending || !this.standbyProbeActive || cfg === null ||
      settingsStore === null || subs === null) {
      return null;
    }
    try {
      const settings: ProxySettingsSnapshot = settingsStore.getCached();
      const mode: ProxyMode = resolveEffectiveProxyMode(settings.mode,
        settings.chainAdvanced.enabled, true, this.mode);
      let ports: ListenerPair = { mixedPort: settings.mixedPort, controllerPort: settings.controllerPort };
      if (this.listenerPrefs !== null) {
        const selected: ListenerPair | null = await proxyListeners.forConfig(this.listenerPrefs, true);
        if (selected === null) { this.stopStandbyProbeKernel(); return null; }
        ports = selected;
      }
      const data: ParsedSubscriptionData | null = mode === ProxyMode.CHAINED
        ? await subs.getEnabledPooledData() : await subs.getActiveData();
      if (!this.standbyPromotionCurrent(generation, epoch, networkId, networkKey)) { return null; }
      if (data === null || data.proxies.length === 0) { this.stopStandbyProbeKernel(); return null; }
      const signature: string = computePoolSignature(data.proxies);
      const digest: string = computeEffectiveConfigDigest(mode, signature, data);
      const currentFingerprint: string = this.standbyFingerprint(mode, settings,
        ports.mixedPort, ports.controllerPort, digest, signature, this.subscriptionRevision(mode));
      if (mode !== this.standbyProbeMode || currentFingerprint !== this.standbyProbeFingerprint ||
        cfg.mixedPort !== ports.mixedPort || cfg.controllerPort !== ports.controllerPort) {
        this.stopStandbyProbeKernel();
        return null;
      }
      const health: ControlResult = await this.control('/version', http.RequestMethod.GET, '', true,
        STANDBY_REUSE_VERSION_TIMEOUT_MS);
      if (!this.standbyPromotionCurrent(generation, epoch, networkId, networkKey)) { return null; }
      if (!health.ok || health.statusCode !== 200) {
        this.stopStandbyProbeKernel();
        return null;
      }
      if (this.standbyProbeNetworkId !== networkId || this.standbyProbeNetworkKey !== networkKey) {
        const activeConns: ControlResult = await this.control('/connections', http.RequestMethod.GET, '', true,
          STANDBY_REUSE_CONNECTION_CLEAR_TIMEOUT_MS);
        if (!this.standbyPromotionCurrent(generation, epoch, networkId, networkKey)) {
          this.stopStandbyProbeKernel();
          return null;
        }
        if (activeConns.ok && activeConns.body.length > 0) {
          try {
            const parsed: ConnectionsBody = JSON.parse(activeConns.body) as ConnectionsBody;
            const conns: Array<Object> = parsed.connections !== undefined &&
              parsed.connections !== null && Array.isArray(parsed.connections)
              ? parsed.connections : [];
            const deleteTasks: Array<Promise<ControlResult>> = [];
            for (let i = 0; i < conns.length; i++) {
              const entry = conns[i] as Record<string, Object>;
              const connId = entry !== null && typeof entry['id'] === 'string' ? entry['id'] as string : '';
              if (connId.length > 0) {
                deleteTasks.push(this.control('/connections/' + encodeURIComponent(connId),
                  http.RequestMethod.DELETE, '', true, STANDBY_REUSE_CONNECTION_CLEAR_TIMEOUT_MS));
              }
            }
            if (deleteTasks.length > 0) {
              await Promise.all(deleteTasks);
            }
          } catch (_err) {
            // Best-effort socket cleanup; the gate remains closed until a fresh proof succeeds.
          }
        }
        if (!this.standbyPromotionCurrent(generation, epoch, networkId, networkKey)) {
          this.stopStandbyProbeKernel();
          return null;
        }
      }
      this.clearStandbyIdleTimer();
      this.standbyProbeActive = false;
      this.standbyPromotionPending = false;
      this.standbyProbeMode = ProxyMode.DIRECT;
      this.standbyProbeConfig = null;
      this.standbyProbeFingerprint = '';
      this.standbyProbeNetworkKey = '';
      this.standbyProbeNetworkId = 0;
      this.standbyProbeTransport = NetworkTransportType.UNKNOWN;
      this.standbyLastProbeAt = 0;
      this.mode = mode;
      this.settingsCacheFresh = false;
      this.applyChainPolicy(settings.chainAdvanced);
      this.applyAutoScheduleValues(settings.autoProbeIntervalSec, settings.autoSwitchCooldownSec,
        settings.autoSwitchEnabled, settings.autoSwitchGainMs);
      this.restoreValidatedPool(data.proxies, mode);
      if (settings.chainAdvanced.enabled && settings.mode !== ProxyMode.CHAINED) {
        await settingsStore.saveMode(ProxyMode.CHAINED);
        if (!this.standbyPromotionCurrent(generation, epoch, networkId, networkKey)) { return null; }
      }
      this.logInfo('standbyReuse=1');
      return cfg;
    } catch (err) {
      this.stopStandbyProbeKernel();
      return null;
    }
  }

  /**
   * Foreground kernel liveness self-recovery.
   *
   * HarmonyOS may freeze the app (and the native kernel socket) overnight;
   * on the next foreground the runtime still claims RUNNING while
   * 127.0.0.1:<mixedPort> is dead. ArkWeb must never stay pointed at that
   * dead port, so:
   *  1. fast-path out when not RUNNING / busy;
   *  2. one cheap `/version` probe (~2ms) — healthy wake returns immediately;
   *  3. on failure wait KERNEL_RECOVERY_RETRY_MS and re-probe once + ask the
   *     native kernel whether it is still running;
   *  4. still dead/frozen -> full restartIfRunning() revival;
   *  5. revival failed -> drop the ArkWeb override and publish ERROR.
   *
   * Resolves true when the kernel is alive (or no action was needed), false
   * only when recovery failed and the proxy runtime is now in ERROR.
   */
  async ensureKernelAlive(): Promise<boolean> {
    if (this.timedRefreshRunning) {
      this.foregroundKernelHealPending = true;
      return true;
    }
    const prearm: Promise<void> | null = this.prearmPromise;
    if (prearm !== null) {
      await prearm;
      if (this.shutDown) { return true; }
    }
    if (this.state !== ProxyRuntimeState.RUNNING || this.busy) {
      return true;
    }
    const generation: number = this.lifecycleGeneration;
    const probe: ControlResult = await this.control('/version', http.RequestMethod.GET, '', true);
    if (probe.ok) {
      return true;
    }
    // A device waking from a long freeze may need a beat to restore the
    // local socket: give it one short grace and re-probe exactly once.
    await ProxyManagerImpl.sleep(KERNEL_RECOVERY_RETRY_MS);
    const retry: ControlResult = await this.control('/version', http.RequestMethod.GET, '', true);
    const status: CoreStatusResult = await MihomoCore.statusAsync();
    if (this.shutDown || generation !== this.lifecycleGeneration) {
      return true;
    }
    const coreRunning: boolean = status.ok && status.running === 1;
    if (!shouldAutoRecoverKernel(this.state, this.busy, retry.ok, coreRunning)) {
      // Either the kernel answered on the retry (healthy again) or a
      // lifecycle op took over while we probed: never fight it.
      return true;
    }
    this.logWarn('kernel unresponsive after foreground wake (probe=' + retry.ok.toString() +
      ' running=' + coreRunning.toString() + '); restarting kernel');
    const revived: boolean = await this.restartIfRunning();
    if (revived) {
      this.logInfo('kernel auto-recovered after foreground wake');
      return true;
    }
    // restartIfRunning() refuses while another lifecycle op owns the kernel
    // (e.g. the subscription auto-update reload): never tear that one down.
    if (this.busy) {
      return true;
    }
    // Serialize the failure cleanup: no new lifecycle op may start between
    // the final liveness check and the ArkWeb override removal.
    this.busy = true;
    try {
      // The kernel may have come back on its own (or via a completed
      // concurrent restart) while restartIfRunning() was being rejected.
      const finalProbe: ControlResult =
        await this.control('/version', http.RequestMethod.GET, '', true);
      if (finalProbe.ok) {
        return true;
      }
      // Revival failed. P0-APP-2 (proxy side): while a proxy mode is
      // requested, KEEP the ArkWeb override pointed at the dead local port so
      // traffic stays fail-closed; only an intentional DIRECT runtime clears
      // it. The runtime still drops out of RUNNING below.
      if (this.mode === ProxyMode.DIRECT) {
        try {
          await this.removeWebProxy();
        } catch (err) {
          this.logWarn('kernel recovery: remove web proxy failed: ' + this.errText(err));
        }
      } else {
        this.logWarn('kernel recovery: keeping ArkWeb proxy override pointed at the dead local port (fail-closed)');
      }
      if (this.snapshot.state !== ProxyRuntimeState.ERROR) {
        this.fail('kernel recovery failed after foreground wake');
      }
      return false;
    } finally {
      this.busy = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  /** Refuse both a plain tap and a rendered chain from another provider
   * while the user has locked the transit. Never mutate the stored pin. */
  acceptsTransitNode(node: string): boolean {
    const chain: ChainAdvancedConfig | undefined = this.settings?.getCached().chainAdvanced;
    if (!chain || !chain.enabled || chain.transitMode !== TransitSelectionMode.SINGLE_NODE) { return true; }
    const pinned: string = chain.pinnedTransitNode.trim();
    if (!pinned || !node) { return false; }
    if (node === pinned) { return true; }
    if (!isStrictLandingChainName(node)) { return false; }
    const loaded: Array<ProxyNode> = this.getLoadedNodes();
    if (!resolveLoadedNodeName(pinned, loaded) && parseStructuredName(pinned).role === 'plain') { return false; }
    if (resolveChainedSelectionTarget(pinned, [node], loaded, this.chainLandingName()) === node) { return true; }
    // A collision with a provider's original name gives both minted hops
    // a numeric suffix. Only accept that exact provider's sole live chain.
    const base: string = node.replace(/ #[0-9]+$/, '');
    return base !== node && this.liveChainMembers.length === 1 && this.liveChainMembers[0] === node &&
      resolveChainedSelectionTarget(pinned, [base], loaded, this.chainLandingName()) === base;
  }

  private fixedTransitEnabled(): boolean {
    const chain: ChainAdvancedConfig | undefined = this.settings?.getCached().chainAdvanced;
    return !!chain?.enabled && chain.transitMode === TransitSelectionMode.SINGLE_NODE;
  }

  async selectNode(group: string, node: string): Promise<boolean> {
    // P0-APP-5: a builtin outbound name (DIRECT / REJECT / GLOBAL / …) is
    // never a real proxy. Refuse before touching the controller so a
    // malicious subscription can never switch the live route to DIRECT.
    if (!this.acceptsTransitNode(node)) { return this.rejectSelection('请先在高级代理中更改固定中转'); }
    if (isBuiltinProxyName(node) || isBuiltinProxyName(group)) {
      this.logWarn('selectNode rejected builtin name: ' + node);
      return false;
    }
    // Revoke probes and preparation before waiting for an in-flight write.
    // Only the most recent waiting tap may take ownership.
    this.manualSelectionRevision++;
    const tap: number = this.manualSelectionRevision;
    if (this.selectionLocked()) {
      const cleared: boolean = await this.waitForSelectionIdle();
      if (tap !== this.manualSelectionRevision) { return false; }
      if (!cleared || this.selectionLocked()) {
        return this.rejectSelection(SELECTION_BUSY_ERROR);
      }
    }
    if (this.state === ProxyRuntimeState.ERROR) { this.cancelNetworkRetry(); }
    if (this.poolTasksStopped || this.snapshot.networkTransitionPending) {
      return this.rejectSelection(this.snapshot.networkTransitionPending
        ? '网络切换中，完成后可重试节点切换' : '代理服务已停止');
    }
    if (!this.acceptsTransitNode(node)) { return this.rejectSelection('请先在高级代理中更改固定中转'); }
    this.busy = true;
    this.selectionRevision++;
    this.clearBusyError();
    const selectionEpoch: number = this.networkHandoffEpoch;
    const selectionId: number = NetworkWatcher.currentNetId();
    let selectionGeneration: number = this.lifecycleGeneration;
    try {
      let chainedTarget: ChainedSelectionTarget | null = null;
      let selectedGroup: string = group;
      let selectedNode: string = node;
      /** Out-of-pool node this tap injected via the one-shot rebuild (P2-09). */
      let preferredSelection: string = '';
      /** Positive pre-PUT probe sample for a rebuilt preferred chain. */
      let preflightDelay: number = -1;
      // A2: a tap while ERROR is a RECOVERY request. The kernel may be dead
      // (an outage) or alive without a verified exit (a failed boot race); a
      // full fail-closed restart converges both on a verified selection.
      // Chained mode pins the tapped node into the rebuilt pool as a REAL
      // 2-hop landing chain, never a plain 1-hop node.
      if (shouldRecoverSelectionFromError(this.state)) {
        if (this.mode === ProxyMode.CHAINED) {
          const canonical: string = this.findLoadedNodeName(node);
          if (canonical.length > 0) {
            this.preferredChainNode = canonical;
            preferredSelection = canonical;
          }
        }
        const recovered: boolean = await this.recoverFromErrorForSelection();
        if (!recovered) {
          if (preferredSelection.length > 0 &&
            this.preferredChainNode === preferredSelection) {
            this.preferredChainNode = '';
          }
          return false;
        }
      }
      if (this.state === ProxyRuntimeState.RUNNING) {
        if (this.mode === ProxyMode.CHAINED) {
          // NodeExplorer rows are PLAIN subscription names, but the chained
          // exit group only accepts groups and 自动容灾优选 only accepts
          // structured chain names: resolve the tap to its chain first.
          let exitGroup: string = group.length > 0 ? group : this.snapshot.activeGroup;
          chainedTarget = await this.resolveChainedSelection(exitGroup, node);
          if (chainedTarget === null) {
            if (this.fixedTransitEnabled()) { return this.rejectSelection('固定中转暂不可用，请检查链式配置'); }
            if (this.lastResolveWasTransientError) {
              // P1-5: the live chain pool could not be READ (transient
              // controller 500/timeout). Never treat that as "outside the
              // pool": a full chained rebuild would restart the kernel and
              // close the gate for seconds on a purely transient hiccup.
              // `resolveChainedSelection` already set a retryable lastError.
              if (preferredSelection.length > 0 &&
                this.preferredChainNode === preferredSelection) {
                // Do not leave a pin from the ERROR-recovery restart behind.
                this.preferredChainNode = '';
              }
              return this.rejectSelection(this.lastError);
            }
            if (preferredSelection.length > 0) {
              // Already pinned and rebuilt by the ERROR recovery above: the
              // fresh live pool should contain its 2-hop chain. Never rebuild
              // twice; if it is still absent, keep the verified route and
              // report the dead tap instead of stranding the runtime.
              return this.keepVerifiedChainAfterDeadTap(preferredSelection);
            }
            // Outside the live 60-slot chain pool. A node that DOES exist in
            // the loaded subscription pool is dynamically rebuilt into the
            // chained config as a temporary preferred transit — still a real
            // 2-hop landing chain, NEVER a plain 1-hop node.
            const canonical: string = this.findLoadedNodeName(node);
            if (canonical.length === 0) {
              // Not loaded at all: a concrete, actionable error — never the
              // vague "不在 60 候选池" refusal for a node the pool does hold.
              return this.rejectSelection('节点不在当前订阅池中: ' + node);
            }
            this.preferredChainNode = canonical;
            preferredSelection = canonical;
            this.logInfo('chained tap outside pool; rebuilding with preferred transit ' +
              canonical);
            const rebuilt: boolean = await this.rebuildChainedConfigForPreferredNode();
            if (!rebuilt) {
              return this.recoverAfterFailedPreferredRebuild(preferredSelection);
            }
            exitGroup = this.snapshot.activeGroup.length > 0
              ? this.snapshot.activeGroup : exitGroup;
            chainedTarget = await this.resolveChainedSelection(exitGroup, canonical);
            if (chainedTarget === null) {
              // The kernel was just rebuilt for this pin: whether the chain is
              // genuinely absent or the pool read failed transiently, keep the
              // freshly verified route instead of tearing the kernel down again.
              return this.keepVerifiedChainAfterDeadTap(preferredSelection);
            }
          }
          selectedGroup = chainedTarget.group;
          selectedNode = chainedTarget.node;
          selectionGeneration = this.lifecycleGeneration;
          if (!this.routeCurrent(selectionGeneration, selectionEpoch, selectionId)) { return false; }
          if (preferredSelection.length > 0) {
            preflightDelay = await this.probeDelay(selectedNode, PRIMARY_PROBE_URL, PROBE_TIMEOUT_MS,
              false, undefined, ProbePriority.USER);
            if (!this.routeCurrent(selectionGeneration, selectionEpoch, selectionId)) { return false; }
            if (preflightDelay <= 0) { return this.keepVerifiedChainAfterDeadTap(preferredSelection); }
          }
          if (await this.selectManualVerifiedRoute(selectedGroup, selectedNode, selectionGeneration,
            selectionEpoch, selectionId) <= 0) { return false; }
          if (preferredSelection.length > 0 && this.preferredChainNode === preferredSelection) {
            // P2-09: the pin existed only to rebuild the config for this one
            // out-of-pool tap. The rebuilt chain is live AND selected now, so
            // drop it — a historical tap must not keep pinning an extra slot
            // into every future chain build until a mode switch.
            this.preferredChainNode = '';
          }
          // Keep the live pool snapshot in sync with the (rebuilt) kernel so
          // `getLiveAliveNodeCount()` and the silent screen see the chain that
          // was just admitted/selected. One localhost read, never a rebuild.
          const liveMembers: Array<string> = filterLandingChainCandidates(
            await this.fetchGroupMembers(GROUP_FALLBACK));
          if (liveMembers.length > 0) {
            this.liveChainMembers = liveMembers.slice();
            this.applyStickyTopologyIfChanged(liveMembers);
          }
        } else {
          // STANDARD: the remembered activeGroup can be stale after a mode
          // toggle or config rebuild, so a rejected PUT falls back to
          // discovering the REAL Selector group that currently lists the node.
          selectionGeneration = this.lifecycleGeneration;
          selectedGroup = group.length > 0 ? group : this.snapshot.activeGroup;
          const members: Array<string> = await this.fetchGroupMembers(selectedGroup);
          if (members.indexOf(node) < 0) {
            const discovered: ChainedSelectionTarget | null = await this.discoverSelectorForNode(node);
            if (discovered === null) { return this.rejectSelection('未找到可用代理组'); }
            selectedGroup = discovered.group;
            selectedNode = discovered.node;
          }
          if (await this.selectManualVerifiedRoute(selectedGroup, selectedNode, selectionGeneration,
            selectionEpoch, selectionId) <= 0) { return false; }
        }
        if (!this.routeCurrent(selectionGeneration, selectionEpoch, selectionId)) { return false; }
      } else if (this.state === ProxyRuntimeState.IDLE) {
        // P2-18: the proxy is OFF. The node explorer deliberately stays
        // visible while idle (`poolViewMode()` shows the chained pool when a
        // chain is configured), and the old code persisted the tapped PLAIN
        // node under the exit group — ConfigBuilder drops a plain member in
        // CHAINED mode and ignored `groupSelections` for the synthetic
        // STANDARD exit group, so the tap silently did nothing on the next
        // boot. Persist the preference in the form the boot can honour.
        if (this.poolViewMode() === ProxyMode.CHAINED) {
          const idleNode: string = this.findLoadedNodeName(node);
          if (idleNode.length === 0) {
            return this.rejectSelection('节点不在当前订阅池中: ' + node);
          }
          // The chain composer reads this pin on the next `buildActiveConfig`
          // and mints a REAL 2-hop landing chain for it — never a plain 1-hop
          // member (see `resolvePreferredBootChain` / ChainBuilder).
          this.preferredChainNode = idleNode;
          if (this.settings !== null) {
            await this.settings.savePendingPreferredNode(idleNode);
            const idleExitGroup: string = group.length > 0 ? group : this.snapshot.activeGroup;
            if (idleExitGroup === GROUP_PRIMARY || idleExitGroup === STANDARD_EXIT_GROUP) {
              // The boot exit group must delegate to the chain pool that will
              // carry the minted preferred chain.
              await this.settings.saveGroupSelection(idleExitGroup, GROUP_FALLBACK);
            }
          }
          this.clearSelectionErrors();
          this.logInfo('idle chained tap saved as a pending 2-hop preference; applied on the next enable');
          return true;
        }
        // STANDARD (or idle DIRECT): remember the plain pick both under the
        // exit group (ConfigBuilder hoists it to the head of the synthetic
        // select group) and as the one-shot boot preference, so the verified
        // boot race re-probes it first and keeps it when it answers.
        selectedGroup = group.length > 0 ? group : STANDARD_EXIT_GROUP;
        const idleStandardNode: string = this.findLoadedNodeName(node);
        selectedNode = idleStandardNode.length > 0 ? idleStandardNode : node;
        this.preferredChainNode = selectedNode;
        if (this.settings !== null) {
          // A standard pick supersedes any stale chained idle preference.
          await this.settings.savePendingPreferredNode(selectedNode);
        }
      }
      if (this.settings !== null) {
        if (chainedTarget !== null) {
          const exitGroup: string = group.length > 0 ? group : this.snapshot.activeGroup;
          if (exitGroup.length > 0 && exitGroup !== chainedTarget.group) {
            // Boot on the fallback pool so the persisted chain can take effect.
            await this.settings.saveGroupSelection(exitGroup, chainedTarget.group);
          }
          await this.settings.saveGroupSelection(chainedTarget.group, chainedTarget.node);
        } else {
          await this.settings.saveGroupSelection(selectedGroup, selectedNode);
        }
      }
      if (this.state === ProxyRuntimeState.RUNNING) {
        // ZERO-DISCONNECT: `PUT /proxies/<group>` only affects NEW connections;
        // the live chatgpt.com stream keeps its established sockets.
        // Manual selection must also refresh the live snapshot: the node list
        // and 链路检测 both read these fields.
        if (!this.routeCurrent(selectionGeneration, selectionEpoch, selectionId)) { return false; }
        if (preflightDelay > 0) { this.recordMeasuredDelay(selectedNode, preflightDelay); }
        this.updateActiveSnapshot(selectedNode, preflightDelay);
        // Manual selection is a deliberate route change: the sticky controller
        // must observe it (resets fail rounds, starts the switch cooldown).
        // In chained mode the switch target is 自动容灾优选 (the exit group does
        // not accept chain names), never the exit group itself.
        this.stickyTargetGroup = chainedTarget !== null
          ? chainedTarget.group
          : (selectedGroup.length > 0 ? selectedGroup : this.snapshot.activeGroup);
        this.stickyHealth.observeActive(selectedNode, this.tierForName(selectedNode));
        this.persistStickyState(true);
        // P2-18: a live tap supersedes any pending idle-tap preference — the
        // applied selection must never be overridden by a stale stored pin on
        // the next boot.
        if (this.settings !== null) {
          await this.settings.clearPendingPreferredNode();
        }
        // A successful manual tap clears any previous selection error (e.g.
        // the outside-pool notice consumed by the dynamic rebuild).
        if (!this.routeCurrent(selectionGeneration, selectionEpoch, selectionId)) { return false; }
        this.clearSelectionErrors();
        this.publish(ProxyRuntimeState.RUNNING, true);
        if (preflightDelay <= 0) {
          this.scheduleSelectedRouteMeasurement(selectedNode, selectionGeneration, selectionEpoch,
            selectionId, this.selectionRevision, tap);
        }
      } else {
        this.clearSelectionErrors();
      }
      return true;
    } finally {
      this.busy = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  private scheduleSelectedRouteMeasurement(node: string, generation: number, epoch: number, id: number,
    revision: number, tap: number): void {
    const current = (): boolean => this.routeCurrent(generation, epoch, id) &&
      this.selectionRevision === revision && this.manualSelectionRevision === tap &&
      this.snapshot.activeNode === node && this.snapshot.verifiedExitReady === true &&
      this.snapshot.networkTransitionPending !== true;
    this.probeDelay(node, PRIMARY_PROBE_URL, PROBE_TIMEOUT_MS, false, undefined, ProbePriority.USER, current)
      .then((delay: number): void => {
        if (!current() || !validLatency(delay)) { return; }
        this.recordMeasuredDelay(node, delay);
        this.updateActiveSnapshot(node, delay);
        this.publish(ProxyRuntimeState.RUNNING);
      }).catch((_err: Error): void => {});
  }

  private selectManualVerifiedRoute(group: string, node: string, generation: number,
    epoch: number, id: number): Promise<number> {
    const deadlineAt: number = Date.now() + MANUAL_ROUTE_SWITCH_BUDGET_MS;
    const rollbackDeadlineAt: number = deadlineAt + MANUAL_ROUTE_SWITCH_BUDGET_MS;
    return this.selectVerifiedRoute(group, node, generation, epoch, id, MANUAL_ROUTE_SWITCH_BUDGET_MS,
      undefined, deadlineAt, rollbackDeadlineAt);
  }

  /**
   * Recover a runtime stuck in ERROR when the user taps a node (A2).
   *
   * A full fail-closed restart is the only path that converges "kernel dead"
   * and "kernel alive but no verified exit" onto a verified selection.
   * `selectNode()` already pinned the tapped chained node into the rebuilt
   * pool, so the fresh config carries it as a REAL 2-hop landing chain.
   */
  private async recoverFromErrorForSelection(): Promise<boolean> {
    if (this.settings === null || this.subs === null) {
      return this.rejectSelection('代理内核未就绪，无法恢复');
    }
    const restarted: boolean = await this.restartLiveConfigForSelection('正在恢复代理内核…');
    if (!restarted) {
      // startCore() already published the concrete fail-closed reason.
      return false;
    }
    this.logInfo('proxy runtime recovered from ERROR by user tap');
    return true;
  }

  /**
   * A preferred-chain rebuild failed (dead node + failed verification). The
   * dead preference must never poison the runtime: drop it, rebuild the live
   * config WITHOUT it, and let the verified race fall back to the best alive
   * NEAR 2-hop chain in `自动容灾优选`. Only a failed second build leaves the
   * runtime in ERROR — fail closed, because no chain was verified at all.
   */
  private async recoverAfterFailedPreferredRebuild(preferred: string): Promise<boolean> {
    if (this.preferredChainNode === preferred) {
      this.preferredChainNode = '';
    }
    const recovered: boolean = await this.restartLiveConfigForSelection('正在恢复可用链式线路…');
    if (!recovered) {
      // startCore() already published the concrete fail-closed reason.
      return false;
    }
    this.lastError = OUT_OF_POOL_TIMEOUT_ERROR;
    this.snapshot.lastError = OUT_OF_POOL_TIMEOUT_ERROR;
    this.publish(ProxyRuntimeState.RUNNING, true);
    this.logWarn(OUT_OF_POOL_TIMEOUT_ERROR + ' (rebuild failed: ' + preferred + ')');
    return false;
  }

  /**
   * Keep the last VERIFIED 2-hop chain live after a tapped chain probed dead.
   *
   * The preference is dropped so no future rebuild re-injects the dead node.
   * `verifyAndSelectInitialExit` re-runs the bounded verified race over the
   * live `自动容灾优选` landing chains across regions, which re-selects and PUTs
   * the best alive chain. The runtime stays RUNNING with the ArkWeb gate open
   * because the rebuild/recovery start verified the currently selected chain
   * moments ago; a failed re-race is transient and must not close a verified
   * gate. Without any verified chain the runtime fails closed to ERROR.
   */
  private async keepVerifiedChainAfterDeadTap(preferred: string): Promise<boolean> {
    let verified: boolean = false;
    if (this.state === ProxyRuntimeState.RUNNING) {
      verified = await this.verifyAndSelectInitialExit(this.lifecycleGeneration);
    }
    // The same pure decision the tests pin drives the runtime: a dead tap
    // keeps RUNNING with the gate open ONLY when the surviving route is a
    // verified STRICT landing chain. A plain/transit/empty leaf fails closed.
    const decision: DeadPreferredTapDecision = resolveDeadPreferredTap(-1,
      this.snapshot.activeNode, verified || this.snapshot.verifiedExitReady === true);
    if (decision.clearPreferred && this.preferredChainNode === preferred) {
      this.preferredChainNode = '';
    }
    this.lastError = decision.lastError;
    this.snapshot.lastError = decision.lastError;
    if (this.state === ProxyRuntimeState.RUNNING &&
      decision.state === ProxyRuntimeState.RUNNING) {
      this.snapshot.verifiedExitReady = true;
      this.snapshot.gateReason = '';
      this.publish(ProxyRuntimeState.RUNNING, true);
      this.logWarn(decision.lastError + ' (dead tap: ' + preferred + ')');
      return false;
    }
    // No verified 2-hop chain to keep: fail closed (never 1-hop, never direct).
    this.snapshot.gateReason = decision.lastError;
    this.blockNetworkTransition();
    this.publish(ProxyRuntimeState.ERROR);
    this.logWarn(decision.lastError + ' (no verified fallback: ' + preferred + ')');
    return false;
  }

  /**
   * Full fail-closed restart for a selection recovery path. The caller owns
   * `busy` (selectNode), so this never re-checks it; `startCore()` runs the
   * verified exit race and opens the ArkWeb gate only on success.
   */
  private async restartLiveConfigForSelection(gateReason: string): Promise<boolean> {
    if (this.settings === null || this.subs === null) {
      return false;
    }
    if (this.state !== ProxyRuntimeState.RUNNING &&
      this.state !== ProxyRuntimeState.ERROR) {
      return false;
    }
    this.stopStickyHeartbeat();
    this.clearPostBootSilentWarmup();
    // Invalidate any in-flight background auto-select from the old kernel.
    this.clearSelectionErrors();
    this.lifecycleGeneration++;
    this.autoSelecting = false;
    this.snapshot.verifiedExitReady = false;
    this.snapshot.gateReason = gateReason;
    this.publish(ProxyRuntimeState.STARTING);
    const generation: number = this.lifecycleGeneration;
    try {
      // NEVER removeWebProxy() before the stop: keep every socket fail-closed.
      const stopped: CoreOpResult = await MihomoCore.stopAsync();
      if (this.shutDown || generation !== this.lifecycleGeneration) {
        return false;
      }
      if (!stopped.ok) {
        this.fail('cannot stop previous kernel instance');
        return false;
      }
      const result: EnableResult = await this.startCore(generation);
      if (this.shutDown || generation !== this.lifecycleGeneration || !result.ok) {
        // startCore() already failed closed with a concrete reason.
        return false;
      }
      this.publish(ProxyRuntimeState.RUNNING, true);
      return true;
    } catch (err) {
      await this.cleanupAfterFailure();
      if (this.shutDown || generation !== this.lifecycleGeneration) {
        return false;
      }
      this.fail(this.errText(err));
      return false;
    }
  }

  /**
   * Resolve a chained-mode tap into a live selection target.
   *
   * Default topology (`ChatGPT · 链式出口` -> `自动容灾优选` -> chains): the chain
   * is selected inside `自动容灾优选` and the caller then points the exit group
   * at `自动容灾优选`. A legacy direct-member topology (exit group lists the
   * chains itself) selects the chain in the exit group instead.
   *
   * Returns null (with an informative `lastError` + log) when the tapped node
   * is outside the live chain pool or the pool cannot be read. P1-5: when the
   * pool read FAILED transiently, `lastResolveWasTransientError` is set so
   * `selectNode()` returns a retryable error instead of rebuilding the kernel.
   */
  private async resolveChainedSelection(exitGroup: string,
    node: string): Promise<ChainedSelectionTarget | null> {
    this.lastResolveWasTransientError = false;
    const fallbackRead: GroupMembersFetchResult =
      await this.fetchGroupMembersDetailed(GROUP_FALLBACK);
    if (!fallbackRead.ok) {
      // P1-5: a transient controller read failure is NOT "outside the pool".
      // Mark it so selectNode() returns a clean retryable error instead of
      // triggering a full kernel rebuild/restart for a node that may be live.
      this.lastResolveWasTransientError = true;
      this.lastError = '控制接口暂时无响应，请稍后重试';
      this.snapshot.lastError = this.lastError;
      this.logWarn(this.lastError + ' (group read failed: ' + GROUP_FALLBACK + ')');
      return null;
    }
    const fallbackMembers: Array<string> = fallbackRead.members;
    if (fallbackMembers.length === 0) {
      // A genuinely empty pool (successful read): the live snapshot is stale.
      this.liveChainMembers = [];
      this.lastError = '链式候选池不可用，无法切换节点';
      this.snapshot.lastError = this.lastError;
      this.logWarn(this.lastError);
      return null;
    }
    // Keep the exact live 60-chain pool snapshot for the UI helpers.
    this.liveChainMembers = filterLandingChainCandidates(fallbackMembers);
    const landingName: string = this.chainLandingName();
    const fixed: boolean = this.fixedTransitEnabled();
    const chainName: string = fixed
      ? (this.liveChainMembers.length === 1 && this.acceptsTransitNode(node) &&
        this.acceptsTransitNode(this.liveChainMembers[0]) ? this.liveChainMembers[0] : '')
      : resolveChainedSelectionTarget(node, fallbackMembers, this.getLoadedNodes(), landingName);
    if (chainName.length === 0) {
      this.lastError = '该节点不在当前链式候选池中，无法切换: ' + node;
      this.snapshot.lastError = this.lastError;
      this.logWarn(this.lastError);
      return null;
    }
    // STRICT CHAIN: the live target must be a landing chain. A plain 1-hop
    // name (legacy pool / stale selection) is rejected, never selected.
    const parsedChain: StructuredNodeName | null = parseChainNameParts(chainName);
    if (parsedChain === null || parsedChain.role !== 'landing') {
      this.lastError = '链式切换目标不是' + landingName +
        '链路，已阻止直连节点: ' + chainName;
      this.snapshot.lastError = this.lastError;
      this.logWarn(this.lastError);
      return null;
    }
    let targetGroup: string = GROUP_FALLBACK;
    if (exitGroup.length > 0 && exitGroup !== GROUP_FALLBACK) {
      const exitMembers: Array<string> = await this.fetchGroupMembers(exitGroup);
      if (exitMembers.length > 0 && exitMembers.indexOf(GROUP_FALLBACK) < 0) {
        // Legacy direct-member topology: only an actual exit member works.
        if (exitMembers.indexOf(chainName) >= 0) {
          targetGroup = exitGroup;
        } else {
          this.lastError = '链式出口未包含该节点对应的链路: ' + chainName;
          this.snapshot.lastError = this.lastError;
          this.logWarn(this.lastError);
          return null;
        }
      }
    }
    const target: ChainedSelectionTarget = { group: targetGroup, node: chainName };
    return target;
  }

  /**
   * Resolved landing role for chain naming / diagnostics: the user's custom
   * `landing.name` when set, otherwise the landing server (IP / hostname).
   * A legacy auto-generated `落地出口` prefix never leaks back out.
   */
  private chainLandingName(): string {
    const settings: ProxySettingsStore | null = this.settings;
    if (settings === null) {
      return '';
    }
    const landing: LandingExitConfig = settings.getCached().chainAdvanced.landing;
    return normalizeLandingRoleName(landing.name, landing.server);
  }

  /**
   * Preparation is revocable. A controller write must finish or roll back first.
   */
  private selectionLocked(): boolean {
    return this.routeWriting || shouldWaitForSelectionIdle(this.busy, this.autoSelecting,
      this.isPoolMaintenanceRunning());
  }

  private clearSelectionErrors(): void {
    this.lastError = '';
    this.snapshot.lastError = '';
  }

  private clearBusyError(): void {
    if (this.lastError === SELECTION_BUSY_ERROR) { this.lastError = ''; }
    if (this.snapshot.lastError === SELECTION_BUSY_ERROR) { this.snapshot.lastError = ''; }
  }

  private async waitForSelectionIdle(): Promise<boolean> {
    const deadline: number = Date.now() + SELECTION_BUSY_WAIT_MS;
    while (this.selectionLocked()) {
      const remaining: number = deadline - Date.now();
      if (remaining <= 0) {
        return false;
      }
      await ProxyManagerImpl.sleep(Math.min(SELECTION_BUSY_POLL_MS, remaining));
    }
    return true;
  }

  /** Record + publish one concrete selection failure (never a silent false). */
  private rejectSelection(message: string): boolean {
    // A wait timeout belongs to the tap, never to the long-lived route banner.
    if (message !== SELECTION_BUSY_ERROR) {
      this.lastError = message;
      this.snapshot.lastError = message;
    } else {
      this.clearBusyError();
    }
    ProxyDiagnostics.record('manual_select_fail', false, 0, 0,
      message === SELECTION_BUSY_ERROR ? 'busy' : 'rejected');
    this.logWarn(message);
    this.publish(this.state);
    return false;
  }

  /**
   * Resolve a tapped name to the CANONICAL loaded node name (exact match,
   * then YAML-Unicode-decoded match). '' when the node is not in the pool.
   */
  private findLoadedNodeName(requested: string): string {
    // Shared pure resolver: exact match, then a YAML-Unicode-decoded match.
    return resolveLoadedNodeName(requested, this.getLoadedNodes());
  }

  /**
   * Read every live controller group and find the REAL `Selector` that holds
   * `node`. Used when the remembered activeGroup is stale (mode toggle,
   * config rebuild) so a standard-mode tap still lands on a valid PUT target.
   */
  private async discoverSelectorForNode(node: string): Promise<ChainedSelectionTarget | null> {
    const result: ControlResult = await this.control('/proxies', http.RequestMethod.GET);
    if (!result.ok || result.body.length === 0) {
      return null;
    }
    let parsed: MihomoProxiesResponse;
    try {
      parsed = JSON.parse(result.body) as MihomoProxiesResponse;
    } catch (err) {
      return null;
    }
    if (parsed.proxies === undefined || parsed.proxies === null) {
      return null;
    }
    const groups: Array<SelectorGroupInfo> = [];
    const names: Array<string> = Object.keys(parsed.proxies);
    for (let i = 0; i < names.length; i++) {
      const info: MihomoProxyInfo = parsed.proxies[names[i]];
      if (info.all !== undefined && info.all !== null) {
        const group: SelectorGroupInfo = {
          name: names[i],
          type: info.type,
          members: info.all
        };
        groups.push(group);
      }
    }
    return pickSelectorGroupForNode(groups, node, this.snapshot.activeGroup);
  }

  /**
   * Rebuild the live chained config so `preferredChainNode` is emitted as a
   * real 2-hop landing chain, then let the caller select it.
   *
   * ZERO-DISCONNECT FIRST (iter51): the rebuild is applied with
   * `PUT /configs?force=false`, which swaps the proxy/group set WITHOUT
   * touching established sockets, and `hotReloadConfig()` re-asserts the
   * previously verified leaf afterwards. The old unconditional kernel restart
   * dropped every live stream just to add one pool slot. A failed build /
   * rejected reload still falls back to the fail-closed verified restart, so
   * the runtime never ends up on an unverified route.
   *
   * The caller owns `busy` (selectNode already holds it).
   */
  private async rebuildChainedConfigForPreferredNode(): Promise<boolean> {
    if (this.state !== ProxyRuntimeState.RUNNING) {
      // Idle: the next 开启代理 builds the config, which reads the preferred
      // node from getPreferredChainNode().
      return true;
    }
    const generation: number = this.lifecycleGeneration;
    try {
      const cfg: ActiveConfigResult = await this.buildActiveConfig(false, true);
      if (!cfg.ok) {
        this.logWarn('preferred rebuild: config build failed; falling back to a verified restart');
        return this.restartLiveConfigForSelection('正在重建链式候选池…');
      }
      if (generation !== this.lifecycleGeneration ||
        this.state !== ProxyRuntimeState.RUNNING) {
        return false;
      }
      // ZERO-DISCONNECT hot reload. The active chain is still a pool member
      // (ChainBuilder pins a healthy champion), so it is re-asserted by
      // hotReloadConfig() and no live connection is dropped.
      const reloaded: boolean = await this.hotReloadConfig(cfg);
      if (generation !== this.lifecycleGeneration ||
        this.state !== ProxyRuntimeState.RUNNING) {
        return false;
      }
      if (!reloaded) {
        this.logWarn('preferred rebuild: hot reload rejected; falling back to a verified restart');
        return this.restartLiveConfigForSelection('正在重建链式候选池…');
      }
      const members: Array<string> = filterLandingChainCandidates(
        await this.fetchGroupMembers(GROUP_FALLBACK));
      if (members.length > 0) {
        this.liveChainMembers = members.slice();
        this.applyStickyTopologyIfChanged(members);
      }
      this.publish(ProxyRuntimeState.RUNNING);
      this.logInfo('preferred rebuild: zero-disconnect hot reload applied');
      return true;
    } catch (err) {
      this.logWarn('preferred rebuild failed: ' + this.errText(err));
      return this.restartLiveConfigForSelection('正在重建链式候选池…');
    }
  }

  /**
   * Manual "自动选优": the same fast bounded-concurrent probe engine used at
   * startup. Works in BOTH modes (standard node pool / chained relay pool)
   * and always refreshes activeNode + activeDelayMs + attribution.
   *
   * CHAINED DEAD-SLOT REPLENISHMENT (iter31d): after the race, if the live
   * 60-slot pool still holds confirmed-dead slots while fresh spare nodes sit
   * outside it, ONE bounded rebuild admits the replacements and probes them so
   * this same 自动选优 pass can promote a healthy replacement immediately.
   */
  async runAutoSelect(): Promise<boolean> {
    if (this.selectionLocked() || this.autoSelecting || this.isPoolMaintenanceRunning() ||
      this.snapshot.networkTransitionPending) { return false; }
    const generation: number = this.lifecycleGeneration;
    const revision: number = this.manualSelectionRevision;
    const epoch: number = this.networkHandoffEpoch;
    const current = (): boolean => generation === this.lifecycleGeneration && epoch === this.networkHandoffEpoch &&
      revision === this.manualSelectionRevision && !this.busy && !this.poolTasksStopped;
    const picked: boolean = await this.runAutoSelectInternal(false, generation);
    if (!current()) { return false; }
    let promoted: boolean = false;
    if (this.mode === ProxyMode.CHAINED && this.state === ProxyRuntimeState.RUNNING) {
      try {
        const replenish: PoolReplenishResult = await this.replenishDepletedChainedPool();
        if (!current()) { return false; }
        if (replenish.replenished && replenish.newlyAddedChains.length > 0) {
          // When the race found nothing usable in the OLD pool, a promoted
          // replacement IS the verified result of this 自动选优 tap.
          promoted = await this.probeAndPromoteReplacementChains(
            replenish.newlyAddedChains);
        }
      } catch (err) {
        // Replenishment is opportunistic: a failure must never turn a
        // successful manual auto-select into an error.
        this.logWarn('auto-select pool replenish failed: ' + this.errText(err));
      }
    }
    return current() && (picked || promoted);
  }

  async pingNode(name: string): Promise<number> {
    if (!this.acceptsTransitNode(name) || isBuiltinProxyName(name) || this.poolTasksStopped ||
      this.snapshot.networkTransitionPending || !canProbeInCurrentState(this.state, this.standbyProbeActive)) {
      return STICKY_PROBE_OFFLINE;
    }
    this.noteStandbyProbeActivity();
    const context: string = this.poolProbeContext();
    const revision: number = this.selectionRevision;
    const tap: number = this.manualSelectionRevision;
    const current = (): boolean => !this.poolTasksStopped && !this.snapshot.networkTransitionPending &&
      revision === this.selectionRevision && tap === this.manualSelectionRevision &&
      context === this.poolProbeContext() && canProbeInCurrentState(this.state, this.standbyProbeActive);
    const chained: boolean = this.effectiveProbeMode() === ProxyMode.CHAINED;
    let measuredName: string = name;
    if (chained) {
      const read: GroupMembersFetchResult = await this.fetchGroupMembersDetailed(GROUP_FALLBACK);
      if (!read.ok || !current()) { return STICKY_PROBE_OFFLINE; }
      const live: Array<string> = filterProbeCandidates(read.members, true, true);
      if (live.length === 0) { return STICKY_PROBE_OFFLINE; }
      if (this.fixedTransitEnabled()) {
        if (live.length !== 1 || !this.acceptsTransitNode(live[0])) { return STICKY_PROBE_OFFLINE; }
        measuredName = live[0];
      } else {
        measuredName = resolveChainedSelectionTarget(name, live, this.getLoadedNodes(), this.chainLandingName());
        if (!measuredName) {
          measuredName = await this.admitOutOfPoolChainForProbe(name, live);
        }
      }
      if (!current() || !isStrictLandingChainName(measuredName)) { return STICKY_PROBE_OFFLINE; }
      this.liveChainMembers = live;
    }
    const roundBudget: number = MANUAL_PROBE_TIMEOUT_MS;
    const startedAt: number = Date.now();
    const deadlineAt: number = startedAt + roundBudget;
    const primaryBudget: number = Math.max(1, Math.floor(roundBudget * 0.65));
    let delay: number = await this.probeDelay(measuredName, PRIMARY_PROBE_URL, primaryBudget, false,
      undefined, ProbePriority.USER, current);
    if (!current() || delay === STICKY_PROBE_OFFLINE) { return STICKY_PROBE_OFFLINE; }
    const fallbackBudget: number = deadlineAt - Date.now();
    if (!validLatency(delay) && fallbackBudget > 0) {
      delay = await this.probeDelay(measuredName, FALLBACK_PROBE_URL, fallbackBudget, false,
        undefined, ProbePriority.USER, current);
    }
    if (!current() || delay === STICKY_PROBE_OFFLINE) { return STICKY_PROBE_OFFLINE; }
    this.recordMeasuredDelay(measuredName, delay);
    if (chained && validLatency(delay)) {
      if (this.stickyTopologyNames.has(measuredName)) {
        this.stickyHealth.recordChainProbe(measuredName, delay);
      } else if (this.liveChainMembers.indexOf(measuredName) < 0) {
        this.manualPoolAdmissionPending = true;
        this.manualPoolAdmissionRevision++;
      }
    }
    if (this.standbyProbeActive) { this.publish(this.state); }
    return resolvePingVerdict(delay);
  }

  /** Resolve a complete path from the current read-only catalogue. Measuring
   * a single row must never rebuild the kernel, change the pin or dial a
   * plain front hop when the requested landing route is unavailable. */
  private async admitOutOfPoolChainForProbe(canonical: string,
    knownLive?: Array<string>): Promise<string> {
    if (!canonical || this.fixedTransitEnabled() || this.probeAdmissionRunning ||
      this.isKernelLifecycleBusy() ||
      this.snapshot.networkTransitionPending || this.isNetworkOffline() ||
      !canProbeInCurrentState(this.state, this.standbyProbeActive)) { return ''; }
    const context: string = this.poolProbeContext();
    const revision: number = this.selectionRevision;
    const tap: number = this.manualSelectionRevision;
    this.probeAdmissionRunning = true;
    this.probeAdmissionToken++;
    const ownerToken: number = this.probeAdmissionToken;
    try {
      const candidates: Array<string> = knownLive === undefined
        ? await this.getProbeTargets(true) : await this.fetchGroupMembers(GROUP_PROBE_ONLY);
      if (this.poolTasksStopped || this.snapshot.networkTransitionPending || this.fixedTransitEnabled() ||
        context !== this.poolProbeContext() || revision !== this.selectionRevision ||
        tap !== this.manualSelectionRevision) { return ''; }
      const chainName: string = resolveChainedSelectionTarget(canonical,
        filterProbeCandidates(candidates, true, true), this.getLoadedNodes(), this.chainLandingName());
      if (!isStrictLandingChainName(chainName)) { return ''; }
      this.clearSelectionErrors();
      return chainName;
    } catch (_err) {
      return '';
    } finally {
      if (this.probeAdmissionToken === ownerToken) {
        this.probeAdmissionRunning = false;
      }
      this.schedulePendingLifecycleDrain();
    }
  }

  /** True while a bounded probe-and-select pass owns the kernel. */
  isAutoSelecting(): boolean {
    return this.autoSelecting;
  }

  // --------------------------------------------------------------------------
  // silent low-concurrency pool screening (iter51)
  // --------------------------------------------------------------------------

  /**
   * Enable/disable the automatic silent pool screen and optionally override
   * the confirmed-alive floor (`minAliveThreshold`, clamped to >= 1).
   * Disabling also cancels a pending staggered post-boot warm-up; the running
   * kernel and the live route are never touched.
   */
  /** Reweight the live selection engine without replacing its measured history. */
  setAutoSelectScoreWeights(weights: AutoSelectScoreWeights | undefined): void {
    this.stickyHealth.applyScoreWeights(weights);
  }

  setAutoSilentScreenEnabled(enabled: boolean, minAliveThreshold?: number): void {
    const wasEnabled: boolean = this.autoSilentScreenEnabled;
    const previousTarget: number = this.autoSilentScreenMinAlive;
    this.autoSilentScreenEnabled = enabled;
    if (minAliveThreshold !== undefined && Number.isFinite(minAliveThreshold)) {
      this.autoSilentScreenMinAlive = normalizePoolTargetCount(minAliveThreshold);
    }
    if (enabled !== wasEnabled || previousTarget !== this.autoSilentScreenMinAlive) {
      this.silentPolicyRevision++;
    }
    if (enabled && (!wasEnabled || this.autoSilentScreenMinAlive > previousTarget)) {
      this.resetSilentScreenCycle();
    }
    if (!enabled) {
      this.clearPostBootSilentWarmup();
    }
    this.logInfo('silent pool screen ' + (enabled ? 'enabled' : 'disabled') +
      ' threshold=' + this.autoSilentScreenMinAlive.toString());
  }

  /** Update saved filter policy without scheduling or cancelling probe work. */
  updateAutoSilentScreenPolicy(enabled: boolean, minAliveThreshold?: number): void {
    this.autoSilentScreenEnabled = enabled;
    if (minAliveThreshold !== undefined && Number.isFinite(minAliveThreshold)) {
      this.autoSilentScreenMinAlive = normalizePoolTargetCount(minAliveThreshold);
    }
  }

  /** True when automatic silent screening is currently allowed. */
  isAutoSilentScreenEnabled(): boolean {
    return this.autoSilentScreenEnabled;
  }

  /**
   * Confirmed-alive count of the LIVE pool (positive measured delay only):
   *  - CHAINED: strict landing-chain members of `自动容灾优选`; 0 while the
   *    live pool is still unknown (the next screening pass refreshes it);
   *  - STANDARD: real loaded pool nodes.
   * Synchronous and side-effect free so the UI and the trigger can call it
   * from any snapshot publish.
   */
  getLiveAliveNodeCount(): number {
    const measured: Map<string, number> = this.getMeasuredDelays();
    if (this.effectiveProbeMode() === ProxyMode.CHAINED) {
      if (this.liveChainMembers.length === 0) {
        // When the probe kernel has left, use only context-validated
        // measurements for deciding whether another boot is necessary.
        return this.state === ProxyRuntimeState.IDLE && !this.standbyProbeActive
          ? countAliveLoadedNodes(this.getLoadedNodes(), measured) : 0;
      }
      const live: Set<string> = new Set<string>(this.liveChainMembers);
      let count: number = 0;
      live.forEach((name: string): void => {
        if (validLatency(this.measuredDelays.get(name) ?? 0)) { count++; }
      });
      return count;
    }
    return countAliveLoadedNodes(this.getLoadedNodes(), measured);
  }

  /**
   * Manual/opportunistic entry point for ONE gentle silent screening pass.
   * Respects the single-flight guard, the running/offline guards and the
   * concurrency cap; bypasses the automatic inter-pass cooldown.
   * `targetAlive` overrides the stop target (default: the configured alive
   * floor) — the automatic DIRECT pre-warm passes its 12-node target here.
   * Returns the number of probe samples actually recorded (0 = skipped).
   */
  async triggerSilentPoolScreenNow(targetAlive?: number): Promise<number> {
    const target: number = this.resolveSilentScreenTarget(targetAlive);
    // A manual tap (including the DIRECT-mode standby empty-state CTA) chains
    // the SAME gentle bounded pass until the alive floor is met
    // or the current cycle runs out of candidates. Bounded to 6 passes so one
    // tap can never become a probe storm; the automatic heartbeat keeps the
    // existing one-pass-per-tick cadence.
    let total: number = 0;
    for (let pass = 0; pass < SILENT_SCREEN_MANUAL_MAX_PASSES; pass++) {
      if (!canProbeInCurrentState(this.state, this.standbyProbeActive)) {
        break;
      }
      if (!isSilentScreenBelowThreshold(this.getLiveAliveNodeCount(), target)) {
        break;
      }
      const probes: number = await this.maybeRunSilentPoolScreen('manual', true,
        target);
      total += probes;
      if (probes === 0) {
        // Offline / single-flight / cycle exhausted / no candidates: stop.
        break;
      }
    }
    return total;
  }

  /**
   * ONE automatic DIRECT (直连) pre-warm batch: at most two low-traffic 204
   * probes (one while backgrounded), chasing `targetAlive` confirmed-alive
   * nodes. The caller paces the bounded batches (in the foreground, every
   * ~1.5 s, bounded rounds) and refreshes the UI after each one.
   *
   * Fail closed: no standby kernel, a non-IDLE runtime, a backgrounded app, a
   * disabled silent screen, a policy drift (the user changed the chain/mode
   * while the kernel probes the OLD topology) or a met target all return 0
   * WITHOUT probing.
   */
  async runDirectPrewarmBatch(
    targetAlive: number = this.autoSilentScreenMinAlive, owns?: () => boolean): Promise<number> {
    const revision: number = this.silentPolicyRevision;
    const current = (): boolean => this.manualProbePasses === 0 &&
      revision === this.silentPolicyRevision && this.autoSilentScreenEnabled &&
      this.appForeground && !this.snapshot.networkTransitionPending && !this.poolTasksStopped &&
      this.state === ProxyRuntimeState.IDLE && (owns === undefined || owns());
    if (!current() || this.isKernelLifecycleBusy() || this.isNetworkOffline()) {
      return 0;
    }
    if (this.state !== ProxyRuntimeState.IDLE || !this.standbyProbeActive) {
      return 0;
    }
    // A saved mode/chain change while the standby kernel is up makes the
    // probe kernel target the WRONG topology: tear it down and let the next
    // trigger rebuild from the new policy instead of recording misleading
    // samples against stale routes.
    if (this.settings !== null) {
      const snap: ProxySettingsSnapshot = this.settings.getCached();
      const desired: ProxyMode = resolveEffectiveProxyMode(snap.mode,
        snap.chainAdvanced.enabled, false, this.mode);
      if (desired !== this.standbyProbeMode) {
        this.logInfo('direct pre-warm: policy changed, standby kernel will rebuild');
        this.stopStandbyProbeKernel();
        return 0;
      }
    }
    targetAlive = Math.min(this.resolveSilentScreenTarget(targetAlive), this.autoSilentScreenMinAlive);
    if (!shouldContinueDirectPrewarm(this.getLiveAliveNodeCount(), targetAlive,
      0, 1)) {
      return 0;
    }
    const probed: number = await this.maybeRunSilentPoolScreen('direct-prewarm', false, targetAlive, current);
    if (probed !== 0 || !current() || !this.standbyRotationKey ||
      this.standbyRotationKey !== this.screeningRunKey()) { return probed; }
    if (!await this.rotateStandbyCandidates(targetAlive) || !current() || !this.standbyProbeActive ||
      this.getLiveAliveNodeCount() >= targetAlive) { return 0; }
    return await this.maybeRunSilentPoolScreen('direct-prewarm', false, targetAlive, current);
  }

  /** Drop only a probe kernel compiled for the previous saved chain. */
  invalidateStandbyChain(): void {
    if (this.state !== ProxyRuntimeState.IDLE) { return; }
    this.silentPolicyRevision++;
    this.stopStandbyProbeKernel();
    this.resetSilentScreenCycle();
    this.standbyRotationAt = 0;
    this.restoreValidatedPool(this.getLoadedNodes(), this.poolViewMode());
  }

  /** Rotate only an exhausted probe-only pool. The live proxy and its
   * verified route are never stopped for a standby refill. */
  private async rotateStandbyCandidates(target: number): Promise<boolean> {
    const now: number = Date.now();
    const chain: ChainAdvancedConfig | undefined = this.settings?.getCached().chainAdvanced;
    if (this.manualProbePasses > 0 || !chain || chain.transitMode === TransitSelectionMode.SINGLE_NODE ||
      !this.autoSilentScreenEnabled || !this.appForeground || this.poolTasksStopped ||
      this.state !== ProxyRuntimeState.IDLE || !this.standbyProbeActive ||
      this.standbyProbeMode !== ProxyMode.CHAINED || this.isKernelLifecycleBusy() ||
      this.snapshot.networkTransitionPending || this.isNetworkOffline() ||
      this.getLiveAliveNodeCount() >= target || !this.standbyRotationKey ||
      this.standbyRotationKey !== this.screeningRunKey() ||
      (this.standbyRotationAt > 0 && now - this.standbyRotationAt < POOL_REPLENISH_COOLDOWN_MS)) { return false; }
    const prior: Set<string> = new Set<string>(this.liveChainMembers);
    const source: string = this.screeningSourceKey();
    const generation: number = this.lifecycleGeneration;
    const tap: number = this.manualSelectionRevision;
    const revision: number = this.silentPolicyRevision;
    this.standbyRotationAt = now;
    this.standbyRotationKey = '';
    this.stopStandbyProbeKernel();
    if (!await this.ensureStandbyProbeKernelReady() || this.state !== ProxyRuntimeState.IDLE ||
      !this.standbyProbeActive || this.standbyProbeMode !== ProxyMode.CHAINED || !this.appForeground ||
      generation !== this.lifecycleGeneration || tap !== this.manualSelectionRevision ||
      revision !== this.silentPolicyRevision || !source || source !== this.screeningSourceKey()) { return false; }
    if (!this.liveChainMembers.some((name: string): boolean => !prior.has(name))) {
      this.markSilentScreenCycleDone();
      return false;
    }
    this.resetSilentScreenCycle();
    return true;
  }

  directRefillRetryMs(): number {
    if (this.state !== ProxyRuntimeState.IDLE || !this.autoSilentScreenEnabled ||
      !this.appForeground || this.poolTasksStopped || this.snapshot.networkTransitionPending ||
      this.isNetworkOffline() || this.getLoadedNodes().length === 0 ||
      (this.settings?.getCached().chainAdvanced.transitMode === TransitSelectionMode.SINGLE_NODE &&
        this.poolViewMode() === ProxyMode.CHAINED) ||
      this.getLiveAliveNodeCount() >= this.autoSilentScreenMinAlive) { return 0; }
    if (this.standbyRotationKey && this.standbyRotationAt > 0) {
      return Math.max(500, POOL_REPLENISH_COOLDOWN_MS - (Date.now() - this.standbyRotationAt) + 100);
    }
    if (this.silentScreenCycleDoneAt > 0) {
      return Math.max(1000, SILENT_SCREEN_CYCLE_RESTART_MS - (Date.now() - this.silentScreenCycleDoneAt) + 100);
    }
    if (this.isKernelLifecycleBusy()) { return SILENT_SCREEN_MIN_GAP_MS; }
    // A failed boot can mean the device has no compatible native core.
    return this.standbyProbeActive ? 30000 : SILENT_SCREEN_CYCLE_RESTART_MS;
  }

  /** Clamp an explicit screen target; malformed values use the live floor. */
  private resolveSilentScreenTarget(targetAlive?: number): number {
    const chain: ChainAdvancedConfig | undefined = this.settings?.getCached().chainAdvanced;
    if (chain?.enabled && chain.transitMode === TransitSelectionMode.SINGLE_NODE) { return 1; }
    if (targetAlive !== undefined && Number.isFinite(targetAlive) &&
      targetAlive > 0) {
      return Math.floor(targetAlive);
    }
    return this.autoSilentScreenMinAlive;
  }

  /**
   * One silent screening pass. Never probes while the runtime is busy, while
   * another pass owns the screen, while the device is offline (a transport
   * handoff would produce false timeouts), or when the confirmed-alive floor
   * is already met.
   *
   * CHAINED: tops the pool up from unused spares when confirmed-dead slots
   * exist, then probes the newly admitted chains and any unprobed/stale pool
   * member; STANDARD: probes unprobed/stale loaded nodes. Every result is
   * mirrored into `measuredDelays` (the node list paints immediately) and into
   * the sticky reputation (chain-only host policy) so proactive promotion can
   * use it, and the pass publishes once at the end.
   */
  private async maybeRunSilentPoolScreen(source: string,
    manual: boolean = false, targetAlive?: number, owns?: () => boolean): Promise<number> {
    if (!manual && !this.appForeground) { return 0; }
    const policy: number = this.silentPolicyRevision;
    const current = (): boolean => !this.poolTasksStopped && !this.snapshot.networkTransitionPending &&
      (manual || (this.autoSilentScreenEnabled && this.silentPolicyRevision === policy)) &&
      (owns === undefined || owns());
    if (!current()) {
      return 0;
    }
    const target: number = this.resolveSilentScreenTarget(targetAlive);
    // DIRECT-mode standby: a probe-only kernel makes the same screening pass
    // valid while the runtime state stays IDLE (ArkWeb remains direct).
    if (!canProbeInCurrentState(this.state, this.standbyProbeActive)) {
      return 0;
    }
    if (this.manualProbePasses > 0 || this.isKernelLifecycleBusy()) {
      return 0;
    }
    if (shouldSkipSilentScreenForOffline(this.isNetworkOffline(),
      this.stickyHealth.isNetworkOffline())) {
      this.logInfo('silent pool screen skipped: network offline');
      return 0;
    }
    const now: number = Date.now();
    if (!manual && source !== 'direct-prewarm' && now - this.lastSilentScreenAt < SILENT_SCREEN_MIN_GAP_MS) {
      return 0;
    }
    if (this.silentScreenCycleDoneAt > 0) {
      // Direct pre-warm also bypasses the inter-batch gap, but only an
      // explicit tap may override the cooldown of an exhausted pool.
      if (source !== 'manual' && now - this.silentScreenCycleDoneAt < SILENT_SCREEN_CYCLE_RESTART_MS) {
        return 0;
      }
      this.resetSilentScreenCycle();
    }
    this.silentScreenRunning = true;
    this.lastSilentScreenAt = now;
    const generation: number = this.lifecycleGeneration;
    try {
      let probes: number = 0;
      if (this.effectiveProbeMode() === ProxyMode.CHAINED) {
        probes = await this.silentScreenChainedPass(generation, target, current);
      } else if (this.effectiveProbeMode() === ProxyMode.STANDARD) {
        probes = await this.silentScreenStandardPass(generation, target, current);
      }
      if (probes > 0) {
        // Publish the ACTUAL state: a standby pass must notify listeners
        // (latencies repaint) without ever flipping the runtime to RUNNING.
        this.publish(this.state);
        this.logInfo('silent pool screen (' + source + '): probed=' +
          probes.toString() + ' alive=' + this.getLiveAliveNodeCount().toString() +
          '/' + target.toString() + ' fg=' +
          (this.appForeground ? '1' : '0'));
      }
      return probes;
    } catch (err) {
      this.logWarn('silent pool screen failed: ' + this.errText(err));
      return 0;
    } finally {
      this.silentScreenRunning = false;
      // The screen is a drain owner too (its probes must not race a restart):
      // a pending pool change that arrived while it ran is drained now.
      this.schedulePendingLifecycleDrain();
    }
  }

  /**
   * CHAINED silent screening pass: refresh the live chain pool, top it up
   * when confirmed-dead slots can be replaced, then probe the newest/unprobed
   * chains at bounded concurrency (1 in background).
   */
  private async silentScreenChainedPass(generation: number,
    targetAlive?: number, owns?: () => boolean): Promise<number> {
    const target: number = this.resolveSilentScreenTarget(targetAlive);
    const run: string = this.screeningRunKey();
    const current = (): boolean => !!run && run === this.screeningRunKey() &&
      generation === this.lifecycleGeneration && (owns === undefined || owns());
    const read: GroupMembersFetchResult =
      await this.fetchGroupMembersDetailed(GROUP_FALLBACK);
    if (!current()) {
      return 0;
    }
    if (!read.ok) {
      // Transient controller read failure: retry on the next tick. Never
      // invent a timeout for a pool that could not be read.
      return 0;
    }
    const members: Array<string> = filterLandingChainCandidates(read.members);
    if (members.length > 0) {
      this.liveChainMembers = members.slice();
      this.applyStickyTopologyIfChanged(members);
    }
    this.prepareSilentScreenCycle(members.join('\n'));
    const belowFloor: boolean = isSilentScreenBelowThreshold(
      this.getLiveAliveNodeCount(), target);
    // Top up depleted slots FIRST (single-flight + anti-loop cooldown live in
    // replenishDepletedChainedPool). Two independent triggers converge here:
    //  - the user-selected available-node target, and
    //  - the existing chained-pool depletion policy (dead slots / shrunken
    //    pool), even when the requested number is still available.
    // Only a pass that actually admitted new chains probes them immediately;
    // otherwise the unprobed/stale members of the current pool are screened.
    const health: ChainedPoolHealth | null = await this.inspectChainedPoolHealth(members);
    if (!current()) {
      return 0;
    }
    let policyDepleted: boolean = false;
    if (health !== null && health.unusedSpareCount > 0) {
      const configuredTarget: number = this.settings !== null
        ? this.settings.getCached().chainAdvanced.fallbackPoolSize : 0;
      const poolTarget: number = Math.max(target,
        configuredTarget > 0 ? configuredTarget : DEFAULT_CANDIDATE_POOL_SIZE);
      policyDepleted = shouldReplenishChainedPool(this.effectiveProbeMode(), poolTarget,
        members.length, health.aliveCount, health.deadCount, health.unusedSpareCount);
    }
    let wantTopUp: boolean = false;
    if (health !== null) {
      if (belowFloor) {
        wantTopUp = shouldTopUpChainedPoolForSilentScreen(health.aliveCount,
          target, health.unusedSpareCount);
      } else {
        wantTopUp = policyDepleted && health.unusedSpareCount > 0;
      }
    }
    const pinned: boolean = this.settings?.getCached().chainAdvanced.transitMode === TransitSelectionMode.SINGLE_NODE;
    if (wantTopUp && health !== null && !pinned && this.state === ProxyRuntimeState.RUNNING) {
      const ratio: number = members.length > 0 ? Math.min(1, target / members.length) : 1;
      const replenish: PoolReplenishResult = await this.replenishDepletedChainedPool(ratio,
        members.length < target && health.unusedSpareCount > 0, owns);
      if ((owns !== undefined && !owns()) || generation !== this.lifecycleGeneration ||
        !canProbeInCurrentState(this.state, this.standbyProbeActive)) {
        return 0;
      }
      if (replenish.replenished && replenish.newlyAddedChains.length > 0) {
        const fresh: Array<string> = replenish.newlyAddedChains.length >
          SILENT_SCREEN_REPLENISH_PROBE_MAX
          ? replenish.newlyAddedChains.slice(0, SILENT_SCREEN_REPLENISH_PROBE_MAX)
          : replenish.newlyAddedChains;
        const slots: number = Math.max(0, target - this.getLiveAliveNodeCount());
        return await this.probeSilentCandidates(fresh.slice(0, slots), generation, true, owns);
      }
    }
    if (!belowFloor) {
      // The alive floor is met and the pool policy did not need a rebuild.
      this.resetSilentScreenCycle();
      return 0;
    }
    const ordered: Array<string> = orderSilentScreenCandidates(members,
      this.getMeasuredDelays(), this.silentScreenCycleProbed);
    // Exclude the live route before slicing, or it can consume the last
    // remaining slot and make a non-empty pass report zero probes.
    const waiting: Array<string> = ordered.filter((name: string): boolean =>
      name !== this.snapshot.activeNode && !validLatency(this.measuredDelays.get(name) ?? 0));
    const deficit: number = Math.max(0, target - this.getLiveAliveNodeCount());
    const batch: number = silentScreenBatchSize(Math.min(waiting.length, deficit), !this.appForeground);
    if (batch === 0) {
      if (deficit > 0) {
        this.markSilentScreenCycleDone();
        if (!pinned && health !== null && health.unusedSpareCount > 0 &&
          (health.deadCount > 0 || members.length < target) &&
          this.state === ProxyRuntimeState.IDLE && this.standbyProbeActive) {
          this.standbyRotationKey = this.screeningRunKey();
        }
      }
      return 0;
    }
    return await this.probeSilentCandidates(waiting.slice(0, batch), generation, true, owns);
  }

  /**
   * STANDARD silent screening pass: probe unprobed/stale loaded nodes at bounded
   * concurrency (1 in background) until the alive floor is restored or every
   * candidate of the cycle has been probed.
   */
  private async silentScreenStandardPass(generation: number,
    targetAlive?: number, owns?: () => boolean): Promise<number> {
    const target: number = this.resolveSilentScreenTarget(targetAlive);
    const candidates: Array<string> = this.standardProbePool(true);
    if (candidates.length === 0) {
      return 0;
    }
    this.prepareSilentScreenCycle(candidates.slice().sort().join('\n'));
    if (!isSilentScreenBelowThreshold(this.getLiveAliveNodeCount(), target)) {
      this.resetSilentScreenCycle();
      return 0;
    }
    const ordered: Array<string> = orderSilentScreenCandidates(candidates,
      this.getMeasuredDelays(), this.silentScreenCycleProbed);
    // Exclude the live route before slicing, or it can consume the last
    // remaining slot and make a non-empty pass report zero probes.
    const waiting: Array<string> = ordered.filter((name: string): boolean =>
      name !== this.snapshot.activeNode && !validLatency(this.measuredDelays.get(name) ?? 0));
    const deficit: number = Math.max(0, target - this.getLiveAliveNodeCount());
    const batch: number = silentScreenBatchSize(Math.min(waiting.length, deficit), !this.appForeground);
    if (batch === 0) {
      if (deficit > 0) { this.markSilentScreenCycleDone(); }
      return 0;
    }
    return await this.probeSilentCandidates(waiting.slice(0, batch), generation, false, owns);
  }

  /**
   * Probe the given candidates with the LOW-TRAFFIC 204 endpoint at the
   * silent-screen concurrency cap, record every verdict (UI + sticky
   * reputation), and never record a controller-offline sentinel as a node
   * failure.
   */
  private async probeSilentCandidates(candidates: Array<string>, generation: number,
    chainProbes: boolean, owns?: () => boolean): Promise<number> {
    if (candidates.length === 0) {
      return 0;
    }
    const context: string = this.poolProbeContext();
    const revision: number = this.selectionRevision;
    const current = (): boolean => generation === this.lifecycleGeneration && !this.poolTasksStopped &&
      (owns === undefined || owns()) && context === this.poolProbeContext() && revision === this.selectionRevision &&
      canProbeInCurrentState(this.state, this.standbyProbeActive) && !this.autoSelecting && !this.routeWriting;
    const targets: Array<string> = candidates.filter((name: string): boolean => name !== this.snapshot.activeNode);
    const concurrency: number = this.appForeground ? SILENT_SCREEN_MAX_CONCURRENCY : 1;
    const probeFn = (name: string): Promise<number> =>
      current() ? this.probeDelay(name, FALLBACK_PROBE_URL, SILENT_SCREEN_PROBE_TIMEOUT_MS, false) :
        Promise.resolve(STICKY_PROBE_OFFLINE);
    const outcomes: Array<NodeProbeOutcome> =
      await probeConcurrently(targets, probeFn, concurrency);
    if (!current()) { return 0; }
    if (candidates.indexOf(this.snapshot.activeNode) >= 0) {
      this.silentScreenCycleProbed.add(this.snapshot.activeNode);
    }
    let recorded: number = 0;
    for (let i = 0; i < outcomes.length; i++) {
      const nodeName: string = outcomes[i].name;
      const delay: number = outcomes[i].delay;
      if (delay === STICKY_PROBE_OFFLINE) {
        // Controller-offline is not a node verdict: never record a fake
        // timeout for a probe that never ran.
        continue;
      }
      this.silentScreenCycleProbed.add(nodeName);
      this.recordMeasuredDelay(nodeName, delay);
      if (chainProbes) {
        // Chain-only reputation update: a 2-hop failure must not poison the
        // shared front-host EWMA of a healthy airport.
        this.stickyHealth.recordChainProbe(nodeName, delay);
      } else {
        this.stickyHealth.recordProbe(nodeName, delay);
      }
      recorded++;
    }
    return recorded;
  }

  /** Reset the screening cycle when the candidate pool actually changed. */
  private prepareSilentScreenCycle(signature: string): void {
    if (signature !== this.silentScreenCycleSignature) {
      this.silentScreenCycleSignature = signature;
      this.silentScreenCycleProbed = new Set<string>();
      this.silentScreenCycleDoneAt = 0;
    }
  }

  /** The alive floor was restored: the next depletion starts a fresh cycle. */
  private resetSilentScreenCycle(): void {
    this.standbyRotationKey = '';
    this.silentScreenCycleProbed = new Set<string>();
    this.silentScreenCycleSignature = '';
    this.silentScreenCycleDoneAt = 0;
  }

  /** Every candidate of this cycle was screened: pause before starting over. */
  private markSilentScreenCycleDone(): void {
    this.silentScreenCycleDoneAt = Date.now();
  }

  /**
   * Resolve display aliases only after collecting the exact route samples.
   * A new pool or a measurement invalidates the cached read-only view.
   */
  getMeasuredDelays(): Map<string, number> {
    const loadedNodes: Array<ProxyNode> = this.getLoadedNodes();
    if (this.cachedMirroredDelays !== null &&
      this.cachedMirroredVersion === this.measuredDelaysVersion &&
      this.cachedMirroredNodesRef === loadedNodes) {
      return this.cachedMirroredDelays;
    }
    // Chained mode: the pool is probed by chain name, while NodeExplorerView
    // renders plain ProxyNode names — mirror every chain sample onto its node.
    const mirrored: Map<string, number> = mirrorDelaysToNodeNames(this.measuredDelays, buildNodeLookupIndexes(loadedNodes));
    this.cachedMirroredDelays = mirrored;
    this.cachedMirroredVersion = this.measuredDelaysVersion;
    this.cachedMirroredNodesRef = loadedNodes;
    return mirrored;
  }

  /** The probe-only kernel can be chained while the browser remains in DIRECT. */
  screeningMode(): ProxyMode {
    return this.effectiveProbeMode();
  }

  screeningRunKey(): string {
    if (this.poolTasksStopped || this.snapshot.networkTransitionPending ||
      !canProbeInCurrentState(this.state, this.standbyProbeActive)) { return ''; }
    return this.poolProbeContext() + '|' + this.selectionRevision.toString() + '|' +
      this.manualSelectionRevision.toString() + '|' + this.snapshot.activeSubscriptionId;
  }

  /** The idle probe kernel may exit after a valid report. Bind that report
   * to the actual network, provider pool and saved chain, not its process. */
  screeningSourceKey(): string {
    if (this.poolTasksStopped || this.snapshot.networkTransitionPending) { return ''; }
    return poolFingerprint(JSON.stringify([this.networkHandoffEpoch.toString(),
      NetworkWatcher.currentNetId().toString(), this.getCurrentNetwork().networkKey,
      this.snapshot.activeSubscriptionId, this.poolViewMode().toString(), this.poolTopologyFingerprint(),
      computePoolSignature(this.getLoadedNodes())]));
  }

  commitScreeningMeasurements(key: string, samples: Map<string, number>): boolean {
    if (!key || key !== this.screeningRunKey() || this.routeWriting) { return false; }
    const chained: boolean = this.effectiveProbeMode() === ProxyMode.CHAINED;
    const indexes: NodeLookupIndexes = buildNodeLookupIndexes(this.getLoadedNodes());
    let recorded: number = 0;
    samples.forEach((delay: number, name: string): void => {
      if (delay === STICKY_PROBE_OFFLINE || !Number.isFinite(delay) || isBuiltinProxyName(name) ||
        (chained && !isStrictLandingChainName(name))) { return; }
      this.recordMeasuredDelay(name, delay, indexes);
      if (chained) { this.stickyHealth.recordChainProbe(name, delay); }
      else { this.stickyHealth.recordProbe(name, delay); }
      recorded++;
    });
    if (recorded > 0) { this.persistStickyState(true); }
    return true;
  }

  /** Automatic checks use the live group. Explicit tests add the passive
   * two-hop catalogue without exposing it as a selectable exit. */
  async getProbeTargets(fullSweep: boolean = false, pending?: Set<() => void>,
    owns?: () => boolean): Promise<Array<string>> {
    if (this.effectiveProbeMode() !== ProxyMode.CHAINED) { return this.standardProbePool(fullSweep); }
    const context: string = this.poolProbeContext();
    const revision: number = this.selectionRevision;
    const valid = (): boolean => (!owns || owns()) && context === this.poolProbeContext() && !this.poolTasksStopped &&
      revision === this.selectionRevision && !this.snapshot.networkTransitionPending;
    const fallback: Array<string> = await this.fetchGroupMembers(GROUP_FALLBACK, pending);
    if (!valid()) { return []; }
    const live: Array<string> = filterProbeCandidates(fallback, true, true);
    if (live.length === 0) { return []; }
    if (this.fixedTransitEnabled()) {
      if (live.length !== 1 || !this.acceptsTransitNode(live[0])) { return []; }
      this.liveChainMembers = live.slice();
      return live;
    }
    this.liveChainMembers = live.slice();
    if (!fullSweep) { return this.landingProbePool(live); }
    const nodes: Array<ProxyNode> = this.getLoadedNodes();
    if (nodes.length <= live.length) { return orderedChainSweep(live, nodes); }
    const reserves: Array<string> = await this.fetchGroupMembers(GROUP_PROBE_ONLY, pending);
    if (!valid()) { return []; }
    // An empty controller response is ambiguous. Do not label a partial sweep
    // as complete. A valid empty catalogue has the non-routable REJECT sentinel.
    if (reserves.length === 0) { throw new Error('无法读取完整测速链路'); }
    return orderedChainSweep(live.concat(reserves), nodes);
  }

  /** Separate standard providers and actual landing configurations. Pool size,
   * order, radio changes and kernel generations do not change a route's identity. */
  private manualProbeSource(mode: ProxyMode): string {
    if (mode === ProxyMode.CHAINED) {
      const chain: ChainAdvancedConfig | undefined = this.settings?.getCached().chainAdvanced;
      return poolFingerprint('chain|' + (chain ? JSON.stringify(chain.landing) : ''));
    }
    return poolFingerprint('standard|' + (this.subs?.getActiveId() ?? this.snapshot.activeSubscriptionId));
  }

  manualProbeResumeText(): string {
    if (!this.manualProgress.hasProgress()) { return ''; }
    return this.manualProgress.summary(this.manualProbeSource(this.poolViewMode()));
  }

  /** Share the lookup index and publish results in batches. A refresh, subscription switch,
   * network handoff or manual selection invalidates every outstanding result. */
  async prepareManualProbeScan(cancelled: () => boolean,
    pending?: Set<() => void>): Promise<ManualProbeScan> {
    this.manualProbePasses++;
    let prepared: boolean = false;
    try {
      const plan: ManualProbeScan = await this.createManualProbeScan(cancelled, pending);
      prepared = true;
      return plan;
    } finally {
      // After a successful handoff, only the plan's idempotent finish releases it.
      if (!prepared) { this.manualProbePasses--; }
    }
  }

  private async createManualProbeScan(cancelled: () => boolean,
    pending?: Set<() => void>): Promise<ManualProbeScan> {
    const networkEpoch: number = this.networkHandoffEpoch;
    const networkId: number = NetworkWatcher.currentNetId();
    const standby: number = this.standbyProbeGeneration;
    const kernel: number = this.lifecycleGeneration;
    const nodes: Array<ProxyNode> = this.getLoadedNodes();
    const context: string = this.poolProbeContext();
    const tap: number = this.manualSelectionRevision;
    const selection: number = this.selectionRevision;
    const subscription: string = this.snapshot.activeSubscriptionId;
    const chained: boolean = this.effectiveProbeMode() === ProxyMode.CHAINED;
    this.probeScheduler.configure(kernel, networkEpoch, chained, this.appForeground);
    const concurrency: number = this.probeScheduler.concurrency();
    let open: boolean = true;
    let recorded: number = 0;
    const current = (): boolean => open && !cancelled() && this.appForeground && !this.poolTasksStopped &&
      !this.snapshot.networkTransitionPending && !this.routeWriting && !this.autoSelecting &&
      canProbeInCurrentState(this.state, this.standbyProbeActive) &&
      tap === this.manualSelectionRevision && selection === this.selectionRevision &&
      subscription === this.snapshot.activeSubscriptionId &&
      (nodes.length === 0 || nodes === this.getLoadedNodes()) && context === this.poolProbeContext();
    const stopReason = (): string => {
      if (cancelled() || !open) { return '测速已停止'; }
      if (!this.appForeground) { return '应用已切到后台'; }
      if (networkEpoch !== this.networkHandoffEpoch || networkId !== NetworkWatcher.currentNetId() ||
        this.snapshot.networkTransitionPending) { return '网络已切换'; }
      if (tap !== this.manualSelectionRevision) { return '已手动选择节点'; }
      if (subscription !== this.snapshot.activeSubscriptionId ||
        (nodes.length > 0 && nodes !== this.getLoadedNodes())) { return '订阅节点已更新'; }
      if (kernel !== this.lifecycleGeneration || standby !== this.standbyProbeGeneration ||
        this.poolTasksStopped || !canProbeInCurrentState(this.state, this.standbyProbeActive)) {
        return '测速服务已切换';
      }
      if (selection !== this.selectionRevision || this.routeWriting || this.autoSelecting) {
        return '代理出口已调整';
      }
      return '测速配置已更新';
    };
    const targets: Array<string> = current() ? await this.getProbeTargets(true, pending, current) : [];
    const indexes: NodeLookupIndexes = buildNodeLookupIndexes(nodes);
    const source: string = this.manualProbeSource(this.effectiveProbeMode());
    const keys: Map<string, string> = new Map<string, string>();
    const ids: Set<string> = new Set<string>();
    // A same-name server change, rotated credential or changed landing must
    // be tested again. A reorder or a pool promotion must not restart a sweep.
    for (const name of targets) {
      const node: ProxyNode | undefined = resolveFrontNodeForCandidate(name,
        indexes.byName, indexes.byAirportLabel, indexes.byLabel);
      const key: string = poolFingerprint(name + '\u0000' + (node ? poolNodeIdentity(node) : context));
      keys.set(name, key);
      ids.add(key);
    }
    const done: Set<string> = current() ? this.manualProgress.resume(source, ids, targets.length) : new Set<string>();
    const remaining: Array<string> = targets.filter((name: string): boolean => !done.has(keys.get(name) ?? ''));
    const eligible: Set<string> = new Set<string>(remaining);
    const measure = async (name: string): Promise<number> => {
      if (!current() || !eligible.delete(name) || (chained && !isStrictLandingChainName(name))) {
        return STICKY_PROBE_OFFLINE;
      }
      const roundBudget: number = MANUAL_PROBE_TIMEOUT_MS;
      const deadlineAt: number = Date.now() + roundBudget;
      let delay: number = await this.probeDelay(name, PRIMARY_PROBE_URL,
        Math.max(1, Math.floor(roundBudget * 0.65)), false, pending, ProbePriority.USER, current);
      if (!current()) { return STICKY_PROBE_OFFLINE; }
      const fallbackBudget: number = deadlineAt - Date.now();
      if (delay !== STICKY_PROBE_OFFLINE && !validLatency(delay) && fallbackBudget > 0) {
        delay = await this.probeDelay(name, FALLBACK_PROBE_URL, fallbackBudget, false, pending,
          ProbePriority.USER, current);
      }
      if (!current() || delay === STICKY_PROBE_OFFLINE) { return STICKY_PROBE_OFFLINE; }
      const result: number = validLatency(delay) ? delay : -1;
      this.recordMeasuredDelay(name, result, indexes);
      if (chained) { this.stickyHealth.recordChainProbe(name, result); }
      else { this.stickyHealth.recordProbe(name, result); }
      const key: string | undefined = keys.get(name);
      if (key !== undefined) { this.manualProgress.record(source, targets.length, key, result); }
      recorded++;
      return result;
    };
    const finish = (): void => {
      if (!open) { return; }
      open = false;
      this.manualProbePasses--;
      this.manualProgress.flush();
      if (recorded > 0 && context === this.poolProbeContext() && !this.poolTasksStopped) {
        this.persistStickyState(true);
      }
    };
    return { targets: targets, remaining: remaining, concurrency: concurrency, current: current, stopReason: stopReason,
      measure: measure, finish: finish };
  }

  /**
   * P1-APP-2 helper: plain pool-node names backing the LIVE chained pool.
   *
   * The chained exit group holds structured `落地出口 | <airport> | <label>`
   * names while NodeExplorerView renders plain `ProxyNode.name` rows; this
   * maps the live 60-chain pool back onto those rows (deduplicated, live
   * order preserved). Empty outside CHAINED mode or before a live pool is
   * known (fail closed — never invent rows).
   */
  getLiveChainedPlainNames(): Array<string> {
    if (this.effectiveProbeMode() !== ProxyMode.CHAINED ||
      this.liveChainMembers.length === 0) {
      return [];
    }
    const indexes: NodeLookupIndexes = buildNodeLookupIndexes(this.getLoadedNodes());
    const out: Array<string> = [];
    for (let i = 0; i < this.liveChainMembers.length; i++) {
      const node: ProxyNode | undefined = resolveFrontNodeForCandidate(this.liveChainMembers[i],
        indexes.byName, indexes.byAirportLabel, indexes.byLabel);
      if (node !== undefined && out.indexOf(node.name) < 0) {
        out.push(node.name);
      }
    }
    return out;
  }

  /**
   * Automatic dead-slot replenishment for the live chained pool (iter31d).
   *
   * The 60-slot pool is composed once per config build. When probes later
   * confirm slots dead (`delay === 0`) those rows used to stay stuck in the
   * pool forever while the unused nodes of every enabled airport sat idle.
   * This pass counts the live pool, applies `shouldReplenishChainedPool`, and
   * — only when the pool is genuinely depleted AND a fresh spare exists —
   * rebuilds the config from the latest probe samples (ChainBuilder demotes
   * dead rows and admits unprobed spares) and hot-reloads the kernel.
   *
   * Safety properties:
   *  - single-flight (`replenishingPool`) + 15 s anti-loop cooldown;
   *  - zero disconnect: the reload re-asserts the active chain when it is
   *    still a member, and the ChainBuilder pins a HEALTHY active chain with
   *    the best pool score so it is never evicted;
   *  - fail closed: a failed rebuild or a rejected reload keeps the OLD
   *    verified config live — never a direct route, never plain 1-hop nodes.
   */
  async replenishDepletedChainedPool(minHealthyRatio?: number, measuredAdmission: boolean = false,
    owns?: () => boolean): Promise<PoolReplenishResult> {
    const empty: PoolReplenishResult = {
      replenished: false,
      replacedCount: 0,
      poolSize: 0,
      newlyAddedChains: [],
      aliveBefore: 0
    };
    if (this.state !== ProxyRuntimeState.RUNNING || this.mode !== ProxyMode.CHAINED) {
      return empty;
    }
    // Embedded mihomo rejects both PUT and PATCH /configs. Once that
    // capability is disproved, do not rebuild candidates on every heartbeat;
    // explicit user changes still use their restartIfRunning() fallback.
    if (!this.hotReloadSupported) {
      return empty;
    }
    if (this.manualProbePasses > 0 || this.replenishingPool || this.busy || this.autoSelecting ||
      this.timedRefreshRunning) {
      return empty;
    }
    const settings: ProxySettingsStore | null = this.settings;
    if (settings === null) {
      return empty;
    }
    const configuredTarget: number = settings.getCached().chainAdvanced.fallbackPoolSize;
    if (settings.getCached().chainAdvanced.transitMode === TransitSelectionMode.SINGLE_NODE) { return empty; }
    const poolTarget: number = Math.max(this.autoSilentScreenEnabled ? this.autoSilentScreenMinAlive : 1,
      configuredTarget > 0 ? configuredTarget : DEFAULT_CANDIDATE_POOL_SIZE);
    this.replenishingPool = true;
    const generation: number = this.lifecycleGeneration;
    const tap: number = this.manualSelectionRevision;
    const epoch: number = this.networkHandoffEpoch;
    const current = (): boolean => generation === this.lifecycleGeneration && tap === this.manualSelectionRevision &&
      epoch === this.networkHandoffEpoch && this.state === ProxyRuntimeState.RUNNING && !this.poolTasksStopped &&
      !this.snapshot.networkTransitionPending && (owns === undefined || owns());
    try {
      const health: ChainedPoolHealth | null = await this.inspectChainedPoolHealth();
      if (!current() || health === null) {
        return empty;
      }
      const poolSize: number = health.members.length;
      const unchanged: PoolReplenishResult = {
        replenished: false,
        replacedCount: 0,
        poolSize: poolSize,
        newlyAddedChains: [],
        aliveBefore: health.aliveCount
      };
      let depleted: boolean = shouldReplenishChainedPool(this.mode, poolTarget, poolSize,
        health.aliveCount, health.deadCount, health.unusedSpareCount);
      // Optional caller floor: a stricter healthy ratio may trigger even when
      // the built-in 48/60 rule would not (never the other way around).
      if (!depleted && minHealthyRatio !== undefined && Number.isFinite(minHealthyRatio) &&
        minHealthyRatio > 0 && health.deadCount > 0 && health.unusedSpareCount > 0) {
        const ratio: number = Math.min(1, minHealthyRatio);
        depleted = health.aliveCount < Math.ceil(poolSize * ratio);
      }
      if (!depleted && !measuredAdmission) {
        return unchanged;
      }
      // Anti-loop: one automatic rebuild per cooldown window, even when the
      // reload fails (a broken controller must not be hammered every tick).
      const now: number = Date.now();
      if (now - this.lastPoolReplenishAt < POOL_REPLENISH_COOLDOWN_MS) {
        return unchanged;
      }
      this.lastPoolReplenishAt = now;
      if (!current()) {
        return unchanged;
      }
      // A manual select / auto-select may have grabbed the kernel while this
      // background pass was inspecting the pool. Never rewrite the config out
      // from under it: the reload below would re-assert the OLD leaf and
      // silently revert the user's pending selection.
      if (this.busy || this.autoSelecting || this.probeAdmissionRunning) {
        return unchanged;
      }
      // Rebuild from the fresh probe samples: the chain builder folds every
      // delay through scoreTransitForPool, so confirmed-dead slots sink behind
      // all alive AND unprobed spares and the pool refills up to its target.
      const cfg: ActiveConfigResult = await this.buildActiveConfig(false, true);
      if (!cfg.ok) {
        this.logWarn('pool replenish: config rebuild failed: ' +
          (cfg.error !== undefined ? cfg.error : 'unknown'));
        return unchanged;
      }
      if (!current()) {
        return unchanged;
      }
      // Re-check AFTER the (awaited) build: a tap that arrived mid-build must
      // win; abort before the hot reload rather than re-asserting the old leaf.
      if (this.busy || this.autoSelecting || this.probeAdmissionRunning) {
        return unchanged;
      }
      // Zero-disconnect hot reload. The active chain is re-asserted when it is
      // still a pool member; a rejected reload keeps the OLD verified config
      // live (fail closed — never a downgrade or a direct route).
      // Do not pause an established tunnel for a rebuild that would
      // re-admit the identical set of routes (e.g. filtered-out spares).
      if (cfg.preseededFallbackChains.length > 0 &&
        cfg.preseededFallbackChains.every((name: string): boolean => health.members.indexOf(name) >= 0)) {
        return unchanged;
      }
      // A manual quality refresh may update alternatives, but must never
      // evict a verified working route merely to install a different ranking.
      const active: string = this.snapshot.activeNode;
      if (measuredAdmission && active && validLatency(this.measuredDelays.get(active) ?? 0) &&
        cfg.preseededFallbackChains.indexOf(active) < 0) { return unchanged; }
      this.lastApplyKernelStatusCode = 0;
      const reloaded: boolean = await this.hotReloadConfig(cfg, true);
      if (!reloaded) {
        if (!this.hotReloadSupported) {
          return unchanged;
        }
        const blockedByCooldown: boolean = Date.now() < this.hotReloadCooldownUntil;
        const status: number = this.lastApplyKernelStatusCode;
        this.logWarn('pool replenish: candidate not committed reason=' +
          (blockedByCooldown ? 'cooldown' : 'notCommitted') +
          ' status=' + status.toString() + ' alive=' + health.aliveCount.toString() +
          '/' + health.members.length.toString() + ' dead=' + health.deadCount.toString() +
          ' spare=' + health.unusedSpareCount.toString());
        return unchanged;
      }
      if (!current()) {
        return unchanged;
      }
      const newMembers: Array<string> = filterLandingChainCandidates(
        await this.fetchGroupMembers(GROUP_FALLBACK));
      if (!current()) { return unchanged; }
      const oldPool: Set<string> = new Set<string>();
      for (let i = 0; i < health.members.length; i++) {
        oldPool.add(health.members[i]);
      }
      const newlyAdded: Array<string> = [];
      for (let i = 0; i < newMembers.length; i++) {
        if (!oldPool.has(newMembers[i]) && newlyAdded.indexOf(newMembers[i]) < 0) {
          newlyAdded.push(newMembers[i]);
        }
      }
      const nextPoolSize: number = newMembers.length > 0 ? newMembers.length : poolSize;
      if (newMembers.length > 0) {
        this.liveChainMembers = newMembers.slice();
        // Let the sticky controller see the replacement members immediately
        // (topology pruning + proactive promotion use the same candidate set).
        this.applyStickyTopologyIfChanged(newMembers);
      }
      this.clearSelectionErrors();
      this.publish(ProxyRuntimeState.RUNNING);
      this.logInfo('pool replenish: ' + health.deadCount.toString() + ' dead slot(s), ' +
        health.unusedSpareCount.toString() + ' spare(s); admitted ' +
        newlyAdded.length.toString() + ' new chain(s), pool=' + nextPoolSize.toString());
      const result: PoolReplenishResult = {
        replenished: true,
        replacedCount: newlyAdded.length,
        poolSize: nextPoolSize,
        newlyAddedChains: newlyAdded,
        aliveBefore: health.aliveCount
      };
      return result;
    } catch (err) {
      this.logWarn('pool replenish failed: ' + this.errText(err));
      return empty;
    } finally {
      this.replenishingPool = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  /**
   * Count the live chained pool's health + the eligible spare supply.
   *
   * A pool member is "alive" with a positive measured delay, "dead" when its
   * last probe timed out (`0`), and unprobed otherwise (absent from the map).
   * Spares are real loaded transit nodes outside the live pool that are NOT
   * confirmed dead, so a rebuild can always admit one of them.
   */
  private async inspectChainedPoolHealth(knownMembers?: Array<string>): Promise<ChainedPoolHealth | null> {
    const members: Array<string> = knownMembers ?? filterLandingChainCandidates(
      await this.fetchGroupMembers(GROUP_FALLBACK));
    if (members.length === 0) {
      return null;
    }
    const measured: Map<string, number> = this.getMeasuredDelays();
    const indexes: NodeLookupIndexes = buildNodeLookupIndexes(this.getLoadedNodes());
    const poolNames: Set<string> = new Set<string>();
    let aliveCount: number = 0;
    let deadCount: number = 0;
    for (let i = 0; i < members.length; i++) {
      const member: string = members[i];
      poolNames.add(member);
      const front: string = resolveTransitNameForChain(member);
      if (front.length > 0) {
        poolNames.add(front);
      }
      const node: ProxyNode | undefined = resolveFrontNodeForCandidate(member,
        indexes.byName, indexes.byAirportLabel, indexes.byLabel);
      if (node !== undefined) {
        poolNames.add(node.name);
      }
      const delay: number | undefined = this.measuredDelays.get(member);
      if (delay !== undefined && delay > 0) {
        aliveCount++;
      } else if (delay === 0) {
        deadCount++;
      }
    }
    const loaded: Array<ProxyNode> = this.getLoadedNodes();
    const landingRole: string = this.chainLandingName();
    const seen: Set<string> = new Set<string>();
    let unusedSpareCount: number = 0;
    for (let i = 0; i < loaded.length; i++) {
      const node: ProxyNode = loaded[i];
      if (node.name.length === 0 || seen.has(node.name) || poolNames.has(node.name) ||
        isBuiltinProxyName(node.name) || isInfoOrJunkNode(node)) {
        continue;
      }
      seen.add(node.name);
      const airport: string = chainAirportOfNode(node);
      const label: string = chainLabelOfNode(node);
      const transitName: string = formatTransitName(airport, label);
      const chainName: string = formatLandingChainName(airport, label, landingRole);
      if (poolNames.has(transitName) || poolNames.has(chainName)) {
        continue;
      }
      let delay: number | undefined = measured.get(node.name);
      if (delay === undefined) {
        delay = measured.get(transitName);
      }
      if (delay === undefined) {
        delay = measured.get(chainName);
      }
      if (delay === 0) {
        // Confirmed dead: it cannot replenish a dead slot.
        continue;
      }
      unusedSpareCount++;
    }
    const health: ChainedPoolHealth = {
      members: members,
      aliveCount: aliveCount,
      deadCount: deadCount,
      unusedSpareCount: unusedSpareCount
    };
    return health;
  }

  /**
   * Probe the freshly admitted replacement chains (bounded concurrency) and
   * promote the fastest healthy one when it beats the current route. This is
   * what makes a manual 自动选优 immediately USE the replacements instead of
   * waiting for the next sticky heartbeat.
   *
   * The same live comparison is required even if the original race failed.
   */
  private async probeAndPromoteReplacementChains(chains: Array<string>): Promise<boolean> {
    if (chains.length === 0 || this.state !== ProxyRuntimeState.RUNNING ||
      this.mode !== ProxyMode.CHAINED) {
      return false;
    }
    // Promotion PUTs into the sticky target group; without one the tap target
    // is ambiguous (the exit group may not accept a chain member directly).
    if (this.stickyTargetGroup.length === 0) {
      return false;
    }
    const generation: number = this.lifecycleGeneration;
    const revision: number = this.manualSelectionRevision;
    const epoch: number = this.networkHandoffEpoch;
    const id: number = NetworkWatcher.currentNetId();
    const selection: number = this.selectionRevision;
    const current = (): boolean => this.routeCurrent(generation, epoch, id) && !this.selectionLocked() &&
      revision === this.manualSelectionRevision && selection === this.selectionRevision &&
      !this.autoSelecting && !this.snapshot.networkTransitionPending;
    const targets: Array<string> = this.raceOrder(chains, '').filter((name: string): boolean =>
      name !== this.snapshot.activeNode && this.stickyHealth.eligible(name)).slice(0, REPLENISH_PROBE_MAX_CHAINS);
    const outcomes: Array<RouteSample> = await compareProbeWindow(targets, MANUAL_PROBE_CONCURRENCY,
      MANUAL_AUTO_SELECT_PROBE_TIMEOUT_MS, MANUAL_GRACE_AFTER_FIRST_MS, '',
      (name: string, remaining: number): Promise<number> =>
        this.probeDelay(name, PRIMARY_PROBE_URL, remaining, false), current);
    if (!current()) { return false; }
    for (const row of outcomes) {
      this.recordMeasuredDelay(row.name, row.delay);
      this.stickyHealth.recordChainProbe(row.name, row.delay);
    }
    const best: RouteSample | null = this.bestLiveSample(outcomes, '');
    if (best === null) {
      return false;
    }
    // stickySwitch compares the replacement and incumbent on the same URL.
    const switched: boolean = await this.stickySwitch(best.name,
      this.tierForName(best.name), 'pool-replenish');
    if (switched) {
      this.logInfo('pool replenish: promoted replacement chain (' +
        best.delay.toString() + 'ms)');
    }
    return switched;
  }

  /**
   * External probe result (manual 测 / 测速) synced back into the manager so
   * background warm-reserve rotations see it and the UI can persist it.
   */
  syncDelayFromExternalProbe(nodeName: string, delayMs: number): void {
    if (this.poolTasksStopped || delayMs === STICKY_PROBE_OFFLINE ||
      (this.effectiveProbeMode() === ProxyMode.CHAINED && !isStrictLandingChainName(nodeName))) { return; }
    this.recordMeasuredDelay(nodeName, delayMs);
    // A manual timeout clears the visible sample without penalising long-term reputation.
    if (validLatency(delayMs) && this.stickyTopologyNames.has(nodeName)) {
      this.stickyHealth.recordChainProbe(nodeName, delayMs);
      this.persistStickyState(true);
    }
    this.scheduleValidatedPoolSave();
  }

  /** Store only the measured route. Transit and plain aliases belong to the display view. */
  private recordMeasuredDelay(nodeName: string, delayMs: number, sharedIndexes?: NodeLookupIndexes): void {
    if (this.poolTasksStopped || nodeName.length === 0 || delayMs === STICKY_PROBE_OFFLINE) { return; }
    const cacheEligible: boolean = this.effectiveProbeMode() === ProxyMode.CHAINED
      ? isStrictLandingChainName(nodeName) : parseStructuredName(nodeName).role === 'plain' ||
        this.getLoadedNodes().some((node: ProxyNode): boolean => node.name === nodeName);
    // A plain 1-hop fallback and a UI mirror never replace a verified 2-hop sample.
    if (!cacheEligible || !Number.isFinite(delayMs)) { return; }
    this.restoredPoolNames.delete(nodeName);
    const indexes: NodeLookupIndexes = sharedIndexes ?? buildNodeLookupIndexes(this.getLoadedNodes());
    const node: ProxyNode | undefined = resolveFrontNodeForCandidate(nodeName,
      indexes.byName, indexes.byAirportLabel, indexes.byLabel);
    // A restored plain alias must never mask a newer chain failure or RTT.
    if (node !== undefined && node.name !== nodeName && this.restoredPoolNames.delete(node.name)) {
      this.measuredDelays.delete(node.name);
    }
    if (delayMs > 0) {
      if (node !== undefined) {
        this.validatedPool.record(node, nodeName, delayMs, this.getCurrentNetwork().networkKey,
          this.effectiveProbeMode().toString(), this.poolTopologyFingerprint(), Date.now());
        this.scheduleValidatedPoolSave();
      }
    }
    if (delayMs <= 0 && delayMs !== STICKY_PROBE_OFFLINE) {
      this.validatedPool.invalidate(nodeName, this.getCurrentNetwork().networkKey, this.effectiveProbeMode().toString());
      this.scheduleValidatedPoolSave();
    }
    // A real probe failure / timeout (-1) is stored as `0` (超时) so the UI
    // can distinguish it from a never-probed node (-1, 未测速).
    const stored: number = delayMs < 0 ? 0 : delayMs;
    this.measuredDelays.set(nodeName, stored);
    // Dirty the mirrored-delay cache: the next getMeasuredDelays() must
    // rebuild instead of returning a snapshot that predates this sample.
    this.measuredDelaysVersion++;
  }

  async setMode(mode: ProxyMode): Promise<void> {
    await this.setModeInternal(mode, true);
  }

  /**
   * Mode switch with explicit manual/automation provenance. Only a user mode
   * change records `manualOverrideNetworkKey`; automation re-applying its own
   * policy must never lock the network against future evaluations.
   *
   * P2-PROXY-14: refuses cleanly while another lifecycle op owns the kernel
   * (the in-memory mode would desync from the live kernel), and REVERTS both
   * the in-memory and persisted mode when the required restart fails.
   */
  private async setModeInternal(mode: ProxyMode, isManual: boolean): Promise<boolean> {
    if (this.shutDown) {
      return false;
    }
    if (this.mode === mode) {
      return true;
    }
    if (this.busy) {
      // P1-11: an automation mode change that lands while a lifecycle op owns
      // the kernel must not be lost — re-evaluate once `busy` clears.
      if (!isManual) {
        this.pendingAutomationEval = true;
      }
      this.logWarn('mode change rejected: busy');
      return false;
    }
    const previous: ProxyMode = this.mode;
    this.clearSelectionErrors();
    this.mode = mode;
    if (this.settings !== null) {
      await this.settings.saveMode(mode);
    }
    if (this.shutDown) {
      return false;
    }
    // Prime the enabled-only chained pool before any restart / UI read, so
    // the first getLoadedNodes() after switching to CHAINED is already
    // filtered (never the all-provider pool).
    if (mode === ProxyMode.CHAINED && this.subs !== null) {
      await this.subs.getEnabledPooledData();
    }
    if (this.shutDown) {
      return false;
    }
    // Manual mode switch on this network: protect from automation.
    if (isManual) {
      this.recordManualOverride();
    }
    if (this.state === ProxyRuntimeState.RUNNING) {
      const restarted: boolean = await this.restartIfRunning();
      if (this.shutDown) {
        return false;
      }
      if (!restarted) {
        this.mode = previous;
        if (this.settings !== null) {
          await this.settings.saveMode(previous);
        }
        this.logWarn('mode change reverted: kernel restart failed');
        return false;
      }
    }
    if (mode !== ProxyMode.CHAINED) {
      this.liveChainMembers = [];
      // A preferred chained transit is meaningless outside chained mode.
      this.preferredChainNode = '';
    }
    return true;
  }

  /**
   * Enable/disable one subscription's membership in the CHAINED pool.
   *
   * Persists the flag, re-resolves the enabled-only pool immediately, and —
   * when a chained kernel is live — restarts it so the updated airport set is
   * actually applied. Zero enabled subscriptions FAIL CLOSED with a clear
   * Chinese error instead of silently falling back to a disabled provider or
   * a direct connection.
   *
   * STANDARD mode ignores this flag entirely (it renders only the single
   * active subscription), so a toggle there only persists + republishes.
   */
  async setSubscriptionEnabled(id: string, enabled: boolean): Promise<void> {
    const subs: Subscriptions | null = this.subs;
    if (subs === null) {
      this.logWarn('setSubscriptionEnabled ignored: proxy runtime not wired');
      return;
    }
    const updated: boolean = await subs.setSubscriptionEnabled(id, enabled);
    if (!updated) {
      this.logWarn('setSubscriptionEnabled ignored: subscription not found');
      return;
    }
    // Re-resolve the chained pool from local caches (no network here).
    await subs.getEnabledPooledData();
    if (this.poolViewMode() !== ProxyMode.CHAINED) {
      // Standard mode: the visible list is the active subscription only, so a
      // chained-pool flag change must not alter it. Still republish so
      // listeners observe the persisted record change.
      this.publish(this.state);
      return;
    }
    const emptyError: string = chainedPoolStartError(subs.getEnabledSubscriptionIds().length);
    if (emptyError.length > 0) {
      // FAIL CLOSED: never keep routing through providers the user disabled.
      this.lastError = emptyError;
      this.snapshot.lastError = emptyError;
      if (this.state === ProxyRuntimeState.RUNNING && !this.busy && !this.autoSelecting) {
        // startCore() rebuilds the pool and refuses to boot chained with zero
        // enabled providers; restartIfRunning() stops the old kernel first, so
        // no connection can keep escaping through the now-disabled airports.
        await this.restartIfRunning();
        return;
      }
      if (this.state === ProxyRuntimeState.RUNNING) {
        // FAIL-CLOSED DEFERRAL: the kernel is still routing through providers
        // the user just disabled. Remember the change and drain it from the
        // owning op's `finally`; without the pending flag the reload was
        // silently dropped until some unrelated lifecycle op ran.
        this.pendingPoolChanged = true;
        this.logWarn('chained pool disabled entirely while busy; live kernel reload deferred');
        this.schedulePendingLifecycleDrain();
      }
      this.publish(this.state);
      return;
    }
    // The pool is valid again: drop the fail-closed no-enabled error so it
    // never lingers in the UI after the user re-enables an airport.
    if (this.lastError === CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR) {
      this.lastError = '';
      this.snapshot.lastError = '';
    }
    if (this.state === ProxyRuntimeState.RUNNING) {
      // The live config embeds the chain pool: restart only when the enabled
      // node set actually changed (notifyPoolChanged has a signature guard).
      await this.notifyPoolChanged();
    } else {
      // Idle: publish the re-resolved pool so the UI drops/keeps rows now.
      this.publish(this.state);
    }
  }

  subscribe(listener: (snap: ProxySnapshot) => void): () => void {
    this.listeners.push(listener);
    const list: Array<(snap: ProxySnapshot) => void> = this.listeners;
    return (): void => {
      const idx: number = list.indexOf(listener);
      if (idx >= 0) {
        list.splice(idx, 1);
      }
    };
  }

  // --------------------------------------------------------------------------
  // network automation surface
  // --------------------------------------------------------------------------

  getCurrentNetwork(): NetworkEnvironmentSnapshot {
    return NetworkWatcher.queryCurrentEnvironment();
  }

  hasCurrentManualOverride(key: string): boolean {
    return key.length > 0 && key === this.manualOverrideNetworkKey && this.manualOverrideNetworkId > 0 &&
      this.manualOverrideNetworkId === NetworkWatcher.currentNetId() &&
      this.manualOverrideObservation === NetworkWatcher.observeIdentity(this.manualOverrideNetworkId, key);
  }

  getLastAutomationDecision(): AutomationDecision | null {
    if (this.lastDecisionNetworkId > 0 && this.lastDecisionNetworkId !== NetworkWatcher.currentNetId()) {
      return null;
    }
    // A manual enable/disable/mode change records `manualOverrideNetworkKey`
    // immediately but does not itself run a policy evaluation, so the last
    // stored decision can still say `suppressed=false`. Project the LIVE
    // override state here so NetworkAutomationCard can explain why the
    // matching Wi-Fi rule is paused right after the manual toggle.
    if (this.manualOverrideNetworkKey.length === 0) {
      return this.withoutManualOverrideFlag(this.lastDecision);
    }
    const config: NetworkAutomationConfig | null = this.lastAutomationConfig;
    if (config === null || !config.enabled || !config.respectManualOverrideUntilNetworkChanges) {
      // Without manual-override protection enabled there is nothing to
      // explain: a recorded key must not masquerade as a paused rule.
      return this.withoutManualOverrideFlag(this.lastDecision);
    }
    try {
      const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
      if (!this.hasCurrentManualOverride(env.networkKey)) {
        return this.withoutManualOverrideFlag(this.lastDecision);
      }
      if (this.lastDecision !== null && this.lastDecision.suppressedByManualOverride) {
        return this.lastDecision;
      }
      const visible: AutomationDecision = {
        matched: this.lastDecision !== null ? this.lastDecision.matched : false,
        ruleLabel: this.lastDecision !== null ? this.lastDecision.ruleLabel : '',
        action: this.lastDecision !== null ? this.lastDecision.action : NetworkAutoAction.KEEP,
        suppressedByManualOverride: true,
        networkKey: env.networkKey
      };
      return visible;
    } catch (err) {
      return this.withoutManualOverrideFlag(this.lastDecision);
    }
  }

  /** Clears a stale suppression flag when override protection is off. */
  private withoutManualOverrideFlag(decision: AutomationDecision | null): AutomationDecision | null {
    if (decision === null || !decision.suppressedByManualOverride) {
      return decision;
    }
    const visible: AutomationDecision = {
      matched: decision.matched,
      ruleLabel: decision.ruleLabel,
      action: decision.action,
      suppressedByManualOverride: false,
      networkKey: decision.networkKey
    };
    return visible;
  }

  async getAutomationConfig(): Promise<NetworkAutomationConfig> {
    if (this.settings === null) {
      // Single source of truth for the default automation policy.
      const fallback: NetworkAutomationConfig = createDefaultAutomationConfig();
      this.lastAutomationConfig = fallback;
      return fallback;
    }
    const snap: ProxySettingsSnapshot = await this.settings.loadAll();
    this.lastAutomationConfig = snap.automation;
    // init() reads this before the first UI publish: adopt the persisted auto
    // schedule immediately so 自动优选巡检 never shows stale defaults.
    this.applyAutoScheduleValues(snap.autoProbeIntervalSec, snap.autoSwitchCooldownSec,
      snap.autoSwitchEnabled, snap.autoSwitchGainMs);
    // Idle chained boot: prime the enabled-only pool BEFORE the first UI
    // paint, so getLoadedNodes() already shows exactly the airports the next
    // 开启代理 will use. A running kernel built this cache in startCore().
    // An active or in-flight standby already owns pool hydration. Promotion
    // still checks its full configuration fingerprint and a fresh route proof.
    if (snap.chainAdvanced.enabled && this.subs !== null &&
      this.state !== ProxyRuntimeState.RUNNING && !this.standbyProbeActive &&
      this.standbyProbeStartPromise === null) {
      await this.subs.getEnabledPooledData();
    }
    // Idle Wi-Fi may never start a kernel. Restore matching history before
    // the first list projection and before deciding whether to pre-warm.
    if (this.state === ProxyRuntimeState.IDLE && !this.busy && !this.standbyProbeActive &&
      !this.poolTasksStopped && this.standbyProbeStartPromise === null) {
      const nodes: Array<ProxyNode> = this.getLoadedNodes();
      if (nodes.length > 0) { this.restoreValidatedPool(nodes, this.poolViewMode()); }
    }
    return snap.automation;
  }

  hasAppliedNodePool(): boolean {
    return this.lastPoolSignature.length > 0 && computePoolSignature(this.getLoadedNodes()) === this.lastPoolSignature;
  }

  private recordAppliedPool(cfg: ActiveConfigResult): void {
    this.lastPoolSignature = cfg.signature;
    this.appliedConfigDigest = cfg.digest;
    this.appliedStandardYamlDigest = cfg.standardYamlDigest;
  }

  getLoadedConfigDigest(signature: string = computePoolSignature(this.getLoadedNodes())): string {
    const mode: ProxyMode = this.poolViewMode();
    const data: ParsedSubscriptionData | null = mode === ProxyMode.STANDARD && this.subs !== null
      ? this.subs.getActiveLoadedData() : null;
    return computeEffectiveConfigDigest(mode, signature, data);
  }

  /** Registry edits that remove nodes still require the verified restart.
   * A policy-only change can use the same guarded PUT as a timed refresh. */
  async notifyPoolChanged(): Promise<boolean> {
    if (this.poolTasksStopped) { return false; }
    if (this.state === ProxyRuntimeState.STARTING) {
      // The boot may already have read the previous subscription snapshot.
      this.pendingPoolChanged = true;
      return false;
    }
    if (this.state !== ProxyRuntimeState.RUNNING) {
      // A standby PROBE kernel embeds the OLD pool. Drop it so the next probe
      // trigger rebuilds from the fresh subscriptions instead of measuring
      // rows that no longer exist.
      if (this.standbyProbeActive || this.standbyProbeStartPromise !== null) {
        this.stopStandbyProbeKernel();
      }
      return true;
    }
    if (this.isKernelLifecycleBusy() || !this.networkObservationSettled || this.pendingAutomationEval ||
      this.snapshot.networkTransitionPending || this.snapshot.verifiedExitReady !== true) {
      // P1-11: do NOT silently drop the change. Remember it and drain it once
      // the owning op releases the kernel, so a disabled provider stops
      // routing immediately instead of waiting for the next manual enable.
      // The silent timed refresh is an owner too: restarting the kernel while
      // it is mid-build/mid-hot-reload gives the config two concurrent writers.
      this.pendingPoolChanged = true;
      this.logInfo('pool changed while busy; deferring live restart until the op finishes');
      return false;
    }
    this.pendingPoolChanged = false;
    // P2-PROXY-13 / P2-APP-5: a zero-diff notification (provider metadata
    // touched, identical candidate pool) must NOT restart a healthy kernel.
    const signature: string = computePoolSignature(this.getLoadedNodes());
    if (this.getLoadedConfigDigest(signature) === this.appliedConfigDigest) {
      this.pendingPoolVersion = 0;
      return true;
    }
    if (this.mode === ProxyMode.STANDARD && signature === this.lastPoolSignature && signature.length > 0) {
      this.pendingPoolVersion = ++this.downloadedPoolVersion;
      return this.applyPendingPoolRefresh();
    }
    this.logInfo('subscription pool changed; restarting live kernel to refresh the proxy pool');
    return this.restartIfRunning();
  }

  async saveAutomationConfig(cfg: NetworkAutomationConfig): Promise<void> {
    const settings: ProxySettingsStore | null = this.settings;
    if (this.poolTasksStopped || settings === null) { throw new Error('网络规则存储尚未就绪'); }
    const revision: number = ++this.automationRevision;
    this.automationSaving = true;
    this.lastDecision = null;
    this.lastDecisionNetworkId = 0;
    // Revoke an obsolete direct grant synchronously. The old rule may not
    // keep forwarding while preferences are being flushed. A matching rule
    // on the same network need not interrupt an existing direct transfer.
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    const next: AutomationDecision = evaluateNetworkPolicy(cfg, env, '');
    const id: number = NetworkWatcher.currentNetId();
    const retainsDirect: boolean = id > 0 && this.snapshot.approvedDirectNetworkId === id &&
      env.online && this.approvedNetworkKey === env.networkKey &&
      next.action === NetworkAutoAction.DISABLE_PROXY && next.holdDirect !== true &&
      this.currentDirectGrant() !== undefined;
    if (this.state === ProxyRuntimeState.IDLE && !retainsDirect) {
      this.clearNetworkApproval();
      WebEgressGate.block();
      this.publish(this.state);
    }
    const write: Promise<void> = this.automationWriteTail.then(async (): Promise<void> => {
      if (this.poolTasksStopped || revision !== this.automationRevision) { return; }
      await settings.saveAutomation(cfg);
    });
    this.automationWriteTail = write.catch((): void => {});
    try {
      await write;
      if (this.poolTasksStopped || revision !== this.automationRevision) { return; }
      this.lastAutomationConfig = cfg;
      this.manualOverrideNetworkKey = '';
      this.manualOverrideNetworkId = 0;
    } finally {
      if (revision === this.automationRevision) { this.automationSaving = false; }
    }
  }

  /**
   * Force a policy evaluation against the CURRENT environment ("立即执行一次").
   *
   * An explicit user tap must ALWAYS evaluate and apply. Any manual override
   * recorded on the current network is therefore cleared first: the user is
   * asking automation to run right now, so the previous "leave me alone"
   * decision no longer applies to this evaluation.
   */
  isAutomationPending(): boolean {
    return this.automationSaving || this.pendingAutomationEval || this.snapshot.networkTransitionPending === true;
  }

  async applyAutomationNow(resetManual: boolean = true): Promise<AutomationDecision> {
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    if (resetManual && this.manualOverrideNetworkKey.length > 0 &&
      this.manualOverrideNetworkKey === env.networkKey) {
      this.manualOverrideNetworkKey = '';
      this.manualOverrideNetworkId = 0;
    }
    return this.queueNetworkEvaluation();
  }

  // --------------------------------------------------------------------------
  // data surface
  // --------------------------------------------------------------------------

  async probeDelay(nodeName: string, url?: string, timeoutMs?: number, cacheResult: boolean = true,
    pending?: Set<() => void>, priority: ProbePriority = ProbePriority.NORMAL,
    ownerCurrent?: () => boolean, sharedDeadlineAt?: number): Promise<number> {
    // P0-APP-5: builtin outbounds are not probeable proxies.
    if (isBuiltinProxyName(nodeName)) {
      return -1;
    }
    // A real RUNNING kernel always probes; a DIRECT-mode standby kernel probes
    // too while `standbyProbeActive` (the runtime state deliberately stays
    // IDLE). Every probe resets the standby idle teardown window.
    if (!canProbeInCurrentState(this.state, this.standbyProbeActive)) {
      return -1;
    }
    this.noteStandbyProbeActivity();
    const probeContext: string = this.poolProbeContext();
    const generation: number = this.lifecycleGeneration;
    const probeUrl: string = url !== undefined && url.length > 0
      ? url : PRIMARY_PROBE_URL;
    const timeout: number = timeoutMs !== undefined && timeoutMs > 0
      ? timeoutMs : PROBE_TIMEOUT_MS;
    const epoch: number = this.networkHandoffEpoch;
    this.probeScheduler.configure(this.lifecycleGeneration, epoch,
      this.effectiveProbeMode() === ProxyMode.CHAINED, this.appForeground);
    const current = (): boolean => !this.poolTasksStopped && generation === this.lifecycleGeneration &&
      epoch === this.networkHandoffEpoch &&
      probeContext === this.poolProbeContext() &&
      canProbeInCurrentState(this.state, this.standbyProbeActive) &&
      (ownerCurrent === undefined || ownerCurrent());
    const chained: boolean = this.effectiveProbeMode() === ProxyMode.CHAINED &&
      isStrictLandingChainName(nodeName);
    const minimumRemainingMs: number = chained ? 1500 : 800;
    const deadlineAt: number = sharedDeadlineAt !== undefined
      ? Math.min(sharedDeadlineAt, Date.now() + timeout)
      : Date.now() + Math.min(timeout, chained ? CHAIN_PROBE_BUDGET_MS : timeout);
    if (deadlineAt - Date.now() < minimumRemainingMs) {
      return STICKY_PROBE_OFFLINE;
    }
    if (chained) {
      const transit: string = resolveTransitNameForChain(nodeName);
      if (transit.length > 0) {
        const transitKey: string = probeContext + '\u0000' + transit;
        let transitDelay: number | undefined = this.transitProbeCache.get(transitKey);
        if (transitDelay === undefined) {
          const transitBudget: number = Math.min(BATCH_PROBE_TIMEOUT_MS,
            Math.max(1, deadlineAt - Date.now()));
          transitDelay = await this.probeDelay(transit, PRIMARY_PROBE_URL, transitBudget,
            false, pending, priority, ownerCurrent, deadlineAt);
          if (!current()) { return STICKY_PROBE_OFFLINE; }
          if (transitDelay === STICKY_PROBE_OFFLINE || transitDelay === PROBE_BUSY) { return transitDelay; }
          this.transitProbeCache.set(transitKey, transitDelay);
        }
        if (!validLatency(transitDelay) || !current()) {
          return STICKY_PROBE_FAIL;
        }
      }
    }
    const remainingBudget: number = deadlineAt - Date.now();
    if (remainingBudget < minimumRemainingMs) {
      return STICKY_PROBE_OFFLINE;
    }
    const publish = (delay: number): void => {
      if (!this.routeWriting && validLatency(delay)) { this.recordMeasuredDelay(nodeName, delay); }
    };
    return this.probeScheduler.probe(nodeName, probeUrl, epoch,
      Math.min(timeout, remainingBudget), priority,
      (remainingMs: number, sharedPending: Set<() => void>): Promise<number> => {
        if (remainingMs < minimumRemainingMs) {
          return Promise.resolve(STICKY_PROBE_OFFLINE);
        }
        return this.performProbeDelay(nodeName, probeUrl, Math.min(timeout, remainingMs),
          sharedPending, probeContext);
      }, current, undefined, pending, cacheResult ? publish : undefined);
  }

  private async performProbeDelay(nodeName: string, probeUrl: string, timeout: number,
    pending: Set<() => void>, probeContext: string): Promise<number> {
    // P1-PERF: the socket read must expire shortly AFTER mihomo's own probe
    // budget. The old unconditional 10 s readTimeout let one hung `/delay`
    // request stall a 1.8-2.2 s startup probe by a full 10 s.
    const readTimeoutMs: number = Math.min(10000, timeout + PROBE_READ_TIMEOUT_PAD_MS);
    const result: ControlResult = await this.control(
      '/proxies/' + encodeURIComponent(nodeName) +
      '/delay?timeout=' + timeout.toString() + '&url=' + encodeURIComponent(probeUrl),
      http.RequestMethod.GET, '', false, readTimeoutMs, pending);
    // A late response belongs to the network/configuration that started it.
    if (this.poolTasksStopped || probeContext !== this.poolProbeContext() ||
      !canProbeInCurrentState(this.state, this.standbyProbeActive)) {
      return STICKY_PROBE_OFFLINE;
    }
    if (!result.ok) {
      const message: string = this.mihomoDelayMessage(result.body);
      if (message.length > 0) {
        this.logWarn('delay probe failed code=' +
          (result.statusCode !== undefined ? result.statusCode.toString() : '-1') +
          ' message=' + message);
      }
      // Transport failure to the LOCAL controller = device/controller offline
      // (-2, never counted as a node failure). An HTTP 404 means the proxy
      // name does not exist in the live config (stale selection / hot-reload
      // race) — also an offline-class condition, NOT a node failure (-1).
      const error: string = result.error !== undefined ? result.error : '';
      if (error.indexOf('cannot reach') >= 0 || error.indexOf('(404)') >= 0) {
        return STICKY_PROBE_OFFLINE;
      }
      return -1;
    }
    try {
      const parsed: DelayResponse = JSON.parse(result.body) as DelayResponse;
      if (parsed.message !== undefined && parsed.message.length > 0) {
        this.logWarn('delay probe failed message=' + parsed.message);
      }
      if (typeof parsed.delay === 'number' && validLatency(parsed.delay)) {
        return parsed.delay;
      }
    } catch (err) {
      // Non-JSON body: treat as probe failure.
    }
    return -1;
  }

  refreshTraffic(): Promise<ProxyTraffic> {
    if (this.trafficRequest !== null) {
      return this.trafficRequest;
    }
    this.trafficRequest = this.readTraffic().finally((): void => {
      this.trafficRequest = null;
    });
    return this.trafficRequest;
  }

  private async readTraffic(): Promise<ProxyTraffic> {
    const empty: ProxyTraffic = {
      uploadBytes: 0,
      downloadBytes: 0,
      activeConnections: 0
    };
    if (this.poolTasksStopped || this.state !== ProxyRuntimeState.RUNNING) {
      return empty;
    }
    // A transient controller hiccup must not blank the hero-card counters.
    const previous: ProxyTraffic = this.snapshot.traffic;
    const context: string = this.poolProbeContext();
    const result: ControlResult = await this.control('/connections', http.RequestMethod.GET);
    if (this.poolTasksStopped || this.state !== ProxyRuntimeState.RUNNING ||
      context !== this.poolProbeContext()) {
      return this.snapshot.traffic;
    }
    if (!result.ok || result.body.length === 0) {
      return trafficAfterProbe(previous, null);
    }
    try {
      const body: ConnectionsBody = JSON.parse(result.body) as ConnectionsBody;
      const conns: Array<Object> = body.connections !== undefined &&
        body.connections !== null && Array.isArray(body.connections)
        ? body.connections : [];
      const traffic: ProxyTraffic = {
        uploadBytes: typeof body.uploadTotal === 'number' ? body.uploadTotal : 0,
        downloadBytes: typeof body.downloadTotal === 'number' ? body.downloadTotal : 0,
        activeConnections: conns.length
      };
      this.snapshot.traffic = trafficAfterProbe(previous, traffic);
      return this.snapshot.traffic;
    } catch (err) {
      return trafficAfterProbe(previous, null);
    }
  }

  /**
   * MODE-AWARE subscription view (the exact node list the UI and ChainBuilder
   * consume):
   *   - STANDARD (or idle without a chain): ONLY the active subscription;
   *   - CHAINED (or idle with a chain configured): ONLY enabled subscriptions.
   * A disabled provider or a non-active standard provider must never leak
   * into the visible list.
   */
  getLoadedNodes(): Array<ProxyNode> {
    const subs: Subscriptions | null = this.subs;
    if (subs === null) {
      return [];
    }
    if (this.poolViewMode() === ProxyMode.CHAINED) {
      return subs.getEnabledLoadedNodes();
    }
    return subs.getActiveLoadedNodes();
  }

  getLoadedGroups(): Array<ProxyGroup> {
    const subs: Subscriptions | null = this.subs;
    if (subs === null) {
      return [];
    }
    if (this.poolViewMode() === ProxyMode.CHAINED) {
      return subs.getEnabledLoadedGroups();
    }
    return subs.getActiveLoadedGroups();
  }

  /**
   * Plain node the user explicitly tapped outside the normal chain pool, or
   * '' when none. The chain-injection builder reads this so every rebuild
   * keeps that node as a real 2-hop landing chain.
   */
  getPreferredChainNode(): string {
    return this.acceptsTransitNode(this.preferredChainNode) ? this.preferredChainNode : '';
  }

  /** Current pool view, resolving idle DIRECT from the saved chain config. */
  private poolViewMode(): ProxyMode {
    const chainConfigured: boolean = this.settings !== null
      ? this.settings.getCached().chainAdvanced.enabled : false;
    return resolvePoolViewMode(this.mode, chainConfigured);
  }

  /**
   * Subscription registry accessor (Phase 3 wiring): the shell shares the
   * manager's single Subscriptions instance so add/refresh/activate calls and
   * startCore() always see the same records and node cache.
   */
  getSubscriptions(): Subscriptions | null {
    return this.subs;
  }

  /**
   * Ensure libmihomo.so is dlopen'd before ANY NAPI call that needs it
   * (normalizeSubscription during subscription import, start during enable).
   * Idempotent: cheap after the first successful load.
   */
  ensureCoreLoaded(): boolean {
    if (MihomoCore.isAvailable()) {
      return true;
    }
    if (this.bundleCodeDir.length === 0 || this.filesDir.length === 0) {
      return false;
    }
    return MihomoCore.load(this.bundleCodeDir, this.filesDir).ok;
  }

  /**
   * Non-blocking variant used by the boot path: joins the process-wide
   * single-flight `MihomoCore.loadAsync()` promise instead of blocking the
   * ArkUI JS thread with a synchronous dlopen. A preload already in flight
   * from AbilityStage/AppCoordinator is shared, never duplicated.
   *
   * Public so AppCoordinator.initRuntimeBranch() can await the SAME in-flight
   * load (its old synchronous ensureCoreLoaded() would have blocked the main
   * JS thread on the native loader mutex while the worker still held it).
   *
   * Returns the structured load result, or null when the runtime paths were
   * never wired (the caller then fails closed exactly as before).
   */
  async ensureCoreLoadedAsync(): Promise<CoreLoadResult | null> {
    if (this.shutDown) {
      return null;
    }
    if (MihomoCore.isAvailable()) {
      const loaded: CoreLoadResult = { ok: true, path: '', version: '' };
      return loaded;
    }
    if (this.bundleCodeDir.length === 0 || this.filesDir.length === 0) {
      return null;
    }
    const startedAt: number = monotonicNowMs();
    try { return await MihomoCore.loadAsync(this.bundleCodeDir, this.filesDir); }
    finally { Wave3Telemetry.phase(2, monotonicNowMs() - startedAt); }
  }

  // --------------------------------------------------------------------------
  // core lifecycle internals
  // --------------------------------------------------------------------------

  /**
   * P1-UI-20: push the persisted chain policy into the sticky controller.
   * `consecutiveFailThreshold` is clamped 1..10 and `switchCooldownSeconds`
   * 30..3600 so a malformed/legacy value can neither disable anti-flap nor
   * freeze failover for a day.
   */
  applyChainPolicy(chain: ChainAdvancedConfig): void {
    const failThreshold: number = Number.isFinite(chain.consecutiveFailThreshold)
      ? Math.max(1, Math.min(10, Math.round(chain.consecutiveFailThreshold))) : 3;
    const cooldownSeconds: number = Number.isFinite(chain.switchCooldownSeconds)
      ? Math.max(30, Math.min(3600, Math.round(chain.switchCooldownSeconds))) : 120;
    this.stickyHealth.applyPolicyOverrides(failThreshold, cooldownSeconds);
  }

  /**
   * In-memory application of the auto schedule. Clamps both values, pushes
   * the cooldown + proactive gate into the sticky controller, and NEVER
   * touches the kernel. Callers decide whether to reschedule the heartbeat.
   */
  private applyAutoScheduleValues(probeIntervalSec: number, switchCooldownSec: number,
    autoSwitchEnabled: boolean, minGainMs: number = this.autoSwitchGainMs): void {
    this.autoSwitchGainMs = clampAutoGainMs(minGainMs);
    this.stickyHealth.setUpgradeThreshold(this.autoSwitchGainMs);
    this.autoProbeIntervalSec = clampAutoProbeIntervalSec(probeIntervalSec);
    this.autoSwitchCooldownSec = clampAutoSwitchCooldownSec(switchCooldownSec);
    this.autoSwitchEnabled = autoSwitchEnabled;
    this.stickyHealth.applyAutoSchedule(this.autoProbeIntervalSec, this.autoSwitchCooldownSec,
      this.autoSwitchEnabled);
  }

  setAutoSelectOnStart(enabled: boolean): void {
    this.autoSelectOnStart = enabled;
  }

  /** Current auto schedule as displayed by ProxyTabView. */
  getAutoSchedule(): AutoScheduleSnapshot {
    const schedule: AutoScheduleSnapshot = {
      probeIntervalSec: this.autoProbeIntervalSec,
      switchCooldownSec: this.autoSwitchCooldownSec,
      autoSwitchEnabled: this.autoSwitchEnabled,
      minGainMs: this.autoSwitchGainMs
    };
    return schedule;
  }

  /**
   * Persist + apply the user's auto schedule LIVE.
   *
   * Zero-disconnect guarantee: the running kernel is never restarted and no
   * connections are flushed. Only the foreground heartbeat timer is re-armed
   * (stop + start) so a new probe interval takes effect immediately; the
   * fixed-node switch suppresses automatic route changes.
   */
  async updateAutoSchedule(probeIntervalSec: number, switchCooldownSec: number,
    autoSwitchEnabled: boolean, minGainMs: number = this.autoSwitchGainMs): Promise<void> {
    const settings: ProxySettingsStore | null = this.settings;
    if (!settings) { throw new Error('自动切换尚未就绪'); }
    const probe: number = clampAutoProbeIntervalSec(probeIntervalSec);
    const cooldown: number = clampAutoSwitchCooldownSec(switchCooldownSec);
    const gain: number = clampAutoGainMs(minGainMs);
    const generation: number = this.lifecycleGeneration;
    await settings.saveAutoSchedule(probe, cooldown, autoSwitchEnabled, gain);
    if (settings !== this.settings) { return; }
    const cadenceChanged: boolean = this.autoProbeIntervalSec !== probe;
    this.applyAutoScheduleValues(probe, cooldown, autoSwitchEnabled, gain);
    if (generation === this.lifecycleGeneration && cadenceChanged && this.state === ProxyRuntimeState.RUNNING) {
      this.stopStickyHeartbeat();
      this.startStickyHeartbeat();
    }
  }

  /**
   * Build the live mihomo config from the pooled subscription data (+ chain
   * injection in chained mode) and atomically write it to disk.
   *
   * Shared by `startCore()` (boot / restart) and the silent timed pool refresh
   * (hot reload). In chained mode a missing usable injection is a HARD error
   * (`failClosedChained`): a user who requested chained routing must never be
   * silently downgraded to an unchained airport IP.
   */
  private async buildActiveConfig(applyModeFromSettings: boolean, candidate: boolean = false,
    standbyGeneration?: number): Promise<ActiveConfigResult> {
    const candidateRevision: number = this.selectionRevision;
    const buildGeneration: number = this.lifecycleGeneration;
    const stale = (): boolean => this.shutDown || this.poolTasksStopped || buildGeneration !== this.lifecycleGeneration ||
      (standbyGeneration !== undefined && (this.standbyStartStale(standbyGeneration) ||
        !this.appForeground || this.snapshot.networkTransitionPending === true));
    // Numeric-only sub-phase timing (iter38b): the boot log splits `config`
    // into inputs / chain / yaml / write so the remaining duplicate reads and
    // the real ConfigBuilder cost are visible without any PII.
    const timing: ConfigBuildTiming = emptyConfigBuildTiming();
    const fail = (error: string): ActiveConfigResult => {
      const result: ActiveConfigResult = {
        ok: false,
        error: error,
        configPath: '',
        exitGroup: '',
        mixedPort: DEFAULT_MIXED_PORT,
        controllerPort: DEFAULT_CONTROLLER_PORT,
        signature: '',
        digest: '',
        standardYamlDigest: '',
        preseededFallbackChains: [],
        timing: timing
      };
      return result;
    };
    const settings: ProxySettingsStore | null = this.settings;
    const subs: Subscriptions | null = this.subs;
    if (settings === null || subs === null) {
      return fail('runtime not wired');
    }
    const inputsStartedAt: number = Date.now();
    // Iteration 16B cold-boot trim: `enableInternal()` has JUST loaded the
    // complete snapshot and every save*() mutates `getCached()` in place, so
    // re-reading every preference here is pure duplicate I/O. One-shot: the
    // flag is cleared so restarts / timed refreshes reload as before.
    let snap: ProxySettingsSnapshot;
    if (this.settingsCacheFresh) {
      snap = settings.getCached();
      this.settingsCacheFresh = false;
    } else {
      snap = await settings.loadAll();
    }
    if (stale()) { return fail('config build canceled'); }
    // P1-UI-20: the user's chain policy (fail threshold / switch cooldown)
    // must actually reach the sticky controller on every config build.
    const effectiveMode: ProxyMode = resolveEffectiveProxyMode(snap.mode, snap.chainAdvanced.enabled,
      applyModeFromSettings, this.mode);
    if (candidate && effectiveMode !== this.mode) { return fail('mode change requires restart'); }
    if (!candidate && standbyGeneration === undefined) {
      this.applyChainPolicy(snap.chainAdvanced);
      this.applyAutoScheduleValues(snap.autoProbeIntervalSec, snap.autoSwitchCooldownSec,
        snap.autoSwitchEnabled, snap.autoSwitchGainMs);
      this.mode = effectiveMode;
      if (snap.chainAdvanced.enabled && snap.mode !== ProxyMode.CHAINED) {
        await settings.saveMode(ProxyMode.CHAINED);
        if (stale()) { return fail('config build canceled'); }
      }
    }
    let data: ParsedSubscriptionData | null = null;
    if (effectiveMode === ProxyMode.CHAINED) {
      data = await subs.getEnabledPooledData();
      timing.inputsMs = Date.now() - inputsStartedAt;
      const emptyError: string = chainedPoolStartError(subs.getEnabledSubscriptionIds().length);
      if (emptyError.length > 0) {
        // FAIL CLOSED with the exact user-facing Chinese error: never boot a
        // chained kernel with zero enabled airports.
        return fail(emptyError);
      }
      if (data === null || data.proxies.length === 0) {
        return fail('链式前置机场暂无可用的本地节点，请先刷新订阅');
      }
    } else {
      data = await subs.getActiveData();
      timing.inputsMs = Date.now() - inputsStartedAt;
      if (data === null || data.proxies.length === 0) {
        return fail('no local nodes; refresh a subscription first');
      }
    }
    if (stale()) { return fail('config build canceled'); }
    if (!candidate) { this.restoreValidatedPool(data.proxies, effectiveMode); }
    if (!candidate) { this.projectRememberedCachedRoute(data.proxies); }
    // Phase 1D chain injection (optional): resolve transit/landing YAML.
    //
    // Iter 44C audit of the `cfgChain` sub-phase (176-337 ms in v16): the cost
    // is the injected chain builder's HUKS/TEE decryption of the landing exit
    // secret plus the pure ChainBuilder YAML composition. Every settings read
    // inside that callback is already an O(1) memoized `loadAll()` cache hit
    // (see ProxySettingsStore), and the builder runs exactly ONCE per config
    // build — there is no redundant non-HUKS work to remove here. Caching the
    // decrypted injection in memory would extend plaintext-secret lifetime for
    // a marginal boot gain, so the HUKS path is deliberately left 100 %
    // intact: decrypt once, use it for this YAML, then let it go.
    const chainStartedAt: number = Date.now();
    let chain: ChainConfigInjection | null = null;
    if (this.chainInjectionBuilder !== null && effectiveMode === ProxyMode.CHAINED) {
      try {
        chain = await this.chainInjectionBuilder();
      } catch (err) {
        this.logWarn('chain builder failed: ' + this.errText(err));
        chain = null;
      }
    }
    timing.chainMs = Date.now() - chainStartedAt;
    if (stale()) { return fail('config build canceled'); }
    if (effectiveMode === ProxyMode.CHAINED && !isUsableChainInjection(chain)) {
      // FAIL CLOSED: never downgrade an enabled chained exit to plain 1-hop
      // airport nodes (that would expose the airport IP instead of the US
      // static residential landing exit).
      return fail('链式出口（' + this.chainLandingName() +
        '）未就绪，已阻止降级为普通直连节点');
    }
    // Persisted selections -> Map for the builder.
    const selections: Map<string, string> = new Map();
    for (let i = 0; i < snap.groupSelections.length; i++) {
      selections.set(snap.groupSelections[i].group, snap.groupSelections[i].node);
    }
    let ports: ListenerPair = { mixedPort: snap.mixedPort, controllerPort: snap.controllerPort };
    if (this.listenerPrefs !== null) {
      const selected: ListenerPair | null = await proxyListeners.forConfig(this.listenerPrefs, candidate);
      if (stale()) { return fail('config build canceled'); }
      if (selected === null) { return fail('本地端口检查失败，代理未启动'); }
      ports = selected;
    }
    const input: BuildConfigInput = {
      mixedPort: ports.mixedPort,
      controllerPort: ports.controllerPort,
      controllerSecret: this.secret,
      filesDir: this.filesDir,
      parsed: data,
      groupSelections: selections,
      mode: effectiveMode,
      chainInjection: chain !== undefined && chain !== null ? chain : undefined
    };
    const yamlStartedAt: number = Date.now();
    const yaml: string = ConfigBuilder.buildMihomoConfig(input);
    timing.yamlMs = Date.now() - yamlStartedAt;
    if (stale()) { return fail('config build canceled'); }
    const configPath: string = this.filesDir + ACTIVE_CONFIG_FILENAME;
    // Atomic replace: write the sibling .tmp file, close it, then rename over
    // the live config. A crash/freeze mid-write can therefore never leave a
    // truncated mihomo_active.yaml that the next start would parse.
    const yamlDigest: string = poolFingerprint(yaml);
    if (!candidate) {
      // The active file is manager-owned: activeYamlDigest is cleared whenever
      // the file is unlinked, so an equal digest safely skips the atomic write.
      const shouldWrite: boolean = this.activeYamlContent.length === 0 ||
        this.activeYamlDigest !== yamlDigest;
      if (shouldWrite) {
        const tmpPath: string = configPath + '.tmp';
        const writeStartedAt: number = Date.now();
        try {
          await this.writeYamlAtomically(tmpPath, configPath, yaml, false);
        } catch (err) {
          // Never leave a partial temp file behind for the next start to trip on.
          try {
            await fileIo.unlink(tmpPath);
          } catch (cleanupErr) {
            // Best effort: the temp file is inert if it cannot be removed.
          }
          timing.writeMs = Date.now() - writeStartedAt;
          return fail('config write failed: ' + this.errText(err));
        }
        timing.writeMs = Date.now() - writeStartedAt;
      } else {
        timing.writeMs = 0;
      }
    }
    // CHAINED fast-boot seed (iter32a): the strict landing chains the composer
    // just baked into `自动容灾优选`, validated all-or-nothing. Empty in
    // STANDARD mode or on any non-chain member, so `startCore()` then keeps
    // the live controller walk.
    const preseededFallbackChains: Array<string> = chain !== null &&
      effectiveMode === ProxyMode.CHAINED
      ? extractPreseededFallbackChains(chain.extraGroupsYaml, chain.primaryExitGroupName)
      : [];
    const signature: string = computePoolSignature(data.proxies);
    const result: ActiveConfigResult = {
      ok: true,
      configPath: configPath,
      exitGroup: chain !== null ? chain.primaryExitGroupName : STANDARD_EXIT_GROUP,
      mixedPort: ports.mixedPort,
      controllerPort: ports.controllerPort,
      signature: signature,
      digest: computeEffectiveConfigDigest(effectiveMode, signature, data),
      standardYamlDigest: effectiveMode === ProxyMode.STANDARD ? poolFingerprint(yaml) : '',
      preseededFallbackChains: preseededFallbackChains,
      timing: timing
    };
    if (candidate) {
      result.candidateYaml = yaml;
      result.candidateNodes = data.proxies;
      result.candidateSettings = snap;
      result.candidateRevision = candidateRevision;
    }
    return result;
  }

  /**
   * P1-PROXY-11: race `MihomoCore.start()` against a hard 20 s cap. A kernel
   * that never resolves (frozen worker, stuck parse) used to leave `busy`
   * latched forever; on timeout the kernel is stopped (the native bridge
   * cancels a pending start) and the caller fails closed.
   */
  private static async startKernelBounded(configPath: string): Promise<CoreOpResult> {
    let timer: number = -1;
    const timeoutPromise: Promise<CoreOpResult> = new Promise<CoreOpResult>(
      (resolve: (value: CoreOpResult) => void): void => {
        timer = setTimeout((): void => {
          resolve(KERNEL_START_TIMEOUT_RESULT);
          MihomoCore.cancelStart();
          // Request native teardown now, without extending the hard deadline.
          MihomoCore.stopAsync();
        }, KERNEL_START_TIMEOUT_MS);
      });
    try {
      return await Promise.race([MihomoCore.start(configPath), timeoutPromise]);
    } finally {
      if (timer !== -1) {
        clearTimeout(timer);
      }
    }
  }

  /**
   * Seed the boot topology map from the config just minted (iter32a): the
   * exit group delegates to `自动容灾优选`, whose members are the exact strict
   * landing chains the kernel will report. This lets the verified race start
   * probing without waiting for the live group walk. Defensive copy: the
   * caller's array is never mutated.
   */
  private static seededLiveGroups(exitGroup: string,
    chains: Array<string>): LiveGroupMembers {
    const members: LiveGroupMembers = { byGroup: new Map<string, Array<string>>() };
    if (exitGroup.length > 0 && exitGroup !== GROUP_FALLBACK) {
      members.byGroup.set(exitGroup, [GROUP_FALLBACK]);
    }
    members.byGroup.set(GROUP_FALLBACK, chains.slice());
    return members;
  }

  private async startCore(generation: number): Promise<EnableResult> {
    if (this.shutDown || generation !== this.lifecycleGeneration) {
      return { ok: false, error: 'start canceled' };
    }
    const watcherAtStart: number = this.watcherGeneration;
    const networkEpochAtStart: number = this.networkHandoffEpoch;
    const bootNetId: number = NetworkWatcher.currentNetId();
    const bootKey: string = NetworkWatcher.queryCurrentEnvironment().networkKey;
    const bootStartedAt: number = Date.now();
    if (this.standbyProbeActive && !this.standbyPromotionPending) {
      this.prepareStandbyPromotion();
    }
    // Gate-open telemetry anchor for THIS boot pass (see markFastGateOpen).
    this.bootStartedAtMs = bootStartedAt;
    this.fastGateOpenAtMs = -1;
    // A failed start must never leave a plan from an older kernel config
    // behind for the next verified race.
    this.bootPlanCache = null;
    // A warm-up from a previous boot cycle must never probe the new kernel.
    this.clearPostBootSilentWarmup();
    // D2-5: no verified pass has run yet in this boot cycle.
    this.lastAutoSelectHadCandidates = false;
    this.lastAutoSelectPlanFetchFailed = false;
    // Boot telemetry: a failed/absent verified pick reports slot0=0 and a
    // boot that never reaches the probe race reports probeWall=0.
    this.lastBootSlot0Hit = false;
    this.lastBootProbeWallMs = 0;
    // FRESH BOOT ROUTE RESET — BEFORE the config build, so EVERY failure path
    // (missing subscription, empty pool, unusable chain injection, kernel
    // load/start error) publishes ERROR without a stale activeNode / latency /
    // attribution from a pool that no longer exists. A restart after a
    // subscription switch / mode change replaces the whole config; keeping the
    // old route used to leak a vanished exit into the ERROR snapshot (e.g.
    // deleting the last subscription while RUNNING). The live walk / seeded
    // plan / verified race repopulate these fields on every successful boot.
    resetRouteProjection(this.snapshot);
    if (this.settings === null || this.subs === null) {
      return { ok: false, error: 'runtime not wired' };
    }
    // A fresh start just rebuilt the pool from disk, so the 30-minute silent
    // refresh clock starts NOW. Without this reset (0 -> now-last > 30 min)
    // the sticky heartbeat fired the timed refresh ~20 s after boot and its
    // kernel restart tore down a perfectly healthy proxy.
    this.lastTimedPoolRefreshAt = Date.now();
    // ASYNC SINGLE-FLIGHT LOAD (iter38b): the dlopen runs on a native worker
    // thread and is shared with any preload already in flight, so boot never
    // blocks the ArkUI main JS thread and never double-loads the kernel.
    const load: CoreLoadResult | null = await this.ensureCoreLoadedAsync();
    if (this.shutDown || generation !== this.lifecycleGeneration) {
      return { ok: false, error: 'start canceled' };
    }
    if (load === null || !load.ok) {
      if (this.standbyPromotionPending) { this.stopStandbyProbeKernel(); }
      const loadError: string = load !== null && load.error !== undefined
        ? load.error : 'runtime paths not wired';
      // Keep the native diagnostic in the redacted system log, but never put
      // dlopen text on the user-facing gate. The failure path remains closed.
      appLogger.error(TAG, 'kernel load failed: ' + loadError);
      const normalizedLoadError: string = loadError.toLowerCase();
      const userMessage: string = normalizedLoadError.indexOf('libmihomo_core.so') >= 0 ||
        normalizedLoadError.indexOf('dlopen') >= 0
        ? '当前设备未提供 mihomo 内核（x86_64 模拟器常见），无法开启代理'
        : '代理内核加载失败，已阻止联网，请重试';
      return this.failEnable(userMessage);
    }
    const configStartedAt: number = Date.now();
    const promoted: ActiveConfigResult | null = await this.promoteMatchingStandbyKernel(
      generation, networkEpochAtStart, bootNetId, bootKey);
    const reusedStandby: boolean = promoted !== null;
    const cfg: ActiveConfigResult = promoted !== null ? promoted : await this.buildActiveConfig(true);
    const configMs: number = Date.now() - configStartedAt;
    if (!cfg.ok) {
      return this.failEnable(cfg.error !== undefined ? cfg.error : 'config build failed');
    }
    if (generation !== this.lifecycleGeneration) {
      return { ok: false, error: 'start canceled' };
    }
    const configPath: string = cfg.configPath;
    const exitGroup: string = cfg.exitGroup;
    this.snapshot.state = ProxyRuntimeState.STARTING;
    this.snapshot.mode = this.mode;
    this.snapshot.activeGroup = exitGroup;
    this.snapshot.mixedPort = cfg.mixedPort;
    this.snapshot.controllerPort = cfg.controllerPort;
    // (The stale-route reset already ran at the TOP of this method, before the
    // config build, so a build failure cannot publish a vanished exit.)
    // FAIL-CLOSED FIRST (iter32a): point ArkWeb at 127.0.0.1:<mixedPort>
    // BEFORE the kernel starts. `applyProxyOverride` is browser-process IPC
    // and does NOT require mihomo to be accepting connections, so it overlaps
    // the whole YAML parse / kernel start and removes the entire apply
    // latency from the critical path. This is also STRONGER than the old
    // order: ArkWeb is locked to the local mixed port from the very first
    // millisecond of boot. A rejection still stops the kernel and fails
    // closed below with the exact same message.
    // applyTotal (iter38b): the FULL applyProxyOverride IPC latency, from
    // call to callback. The join below only measures the residual wait, so
    // the two numbers must never be conflated.
    const applyStartedAt: number = Date.now();
    let applyResolvedAt: number = -1;
    const webProxyPromise: Promise<void> = this.applyWebProxy(cfg.mixedPort).then(
      (): void => {
        applyResolvedAt = Date.now();
      });
    // The join below owns the error; this no-op catch only prevents an
    // unhandled rejection when the kernel-start path aborts first.
    webProxyPromise.catch((): void => {});
    const kernelStartedAt: number = Date.now();
    const kernelMonotonicAt: number = monotonicNowMs();
    // P0-1: a retry from ERROR (or any re-enable) may run while the PREVIOUS
    // kernel is still alive (a failed verification deliberately keeps it up so
    // nothing escapes directly). `MihomoStart` returns 0 WITHOUT calling
    // `ApplyConfig` when `running == true`, so the freshly rebuilt config
    // (new subscriptions / edited chain) would be silently ignored and the old
    // pool would keep routing. Stop the stale kernel first so the new YAML is
    // always applied. The caller already owns generation/busy.
    if (!reusedStandby) {
      const staleStatus: CoreStatusResult = await MihomoCore.statusAsync();
      if (this.shutDown || generation !== this.lifecycleGeneration) {
        return { ok: false, error: 'start canceled' };
      }
      if (staleStatus.ok && staleStatus.running === 1) {
        this.logInfo('startCore: stopping stale live kernel before applying the rebuilt config');
        const stopped: CoreOpResult = await MihomoCore.stopAsync();
        if (this.shutDown || generation !== this.lifecycleGeneration) {
          return { ok: false, error: 'start canceled' };
        }
        if (!stopped.ok) {
          return this.failEnable('cannot stop previous kernel instance');
        }
      }
    }
    let started: CoreOpResult = reusedStandby
      ? { ok: true } : await ProxyManagerImpl.startKernelBounded(configPath);
    if (generation !== this.lifecycleGeneration) { return { ok: false, error: 'start canceled' }; }
    if (!started.ok) {
      const firstError: string = started.lastError !== undefined ? started.lastError
        : (started.error !== undefined ? started.error : 'unknown');
      if (isPortConflictError(firstError)) {
        // A previous kernel instance (or a sibling process) still owns the
        // mixed/controller port: stop, give the OS a beat to release the
        // socket, then retry ONCE cleanly before reporting failure.
        this.logWarn('kernel start hit a port conflict; retrying once: ' + firstError);
        await MihomoCore.stopAsync();
        await ProxyManagerImpl.sleep(PORT_CONFLICT_RETRY_MS);
        if (generation !== this.lifecycleGeneration) {
          return { ok: false, error: 'start canceled' };
        }
        started = await ProxyManagerImpl.startKernelBounded(configPath);
        if (generation !== this.lifecycleGeneration) {
          return { ok: false, error: 'start canceled' };
        }
      }
      if (!started.ok) {
        if (started !== KERNEL_START_TIMEOUT_RESULT) {
          await MihomoCore.stopAsync();
        }
        if (this.shutDown || generation !== this.lifecycleGeneration) {
          return { ok: false, error: 'start canceled' };
        }
        return this.failEnable('kernel start failed: ' +
          (started.lastError !== undefined ? started.lastError
            : (started.error !== undefined ? started.error : 'unknown')));
      }
    }
    const kernelMs: number = Date.now() - kernelStartedAt;
    Wave3Telemetry.phase(3, monotonicNowMs() - kernelMonotonicAt);
    // Bounded readiness probe: count + total-time double bound.
    const readyStartedAt: number = Date.now();
    const ready: boolean = reusedStandby || await this.waitForControllerReady((): boolean =>
      !this.shutDown && generation === this.lifecycleGeneration);
    if (this.shutDown || generation !== this.lifecycleGeneration) { return { ok: false, error: 'start canceled' }; }
    if (!ready) {
      await MihomoCore.stopAsync();
      if (this.shutDown || generation !== this.lifecycleGeneration) {
        return { ok: false, error: 'start canceled' };
      }
      return this.failEnable('controller not ready; retry');
    }
    if (this.listenerPrefs !== null) {
      proxyListeners.confirm(this.listenerPrefs, { mixedPort: cfg.mixedPort, controllerPort: cfg.controllerPort });
    }
    const readyMs: number = Date.now() - readyStartedAt;
    // Fail-closed default: the exit is NOT verified yet. Keep the gate shut
    // from here until an exit probe actually succeeds.
    this.snapshot.verifiedExitReady = false;
    this.snapshot.gateReason = '正在验证出口节点…';
    // CHAINED fast-boot seed (iter32a): the config we JUST wrote carries the
    // exact `自动容灾优选` member list and the exit group's `[自动容灾优选]`
    // delegation, so seed the live topology from it and skip 2-3 serial
    // localhost `GET /proxies/<group>` round-trips before the first probe.
    // The seed is all-or-nothing (strict 2-hop landing chains only); STANDARD
    // mode or an empty seed keeps the live controller walk.
    const seededGroups: LiveGroupMembers | null =
      this.mode === ProxyMode.CHAINED && cfg.preseededFallbackChains.length > 0
        ? ProxyManagerImpl.seededLiveGroups(exitGroup, cfg.preseededFallbackChains)
        : null;
    let liveGroupsPromise: Promise<LiveGroupMembers> | null = null;
    if (seededGroups === null) {
      const liveWalk: Promise<LiveGroupMembers> = this.syncLiveActiveSelection(exitGroup);
      liveWalk.catch((): void => {});
      liveGroupsPromise = liveWalk;
    }
    // Join the web-proxy apply (normally finished long ago, while the kernel
    // was parsing YAML). A rejection keeps the exact fail-closed handling.
    const webProxyJoinStartedAt: number = Date.now();
    try {
      await webProxyPromise;
    } catch (err) {
      if (this.shutDown || generation !== this.lifecycleGeneration) {
        return { ok: false, error: 'start canceled' };
      }
      await MihomoCore.stopAsync();
      if (this.shutDown || generation !== this.lifecycleGeneration) {
        return { ok: false, error: 'start canceled' };
      }
      return this.failEnable('apply web proxy failed: ' + this.errText(err));
    }
    // Critical-path cost of the web proxy: the time this boot still had to
    // WAIT for it after the kernel became ready (usually ~0 ms). applyTotal
    // above is the full IPC duration; applyJoin below is only this residual.
    const webProxyMs: number = Date.now() - webProxyJoinStartedAt;
    const applyTotalMs: number = applyResolvedAt >= 0
      ? applyResolvedAt - applyStartedAt : -1;
    if (generation !== this.lifecycleGeneration) {
      await this.removeWebProxy();
      return { ok: false, error: 'start canceled' };
    }
    // Resolve the LIVE leaf selection from mihomo (group -> now -> ... -> leaf)
    // so snapshot.activeNode / attribution are never empty after a clean boot.
    // In the preseeded chained path the verified race itself publishes the
    // authoritative leaf moments later, so the walk is skipped entirely.
    let liveGroups: LiveGroupMembers;
    if (seededGroups !== null) {
      liveGroups = seededGroups;
    } else if (liveGroupsPromise !== null) {
      liveGroups = await liveGroupsPromise;
    } else {
      liveGroups = { byGroup: new Map<string, Array<string>>() };
    }
    if (generation !== this.lifecycleGeneration) {
      await this.removeWebProxy();
      return { ok: false, error: 'start canceled' };
    }
    // Register the live topology + observed active route with the sticky
    // controller and start the mobile heartbeat (dual-URL, 3-round anti-flap).
    try {
      await this.prepareStickyRuntime(liveGroups);
    } catch (err) {
      this.logWarn('sticky runtime prep failed: ' + this.errText(err));
    }
    if (generation !== this.lifecycleGeneration) {
      this.stopStickyHeartbeat();
      await this.removeWebProxy();
      return { ok: false, error: 'start canceled' };
    }
    if (watcherAtStart !== this.watcherGeneration) {
      this.stopStickyHeartbeat();
      return { ok: false, superseded: true };
    }
    this.snapshot.state = ProxyRuntimeState.RUNNING;
    // The runtime must be RUNNING for probeDelay()/auto-select to issue
    // controller probes. This does NOT open the ArkWeb gate: `verifiedExitReady`
    // is still false, so computeProxyGateView keeps it shut.
    this.state = ProxyRuntimeState.RUNNING;
    this.snapshot.mode = this.mode;
    // VERIFY the exit BEFORE reporting success. `applyWebProxy` already points
    // ArkWeb at 127.0.0.1:<mixedPort>, so even the failure path below can never
    // leak a direct connection.
    //
    // Overlap the remembered route's web proof with the controller RTT race.
    // A different winner needs its own proof before ArkWeb can use the route.
    const verifyStartedAt: number = Date.now();
    // A background start can outlive an entire cellular interval. Never
    // capture a replacement bearer in a fallback belonging to this boot.
    const currentBoot = (): boolean => generation === this.lifecycleGeneration && !this.poolTasksStopped &&
      watcherAtStart === this.watcherGeneration &&
      (!this.watcherStarted || (this.networkObservationSettled &&
        this.sameNetwork(networkEpochAtStart, bootNetId, bootKey)));
    const yieldBoot = (): EnableResult => {
      if (generation === this.lifecycleGeneration && !this.poolTasksStopped && this.watcherStarted &&
        watcherAtStart === this.watcherGeneration && this.snapshot.networkTransitionPending === true) {
        this.snapshot.verifiedExitReady = false;
        this.pendingAutomationEval = true;
        this.recordAppliedPool(cfg);
        this.publish(ProxyRuntimeState.RUNNING);
        this.logInfo('handoff boot superseded');
      }
      return { ok: false, superseded: true };
    };
    if (!currentBoot()) { return yieldBoot(); }
    const optimisticGate: boolean = this.openOptimisticCachedRoute(networkEpochAtStart, bootNetId, bootKey);
    const fastGate: boolean = optimisticGate || (this.autoSelectOnStart
      ? await this.tryPipelinedRememberedBoot(generation) : false);
    if (optimisticGate) {
      this.verifyOptimisticCachedRouteInBackground(generation, networkEpochAtStart, bootNetId, bootKey);
    }
    if (!currentBoot()) { return yieldBoot(); }
    let verifyMs: number = Date.now() - verifyStartedAt;
    let verified: boolean = fastGate;
    if (!fastGate) {
      if (!this.autoSelectOnStart) {
        verified = await this.verifyRememberedBootOnly(generation);
      } else {
      verified = await this.verifyAndSelectInitialExit(generation);
      }
      if (!currentBoot()) { return yieldBoot(); }
      verifyMs = Date.now() - verifyStartedAt;
    }
    // P2-18: the pending idle-tap preference is one-shot. The config build
    // above minted it into this boot's strict 2-hop pool and the verified
    // race honoured it; clear it so a historical tap can never keep pinning
    // an extra slot into every future build.
    if (verified && generation === this.lifecycleGeneration && this.sameNetwork(networkEpochAtStart, bootNetId, bootKey)) {
      const fastSource: string = this.snapshot.networkTransitionPending ? 'handoff' : 'remembered';
      this.markFastGateOpen(fastGate ? fastSource : 'verified');
    }
    await this.consumePendingPreferredNode();
    if (!currentBoot()) { return yieldBoot(); }
    // Single-line boot telemetry: phase durations, the config sub-phases, the
    // full applyProxyOverride latency vs its residual join wait, and the
    // numeric slot-0/probe-wall/gate-open markers only (no node names, URLs
    // or secrets), so a slow boot can be diagnosed from one log line and v8
    // benchmarks prove the head start. `probeWall` exposes the REAL 2-hop dial
    // cost that mihomo's `unified-delay` under-reports (~300 ms reported vs
    // 1.45-2.20 s real). `fastGate=1` marks a completed pipelined comparison.
    // `fastGateOpen` is the boot-relative gate-release moment; the immediate
    // `fastGateOpen at=…` line was logged at that instant, BEFORE the
    // gate-carrying publish — this line is emitted later and must never be
    // used as the navigation-release timestamp.
    const bootSample: BootTimingSample = {
      configMs: configMs,
      kernelMs: kernelMs,
      readyMs: readyMs,
      applyJoinMs: webProxyMs,
      applyTotalMs: applyTotalMs,
      verifyMs: verifyMs,
      probeWallMs: this.lastBootProbeWallMs,
      fastGate: fastGate,
      totalMs: Date.now() - bootStartedAt,
      slot0: this.lastBootSlot0Hit,
      cfgInputsMs: cfg.timing.inputsMs,
      cfgChainMs: cfg.timing.chainMs,
      cfgYamlMs: cfg.timing.yamlMs,
      cfgWriteMs: cfg.timing.writeMs,
      fastGateOpenMs: this.fastGateOpenAtMs
    };
    this.logInfo(formatBootTiming(bootSample));
    if (generation !== this.lifecycleGeneration) {
      return { ok: false, error: 'start canceled' };
    }
    if (verified) {
      this.recordAppliedPool(cfg);
      // Immediate gate-open marker, right BEFORE the fail-closed state
      // transition the next publish carries to snapshot listeners. Guarded so
      // a pipelined boot logs only its FIRST (fast-gate) open.
      this.snapshot.verifiedExitReady = this.sameNetwork(networkEpochAtStart, bootNetId, bootKey) &&
          this.networkObservationSettled && bootNetId > 0;
        if (this.snapshot.verifiedExitReady) {
          this.verifiedNetworkEpoch = networkEpochAtStart;
          this.approvedNetworkKey = bootKey;
          this.snapshot.approvedDirectNetworkId = bootNetId;
        }
        if (this.snapshot.networkTransitionPending === true) { this.pendingAutomationEval = true; }
      this.snapshot.gateReason = '';
      this.clearSelectionErrors();
      if (!fastGate && this.appForeground) {
        // Cold start validates one remembered route; full-pool probing belongs
        // to the explicit user speed-test flow only.
      }
      return { ok: true };
    }
    // Every candidate failed: stay fail-closed (kernel + web proxy still up so
    // nothing escapes directly), but report ERROR so the gate shows an error.
    // The heartbeat was armed by prepareStickyRuntime() for this boot; stop it
    // so an ERROR runtime never leaves a timer cycling forever (stickyTick()
    // short-circuits on state !== RUNNING, so it could never recover anyway —
    // the next enable/restart re-arms it).
    this.stopStickyHeartbeat();
    this.clearPostBootSilentWarmup();
    this.clearPostBootPoolReplenish();
    this.snapshot.gateReason = '代理节点/链式出口测速均不可用，已阻止直连防泄露';
    this.lastError = this.snapshot.gateReason;
    this.snapshot.lastError = this.snapshot.gateReason;
    this.blockNetworkTransition();
    this.publish(ProxyRuntimeState.ERROR);
    this.logError(this.snapshot.gateReason);
    return { ok: false, error: this.snapshot.gateReason };
  }

  private async verifyRememberedBootOnly(generation: number): Promise<boolean> {
    const plan: AutoSelectPlan = this.bootPlanCache !== null ? this.bootPlanCache : await this.buildAutoSelectPlan();
    this.bootPlanCache = null;
    if (generation !== this.lifecycleGeneration || this.state !== ProxyRuntimeState.RUNNING ||
      plan.targetGroup.length === 0) { return false; }
    const preferred: string = this.mode === ProxyMode.CHAINED
      ? this.preferredBootChainName(plan) : this.preferredBootPlainNode(plan);
    const selected: string = preferred.length > 0 ? preferred : this.resolveFixedBootNode(plan);
    if (selected.length === 0) { return false; }
    const epoch: number = this.networkHandoffEpoch;
    const id: number = NetworkWatcher.currentNetId();
    const delay: number = await this.probeDelay(selected, PRIMARY_PROBE_URL, STARTUP_PROBE_TIMEOUT_MS,
      false, undefined, ProbePriority.ACTIVE);
    if (!validLatency(delay) || !this.routeCurrent(generation, epoch, id)) { return false; }
    const verified: number = await this.selectVerifiedRoute(plan.targetGroup, selected, generation, epoch, id);
    if (verified <= 0 || !this.routeCurrent(generation, epoch, id)) { return false; }
    this.stickyTargetGroup = plan.targetGroup;
    this.updateActiveSnapshot(selected, verified);
    this.stickyHealth.observeActive(selected, this.tierForName(selected));
    this.recordMeasuredDelay(selected, verified);
    this.persistStickyState(true);
    return true;
  }

  /**
   * Post-boot self-heal (iter32a): once the verified chained gate is OPEN,
   * schedule ONE non-blocking dead-slot check.
   *
   * The boot race screens the 60-slot pool and routinely confirms some slots
   * dead; replenishing them DURING boot would compete with the exit-verification
   * probes, so it waits POST_BOOT_POOL_REPLENISH_DELAY_MS and then runs the
   * existing `replenishDepletedChainedPool()` — single-flight, 15 s cooldown,
   * zero-disconnect hot reload, and a no-op unless the pool is genuinely
   * depleted. Generation/state-guarded: a disable, restart, mode change or
   * failed runtime cancels the pending check instead of rebuilding a config
   * for a kernel that no longer exists.
   */
  private schedulePostBootPoolReplenish(generation: number): void {
    if (this.shutDown || this.poolTasksStopped || generation !== this.lifecycleGeneration ||
      this.state !== ProxyRuntimeState.RUNNING) {
      return;
    }
    if (this.mode !== ProxyMode.CHAINED) {
      return;
    }
    if (!this.appForeground) {
      this.clearPostBootPoolReplenish();
      return;
    }
    this.clearPostBootPoolReplenish();
    this.postBootReplenishTimerId = setTimeout((): void => {
      this.postBootReplenishTimerId = -1;
      if (this.shutDown || this.poolTasksStopped || generation !== this.lifecycleGeneration ||
        this.state !== ProxyRuntimeState.RUNNING || this.mode !== ProxyMode.CHAINED) {
        return;
      }
      this.replenishDepletedChainedPool().catch((err: Object): void => {
        this.logWarn('post-boot pool replenish failed: ' + this.errText(err));
      });
    }, POST_BOOT_POOL_REPLENISH_DELAY_MS);
  }

  /** Cancel a pending post-boot self-heal (teardown / a newer boot owns it). */
  private clearPostBootPoolReplenish(): void {
    if (this.postBootReplenishTimerId !== -1) {
      clearTimeout(this.postBootReplenishTimerId);
      this.postBootReplenishTimerId = -1;
    }
  }

  /**
   * Gentle STAGGERED post-boot warm-up (iter51).
   *
   * The verified boot race opens the ArkWeb gate as soon as ONE route is
   * proven, which routinely leaves the rest of the pool unprobed. Once the
   * gate is open and the first page load has its TLS handshake, a few
   * low-concurrency 204 passes fill missing pool measurements (bounded probes per
   * pass, one in background, 2.5 s apart). The bounded budget includes retry
   * headroom for the missing nodes, and stops at the alive floor or exhaustion.
   */
  private schedulePostBootSilentWarmup(generation: number): void {
    if (this.shutDown || this.poolTasksStopped || generation !== this.lifecycleGeneration ||
      this.state !== ProxyRuntimeState.RUNNING || !this.autoSilentScreenEnabled) {
      return;
    }
    if (this.mode !== ProxyMode.CHAINED && this.mode !== ProxyMode.STANDARD) {
      return;
    }
    this.clearPostBootSilentWarmup();
    this.postBootWarmupPass = 0;
    const target: number = this.resolveSilentScreenTarget();
    const alive: number = this.getLiveAliveNodeCount();
    if (!isSilentScreenBelowThreshold(alive, target)) {
      return;
    }
    this.postBootWarmupPassLimit = Math.max(POST_BOOT_SILENT_WARMUP_MAX_PASSES,
      Math.min(DEFAULT_CANDIDATE_POOL_SIZE, (target - alive) * 2));
    this.armPostBootSilentWarmup(generation, POST_BOOT_SILENT_WARMUP_DELAY_MS);
  }

  /** Arm the next staggered warm-up pass (generation/state guarded). */
  private armPostBootSilentWarmup(generation: number, delayMs: number): void {
    if (this.shutDown || this.poolTasksStopped || generation !== this.lifecycleGeneration ||
      this.state !== ProxyRuntimeState.RUNNING) { return; }
    if (!this.appForeground) { return; }
    const effectiveDelayMs: number = delayMs;
    this.postBootWarmupTimerId = setTimeout((): void => {
      this.postBootWarmupTimerId = -1;
      if (this.shutDown || this.poolTasksStopped || generation !== this.lifecycleGeneration ||
        this.state !== ProxyRuntimeState.RUNNING) {
        return;
      }
      this.maybeRunSilentPoolScreen('post-boot').then((probes: number): void => {
        if (this.shutDown || this.poolTasksStopped || !this.autoSilentScreenEnabled || generation !== this.lifecycleGeneration ||
          this.state !== ProxyRuntimeState.RUNNING || this.postBootWarmupTimerId !== -1) {
          return;
        }
        this.postBootWarmupPass++;
        if (this.postBootWarmupPass >= this.postBootWarmupPassLimit ||
          (probes === 0 && this.silentScreenCycleDoneAt > 0)) {
          return;
        }
        if (!isSilentScreenBelowThreshold(this.getLiveAliveNodeCount(),
          this.resolveSilentScreenTarget())) {
          return;
        }
        this.armPostBootSilentWarmup(generation, POST_BOOT_SILENT_WARMUP_INTERVAL_MS);
      }).catch((err: Object): void => {
        this.logWarn('post-boot silent warm-up failed: ' + this.errText(err));
      });
    }, effectiveDelayMs);
  }

  /** Cancel a pending staggered warm-up (disable / restart / teardown). */
  private clearPostBootSilentWarmup(): void {
    if (this.postBootWarmupTimerId !== -1) {
      clearTimeout(this.postBootWarmupTimerId);
      this.postBootWarmupTimerId = -1;
    }
    this.postBootWarmupPass = 0;
    this.postBootWarmupPassLimit = POST_BOOT_SILENT_WARMUP_MAX_PASSES;
  }

  /** Serialize YAML disk writes off the caller's synchronous path. */
  private async writeYamlAtomically(tempPath: string, path: string, yaml: string,
    candidate: boolean): Promise<void> {
    const write: Promise<void> = this.yamlWriteTail.then(async (): Promise<void> => {
      const previous: string = candidate ? this.candidateYamlContent : this.activeYamlContent;
      if (previous === yaml) { return; }
      const file: fileIo.File = await fileIo.open(tempPath,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      try {
        await fileIo.write(file.fd, yaml);
      } finally {
        await fileIo.close(file.fd);
      }
      await fileIo.rename(tempPath, path);
      if (candidate) { this.candidateYamlContent = yaml; }
      else {
        this.activeYamlContent = yaml;
        this.activeYamlDigest = poolFingerprint(yaml);
      }
    });
    this.yamlWriteTail = write.then((): void => {}, (): void => {});
    await write;
  }

  /** Candidate was consumed by hot reload; retain only the committed YAML. */
  private async renameYamlCandidate(candidate: string, active: string): Promise<void> {
    const rename: Promise<void> = this.yamlWriteTail.then(async (): Promise<void> => {
      await fileIo.rename(candidate, active);
      this.activeYamlContent = this.candidateYamlContent;
      this.activeYamlDigest = poolFingerprint(this.activeYamlContent);
      this.candidateYamlContent = '';
    });
    this.yamlWriteTail = rename.then((): void => {}, (): void => {});
    await rename;
  }

  /**
   * Boot probes compare live samples across both regions under a shared
   * wall-clock budget. The winner must pass a separate web-route proof.
   *
   * Iteration 24E: ONE transient first-attempt failure (a cold-boot 504 on
   * the chained-exit group probe, a probe-wave timeout, or a rejected PUT)
   * gets exactly ONE bounded re-probe after a short backoff. The retry
   * re-builds the auto-select plan from the live groups, so a transient
   * group-fetch error recovers too. If the retry ALSO fails — or the device
   * is offline — the result stays false: `startCore()` keeps
   * `verifiedExitReady = false`, publishes ERROR, and the ArkWeb gate stays
   * shut (never direct, never a plain 1-hop node in chained mode).
   */
  private async verifyAndSelectInitialExit(generation: number): Promise<boolean> {
    const epoch: number = this.networkHandoffEpoch;
    const id: number = NetworkWatcher.currentNetId();
    const current = (): boolean => this.routeCurrent(generation, epoch, id) &&
      (!this.watcherStarted || this.networkObservationSettled);
    if (!current()) { return false; }
    // Defaults come from `fastBootRaceConfig(true)` (the same pure contract
    // pinned by ProxyGatePolicy.test.ets).
    if (this.snapshot.networkTransitionPending && this.snapshot.activeNode.length > 0) {
      const group: string = this.stickyTargetGroup.length > 0 ? this.stickyTargetGroup : this.snapshot.activeGroup;
      const delay: number = await this.writeRoute(group, this.snapshot.activeNode, generation, epoch, id);
      if (!current()) { return false; }
      if (delay > 0) {
        // This is a web-route proof. The next controller probe supplies the comparable RTT.
        this.updateActiveSnapshot(this.snapshot.activeNode, 0);
        this.clearSelectionErrors();
        return true;
      }
    }
    let verified: boolean = await this.runAutoSelectInternal(true, generation);
    let attempt: number = 0;
    // D2-5: the retry is only justified when the failed pass actually had
    // something to probe. An empty/invalid candidate pool is permanent
    // misconfiguration, so `hasActiveExitCandidates()` is false and the gate
    // fails closed without wasting the bounded retry budget.
    const transient: boolean = this.hasActiveExitCandidates();
    // The pure policy decides EVERY re-probe: at most ONE, never offline and
    // never after a non-transient failure. A cancelled lifecycle exits the
    // loop too, so a stale retry can never outlive its boot.
    while (!verified && current() &&
      shouldRetryColdBootVerification(attempt, COLD_BOOT_VERIFY_MAX_RETRIES,
        transient, this.isNetworkOffline())) {
      attempt++;
      this.logWarn('cold-boot exit verification failed; bounded retry ' +
        attempt.toString() + '/' + COLD_BOOT_VERIFY_MAX_RETRIES.toString());
      await ProxyManagerImpl.sleep(COLD_BOOT_VERIFY_RETRY_BACKOFF_MS);
      if (!current()) { return false; }
      // The retry re-fetches the live groups (`buildAutoSelectPlan`) and races
      // them again inside a bounded wall-clock cap that still fits a FULL
      // 2-hop probe (backoff + retry <= 5.75 s).
      const boot: FastBootRaceConfig = fastBootRaceConfig(true);
      verified = await this.runAutoSelectInternal(true, generation, boot.concurrency,
        boot.probeTimeoutMs, boot.targetSuccesses, boot.graceAfterFirstMs,
        boot.firstWaveSize, COLD_BOOT_VERIFY_RETRY_BUDGET_MS);
    }
    // Both the initial attempt and the single bounded retry failed: the
    // caller keeps `verifiedExitReady = false` and publishes ERROR — the gate
    // never opens, never falls back to direct traffic, never to plain 1-hop.
    return verified && current();
  }

  /**
   * Select and freshly probe the remembered route before opening the gate.
   * Cached history orders this attempt; it never certifies a live route. A
   * missing, user-overridden or failed route falls through to the full race.
   * Compare fresh controller delays while proving the remembered web route.
   */
  private async tryPipelinedRememberedBoot(generation: number): Promise<boolean> {
    // A settled handoff may reuse the candidate name only. writeRoute still
    // checks both selections around a fresh web request on the new network.
    // An existing live route is handled by verifyAndSelectInitialExit.
    if (this.snapshot.networkTransitionPending === true &&
      (!this.networkObservationSettled || this.snapshot.activeNode.length > 0)) {
      return false;
    }
    // Reuse the plan `prepareStickyRuntime()` just built (zero duplicate
    // controller reads). A null cache (its build failed) is rebuilt here so
    // the decision still sees the live pool; either way the cache is kept so
    // the background race never re-fetches the same group documents.
    let plan: AutoSelectPlan;
    if (this.bootPlanCache !== null) {
      plan = this.bootPlanCache;
    } else {
      plan = await this.buildAutoSelectPlan();
    }
    this.bootPlanCache = plan;
    if (generation !== this.lifecycleGeneration ||
      this.state !== ProxyRuntimeState.RUNNING) {
      return false;
    }
    // P2-18: an explicit user preference (an idle node tap or an ERROR-tap
    // recovery) must be honoured by the VERIFIED race below, never skipped in
    // favour of the remembered route: the gate may only open on the route the
    // user actually asked for, after a fresh probe.
    const pendingPreferred: string = this.mode === ProxyMode.CHAINED
      ? this.preferredBootChainName(plan)
      : this.preferredBootPlainNode(plan);
    if (pendingPreferred.length > 0) {
      return false;
    }
    if (plan.targetGroup.length === 0) {
      return false;
    }
    const remembered: string = resolveLastGoodInPool(
      this.stickyHealth.getLastGoodNode(), plan.candidates);
    if (this.snapshot.networkTransitionPending === true && this.autoSwitchEnabled &&
      plan.candidates.length > 1) {
      const networkKey: string = NetworkWatcher.queryCurrentEnvironment().networkKey;
      const bearerChanged: boolean = this.rememberedRouteBearerChanged(networkKey);
      // A failed fast proof returns false to startCore(), which then runs the
      // full cold-boot race and its bounded retry. Keep that orchestration at
      // the caller so this helper cannot accidentally certify a partial race.
      const handoffVerified: boolean = await this.tryHandoffPlan(plan, remembered, generation, bearerChanged);
      if (handoffVerified) { return true; }
      return false;
    }
    // The kernel answered `/version` above and `webProxyPromise` resolved
    // before this call, so both hard preconditions are true by construction.
    if (!canUsePipelinedRememberedBoot(this.mode, remembered, plan.candidates,
      true, true)) {
      return false;
    }
    const epoch: number = this.networkHandoffEpoch;
    const netId: number = NetworkWatcher.currentNetId();
    const started: number = Date.now();
    // Cold start performs exactly one remembered-route live proof. Cached RTTs
    // remain available for display/order but never certify the fail-closed gate.
    const current = (): boolean => this.routeCurrent(generation, epoch, netId) &&
      this.networkObservationSettled;
    const proofTimeoutMs: number = this.mode === ProxyMode.CHAINED
      ? REMEMBERED_BOOT_CHAINED_PROBE_TIMEOUT_MS : REMEMBERED_BOOT_PROBE_TIMEOUT_MS;
    const delay: number = await this.selectVerifiedRoute(plan.targetGroup, remembered, generation, epoch, netId,
      proofTimeoutMs);
    const wallMs: number = Date.now() - started;
    this.lastBootProbeWallMs += Math.max(0, wallMs);
    if (!this.routeCurrent(generation, epoch, netId) || !this.networkObservationSettled ||
      !isPipelinedSlot0Healthy(delay, wallMs)) {
      // A failed remembered proof falls through to the bounded fail-closed race.
      return false;
    }
    this.stickyHealth.observeActive(remembered, this.tierForName(remembered));
    this.updateActiveSnapshot(remembered, 0);
    this.clearSelectionErrors();
    this.stickyTargetGroup = plan.targetGroup;
    this.lastBootSlot0Hit = true;
    this.bootPlanCache = null;
    this.persistStickyState(true);
    return true;
  }

  /**
   * A settled handoff needs one fresh end-to-end proof before web traffic
   * resumes. History and controller RTTs only choose which route to prove.
   * Keep the normal comparison policy for manual selection and cold launch.
   */
  private async tryHandoffPlan(plan: AutoSelectPlan, remembered: string, generation: number,
    bearerChanged: boolean = false): Promise<boolean> {
    const epoch: number = this.networkHandoffEpoch;
    const netId: number = NetworkWatcher.currentNetId();
    const key: string = NetworkWatcher.queryCurrentEnvironment().networkKey;
    const revision: number = this.manualSelectionRevision;
    const mode: ProxyMode = this.mode;
    let closed: boolean = false;
    const current = (): boolean => !closed && this.routeCurrent(generation, epoch, netId) &&
      this.networkObservationSettled && this.snapshot.networkTransitionPending === true &&
      this.snapshot.verifiedExitReady !== true && this.manualSelectionRevision === revision &&
      this.mode === mode && this.autoSwitchEnabled && NetworkWatcher.queryCurrentEnvironment().networkKey === key;
    if (!current() || mode === ProxyMode.DIRECT || plan.targetGroup.length === 0) { return false; }
    const order: Array<string> = this.raceOrder(plan.candidates, remembered, true)
      .filter((name: string): boolean => this.stickyHealth.eligible(name))
      .slice(0, STARTUP_PROBE_CONCURRENCY)
      .filter((name: string): boolean => canUsePipelinedRememberedBoot(mode, name, plan.candidates, true, true));
    if (order.length === 0) { return false; }
    const primary: string = order[0];
    const reserve: Array<string> = order.slice(1, 1 + HANDOFF_RESERVE_MAX_PROBES);
    const sampled: Array<string> = [primary];
    const started: number = Date.now();
    const handoffProbeWindow: number = bearerChanged ? STARTUP_PROBE_TIMEOUT_MS
      : REMEMBERED_BOOT_PROBE_TIMEOUT_MS;
    const handoffWallLimit: number = bearerChanged
      ? STARTUP_PROBE_TIMEOUT_MS : PIPELINED_SLOT0_MAX_WALL_MS;
    const readyTimeoutMs: number = mode === ProxyMode.CHAINED
      ? REMEMBERED_BOOT_CHAINED_PROBE_TIMEOUT_MS : REMEMBERED_BOOT_PROBE_TIMEOUT_MS;
    const deadline: HandoffProofDeadline = new HandoffProofDeadline(started,
      readyTimeoutMs, handoffWallLimit);
    // Only this handoff owns these read-only /delay calls. A successful
    // proof must not leave the other probes competing with the first page.
    const reservesInFlight: Set<() => void> = new Set<() => void>();
    const releaseReserves = (): void => {
      reservesInFlight.forEach((cancel: () => void): void => { cancel(); });
      reservesInFlight.clear();
    };
    let readyMs: number = -1;
    let reserveFailedFast: boolean = false;
    let comparison: Promise<Array<RouteSample>> | null = null;
    const startReserve = (): Promise<Array<RouteSample>> => {
      if (comparison === null) {
        const group: Array<string> = this.appForeground ? reserve : reserve.slice(0, HIDDEN_HANDOFF_PROBES);
        const elapsed: number = Math.max(0, Date.now() - started);
        const reserveDelay: number = bearerChanged ? CROSS_BEARER_RESERVE_DELAY_MS : HANDOFF_RESERVE_DELAY_MS;
        const budget: number = Math.min(STARTUP_PROBE_TIMEOUT_MS,
          reserveDelay + STARTUP_PROBE_TIMEOUT_MS - elapsed);
        comparison = compareProbeWindow(group, group.length, budget,
          bearerChanged ? STARTUP_GRACE_AFTER_FIRST_MS : PIPELINED_BG_VERIFY_HEADSTART_MS, '',
          (name: string, remaining: number): Promise<number> => {
            sampled.push(name);
            return this.probeDelay(name, PRIMARY_PROBE_URL, remaining, false, reservesInFlight);
          }, current,
          started + handoffProbeWindow)
          .then((rows: Array<RouteSample>): Array<RouteSample> => {
            releaseReserves();
            const reserveReady: boolean = rows.some((row: RouteSample): boolean =>
              validLatency(row.delay) && this.stickyHealth.eligible(row.name));
            if (current() && reserveReady) {
              readyMs = Math.max(0, Date.now() - started);
              deadline.markReserveReady();
            } else if (current() && bearerChanged && rows.length === group.length &&
              rows.every((row: RouteSample): boolean => row.delay === -1) &&
              Date.now() - started <= HANDOFF_RESERVE_FAIL_FAST_MS) {
              reserveFailedFast = true;
              deadline.failFast();
            }
            return rows;
          }).catch((_err: Error): Array<RouteSample> => {
            releaseReserves();
            return [];
          });
      }
      return comparison;
    };
    let timer: number = -1;
    const launch = (): void => {
      if (timer === -1) { return; }
      clearTimeout(timer);
      timer = -1;
      if (this.expediteHandoff === launch) { this.expediteHandoff = null; }
      if (current()) { startReserve(); }
    };
    if (reserve.length > 0) {
      if (!this.appForeground) { this.expediteHandoff = launch; }
      timer = setTimeout(launch, bearerChanged ? CROSS_BEARER_RESERVE_DELAY_MS :
        (this.appForeground ? HANDOFF_RESERVE_DELAY_MS : HIDDEN_HANDOFF_RESERVE_DELAY_MS));
    }
    let primaryMs: number = 0;
    let selected: string = primary;
    let measured: number = 0;
    let success: boolean = false;
    try {
      let proof: number = await this.selectVerifiedRoute(plan.targetGroup, primary, generation, epoch, netId,
        handoffWallLimit, deadline);
      deadline.finish();
      primaryMs = Math.max(0, Date.now() - started);
      if (!current()) { return false; }
      if (!validLatency(proof) || primaryMs > handoffWallLimit) {
        if (reserve.length === 0) { return false; }
        const rows: Array<RouteSample> = await startReserve();
        if (!current()) { return false; }
        const best: RouteSample | null = this.bestLiveSample(rows, '');
        if (best === null && reserveFailedFast && bearerChanged) {
          await ProxyManagerImpl.sleep(HANDOFF_SETTLE_MS);
          if (!current()) { return false; }
          const retryDeadline: HandoffProofDeadline = new HandoffProofDeadline(Date.now(),
            REMEMBERED_BOOT_CHAINED_PROBE_TIMEOUT_MS, REMEMBERED_BOOT_CHAINED_PROBE_TIMEOUT_MS);
          try {
            proof = await this.selectVerifiedRoute(plan.targetGroup, primary, generation, epoch, netId,
              REMEMBERED_BOOT_CHAINED_PROBE_TIMEOUT_MS, retryDeadline);
          } finally {
            retryDeadline.finish();
          }
          primaryMs = Math.max(0, Date.now() - started);
          if (!current()) { return false; }
        }
        if (!validLatency(proof) || primaryMs > handoffWallLimit) {
          if (best === null && (deadline.expired || primaryMs >= readyTimeoutMs)) {
            plan.exhaustedHandoff = { epoch: epoch, networkId: netId, startedAt: started, names: sampled };
          }
          if (best === null || reserve.indexOf(best.name) < 0) { return false; }
          selected = best.name;
          measured = best.delay;
          const verified: number = await this.selectVerifiedRoute(plan.targetGroup, selected, generation, epoch, netId);
          if (!current() || !validLatency(verified)) { return false; }
          if (deadline.expired) { this.stickyHealth.recordChainProbe(primary, -1); }
        }
      }
      this.stickyHealth.observeActive(selected, this.tierForName(selected));
      if (measured > 0) {
        this.stickyHealth.recordProbe(selected, measured);
        this.recordMeasuredDelay(selected, measured);
      }
      this.updateActiveSnapshot(selected, measured);
      this.clearSelectionErrors();
      this.stickyTargetGroup = plan.targetGroup;
      this.lastBootSlot0Hit = selected === primary;
      this.bootPlanCache = null;
      this.persistStickyState(true);
      if (this.appForeground) {
        this.schedulePostBootPoolReplenish(generation);
        // Do not launch a cold-start pool sweep after the live gate opens.
      }
      // Reuse the existing heartbeat to collect comparable RTTs after the page
      // resumes. Never put the web handshake time into the selection history.
      if (this.stickyHeartbeatActive && this.appForeground && this.stickyTimerId !== -1 &&
        this.stickyHeartbeatDueAt > Date.now() + HANDOFF_RANKING_RECHECK_MS) {
        this.scheduleStickyHeartbeat(HANDOFF_RANKING_RECHECK_MS);
      }
      success = true;
      return true;
    } finally {
      closed = true;
      if (this.expediteHandoff === launch) { this.expediteHandoff = null; }
      releaseReserves();
      deadline.finish();
      if (timer !== -1) { clearTimeout(timer); }
      const elapsed: number = Math.max(0, Date.now() - started);
      this.lastBootProbeWallMs += elapsed;
      this.logInfo('handoff proof primary=' + primaryMs.toString() + 'ms total=' + elapsed.toString() +
        'ms remembered=' + (primary === remembered ? '1' : '0') + ' reserve=' +
        (selected === primary ? '0' : '1') + ' ok=' + (success ? '1' : '0') +
        ' reserveReady=' + readyMs.toString() + 'ms expired=' + (deadline.expired ? '1' : '0') +
        ' reserves=' + (sampled.length - 1).toString() + ' visible=' + (this.appForeground ? '1' : '0'));
    }
  }

  private markFastGateOpen(source: string): void {
    if (this.fastGateOpenAtMs >= 0) {
      return;
    }
    this.lastVerifiedRememberedNetworkKey = NetworkWatcher.queryCurrentEnvironment().networkKey;
    this.fastGateOpenAtMs = this.bootStartedAtMs > 0
      ? Date.now() - this.bootStartedAtMs : 0;
    // Numeric marker + fixed ASCII source token only — never a node name,
    // URL or secret.
    this.logInfo('fastGateOpen at=' + this.fastGateOpenAtMs.toString() +
      'ms src=' + source);
  }

  private rememberedRouteBearerChanged(networkKey: string): boolean {
    if (this.lastVerifiedRememberedNetworkKey.length === 0 || networkKey.length === 0) {
      return true;
    }
    const previousSeparator: number = this.lastVerifiedRememberedNetworkKey.indexOf(':');
    const currentSeparator: number = networkKey.indexOf(':');
    const previousBearer: string = previousSeparator >= 0
      ? this.lastVerifiedRememberedNetworkKey.substring(0, previousSeparator)
      : this.lastVerifiedRememberedNetworkKey;
    const currentBearer: string = currentSeparator >= 0
      ? networkKey.substring(0, currentSeparator) : networkKey;
    return previousBearer !== currentBearer;
  }

  private openOptimisticCachedRoute(epoch: number, networkId: number, networkKey: string): boolean {
    if (this.mode === ProxyMode.DIRECT || this.snapshot.mixedPort <= 0 || networkId <= 0 ||
      networkKey.length === 0 || this.snapshot.activeNode.length === 0 ||
      this.lastVerifiedRememberedNetworkKey.length === 0 ||
      this.stickyHealth.getLastGoodNode() !== this.snapshot.activeNode ||
      (this.mode === ProxyMode.CHAINED && !isStrictLandingChainName(this.snapshot.activeNode)) ||
      epoch !== this.networkHandoffEpoch || networkId !== NetworkWatcher.currentNetId()) {
      return false;
    }
    const opened: boolean = WebEgressGate.open(true, this.snapshot.mixedPort, 0, this.routeKeyForNetwork(networkKey));
    if (!opened) { return false; }
    this.snapshot.networkTransitionPending = false;
    this.snapshot.verifiedExitReady = true;
    this.verifiedNetworkEpoch = epoch;
    this.approvedNetworkKey = networkKey;
    this.snapshot.approvedDirectNetworkId = networkId;
    this.markFastGateOpen('optimistic');
    this.publish(ProxyRuntimeState.RUNNING, true);
    this.logInfo('optimistic cached proxy route opened; background verification armed');
    return true;
  }

  private verifyOptimisticCachedRouteInBackground(generation: number, epoch: number,
    networkId: number, networkKey: string): void {
    if (this.optimisticVerificationRunning) { return; }
    this.optimisticVerificationRunning = true;
    (async (): Promise<void> => {
      const current = (): boolean => !this.shutDown && !this.poolTasksStopped &&
        generation === this.lifecycleGeneration && epoch === this.networkHandoffEpoch &&
        networkId === NetworkWatcher.currentNetId() &&
        networkKey === NetworkWatcher.queryCurrentEnvironment().networkKey;
      try {
        const proof: number = await this.probeWebRoute(CHAIN_PROBE_BUDGET_MS);
        if (!current()) { return; }
        if (proof > 0) {
          this.routeWallTimes.set(this.snapshot.activeNode, proof);
          this.logInfo('optimistic cached proxy route verified wall=' + proof.toString() + 'ms');
          return;
        }
        WebEgressGate.beginHandoff();
        this.snapshot.networkTransitionPending = true;
        this.snapshot.verifiedExitReady = false;
        this.pendingAutomationEval = true;
        this.publish(ProxyRuntimeState.RUNNING);
        const verifyGeneration: number = this.lifecycleGeneration;
        this.busy = true;
        let verified: boolean = false;
        try {
          verified = await this.verifyAndSelectInitialExit(verifyGeneration);
        } finally {
          this.busy = false;
          this.schedulePendingLifecycleDrain();
        }
        if (!verified || !current()) {
          this.state = ProxyRuntimeState.ERROR;
          this.snapshot.state = ProxyRuntimeState.ERROR;
          this.lastError = '缓存代理出口验证失败，已保持阻断';
          this.snapshot.lastError = this.lastError;
          this.blockNetworkTransition();
          this.publish(ProxyRuntimeState.ERROR);
          return;
        }
        this.snapshot.verifiedExitReady = true;
        this.verifiedNetworkEpoch = epoch;
        this.approvedNetworkKey = networkKey;
        this.snapshot.approvedDirectNetworkId = networkId;
        this.snapshot.networkTransitionPending = false;
        this.pendingAutomationEval = false;
        this.lastError = '';
        this.snapshot.lastError = '';
        this.startStickyHeartbeat();
        this.publish(ProxyRuntimeState.RUNNING, true);
        this.logInfo('optimistic cached proxy route switched to verified exit');
      } finally {
        this.optimisticVerificationRunning = false;
      }
    })().catch((err: Object): void => {
      this.optimisticVerificationRunning = false;
      this.logWarn('optimistic cached proxy verification failed: ' + this.errText(err));
    });
  }

  private routeWriting: boolean = false;
  private selectionRevision: number = 0;

  private routeCurrent(generation: number, epoch: number, id: number): boolean {
    return !this.poolTasksStopped && this.state === ProxyRuntimeState.RUNNING &&
      generation === this.lifecycleGeneration && epoch === this.networkHandoffEpoch &&
      id > 0 && id === NetworkWatcher.currentNetId();
  }

  // Exercise the same local HTTP proxy as the web ingress. A fresh connection
  // avoids accidentally reusing a previous selection's pooled TLS connection.
  // `timeoutMs` lets the remembered-route boot cap its single probe tightly
  // (REMEMBERED_BOOT_PROBE_TIMEOUT_MS) without shortening the verified race.
  private async probeWebRoute(timeoutMs: number = STARTUP_PROBE_TIMEOUT_MS,
    deadline?: HandoffProofDeadline): Promise<number> {
    const port: number = this.snapshot.mixedPort;
    if (!Number.isInteger(port) || port <= 0 || port > 65535 ||
      (deadline !== undefined && deadline.remainingMs() <= 0)) { return -1; }
    const budget: number = Number.isFinite(timeoutMs) && timeoutMs > 0
      ? Math.floor(timeoutMs) : STARTUP_PROBE_TIMEOUT_MS;
    const request = http.createHttp();
    const started: number = Date.now();
    try {
      const proxy: connection.HttpProxy = { host: '127.0.0.1', port: port, exclusionList: [] };
      const response: http.HttpResponse | null = await this.waitForNetworkProbe(request.request(WEB_ROUTE_PROOF_URL, {
        method: http.RequestMethod.HEAD, usingProxy: proxy, usingCache: false, reuseConnections: false,
        header: { 'Connection': 'close' }, connectTimeout: budget,
        readTimeout: budget
      }), deadline);
      if (response === null) {
        this.logInfo('web proof failed wall=' + (Date.now() - started).toString() + 'ms');
        return -1;
      }
      const extra: http.ConnectionExtraInfo | undefined = response.connectionExtraInfo;
      const timing: http.PerformanceTiming = response.performanceTiming;
      if (timing !== undefined && timing !== null) {
        this.logInfo('web proof timing dns=' + timing.dnsTiming.toFixed(0) +
          'ms tcp=' + timing.tcpTiming.toFixed(0) + 'ms tls=' + timing.tlsTiming.toFixed(0) +
          'ms firstByte=' + timing.firstReceiveTiming.toFixed(0) +
          'ms total=' + timing.totalFinishTiming.toFixed(0) + 'ms wall=' +
          (Date.now() - started).toString() + 'ms reused=' +
          (extra === undefined ? '-1' : extra.isReusedConnection ? '1' : '0') +
          ' proxy=' + (extra === undefined ? '-1' : extra.isProxyConnection ? '1' : '0') +
          ' cached=' + (extra === undefined ? '-1' : extra.isCacheHit ? '1' : '0'));
      }
      if (extra !== undefined && (extra.isReusedConnection || !extra.isProxyConnection || extra.isCacheHit)) {
        return -1;
      }
      const code: number = response.responseCode;
      return code >= 200 && code < 500 && code !== 407 && code !== 408 && code !== 429
        ? Math.max(1, Date.now() - started) : -1;
    } catch (err) {
      this.logInfo('web proof failed wall=' + (Date.now() - started).toString() + 'ms');
      return -1;
    } finally {
      request.destroy();
    }
  }

  private async readRoute(group: string, leaf: string, timeoutMs?: number): Promise<boolean> {
    const exit: string = this.snapshot.activeGroup;
    if (exit.length === 0 || group.length === 0 || leaf.length === 0) { return false; }
    if (exit === group) { return (await this.fetchGroupNow(group, timeoutMs)) === leaf; }
    const selected: Array<string> = await Promise.all([
      this.fetchGroupNow(exit, timeoutMs), this.fetchGroupNow(group, timeoutMs)
    ]);
    return selected[0] === group && selected[1] === leaf;
  }

  private routeDeadlineBudget(deadlineAt: number | undefined, requestedMs: number): number {
    if (deadlineAt === undefined) { return requestedMs; }
    return Math.min(requestedMs, Math.max(0, deadlineAt - Date.now()));
  }

  private async writeRoute(group: string, leaf: string, generation: number, epoch: number,
    id: number, timeoutMs: number = STARTUP_PROBE_TIMEOUT_MS,
    deadline?: HandoffProofDeadline, wallDeadlineAt?: number): Promise<number> {
    if (!this.routeCurrent(generation, epoch, id) || !group || !leaf || !this.snapshot.activeGroup) { return -1; }
    let budget: number = this.routeDeadlineBudget(wallDeadlineAt, timeoutMs);
    if (budget <= 0) { return -1; }
    const writes: Array<Promise<ControlResult>> = [this.putSelection(group, leaf, budget)];
    if (group !== this.snapshot.activeGroup) {
      writes.push(this.putSelection(this.snapshot.activeGroup, group, budget));
    }
    const results: Array<ControlResult> = await Promise.all(writes);
    if (results.some((v: ControlResult): boolean => !v.ok) || !this.routeCurrent(generation, epoch, id)) { return -1; }
    budget = this.routeDeadlineBudget(wallDeadlineAt, timeoutMs);
    if (budget <= 0 || !await this.readRoute(group, leaf, budget) ||
      !this.routeCurrent(generation, epoch, id)) { return -1; }
    budget = this.routeDeadlineBudget(wallDeadlineAt, timeoutMs);
    const readbackReserve: number = wallDeadlineAt !== undefined
      ? Math.min(300, Math.max(100, Math.floor(budget / 4))) : 0;
    const proofBudget: number = budget - readbackReserve;
    if (proofBudget <= 0) { return -1; }
    const delay: number = await this.probeWebRoute(proofBudget, deadline);
    if (delay <= 0 || !this.routeCurrent(generation, epoch, id)) { return -1; }
    this.routeWallTimes.set(leaf, delay);
    budget = this.routeDeadlineBudget(wallDeadlineAt, timeoutMs);
    if (budget <= 0 || !await this.readRoute(group, leaf, budget) ||
      !this.routeCurrent(generation, epoch, id)) { return -1; }
    return delay;
  }

  private async selectVerifiedRoute(group: string, leaf: string, generation: number,
    epoch: number, id: number, timeoutMs: number = STARTUP_PROBE_TIMEOUT_MS,
    deadline?: HandoffProofDeadline, wallDeadlineAt?: number,
    rollbackDeadlineAt?: number): Promise<number> {
    if (this.routeWriting || !this.routeCurrent(generation, epoch, id) || isBuiltinProxyName(leaf) ||
      (this.mode === ProxyMode.CHAINED && !isStrictLandingChainName(leaf))) { return -1; }
    const tap: number = this.manualSelectionRevision;
    const revocable: boolean = !this.busy;
    const old: string = this.snapshot.activeNode;
    const approved: boolean = this.snapshot.verifiedExitReady === true;
    this.routeWriting = true;
    this.selectionRevision++;
    try {
      if (approved) {
        WebEgressGate.beginHandoff();
        this.snapshot.verifiedExitReady = false;
        this.publish(ProxyRuntimeState.RUNNING);
      }
      const measured: number = await this.writeRoute(group, leaf, generation, epoch, id, timeoutMs,
        deadline, wallDeadlineAt);
      if (!this.routeCurrent(generation, epoch, id)) { this.reconcileNetwork(); return -1; }
      // Restore the incumbent if a tap superseded this automatic PUT during verification.
      if (measured > 0 && (!revocable || tap === this.manualSelectionRevision)) {
        if (approved) { this.snapshot.verifiedExitReady = true; }
        return measured;
      }
      if (approved) {
        const oldGroup: string = this.mode === ProxyMode.CHAINED && this.stickyTargetGroup.length > 0
          ? this.stickyTargetGroup : this.snapshot.activeGroup;
        const restored: number = old.length > 0
          ? await this.writeRoute(oldGroup, old, generation, epoch, id, timeoutMs,
            undefined, rollbackDeadlineAt ?? wallDeadlineAt) : -1;
        if (!this.routeCurrent(generation, epoch, id)) { this.reconcileNetwork(); return -1; }
        if (restored > 0) {
          // The HTTP proof is not a controller delay sample.
          this.snapshot.verifiedExitReady = true;
          this.stickyHealth.observeActive(old, this.tierForName(old));
          this.publish(ProxyRuntimeState.RUNNING);
        } else {
          this.fail('代理出口验证失败，请重试');
        }
      }
      return -1;
    } finally {
      this.routeWriting = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  private bumpPipelinedRouteSwitchTick(): void {
    this.pipelinedRouteSwitchTick++;
    this.snapshot.pipelinedSwitchTick = this.pipelinedRouteSwitchTick;
    // Numeric-only marker: never a node name, URL or secret.
    this.logInfo('pipelined bg route switched tick=' +
      this.pipelinedRouteSwitchTick.toString());
  }

  /**
   * D2-5: whether the last verification pass had probeable exit candidates.
   * `false` means the pool/group was empty or invalid — permanent, so the
   * cold-boot retry must not fire and the gate fails closed immediately.
   *
   * P1-4: a transient live group READ failure is NOT permanent — it earns the
   * one bounded retry so a cold-boot `/proxies/<group>` 500/timeout recovers.
   */
  private hasActiveExitCandidates(): boolean {
    return this.lastAutoSelectHadCandidates || this.lastAutoSelectPlanFetchFailed;
  }

  /** True when the device currently has no default network (never throws). */
  private isNetworkOffline(): boolean {
    try {
      return !NetworkWatcher.queryCurrentEnvironment().online;
    } catch (err) {
      // Unknown transport state is NOT treated as offline: the retry is
      // bounded either way and the gate still fails closed if it fails.
      return false;
    }
  }

  // --------------------------------------------------------------------------
  // live selection sync + concurrent auto-select
  // --------------------------------------------------------------------------

  /**
   * Follow mihomo's live group chain (`GET /proxies/<group>` -> `now`, up to
   * LIVE_GROUP_MAX_DEPTH) and publish the concrete leaf proxy. In chained
   * mode the matching `前置 | ...` transit name is derived so hop attribution
   * probes real names instead of the empty string (which used to 404 and
   * falsely report `前置中转故障 · +0ms`).
   */
  private async syncLiveActiveSelection(exitGroup: string): Promise<LiveGroupMembers> {
    const generation: number = this.lifecycleGeneration;
    const revision: number = this.selectionRevision;
    const epoch: number = this.networkHandoffEpoch;
    const members: LiveGroupMembers = { byGroup: new Map<string, Array<string>>() };
    if (exitGroup.length === 0) {
      return members;
    }
    let current: string = exitGroup;
    let info: MihomoProxyInfo | null = null;
    for (let depth = 0; depth < LIVE_GROUP_MAX_DEPTH; depth++) {
      const result: ControlResult = await this.control(
        '/proxies/' + encodeURIComponent(current), http.RequestMethod.GET);
      if (!result.ok) {
        return members;
      }
      let parsed: MihomoProxyInfo;
      try {
        parsed = JSON.parse(result.body) as MihomoProxyInfo;
      } catch (err) {
        return members;
      }
      info = parsed;
      // Keep the group membership from this walk so buildAutoSelectPlan()
      // does not fetch the exact same document again during this boot.
      if (parsed.all !== undefined && parsed.all !== null) {
        members.byGroup.set(current, parsed.all.slice());
      }
      const next: string = parsed.now !== undefined ? parsed.now : '';
      const isGroup: boolean = parsed.all !== undefined && parsed.all !== null;
      if (!isGroup || next.length === 0 || next === current) {
        break;
      }
      current = next;
    }
    if (info === null) {
      return members;
    }
    let leafName: string = current;
    const hasAll: boolean = info.all !== undefined && info.all !== null;
    if (!hasAll) {
      // Reached a concrete proxy: its own name is authoritative.
      leafName = info.name !== undefined && info.name.length > 0 ? info.name : current;
    } else if (info.now !== undefined && info.now.length > 0) {
      // Depth cap / self-reference: fall back to the group's live selection.
      leafName = info.now;
    } else if (info.all !== undefined && info.all.length > 0) {
      leafName = info.all[0];
    }
    if (leafName.length === 0) {
      return members;
    }
    if (generation !== this.lifecycleGeneration || revision !== this.selectionRevision ||
      epoch !== this.networkHandoffEpoch || this.routeWriting || this.poolTasksStopped) { return members; }
    if (this.snapshot.verifiedExitReady && this.snapshot.activeNode !== leafName) {
      this.beginNetworkChange(true);
      this.schedulePendingLifecycleDrain();
      return members;
    }
    this.snapshot.activeNode = leafName;
    this.snapshot.activeGroup = exitGroup;
    const cachedDelay: number = lastHistoryDelay(info.history);
    if (!this.snapshot.verifiedExitReady) { this.snapshot.activeDelayMs = cachedDelay > 0 ? cachedDelay : 0; }
    if (this.mode === ProxyMode.CHAINED) {
      this.snapshot.attribution.activeChainName = leafName;
      const front: string = resolveTransitNameForChain(leafName);
      this.snapshot.attribution.activeFrontName = front.length > 0 ? front : leafName;
    }
    this.logInfo('live selection: ' + leafName +
      (cachedDelay > 0 ? ' (' + cachedDelay.toString() + 'ms)' : ''));
    return members;
  }

  /** Fetch a group's `all` member names from the live controller. */
  private async fetchGroupMembers(group: string, pending?: Set<() => void>): Promise<Array<string>> {
    const result: GroupMembersFetchResult = await this.fetchGroupMembersDetailed(group, pending);
    return result.members;
  }

  /**
   * Fetch a group's `all` member names, DISTINGUISHING a controller read
   * failure (`ok: false`) from a genuinely empty group (`ok: true, []`).
   *
   * P1-4/P1-5/P2-14: callers that treat "no members" as "the node is outside
   * the pool" (cold-boot retry gating, node-tap resolution, ping) must not
   * collapse a transient `/proxies/<group>` 500/timeout into that verdict.
   */
  private async fetchGroupMembersDetailed(group: string,
    pending?: Set<() => void>): Promise<GroupMembersFetchResult> {
    const failed: GroupMembersFetchResult = { ok: false, members: [] };
    if (group.length === 0) {
      return failed;
    }
    const result: ControlResult = await this.control(
      '/proxies/' + encodeURIComponent(group), http.RequestMethod.GET, '', false, undefined, pending);
    if (!result.ok) {
      return failed;
    }
    try {
      const info: MihomoProxyInfo = JSON.parse(result.body) as MihomoProxyInfo;
      if (info.all !== undefined && info.all !== null) {
        const okResult: GroupMembersFetchResult = { ok: true, members: info.all };
        return okResult;
      }
    } catch (err) {
      // Non-JSON body: a failed read, never an empty group.
      return failed;
    }
    // Valid JSON with no `all`: the group is a real proxy, not a selector.
    const emptyResult: GroupMembersFetchResult = { ok: true, members: [] };
    return emptyResult;
  }

  /**
   * Build the auto-select plan from mihomo's LIVE group membership.
   *
   * Chained mode has two possible live topologies (mihomo keeps the LAST
   * duplicate group definition):
   *  - exit group delegates to `自动容灾优选` -> probe the REAL 2-hop chain
   *    entries and select the winner inside `自动容灾优选`;
   *  - exit group lists proxies directly -> probe those members and select
   *    inside the exit group.
   * Standard mode probes the pooled real nodes and selects in the exit group.
   */
  private async buildAutoSelectPlan(live?: LiveGroupMembers, current?: () => boolean): Promise<AutoSelectPlan> {
    const exitGroup: string = this.snapshot.activeGroup;
    const stale: AutoSelectPlan = { candidates: [], targetGroup: '' };
    // P1-4: a FAILED live group read (transport/HTTP error) is transient, not
    // an empty pool. Track it so `verifyAndSelectInitialExit` still runs the
    // one bounded cold-boot retry instead of failing closed as if the pool
    // were permanently misconfigured. Cache hits (`live.byGroup`) never fail.
    let fetchFailed: boolean = false;
    if (this.mode === ProxyMode.CHAINED) {
      // STRICT CHAIN: only landing-chain members are ever probed/selected.
      // The plain 1-hop subscription pool is deliberately NOT a fallback.
      if (exitGroup.length > 0) {
        const cachedExit: Array<string> | undefined =
          live !== undefined ? live.byGroup.get(exitGroup) : undefined;
        let exitMembers: Array<string> = [];
        if (cachedExit !== undefined) {
          exitMembers = cachedExit;
        } else {
          const exitRead: GroupMembersFetchResult =
            await this.fetchGroupMembersDetailed(exitGroup);
          if (current !== undefined && !current()) { return stale; }
          if (!exitRead.ok) {
            fetchFailed = true;
          }
          exitMembers = exitRead.members;
        }
        if (exitMembers.indexOf(GROUP_FALLBACK) >= 0) {
          const cachedFallback: Array<string> | undefined =
            live !== undefined ? live.byGroup.get(GROUP_FALLBACK) : undefined;
          let fallbackMembers: Array<string> = [];
          if (cachedFallback !== undefined) {
            fallbackMembers = cachedFallback;
          } else {
            const fallbackRead: GroupMembersFetchResult =
              await this.fetchGroupMembersDetailed(GROUP_FALLBACK);
            if (current !== undefined && !current()) { return stale; }
            if (!fallbackRead.ok) {
              fetchFailed = true;
            }
            fallbackMembers = fallbackRead.members;
          }
          const chains: Array<string> = this.landingProbePool(fallbackMembers);
          if (chains.length > 0) {
            this.lastAutoSelectPlanFetchFailed = false;
            this.liveChainMembers = chains.slice();
            const plan: AutoSelectPlan = {
              candidates: frontLoadAutoSelectCandidate(chains, this.bootFrontLoadName(chains)),
              targetGroup: GROUP_FALLBACK
            };
            return plan;
          }
        }
        const directMembers: Array<string> = this.landingProbePool(exitMembers);
        if (directMembers.length > 0) {
          this.lastAutoSelectPlanFetchFailed = false;
          this.liveChainMembers = directMembers.slice();
          const plan: AutoSelectPlan = {
            candidates: frontLoadAutoSelectCandidate(directMembers,
              this.bootFrontLoadName(directMembers)),
            targetGroup: exitGroup
          };
          return plan;
        }
      }
      const cachedFallbackOnly: Array<string> | undefined =
        live !== undefined ? live.byGroup.get(GROUP_FALLBACK) : undefined;
      let fallbackMembersOnly: Array<string> = [];
      if (cachedFallbackOnly !== undefined) {
        fallbackMembersOnly = cachedFallbackOnly;
      } else {
        const fallbackOnlyRead: GroupMembersFetchResult =
          await this.fetchGroupMembersDetailed(GROUP_FALLBACK);
        if (current !== undefined && !current()) { return stale; }
        if (!fallbackOnlyRead.ok) {
          fetchFailed = true;
        }
        fallbackMembersOnly = fallbackOnlyRead.members;
      }
      const fallbackChains: Array<string> = this.landingProbePool(fallbackMembersOnly);
      if (fallbackChains.length > 0) {
        this.lastAutoSelectPlanFetchFailed = false;
        this.liveChainMembers = fallbackChains.slice();
        const plan: AutoSelectPlan = {
          candidates: frontLoadAutoSelectCandidate(fallbackChains,
            this.bootFrontLoadName(fallbackChains)),
          targetGroup: GROUP_FALLBACK
        };
        return plan;
      }
      this.liveChainMembers = [];
      // P1-4: remember whether the empty plan came from a FAILED read so the
      // bounded cold-boot retry still fires on a transient controller error.
      this.lastAutoSelectPlanFetchFailed = fetchFailed;
      if (fetchFailed) {
        this.logWarn('chained auto-select: live group read failed; treating as transient');
      } else {
        // FAIL CLOSED: an enabled chained exit with no usable landing chain
        // must never fall through to plain 1-hop airport nodes.
        this.logWarn('chained auto-select: no landing chain in the live pool; refusing plain nodes');
      }
      const none: AutoSelectPlan = { candidates: [], targetGroup: '' };
      return none;
    }
    // Standard mode reads only the local loaded pool — no live group fetch.
    this.lastAutoSelectPlanFetchFailed = false;
    const standardPool: Array<string> = this.standardProbePool();
    const plan: AutoSelectPlan = {
      candidates: frontLoadAutoSelectCandidate(standardPool,
        this.bootFrontLoadName(standardPool)),
      targetGroup: exitGroup
    };
    return plan;
  }

  private standardProbePool(fullSweep: boolean = false): Array<string> {
    const loaded: Array<ProxyNode> = this.getLoadedNodes();
    const all: Array<string> = prioritizeAutoSelectNodes(loaded, loaded.length);
    if (fullSweep) { return all; }
    return this.cappedProbePool(all, loaded);
  }

  private landingProbePool(members: Array<string>): Array<string> {
    const chains: Array<string> = filterProbeCandidates(members, true);
    return chains.length <= AUTO_PROBE_MAX_CANDIDATES ? chains : this.cappedProbePool(chains);
  }

  private cappedProbePool(names: Array<string>, loaded?: Array<ProxyNode>): Array<string> {
    const ordered: Array<string> = this.frontLoadVerifiedHistory(this.probeOrder(names, loaded));
    return frontLoadAutoSelectCandidate(ordered, this.snapshot.activeNode).slice(0, AUTO_PROBE_MAX_CANDIDATES);
  }

  /** Rank historical successes using the configured weights. Do not add an
   * old observation to current RTTs, live counts, health statistics or proof. */
  historicalProbeCosts(mode: ProxyMode): Map<string, number> {
    const costs: Map<string, number> = new Map<string, number>();
    const history: Map<string, number> = this.validatedPool.orderingSamples(this.getLoadedNodes(),
      mode.toString(), this.poolTopologyFingerprint(), Date.now());
    history.forEach((delay: number, name: string): void => {
      if (this.measuredDelays.has(name) || !this.stickyHealth.eligible(name) ||
        (mode === ProxyMode.CHAINED && !isStrictLandingChainName(name))) { return; }
      costs.set(name, this.stickyHealth.liveRouteCost(name, delay));
    });
    return costs;
  }

  private frontLoadVerifiedHistory(names: Array<string>): Array<string> {
    let ordered: Array<string> = names;
    const remembered: Array<string> = this.stickyHealth.getLastGoodNodes();
    for (let i = remembered.length - 1; i >= 0; i--) {
      const resolved: string = resolveLastGoodInPool(remembered[i], names);
      if (resolved.length > 0 && this.stickyHealth.eligible(resolved)) {
        ordered = frontLoadAutoSelectCandidate(ordered, resolved);
      }
    }
    return ordered;
  }

  /** Reserve representatives of each region and provider before truncating large pools. */
  private probeOrder(names: Array<string>, loaded?: Array<ProxyNode>): Array<string> {
    const costs: Map<string, number> = this.historicalProbeCosts(this.effectiveProbeMode());
    const oversized: boolean = names.length > AUTO_PROBE_MAX_CANDIDATES;
    const airports: Map<string, string> = new Map<string, string>();
    if (oversized && loaded !== undefined) {
      for (const node of loaded) { airports.set(node.name, node.airport); }
    }
    const candidates: Array<string> = oversized ? orderByLatencyHint(names, this.measuredDelays, costs) : names;
    const seen: Set<number> = new Set<number>();
    const providers: Set<string> = new Set<string>();
    const first: Array<string> = [];
    const rest: Array<string> = [];
    for (const name of candidates) {
      const parsed: StructuredNodeName | null = parseChainNameParts(name);
      const rank: number = autoSelectRegionRank(parsed !== null ? parsed.label : name);
      const provider: string = parsed !== null ? parsed.airport : (airports.get(name) ?? '');
      if (!seen.has(rank) || (provider.length > 0 && !providers.has(provider))) {
        first.push(name);
        seen.add(rank);
        providers.add(provider);
      } else {
        rest.push(name);
      }
    }
    const diverse: Array<string> = first.concat(rest);
    return oversized ? diverse : orderByLatencyHint(diverse, this.measuredDelays, costs);
  }

  /**
   * Boot probe priority for a freshly built plan.
   *
   * The sticky controller's `lastGoodNode` is the route a REAL positive probe
   * verified last session. It is resolved against the live pool (exact match,
   * else the `<airport> | <label>` suffix across a landing-prefix rename) and
   * front-loaded AHEAD of `snapshot.activeNode`, which after a
   * `store-selected: false` boot is only mihomo's arbitrary index-0 default —
   * frequently an unverified dead member. This is a probe-order hint only:
   * the fail-closed gate still opens solely on a fresh live probe.
   */
  private bootFrontLoadName(pool: Array<string>): string {
    const proven: string = resolveLastGoodInPool(this.stickyHealth.getLastGoodNode(), pool);
    if (proven.length > 0) {
      return proven;
    }
    const live: string = this.snapshot.activeNode;
    return pool.indexOf(live) >= 0 ? live : '';
  }

  /**
   * P2-18: the minted strict 2-hop chain for the current one-shot preferred
   * plain node inside a boot plan's candidate pool ('' when none).
   *
   * A preference that is no longer represented in the freshly built pool is
   * ignored — the boot then proceeds with the normal verified race instead of
   * failing closed for a vanished node.
   */
  private preferredBootChainName(plan: AutoSelectPlan): string {
    if (this.mode !== ProxyMode.CHAINED || this.getPreferredChainNode().length === 0) {
      return '';
    }
    return resolvePreferredBootChain(this.preferredChainNode, plan.candidates,
      this.getLoadedNodes(), this.chainLandingName());
  }

  /**
   * P2-18 (STANDARD): the persisted idle-tap plain node inside a boot plan's
   * candidate pool ('' when none). The match tolerates a YAML-Unicode rename
   * exactly like `findLoadedNodeName()` does. A tapped node outside the
   * prioritized probe plan still qualifies when it is a loaded real proxy:
   * the synthetic exit group lists every real node, so the PUT/re-probe are
   * both valid and the explicit tap is honoured instead of silently ignored.
   */
  private preferredBootPlainNode(plan: AutoSelectPlan): string {
    if (this.mode !== ProxyMode.STANDARD || this.preferredChainNode.length === 0) {
      return '';
    }
    for (let i = 0; i < plan.candidates.length; i++) {
      if (plan.candidates[i] === this.preferredChainNode) {
        return plan.candidates[i];
      }
    }
    const decoded: string = decodeYamlUnicodeEscapes(this.preferredChainNode);
    for (let i = 0; i < plan.candidates.length; i++) {
      if (decodeYamlUnicodeEscapes(plan.candidates[i]) === decoded) {
        return plan.candidates[i];
      }
    }
    return this.findLoadedNodeName(this.preferredChainNode);
  }

  /**
   * P2-18: consume the one-shot idle-tap preference after a boot attempt.
   *
   * The CHAINED config build already minted the preference into this boot's
   * strict 2-hop pool (STANDARD re-probed the plain row) and the verified
   * race honoured it. Clearing it here keeps the P2-09 one-shot contract: a
   * historical tap can never keep pinning an extra slot into every future
   * chain build until a mode switch.
   */
  private async consumePendingPreferredNode(): Promise<void> {
    if (this.settings === null) {
      return;
    }
    const pending: string = this.settings.getPendingPreferredNodeSync();
    if (pending.length === 0) {
      return;
    }
    if (this.preferredChainNode === pending) {
      this.preferredChainNode = '';
    }
    await this.settings.clearPendingPreferredNode();
  }

  /**
   * Apply the persisted last-good route to the freshly loaded pool.
   *
   * `prepareStickyRuntime` restores the live leaf BEFORE the verified race
   * runs; when that leaf is empty (a cold start where mihomo fell back to the
   * first group member) the sticky controller still knows the chain proven
   * healthy last session. Observing it here puts it at slot 0 of Wave 1, so
   * the proven ~300 ms node is re-verified on the very first probe instead of
   * after a round-robin walk. It is NEVER trusted without a new probe.
   *
   * `prepareStickyRuntime` already called this for the same plan; the race
   * calls it again because that boot-time active can be CLEARED when the live
   * leaf is not in the fresh pool. `lastGoodNode` is only rewritten by a
   * successful probe of the CURRENTLY OBSERVED active, so this priming is
   * idempotent and can never drift to a random standby node.
   */
  private observeRememberedRoute(plan: AutoSelectPlan): void {
    if (this.snapshot.activeNode.length > 0) {
      return;
    }
    // Resolve across a landing-prefix rename (exact match first, then the
    // shared `<airport> | <label>` suffix) so a renamed landing node still
    // occupies slot 0 of Wave 1.
    const remembered: string = resolveLastGoodInPool(
      this.stickyHealth.getLastGoodNode(), plan.candidates);
    if (remembered.length === 0) {
      return;
    }
    this.stickyHealth.observeActive(remembered, this.tierForName(remembered));
  }

  /**
   * STRICT FIXED IP (`自动切换` OFF): the node a cold start must try to keep.
   *
   * Precedence mirrors `bootFrontLoadName`: the probe-verified route of the
   * previous session first (resolved across a landing-prefix rename), then
   * the live selected leaf. Only a node that is actually present in the
   * freshly built pool qualifies — a vanished node is ignored and the normal
   * verified race runs instead (a dead route can never freeze the boot).
   * The caller re-probes this name; it is never trusted without a fresh
   * answer.
   */
  private resolveFixedBootNode(plan: AutoSelectPlan): string {
    const remembered: string = resolveLastGoodInPool(
      this.stickyHealth.getLastGoodNode(), plan.candidates);
    if (remembered.length > 0) {
      return remembered;
    }
    const live: string = this.snapshot.activeNode;
    return live.length > 0 && plan.candidates.indexOf(live) >= 0 ? live : '';
  }

  private raceOrder(candidates: Array<string>, incumbent: string, boot: boolean = false): Array<string> {
    const allowed: Array<string> = filterProbeCandidates(candidates, this.mode === ProxyMode.CHAINED);
    const ordered: Array<string> = this.probeOrder(allowed);
    if (NetworkWatcher.queryCurrentEnvironment().transport === NetworkTransportType.CELLULAR) {
      const originalOrder: Map<string, number> = new Map<string, number>();
      ordered.forEach((name: string, index: number): void => { originalOrder.set(name, index); });
      ordered.sort((left: string, right: string): number => {
        const leftFast: number = this.isMobileFastRoute(left) ? 0 : 1;
        const rightFast: number = this.isMobileFastRoute(right) ? 0 : 1;
        return leftFast - rightFast || (originalOrder.get(left) ?? 0) - (originalOrder.get(right) ?? 0);
      });
    }
    const available: Array<string> = [];
    const reserve: Array<string> = [];
    for (const name of ordered) {
      if (this.stickyHealth.eligible(name)) { available.push(name); }
      else { reserve.push(name); }
    }
    const ready: Array<string> = boot ? this.frontLoadVerifiedHistory(available) : available;
    const alternatives: boolean = available.some((name: string): boolean => name !== incumbent);
    const fallback: Array<string> = alternatives ? reserve.filter((name: string): boolean =>
      name === incumbent || !this.stickyHealth.isBackedOff(name)) : reserve;
    return frontLoadAutoSelectCandidate(ready.concat(fallback), incumbent).slice(0, AUTO_PROBE_MAX_CANDIDATES);
  }

  private bestLiveSample(rows: Array<RouteSample>, active: string): RouteSample | null {
    const successes: Array<RouteSample> = rows.filter((row: RouteSample): boolean => validLatency(row.delay));
    const eligible: Array<RouteSample> = successes.filter((row: RouteSample): boolean =>
      row.name === active || this.stickyHealth.eligible(row.name));
    const pool: Array<RouteSample> = eligible.length > 0 ? eligible : successes;
    const incumbent: RouteSample | undefined = pool.find((row: RouteSample): boolean => row.name === active);
    // A good current route cannot lose to a slower sample, even if historical
    // reliability or sample count would rank the other route higher.
    const ranked: Array<RouteSample> = incumbent === undefined ? pool :
      pool.filter((row: RouteSample): boolean => row.name === active || row.delay < incumbent.delay);
    for (const row of ranked) {
      const stats = this.stickyHealth.computeStats(row.name);
      row.historyCost = stats?.score;
      row.score = this.stickyHealth.liveRouteCost(row.name, row.delay, stats);
    }
    const ordered: Array<RouteSample> = rankLiveRoutes(ranked, active);
    if (this.routeWallTimes.size > 0) {
      ordered.sort((left: RouteSample, right: RouteSample): number => {
        if (left.name === active) { return -1; }
        if (right.name === active) { return 1; }
        const leftDelay: number = this.routeWallTimes.get(left.name) ?? left.delay;
        const rightDelay: number = this.routeWallTimes.get(right.name) ?? right.delay;
        return leftDelay - rightDelay || left.score - right.score;
      });
    }
    return ordered.length > 0 ? ordered[0] : null;
  }

  private isMobileFastRoute(name: string): boolean {
    const lower: string = name.toLowerCase();
    if (lower.indexOf('hysteria') >= 0 || lower.indexOf('hy2') >= 0 ||
      lower.indexOf('quic') >= 0) { return true; }
    const node: ProxyNode | undefined = this.getLoadedNodes().find((item: ProxyNode): boolean => item.name === name);
    if (node === undefined) { return false; }
    const protocol: string = node.type.toLowerCase();
    return protocol.indexOf('hysteria') >= 0 || protocol.indexOf('quic') >= 0;
  }

  private async runFastManualAutoSelect(order: Array<string>, active: string, current: () => boolean,
    deadlineAt: number): Promise<FastManualAutoSelectResult> {
    const incumbent: string = order.indexOf(active) >= 0 ? active : '';
    const chained: boolean = this.effectiveProbeMode() === ProxyMode.CHAINED;
    const concurrency: number = chained ? 4 : 8;
    let probeUrl: string = PRIMARY_PROBE_URL;
    let lastProgressPublishAt: number = Date.now();
    let firstSuccessPublished: boolean = false;
    const runWave = async (targets: Array<string>, budgetMs: number,
      urlProbe: string = probeUrl): Promise<Array<NodeProbeOutcome>> => {
      const end: number = Math.min(deadlineAt, Date.now() + budgetMs);
      const rows: Array<NodeProbeOutcome> = [];
      const cursor: ProbeState = new ProbeState();
      const worker = async (): Promise<void> => {
        while (current() && Date.now() < end) {
          const index: number = cursor.cursor++;
          if (index >= targets.length) { return; }
          const name: string = targets[index];
          const remaining: number = end - Date.now();
          if (remaining <= 0) { return; }
          const pending: Set<() => void> = new Set<() => void>();
          let timer: number = -1;
          const timeout: Promise<number> = new Promise<number>((resolve): void => {
            timer = setTimeout((): void => {
              pending.forEach((cancel: () => void): void => { cancel(); });
              resolve(STICKY_PROBE_OFFLINE);
            }, remaining);
          });
          const remainingForProbe: number = end - Date.now();
          const operation: Promise<number> = this.probeDelay(name, urlProbe,
            Math.min(FAST_PROBE_TIMEOUT_MS, remainingForProbe), false, pending, ProbePriority.USER);
          const delay: number = await Promise.race([operation, timeout]);
          if (timer !== -1) { clearTimeout(timer); }
          if (current() && Date.now() < end) {
            rows.push({ name: name, delay: delay, index: index });
            if (delay !== STICKY_PROBE_OFFLINE) {
              this.recordMeasuredDelay(name, delay);
              const now: number = Date.now();
              if ((validLatency(delay) && !firstSuccessPublished) ||
                now - lastProgressPublishAt >= 120) {
                this.publish(this.state);
                lastProgressPublishAt = now;
                if (validLatency(delay)) { firstSuccessPublished = true; }
              }
            }
          }
        }
      };
      const workers: Array<Promise<void>> = [];
      for (let index = 0; index < Math.min(targets.length, concurrency); index++) {
        workers.push(worker());
      }
      await Promise.all(workers);
      return rows;
    };
    let screen: Array<NodeProbeOutcome> = await runWave(order, FAST_PROBE_TIMEOUT_MS);
    if (!current()) { return { best: null, probed: 0, keptIncumbent: false }; }
    if (screen.length === 0) {
      const kept: boolean = incumbent.length > 0 && this.snapshot.verifiedExitReady === true;
      this.logInfo('auto-select deadline: keeping verified incumbent=' +
        (kept ? incumbent : 'none') + ' phase=shortlist');
      return { best: null, probed: 0, keptIncumbent: kept };
    }
    let activeRow: NodeProbeOutcome | undefined =
      screen.find((row: NodeProbeOutcome): boolean => row.name === incumbent);
    if (activeRow !== undefined && activeRow.delay === STICKY_PROBE_OFFLINE) {
      this.logWarn('auto-select shortlist: controller offline; no route decision');
      return { best: null, probed: screen.length, keptIncumbent: false };
    }
    if (incumbent.length > 0 && (activeRow === undefined || !validLatency(activeRow.delay))) {
      probeUrl = FALLBACK_PROBE_URL;
      const fallbackRows: Array<NodeProbeOutcome> =
        await runWave(order, FAST_PROBE_TIMEOUT_MS, FALLBACK_PROBE_URL);
      if (!current()) { return { best: null, probed: screen.length, keptIncumbent: false }; }
      if (fallbackRows.length > 0) {
        // Fallback probes are partial: retain primary samples for nodes that
        // were not re-measured, and never replace a valid primary sample with
        // an offline/failed fallback result.
        const merged: Map<string, NodeProbeOutcome> = new Map<string, NodeProbeOutcome>();
        for (const row of screen) { merged.set(row.name, row); }
        for (const row of fallbackRows) {
          const prior: NodeProbeOutcome | undefined = merged.get(row.name);
          if (prior === undefined || validLatency(row.delay)) {
            merged.set(row.name, row);
          }
        }
        screen = Array.from(merged.values());
      }
      activeRow = screen.find((row: NodeProbeOutcome): boolean => row.name === incumbent);
    }
    if (activeRow !== undefined && activeRow.delay === STICKY_PROBE_OFFLINE) {
      this.logWarn('auto-select fallback: controller offline; no route decision');
      return { best: null, probed: screen.length, keptIncumbent: false };
    }
    // `undefined` means the incumbent was not sampled in this wave. It is
    // distinct from an explicit failed sample and must never trigger the
    // emergency-failover path.
    const incumbentFailed: boolean = incumbent.length > 0 && activeRow !== undefined &&
      !validLatency(activeRow.delay);
    const priorStats: Map<string, NodeHealthStats | null> = new Map<string, NodeHealthStats | null>();
    for (const row of screen) {
      priorStats.set(row.name, this.stickyHealth.computeStats(row.name));
      this.stickyHealth.recordChainProbe(row.name, row.delay);
    }
    const activeDelay: number = activeRow !== undefined ? activeRow.delay : 0;
    const challengers: Array<NodeProbeOutcome> = screen.filter((row: NodeProbeOutcome): boolean =>
      row.name !== incumbent && validLatency(row.delay) && this.stickyHealth.eligible(row.name));
    challengers.sort((left: NodeProbeOutcome, right: NodeProbeOutcome): number =>
      left.delay - right.delay || left.index - right.index);
    const finalists: Array<NodeProbeOutcome> = challengers.slice(0, 2);
    if (finalists.length === 0) {
      return {
        best: activeRow !== undefined ? { name: incumbent, delay: activeDelay, score: 0 } : null,
        probed: screen.length,
        keptIncumbent: incumbent.length > 0 && !incumbentFailed &&
          this.snapshot.verifiedExitReady === true
      };
    }

    const activeRounds: Array<number> = [];
    const candidateRounds: Map<string, Array<number>> = new Map<string, Array<number>>();
    finalists.forEach((row: NodeProbeOutcome): void => {
      candidateRounds.set(row.name, []);
    });
    let confirmationTimedOut: boolean = false;
    for (let round = 0; round < 3; round++) {
      if (!current() || Date.now() >= deadlineAt) {
        confirmationTimedOut = true;
        break;
      }
      const targets: Array<string> = incumbent.length > 0
        ? [incumbent, ...finalists.map((row: NodeProbeOutcome): string => row.name)]
        : finalists.map((row: NodeProbeOutcome): string => row.name);
      const results: Array<NodeProbeOutcome> = await runWave(targets, FAST_PROBE_TIMEOUT_MS);
      if (!current()) { return { best: null, probed: screen.length, keptIncumbent: false }; }
      if (results.length < targets.length) { confirmationTimedOut = true; }
      for (const result of results) {
        this.recordMeasuredDelay(result.name, result.delay);
        this.stickyHealth.recordChainProbe(result.name, result.delay);
      }
      if (incumbent.length > 0) {
        const activeResult: NodeProbeOutcome | undefined =
          results.find((row: NodeProbeOutcome): boolean => row.name === incumbent);
        activeRounds.push(activeResult !== undefined ? activeResult.delay : STICKY_PROBE_OFFLINE);
      }
      for (const row of finalists) {
        const result: NodeProbeOutcome | undefined =
          results.find((sample: NodeProbeOutcome): boolean => sample.name === row.name);
        const rows: Array<number> | undefined = candidateRounds.get(row.name);
        if (rows !== undefined) { rows.push(result !== undefined ? result.delay : STICKY_PROBE_OFFLINE); }
      }
      if (confirmationTimedOut) { break; }
    }
    const median = (values: Array<number>): number => {
      const valid: Array<number> = values.filter((value: number): boolean => validLatency(value))
        .sort((left: number, right: number): number => left - right);
      if (valid.length === 0) { return 0; }
      const middle: number = Math.floor(valid.length / 2);
      return valid.length % 2 === 0 ? (valid[middle - 1] + valid[middle]) / 2 : valid[middle];
    };
    const activeMedian: number = median(activeRounds);
    if (confirmationTimedOut) {
      const kept: boolean = incumbent.length > 0 && !incumbentFailed &&
        this.snapshot.verifiedExitReady === true;
      this.logInfo('auto-select deadline: keeping verified incumbent=' +
        (kept ? incumbent : 'none') + ' phase=confirmation');
      return {
        best: incumbent.length > 0 && !incumbentFailed && kept
          ? { name: incumbent, delay: activeMedian, score: 0 } : null,
        probed: screen.length,
        keptIncumbent: kept
      };
    }
    let best: RouteSample | null = !incumbentFailed && activeRow !== undefined
      ? { name: incumbent, delay: activeMedian, score: this.stickyHealth.liveRouteCost(incumbent, activeMedian) }
      : null;
    let incumbentGainMs: number = 0;
    let incumbentGainEligible: boolean = false;
    for (const row of finalists) {
      const candidateValues: Array<number> = candidateRounds.get(row.name) ?? [];
      const candidateMedian: number = median(candidateValues);
      if (!validLatency(candidateMedian)) { continue; }
      let eligibleByPolicy: boolean = incumbentFailed;
      if (incumbent.length > 0 && !incumbentFailed) {
        const confirmation: Array<AutoSelectConfirmRound> = [];
        const count: number = Math.min(activeRounds.length, candidateValues.length);
        for (let i = 0; i < count; i++) {
          confirmation.push({ activeMs: activeRounds[i], candidateMs: candidateValues[i] });
        }
        const gain = AutoSwitchPolicy.evaluateGain(activeMedian, candidateMedian, this.autoSwitchGainMs);
        incumbentGainMs = gain.gainMs;
        incumbentGainEligible = gain.eligible;
        eligibleByPolicy = gain.eligible &&
          confirmedAutoSelectUpgrade(confirmation, this.autoSwitchGainMs);
        const before: NodeHealthStats | null = priorStats.get(row.name) ?? null;
        const after: NodeHealthStats | null = this.stickyHealth.computeStats(row.name);
        const candidateHost: string = after !== null ? after.host : 'unknown';
        const activeStats: NodeHealthStats | null = this.stickyHealth.computeStats(incumbent);
        const independentHost: boolean = activeStats !== null && activeStats.host !== 'unknown' &&
          candidateHost !== 'unknown' && activeStats.host !== candidateHost;
        let rejection: string = '';
        const candidateSuccesses: number =
          candidateValues.filter((value: number): boolean => validLatency(value)).length;
        if (!incumbentFailed &&
          (!confirmedAutoSelectUpgrade(confirmation, this.autoSwitchGainMs) || !gain.eligible)) {
          rejection = 'gain/minGain';
        } else if (!incumbentFailed && (after === null || after.samples < 2)) {
          rejection = 'samples';
        } else if (!incumbentFailed && after !== null && after.successRate < 0.85) {
          rejection = 'success';
        } else if (!incumbentFailed && before !== null && before.samples > 0 && before.successRate < 0.85) {
          rejection = 'success';
        } else if (!incumbentFailed && !independentHost) {
          rejection = 'host';
        }
        if (rejection.length > 0) {
          this.logWarn('auto-select reject candidate=' + row.name + ' reason=' + rejection +
            ' activeMedian=' + gain.activeMedianMs.toString() + ' candidateMedian=' +
            gain.candidateMedianMs.toString() + ' gain=' + gain.gainMs.toString() +
            ' minGain=' + gain.minGainMs.toString() + ' samples=' +
            (after !== null ? after.samples : 0).toString() + ' success=' +
            (after !== null ? after.successRate.toFixed(2) : '0') + ' hostIndependent=' +
            (independentHost ? '1' : '0'));
          continue;
        }
        if (incumbentFailed && candidateSuccesses < 2) { continue; }
      } else {
        const successes: number = candidateValues.filter((value: number): boolean => validLatency(value)).length;
        if (successes < 2) { continue; }
        eligibleByPolicy = true;
      }
      const score: number = this.stickyHealth.liveRouteCost(row.name, candidateMedian);
      const beatsIncumbentByThreshold: boolean = row.name !== incumbent &&
        incumbent.length > 0 && incumbentGainEligible &&
        incumbentGainMs >= this.autoSwitchGainMs;
      if (best === null ||
        best.name === incumbent && beatsIncumbentByThreshold && eligibleByPolicy ||
        best.name !== incumbent && incumbent.length === 0 && score < best.score ||
        best.name !== incumbent && incumbent.length > 0 && candidateMedian < best.delay) {
        best = { name: row.name, delay: candidateMedian, score: score };
      }
    }
    return {
      best: best,
      probed: screen.length + finalists.length * 3 + (incumbent.length > 0 ? 3 : 0),
      keptIncumbent: best !== null ? best.name === incumbent :
        incumbent.length > 0 && !incumbentFailed && this.snapshot.verifiedExitReady === true
    };
  }

  /** Compare same-URL samples before committing a verified route. Cached delays only seed probe order. */
  private async runAutoSelectInternal(initial: boolean, generation: number,
    concurrency: number = fastBootRaceConfig(initial).concurrency,
    probeTimeoutMs: number = fastBootRaceConfig(initial).probeTimeoutMs,
    targetSuccesses: number = fastBootRaceConfig(initial).targetSuccesses,
    graceAfterFirstMs: number = fastBootRaceConfig(initial).graceAfterFirstMs,
    firstWaveSize: number = fastBootRaceConfig(initial).firstWaveSize,
    totalBudgetMs: number = initial ? STARTUP_TOTAL_BUDGET_MS : MANUAL_TOTAL_BUDGET_MS): Promise<boolean> {
    if (this.state !== ProxyRuntimeState.RUNNING) {
      return false;
    }
    if (generation !== this.lifecycleGeneration) {
      return false;
    }
    const manualRevision: number = this.manualSelectionRevision;
    if (!initial && (this.selectionLocked() || this.isPoolMaintenanceRunning() || this.snapshot.networkTransitionPending)) {
      // Manual 自动选优 must not race a background pool rebuild + hot reload:
      // the reload re-asserts the previous leaf (silently reverting this race's
      // PUT) and the probe plan may be built from a pool being swapped. The
      // boot path (initial) is already serialized by `busy` and never waits.
      return false;
    }
    if (this.autoSelecting) {
      return false;
    }
    const epoch: number = this.networkHandoffEpoch;
    const id: number = NetworkWatcher.currentNetId();
    const current = (): boolean => this.routeCurrent(generation, epoch, id) &&
      shouldCommitAutoSelection(initial, manualRevision, this.manualSelectionRevision) && (initial || !this.busy);
    let expectedActive: string = this.snapshot.activeNode;
    this.autoSelecting = true;
    try {
      // Boot-cycle dedupe: `prepareStickyRuntime()` already walked the live
      // groups moments ago, so the verified initial pass reuses that plan
      // instead of re-fetching `/proxies` for the same kernel config.
      let plan: AutoSelectPlan;
      if (initial && this.bootPlanCache !== null) {
        plan = this.bootPlanCache;
        this.bootPlanCache = null;
      } else {
        plan = await this.buildAutoSelectPlan(undefined, current);
      }
      if (!current()) { return false; }
      if (plan.candidates.length === 0 || plan.targetGroup.length === 0) {
        // Empty entry pool / no routable group: a permanent configuration
        // failure, not a transient probe hiccup, so record it for D2-5.
        this.lastAutoSelectHadCandidates = false;
        return false;
      }
      this.lastAutoSelectHadCandidates = true;
      // Register the two-tier topology (NEAR = JP/HK/TW/SG/KR) and remember
      // the group the sticky switch callback selects inside. IDEMPOTENT per
      // boot: `prepareStickyRuntime` already registered this exact plan, so
      // only a DIFFERENT candidate set is re-applied (that double call used
      // to log `sticky topology: …` twice back-to-back).
      this.applyStickyTopologyIfChanged(plan.candidates);
      this.stickyTargetGroup = plan.targetGroup;
      if (initial) { this.observeRememberedRoute(plan); }
      // P2-18: an explicit pending tap (idle node row / ERROR-tap recovery)
      // must be re-verified on boot and, when it answers, become the initial
      // selection instead of letting an arbitrary race winner override it.
      // The probe is bounded (same budget as the race) and only runs while a
      // preference exists; CHAINED resolves a strict 2-hop landing chain from
      // the freshly built pool (never a 1-hop name), STANDARD resolves the
      // plain pool row.
      let preferredName: string = '';
      let preferredDelay: number = -1;
      /**
       * True when the preferred route is the STRICT-FIXED remembered/selected
       * node (自动切换 OFF), not an explicit pending tap. Only changes the log
       * line; the verified route wins over the race either way.
       */
      let fixedBoot: boolean = false;
      if (initial) {
        preferredName = this.mode === ProxyMode.CHAINED
          ? this.preferredBootChainName(plan)
          : this.preferredBootPlainNode(plan);
        if (preferredName.length === 0 && !this.autoSwitchEnabled) {
          // STRICT FIXED IP: with 自动切换 OFF the user's remembered/selected
          // route must survive a cold start. It is still re-verified with a
          // fresh probe (never trusted blindly) and only wins when it answers.
          preferredName = this.resolveFixedBootNode(plan);
          fixedBoot = preferredName.length > 0;
        }
        if (preferredName.length > 0) {
          preferredDelay = await this.probeDelay(preferredName, PRIMARY_PROBE_URL,
            probeTimeoutMs, false, undefined, initial ? ProbePriority.ACTIVE : ProbePriority.USER);
          if (!current()) { return false; }
          if (!validLatency(preferredDelay)) {
            this.stickyHealth.recordChainProbe(preferredName, preferredDelay);
            this.recordMeasuredDelay(preferredName, preferredDelay);
          }
        }
      }
      const probeStartedAt: number = Date.now();
      const active: string = expectedActive;
      let bestName: string = preferredName;
      let bestDelay: number = preferredDelay;
      let probed: number = 1;
      let best: RouteSample | null = null;
      if (!validLatency(preferredDelay)) {
        const rankedOrder: Array<string> = this.raceOrder(plan.candidates, active, initial);
        const order: Array<string> = initial ? rankedOrder :
          buildFastAutoSelectShortlist(rankedOrder, active);
        const incumbent: string = order.indexOf(active) >= 0 ? active : '';
        if (!initial && active.length > 0 && incumbent.length === 0 && this.snapshot.verifiedExitReady) { return false; }
        const end: number = probeStartedAt + totalBudgetMs;
        if (!initial) {
          const fast: FastManualAutoSelectResult =
            await this.runFastManualAutoSelect(order, active, current, end);
          if (!current()) { return false; }
          probed = fast.probed;
          if (fast.best === null) {
            return fast.keptIncumbent;
          }
          // Leave time for the selector transaction and route proof. The
          // incumbent is safer than starting a switch that cannot be proved.
          if (fast.best.name !== active && end - Date.now() < 2200) {
            this.logInfo('auto-select deadline: keeping verified incumbent=' + active +
              ' phase=route-proof-reserve');
            return this.snapshot.verifiedExitReady === true;
          }
          best = fast.best;
        } else {
        const spent: HandoffProbeBatch | undefined = initial && this.snapshot.networkTransitionPending &&
          plan.exhaustedHandoff?.epoch === epoch && plan.exhaustedHandoff.networkId === id
          ? plan.exhaustedHandoff : undefined;
        const startupEnd: number = (spent === undefined ? probeStartedAt : Math.min(probeStartedAt, spent.startedAt)) +
          totalBudgetMs;
        const primaryTargets: Array<string> = spent === undefined ? order :
          order.filter((name: string): boolean => spent.names.indexOf(name) < 0);
        let primaryWinner: RouteSample | null = null;
        probed = 0;
        for (const url of [PRIMARY_PROBE_URL, FALLBACK_PROBE_URL]) {
          if (url === PRIMARY_PROBE_URL && primaryTargets.length === 0) { continue; }
          const targets: Array<string> = url === PRIMARY_PROBE_URL ? primaryTargets :
            order.slice(0, Math.max(firstWaveSize, targetSuccesses));
          if (primaryWinner !== null && targets.indexOf(primaryWinner.name) < 0) {
            targets.push(primaryWinner.name);
          }
          const probe = (name: string, remaining: number): Promise<number> =>
            this.probeDelay(name, url, Math.min(probeTimeoutMs, remaining), false, undefined,
              initial ? ProbePriority.ACTIVE : ProbePriority.USER);
          const workers: number = initial && this.snapshot.networkTransitionPending && !this.appForeground
            ? Math.min(concurrency, HIDDEN_HANDOFF_PROBES) : concurrency;
          const rows: Array<RouteSample> = await compareProbeWindow(targets, workers, startupEnd - Date.now(),
            initial ? Math.max(graceAfterFirstMs, PIPELINED_BG_VERIFY_HEADSTART_MS) : graceAfterFirstMs,
            incumbent, probe, current);
          if (!current()) { return false; }
          probed += rows.length;
          const activeRow: RouteSample | undefined = rows.find((row: RouteSample): boolean => row.name === incumbent);
          if (!initial && incumbent.length > 0 && (activeRow === undefined || activeRow.delay === STICKY_PROBE_OFFLINE)) {
            return false;
          }
          best = this.bestLiveSample(rows, incumbent);
          // A target-specific outage is not proof that a healthy incumbent failed.
          // Compare both leaves on the alternate URL before allowing a downgrade.
          if (!initial && url === PRIMARY_PROBE_URL && activeRow !== undefined && !validLatency(activeRow.delay)) {
            primaryWinner = best;
            best = null;
            continue;
          }
          if (best === null && primaryWinner !== null && activeRow !== undefined &&
            !validLatency(activeRow.delay)) { best = primaryWinner; }
          for (const row of rows) {
            // A whole cohort timing out during bearer setup says nothing
            // about one node's reliability. Do not quarantine the entire pool.
            if (spent !== undefined && best === null) { continue; }
            if (row.delay === STICKY_PROBE_OFFLINE || (best !== null && row.name === best.name)) { continue; }
            this.recordMeasuredDelay(row.name, row.delay);
            this.stickyHealth.recordChainProbe(row.name, row.delay);
          }
          if (best !== null || rows.length === 0 || rows.every((row: RouteSample): boolean =>
            row.delay === STICKY_PROBE_OFFLINE)) { break; }
        }
        this.lastBootProbeWallMs += Date.now() - probeStartedAt;
        this.lastBootSlot0Hit = best !== null && best.name === order[0];
        }
        if (best === null) { return false; }
        bestName = best.name;
        bestDelay = best.delay;
      } else {
        this.logInfo(fixedBoot ? 'auto-select startup keeps the fixed node' : 'startup honours the pending node');
      }
      if (!current() || this.snapshot.activeNode !== expectedActive ||
        !validLatency(bestDelay) || bestName.length === 0) { return false; }
      const retainedIncumbent: boolean = !initial && bestName === expectedActive &&
        this.snapshot.verifiedExitReady === true;
      const proof: number = retainedIncumbent ? bestDelay :
        await this.selectVerifiedRoute(plan.targetGroup, bestName, generation, epoch, id,
          Math.max(1, probeStartedAt + totalBudgetMs - Date.now()), undefined,
          initial ? undefined : probeStartedAt + totalBudgetMs -
            (bestName !== expectedActive ? 1000 : 0),
          initial || bestName === expectedActive ? undefined : probeStartedAt + totalBudgetMs);
      if (!current() || this.snapshot.activeNode !== expectedActive || proof <= 0) { return false; }
      this.stickyHealth.observeActive(bestName, this.tierForName(bestName));
      this.stickyHealth.recordChainProbe(bestName, bestDelay);
      this.recordMeasuredDelay(bestName, bestDelay);
      if (this.snapshot.activeNode.length > 0 && this.snapshot.activeNode !== bestName) {
        this.bumpPipelinedRouteSwitchTick();
      }
      this.updateActiveSnapshot(bestName, bestDelay);
      expectedActive = bestName;
      const frontName: string = this.snapshot.attribution.activeFrontName;
      this.logInfo('auto-select ' + (initial ? 'startup' : 'manual') + ' picked ' +
        bestName + ' (' + bestDelay.toString() + 'ms, ' +
        probed.toString() + '/' + plan.candidates.length.toString() + ' probed)');
      // The fail-closed ArkWeb gate opens the moment the VERIFIED 2-hop chain
      // is selected. Cold boot must not wait for the optional 1-hop
      // attribution probe (up to probeTimeoutMs), so it runs afterwards.
      this.clearSelectionErrors();
      ProxyDiagnostics.record('auto_select_ok', true, 0, bestDelay > 0 ? bestDelay : 0,
        initial ? 'boot' : 'manual');
      this.publish(ProxyRuntimeState.RUNNING, true);
      this.persistStickyState(true);
      if (this.mode === ProxyMode.CHAINED) {
        if (initial) {
          // Fire-and-forget, generation/state guarded inside.
          this.fillAttributionAsync(bestName, frontName, bestDelay, probeTimeoutMs,
            generation).catch((err: Object): void => {
            this.logWarn('async hop attribution failed: ' + this.errText(err));
          });
        } else {
          // Manual 自动选优 keeps the awaited attribution so the result is
          // visible by the time the tap resolves.
          const frontDelay: number = await this.probeDelay(frontName, PRIMARY_PROBE_URL,
            probeTimeoutMs, false);
          if (!current() || this.snapshot.activeNode !== bestName) { return false; }
          this.snapshot.attribution.chainDelayMs = bestDelay > 0 ? bestDelay : 0;
          this.snapshot.attribution.frontDelayMs = frontDelay > 0 ? frontDelay : 0;
          this.snapshot.attribution.overheadMs = frontDelay > 0 && bestDelay > 0
            ? Math.max(0, bestDelay - frontDelay) : 0;
          this.snapshot.attribution.status = frontDelay > 0
            ? HopAttributionStatus.OK : HopAttributionStatus.TRANSIENT;
          this.snapshot.attribution.checkedAt = Date.now();
          this.publish(ProxyRuntimeState.RUNNING, true);
        }
      }
      return true;
    } catch (err) {
      this.logWarn('auto-select failed: ' + this.errText(err));
      return false;
    } finally {
      // Generation guard: a stale pass cancelled by enable/restart/disable must
      // NEVER clear the flag of a fresh pass (that used to race a 9 ms
      // fail-closed ERROR right after startup).
      if (generation === this.lifecycleGeneration) {
        this.autoSelecting = false;
        if (current() && this.snapshot.activeNode === expectedActive &&
          (this.lastError === SELECTION_BUSY_ERROR || this.snapshot.lastError === SELECTION_BUSY_ERROR)) {
          this.clearBusyError();
          this.publish(this.state);
        }
      }
      // A pool change / automation evaluation that arrived while this race
      // owned the kernel was deferred onto `pendingPoolChanged` /
      // `pendingAutomationEval`. This `finally` is the last owner to settle,
      // so drain them now instead of waiting for an unrelated lifecycle op.
      this.schedulePendingLifecycleDrain();
    }
  }

  /**
   * Optional post-pick 1-hop attribution probe (cold boot only).
   *
   * Runs AFTER `publish(RUNNING, true)` has opened the fail-closed ArkWeb
   * gate: the 2-hop chain is already verified and selected, so measuring the
   * front hop is pure telemetry and must never delay boot. Generation-, state-
   * and selection-guarded so a restart / disable / manual switch mid-probe
   * can never resurrect a stale attribution on the new route.
   */
  private async fillAttributionAsync(chainName: string, frontName: string,
    chainDelayMs: number, probeTimeoutMs: number, generation: number): Promise<void> {
    const revision: number = this.manualSelectionRevision;
    const epoch: number = this.networkHandoffEpoch;
    const frontDelay: number = await this.probeDelay(frontName, PRIMARY_PROBE_URL,
      probeTimeoutMs);
    if (generation !== this.lifecycleGeneration || revision !== this.manualSelectionRevision ||
      epoch !== this.networkHandoffEpoch ||
      this.state !== ProxyRuntimeState.RUNNING) {
      return;
    }
    if (this.snapshot.activeNode !== chainName) {
      // A manual tap or sticky failover already moved the live route.
      return;
    }
    this.snapshot.attribution.activeChainName = chainName;
    this.snapshot.attribution.activeFrontName = frontName;
    this.snapshot.attribution.chainDelayMs = chainDelayMs > 0 ? chainDelayMs : 0;
    this.snapshot.attribution.frontDelayMs = frontDelay > 0 ? frontDelay : 0;
    this.snapshot.attribution.overheadMs = frontDelay > 0 && chainDelayMs > 0
      ? Math.max(0, chainDelayMs - frontDelay) : 0;
    this.snapshot.attribution.status = frontDelay > 0
      ? HopAttributionStatus.OK : HopAttributionStatus.TRANSIENT;
    this.snapshot.attribution.checkedAt = Date.now();
    this.publish(ProxyRuntimeState.RUNNING);
  }

  private async cleanupAfterFailure(): Promise<void> {
    if (this.shutDown) {
      return;
    }
    this.stopStickyHeartbeat();
    this.blockNetworkTransition();
    this.snapshot.gateReason = '';
    // P0-APP-2 (proxy side): FAIL CLOSED. While a proxy mode is requested,
    // ArkWeb must stay pointed at 127.0.0.1:<mixedPort> even though the
    // kernel is dead — removing the override would let every socket escape
    // directly with the real device IP. Only an intentional DIRECT runtime
    // clears the override.
    if (this.mode === ProxyMode.DIRECT) {
      try {
        this.removeWebProxy().catch(() => {});
      } catch (err) {
        // Best effort.
      }
    } else {
      this.logWarn('cleanupAfterFailure: keeping ArkWeb proxy override pointed at the dead local port (fail-closed)');
    }
    await MihomoCore.stopAsync();
  }

  // --------------------------------------------------------------------------
  // sticky health integration (OpenWrt v3.1 mobile port)
  // --------------------------------------------------------------------------

  /**
   * Register the live topology + observed active route and start the sticky
   * heartbeat. Called once at the end of a successful startCore().
   */
  private async prepareStickyRuntime(live?: LiveGroupMembers): Promise<void> {
    // Reuse the membership captured by syncLiveActiveSelection() so this boot
    // does not fetch the same /proxies group documents again.
    const plan: AutoSelectPlan = await this.buildAutoSelectPlan(live);
    // Hand the freshly walked plan to the verified initial race so startCore
    // does not fetch the same live groups a second time.
    this.bootPlanCache = plan;
    this.applyStickyTopology(plan.candidates);
    // Restored measurements rank candidates only. Replaying them as fresh
    // successes would reset backoff and fabricate host-health evidence.
    if (plan.targetGroup.length > 0) {
      this.stickyTargetGroup = plan.targetGroup;
    }
    const active: string = this.snapshot.activeNode;
    // Probe-order priority: the route a REAL probe verified last session is
    // re-checked first, even when mihomo (`store-selected: false`) booted the
    // exit group on an arbitrary index-0 member. Observing it here keeps the
    // heartbeat / failover state anchored to a genuinely proven route instead
    // of that unverified default. It is NEVER trusted without a fresh probe:
    // the fail-closed gate still waits for the verified boot race.
    const preferred: string = this.bootFrontLoadName(plan.candidates);
    if (preferred.length > 0) {
      this.stickyHealth.observeActive(preferred, this.tierForName(preferred));
    } else if (active.length > 0) {
      this.stickyHealth.observeActive(active, this.tierForName(active));
    } else {
      // No live leaf resolved: never keep a stale active from a previous run.
      this.stickyHealth.observeActive('', PoolTier.FAR);
    }
    // A successful start implies the device is online; clear any stale
    // offline latch left by a previous run's network watcher event.
    this.stickyHealth.onNetworkChanged(true);
    this.startStickyHeartbeat();
  }

  /**
   * Apply the topology only when the candidate set actually changed.
   *
   * `prepareStickyRuntime()` registers the plan captured moments earlier and
   * the verified race then reuses that SAME plan; re-registering it was pure
   * duplicated work (and produced two identical `sticky topology:` log lines
   * on every boot). `setTopology` also prunes reputation, so skipping a no-op
   * call keeps the controller state stable.
   */
  private applyStickyTopologyIfChanged(candidates: Array<string>): void {
    if (candidates.length === this.stickyTopologyNames.size) {
      let unchanged: boolean = true;
      for (let i = 0; i < candidates.length; i++) {
        if (!this.stickyTopologyNames.has(candidates[i])) {
          unchanged = false;
          break;
        }
      }
      if (unchanged) {
        return;
      }
    }
    this.applyStickyTopology(candidates);
  }

  /** Build the two-tier NodeTopologyMeta lists from live candidates. */
  private applyStickyTopology(candidates: Array<string>): void {
    // The loaded pool carries PLAIN subscription names while chained-mode
    // candidates are structured chain names: build the bridge indexes ONCE so
    // every candidate recovers its real front host + provider.
    const indexes: NodeLookupIndexes = buildNodeLookupIndexes(this.getLoadedNodes());
    const near: Array<NodeTopologyMeta> = [];
    const far: Array<NodeTopologyMeta> = [];
    for (let i = 0; i < candidates.length; i++) {
      const meta: NodeTopologyMeta = this.buildTopologyMeta(candidates[i], indexes);
      if (meta.tier === PoolTier.NEAR) {
        near.push(meta);
      } else {
        far.push(meta);
      }
    }
    this.stickyHealth.setTopology(near, far);
    this.validatedPool.setMembers(candidates);
    this.scheduleValidatedPoolSave();
    // Exact NEAR/FAR split for diagnostics: a mis-parsed multi-segment label
    // (e.g. `落地出口 | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended`) used to land in
    // the FAR pool and sent boot probes to the US.
    this.logInfo('sticky topology: ' + near.length.toString() + ' near, ' +
      far.length.toString() + ' far');
    // Mirror the exact candidate names so external probes (manual 测 / 测速)
    // can tell whether the sticky controller knows a node before recording.
    this.stickyTopologyNames = new Set<string>();
    for (let i = 0; i < near.length; i++) {
      this.stickyTopologyNames.add(near[i].name);
    }
    for (let i = 0; i < far.length; i++) {
      this.stickyTopologyNames.add(far[i].name);
    }
  }

  /**
   * Topology metadata for one candidate. Chain names (`落地出口 | airport |
   * label`) resolve their matching PLAIN pool node for the shared front-host
   * (host-diversity EWMA) and provider keys.
   */
  private buildTopologyMeta(name: string, indexes: NodeLookupIndexes): NodeTopologyMeta {
    const parsed: StructuredNodeName = parseStructuredName(name);
    const label: string = parsed.role === 'plain' ? name : parsed.label;
    const transit: string = resolveTransitNameForChain(name);
    const frontName: string = transit.length > 0 ? transit : name;
    const frontNode: ProxyNode | undefined =
      resolveFrontNodeForCandidate(name, indexes.byName, indexes.byAirportLabel, indexes.byLabel);
    const selfNode: ProxyNode | undefined = indexes.byName.get(name);
    let frontHost: string = '';
    if (frontNode !== undefined) {
      frontHost = frontNode.server;
    } else if (selfNode !== undefined) {
      frontHost = selfNode.server;
    }
    let provider: string = parsed.airport;
    if (selfNode !== undefined && selfNode.airport.length > 0) {
      provider = selfNode.airport;
    } else if (frontNode !== undefined && frontNode.airport.length > 0) {
      provider = frontNode.airport;
    }
    const tier: PoolTier = isNearRegionLabel(label) ? PoolTier.NEAR : PoolTier.FAR;
    const meta: NodeTopologyMeta = {
      name: name,
      frontName: frontName,
      frontHost: frontHost,
      provider: provider,
      tier: tier
    };
    return meta;
  }

  /** Tier of a node name (structured labels drive the near-region test). */
  private tierForName(name: string): PoolTier {
    const parsed: StructuredNodeName = parseStructuredName(name);
    const label: string = parsed.role === 'plain' ? name : parsed.label;
    return isNearRegionLabel(label) ? PoolTier.NEAR : PoolTier.FAR;
  }

  /**
   * Healthy heartbeat cadence: the user's autoProbeIntervalSec while
   * foreground, floored at 90 s in background to protect battery/CPU. A
   * failing active node is re-probed on the fast burst instead (see
   * computeStickyRescheduleDelayMs) so a dead route fails over in ~15–20 s.
   */
  private normalHeartbeatIntervalSec(): number {
    if (this.appForeground) {
      return this.autoProbeIntervalSec;
    }
    return Math.max(this.autoProbeIntervalSec, Math.floor(STICKY_HEARTBEAT_BG_MS / 1000));
  }

  /** Arm (or re-arm) the single pending heartbeat timeout. */
  private scheduleStickyHeartbeat(delayMs: number): void {
    if (this.shutDown || this.poolTasksStopped || !this.stickyHeartbeatActive) { return; }
    if (this.stickyTimerId !== -1) {
      clearTimeout(this.stickyTimerId);
      this.stickyTimerId = -1;
    }
    const delay: number = Math.max(1000, Math.round(delayMs));
    this.stickyHeartbeatDueAt = Date.now() + delay;
    this.stickyTimerId = setTimeout((): void => {
      this.stickyTimerId = -1;
      this.stickyHeartbeatDueAt = 0;
      if (this.stickyTickPromise !== null) { return; }
      this.runStickyHeartbeatCycle();
    }, delay);
  }

  /**
   * One adaptive timeout cycle: probe, then reschedule with the delay the
   * fresh fail streak asks for (10 s burst after a failure, normal cadence
   * as soon as the active recovers).
   */
  private runStickyHeartbeatCycle(): void {
    if (this.shutDown || this.poolTasksStopped || this.state !== ProxyRuntimeState.RUNNING) {
      this.stopStickyHeartbeat();
      return;
    }
    this.stickyResumeProbePending = false;
    const generation: number = this.stickyHeartbeatGeneration;
    this.stickyHeartbeatNetworkEpoch = this.networkHandoffEpoch;
    const flight: Promise<void> = this.stickyTick();
    this.stickyTickPromise = flight;
    flight.then((): void => {
      if (this.stickyTickPromise === flight) { this.stickyTickPromise = null; }
      if (generation === this.stickyHeartbeatGeneration) {
        if (this.shutDown || this.poolTasksStopped || this.state !== ProxyRuntimeState.RUNNING) {
          this.stopStickyHeartbeat();
        } else if (this.stickyResumeProbePending && this.appForeground) {
          this.stickyResumeProbePending = false;
          this.scheduleStickyHeartbeat(1000);
        } else { this.rescheduleStickyHeartbeat(); }
      }
    }).catch((err: Object): void => {
      if (this.stickyTickPromise === flight) { this.stickyTickPromise = null; }
      this.logWarn('sticky heartbeat failed: ' + this.errText(err));
      if (generation === this.stickyHeartbeatGeneration) {
        if (this.shutDown || this.poolTasksStopped || this.state !== ProxyRuntimeState.RUNNING) {
          this.stopStickyHeartbeat();
        } else if (this.stickyResumeProbePending && this.appForeground) {
          this.stickyResumeProbePending = false;
          this.scheduleStickyHeartbeat(1000);
        } else { this.rescheduleStickyHeartbeat(); }
      }
    });
  }

  /** Pure scheduling seam (unit-tested via computeStickyRescheduleDelayMs). */
  private rescheduleStickyHeartbeat(): void {
    if (this.shutDown || this.poolTasksStopped) {
      this.stopStickyHeartbeat();
      return;
    }
    if (!this.stickyHeartbeatActive) {
      return;
    }
    const streak: number = this.stickyHealth.getActiveFailRounds();
    const online: boolean = !this.stickyHealth.isNetworkOffline();
    this.scheduleStickyHeartbeat(
      computeStickyRescheduleDelayMs(this.normalHeartbeatIntervalSec(), streak, online));
  }

  /** Start the adaptive heartbeat (idempotent). */
  private startStickyHeartbeat(): void {
    if (this.shutDown || this.poolTasksStopped || this.stickyHeartbeatActive) {
      return;
    }
    this.stickyHeartbeatActive = true;
    this.stickyTickCount = 0;
    this.scheduleStickyHeartbeat(this.normalHeartbeatIntervalSec() * 1000);
  }

  /** Stop the heartbeat, cancelling any pending timeout (no leaks). */
  private stopStickyHeartbeat(): void {
    this.stickyHeartbeatGeneration++;
    this.stickyHeartbeatActive = false;
    this.stickyResumeProbePending = false;
    this.stickyHeartbeatDueAt = 0;
    if (this.stickyTimerId !== -1) {
      clearTimeout(this.stickyTimerId);
      this.stickyTimerId = -1;
    }
  }

  /** Drop derived data only. A later background save must still contain
   * every retained measurement, including entries restored from disk. */
  trimMemoryCaches(): void {
    ProxyDiagnostics.trimForMemoryPressure();
    this.cachedMirroredDelays = null;
    this.cachedMirroredVersion = -1;
    this.cachedMirroredNodesRef = null;
  }

  /**
   * Foreground/background cadence hook. Preserve a pending earlier deadline
   * and maintenance progress so repeated app switching cannot starve checks.
   * The next completed check adopts the current foreground/background cadence.
   */
  setAppForeground(foreground: boolean): void {
    if (foreground && this.pendingPoolVersion !== 0) {
      this.schedulePendingLifecycleDrain();
    }
    if (this.appForeground === foreground) {
      return;
    }
    const networkChanged: boolean = this.stickyHeartbeatNetworkEpoch !== this.networkHandoffEpoch;
    this.appForeground = foreground;
    this.probeScheduler.configure(this.lifecycleGeneration, this.networkHandoffEpoch,
      this.effectiveProbeMode() === ProxyMode.CHAINED, foreground);
    if (foreground) { this.expediteHandoff?.(); }
    if (!foreground) {
      this.stickyResumeProbePending = false;
      this.probeScheduler.cancelBackgroundReserves();
      this.stopStandbyProbeKernel();
      this.manualProgress.flush();
      this.persistValidatedPool();
      this.clearPostBootPoolReplenish();
      this.clearPostBootSilentWarmup();
    } else if (this.state === ProxyRuntimeState.RUNNING && !this.shutDown && !this.poolTasksStopped) {
      this.schedulePostBootPoolReplenish(this.lifecycleGeneration);
    }
    if (!this.stickyHeartbeatActive) {
      return;
    }
    if (foreground) {
      if (this.stickyTickPromise !== null) {
        this.stickyResumeProbePending = true;
        return;
      }
      if (this.stickyTimerId !== -1) {
        if (networkChanged || this.stickyHeartbeatDueAt > Date.now() + 1000) {
          this.scheduleStickyHeartbeat(1000);
        }
      } else {
        this.stickyResumeProbePending = true;
      }
      return;
    }
    if (this.stickyTimerId === -1) {
      // An in-flight check owns rearming; do not create a competing timer.
      return;
    }
    const nextDelay: number = computeStickyRescheduleDelayMs(
      this.normalHeartbeatIntervalSec(), this.stickyHealth.getActiveFailRounds(),
      !this.stickyHealth.isNetworkOffline());
    if (this.stickyHeartbeatDueAt > Date.now() + nextDelay) {
      this.scheduleStickyHeartbeat(nextDelay);
    }
  }

  /**
   * One heartbeat: dual-URL active probe + 3-consecutive-round anti-flap
   * failover. Each healthy tick also runs the bounded
   * promotion/proactive evaluation (cooldowns gate the actual switch).
   *
   * Chained mode wires a REAL 1-hop front probe so a 2-hop exit hiccup is
   * attributed to the exit/transit hop and never poisons the shared front-host
   * EWMA of a healthy airport.
   *
   * Healthy ticks advance at most eight reserve candidates per minute,
   * at concurrency four. Background ticks probe one reserve candidate.
   * Manual operations preempt remaining queued probes.
   */
  private async stickyTick(): Promise<void> {
    // P1-PROXY-5: a slow probe round (up to 6 s) can outlive the 20 s timer;
    // a re-entrant tick would double the probe load and race the sticky
    // state machine. Single-flight guard, always released in `finally`.
    if (this.stickyTickRunning) {
      return;
    }
    this.stickyTickRunning = true;
    const generation: number = this.lifecycleGeneration;
    const tap: number = this.manualSelectionRevision;
    const epoch: number = this.networkHandoffEpoch;
    const revision: number = this.selectionRevision;
    const current = (): boolean => generation === this.lifecycleGeneration && tap === this.manualSelectionRevision &&
      epoch === this.networkHandoffEpoch && this.state === ProxyRuntimeState.RUNNING && !this.poolTasksStopped &&
      !this.snapshot.networkTransitionPending && !this.selectionLocked() && !this.autoSelecting;
    try {
      if (!current() || this.isPoolMaintenanceRunning() || this.probeAdmissionRunning) {
        return;
      }
      // P1-PROXY-4: re-read the LIVE leaf before probing. A manual tap, a
      // hot reload or an external controller call may have changed the
      // selected chain without the sticky controller observing it.
      await this.syncLiveActiveSelection(this.snapshot.activeGroup);
      if (!current() || revision !== this.selectionRevision) { return; }
      const liveLeaf: string = this.snapshot.activeNode;
      if (liveLeaf.length > 0 && liveLeaf !== this.stickyHealth.getActiveNode()) {
        this.stickyHealth.observeActive(liveLeaf, this.tierForName(liveLeaf));
        this.logInfo('sticky observed live leaf change: ' + liveLeaf);
      }
      const unchanged = (): boolean => current() && revision === this.selectionRevision &&
        this.snapshot.activeNode === liveLeaf;
      const probeFn: StickyProbeFn = async (name: string, url: string, timeoutMs: number): Promise<number> => {
        if (!unchanged()) { return STICKY_PROBE_OFFLINE; }
        const priority: ProbePriority = name === liveLeaf ? ProbePriority.ACTIVE :
          (this.appForeground ? ProbePriority.RESERVE : ProbePriority.BACKGROUND);
        const result: number = await this.probeDelay(name, url, timeoutMs, false, undefined, priority);
        return unchanged() ? result : STICKY_PROBE_OFFLINE;
      };
      const switchFn: StickySwitchFn = (name: string, tier: PoolTier, reason: string): Promise<boolean> =>
        unchanged() ? this.stickySwitch(name, tier, reason) : Promise.resolve(false);
      const decision: StickyTickDecision =
        await this.stickyHealth.tickActiveHealth(probeFn, switchFn, probeFn);
      if (!current() || (!decision.switched && !unchanged())) { return; }
      this.applyStickyDecision(decision);
      let proactiveSwitched: boolean = false;
      const healthy: boolean = decision.action === STICKY_ACTION_KEEP ||
        decision.action === STICKY_ACTION_RECOVERED;
      // Keep the active route health check and emergency failover above.
      // Delay only speculative comparisons while a user sweep owns the pool.
      if (healthy && !decision.switched && this.appForeground && this.manualProbePasses === 0) {
        proactiveSwitched = await this.patrolLatency(liveLeaf, probeFn,
          (): boolean => this.manualProbePasses === 0 && unchanged());
        if (!current() || (!proactiveSwitched && !unchanged())) { return; }
      }
      if (healthy && !decision.switched && !proactiveSwitched && this.appForeground) {
        await this.maintainValidatedPool(generation);
        if (generation !== this.lifecycleGeneration || this.state !== ProxyRuntimeState.RUNNING) { return; }
      }
      // SILENT <10-ALIVE SCREEN (iter51): when the confirmed-alive pool drops
      // below the floor, run a gentle bounded 204 screening pass
      // (CHAINED tops the pool up first when dead slots can be replaced).
      // It runs AFTER this tick's active/failover probes (never concurrently)
      // and is skipped on a switch tick so the fresh route can settle; the
      // pass's own floor check makes a healthy full pool a no-op.
      if (!decision.switched && !proactiveSwitched && this.appForeground) {
        await this.maybeRunSilentPoolScreen('sticky-tick');
        if (generation !== this.lifecycleGeneration ||
          this.state !== ProxyRuntimeState.RUNNING) {
          return;
        }
      }
      this.persistStickyState(decision.switched || proactiveSwitched);
    } finally {
      this.stickyTickRunning = false;
      // P2-PROXY-18: the timed pool refresh is attempted on EVERY tick —
      // including failing/exhausted ones — so a long outage cannot postpone
      // the 30-minute provider refresh indefinitely. Its own single-flight
      // guard + due check keep it a no-op otherwise.
      this.maybeStartTimedPoolRefresh(generation);
    }
  }

  /**
   * Compare a bounded set of challengers on the primary URL. A successful
   * comparison still requires multi-probe validation and a final live check.
   */
  private async patrolLatency(active: string, probe: StickyProbeFn, current: () => boolean): Promise<boolean> {
    const policy = DEFAULT_MOBILE_STICKY_POLICY;
    if (!this.appForeground || !this.autoSwitchEnabled || !this.stickyHealth.isProactiveEnabled() || !active ||
      this.stickyHealth.elapsedSeconds() < policy.emergencyMinGapSec) { return false; }
    const names: Array<string> = [];
    this.stickyTopologyNames.forEach((name: string): void => {
      if (name !== active && this.stickyHealth.eligible(name) &&
        (this.mode !== ProxyMode.CHAINED || isStrictLandingChainName(name))) { names.push(name); }
    });
    if (names.length === 0) { return false; }
    // Revisit fast rows and rotate the other slots so an untested tail cannot starve.
    const count: number = this.appForeground ? PATROL_BATCH_SIZE : 2;
    const targets: Array<string> = orderByLatencyHint(names, this.measuredDelays).slice(0, count / 2);
    for (let i = 0; i < names.length && targets.length < count; i++) {
      const name: string = names[this.stickyTickCount++ % names.length];
      if (targets.indexOf(name) < 0) { targets.push(name); }
    }
    targets.unshift(active);
    const rows: Array<RouteSample> = await compareProbeWindow(targets, this.appForeground ? 3 : 2,
      policy.probeMaxBudgetMs, MANUAL_GRACE_AFTER_FIRST_MS, active,
      (name: string, remaining: number): Promise<number> => probe(name, PRIMARY_PROBE_URL, remaining), current);
    if (!current()) { return false; }
    let baseline: number = 0;
    for (const row of rows) {
      // A healthy dual-URL heartbeat already proved the incumbent this tick.
      if (row.name === active && !validLatency(row.delay)) { continue; }
      this.recordMeasuredDelay(row.name, row.delay);
      if (row.name === active) { baseline = row.delay; }
      else { this.stickyHealth.recordChainProbe(row.name, row.delay); }
    }
    if (!validLatency(baseline)) { return false; }
    this.updateActiveSnapshot(active, baseline);
    this.publish(this.state);
    const qualifies = (row: RouteSample): boolean => this.stickyHealth.canUpgrade(active, baseline, row,
      this.tierForName(active) === PoolTier.FAR && this.tierForName(row.name) === PoolTier.NEAR);
    for (const row of rows) {
      if (row.name !== active && validLatency(row.delay) && !qualifies(row)) {
        this.logUpgradeRejection(active, baseline, row);
      }
    }
    const candidates: Array<string> = rows.filter(qualifies).map((row: RouteSample): string => row.name);
    const verified: Array<RouteSample> = await this.stickyHealth.compareVerified(candidates, probe, current,
      policy.probeMaxBudgetMs, MANUAL_GRACE_AFTER_FIRST_MS);
    if (!current()) { return false; }
    for (const row of verified) { this.recordMeasuredDelay(row.name, row.delay); }
    for (const row of verified) {
      if (!qualifies(row)) { continue; }
      if (await this.stickySwitch(row.name, this.tierForName(row.name), 'latency upgrade')) { return true; }
      this.logWarn('auto-switch reject candidate=' + row.name + ' reason=notCommitted');
      if (!current()) { return false; }
    }
    return false;
  }

  private logUpgradeRejection(active: string, baseline: number, row: RouteSample): void {
    const policy = DEFAULT_MOBILE_STICKY_POLICY;
    const activeStats: NodeHealthStats | null = this.stickyHealth.computeStats(active);
    const candidateStats: NodeHealthStats | null = this.stickyHealth.computeStats(row.name);
    const gain = AutoSwitchPolicy.evaluateGain(baseline, row.delay, this.autoSwitchGainMs);
    const degraded: boolean = baseline >= policy.proactiveDegradedMedianMs ||
      (activeStats !== null && activeStats.successRate < policy.proactiveDegradedSuccess);
    const minimumSamples: number = degraded ? policy.proactiveMinSamples : policy.fastUpgradeMinSamples;
    const minimumSpan: number = degraded ? policy.proactiveMinSpanSec : 0;
    const hostIndependent: boolean = activeStats !== null && candidateStats !== null &&
      activeStats.host !== 'unknown' && candidateStats.host !== 'unknown' &&
      activeStats.host !== candidateStats.host;
    const age: number = candidateStats !== null ? Date.now() / 1000 - candidateStats.lastAt : Number.MAX_SAFE_INTEGER;
    const dwell: number = this.stickyHealth.elapsedSeconds();
    const cooldown: number = this.stickyHealth.getProactiveCooldownSec();
    let reason: string = 'gain/minGain';
    if (candidateStats === null || candidateStats.samples < minimumSamples) {
      reason = 'samples';
    } else if (candidateStats.spanSec < minimumSpan || age < 0 || age > 30) {
      reason = 'span';
    } else if (candidateStats.successRate < policy.proactiveMinSuccess) {
      reason = 'success';
    } else if (!hostIndependent) {
      reason = 'host';
    } else if (dwell < 60) {
      reason = 'dwell';
    } else if (dwell < cooldown) {
      reason = 'cooldown';
    }
    this.logInfo('auto-switch reject candidate=' + row.name + ' reason=' + reason +
      ' activeMedian=' + gain.activeMedianMs.toString() + ' candidateMedian=' +
      gain.candidateMedianMs.toString() + ' gain=' + gain.gainMs.toString() +
      ' minGain=' + gain.minGainMs.toString() + ' samples=' +
      (candidateStats !== null ? candidateStats.samples : 0).toString() +
      ' span=' + (candidateStats !== null ? candidateStats.spanSec : 0).toString() +
      ' hostIndependent=' + (hostIndependent ? '1' : '0') + ' success=' +
      (candidateStats !== null ? candidateStats.successRate.toFixed(2) : '0') +
      ' cooldown=' + cooldown.toString() + ' dwell=' + dwell.toFixed(1));
  }

  private async stickySwitch(nodeName: string, tier: PoolTier, reason: string): Promise<boolean> {
    if (this.state !== ProxyRuntimeState.RUNNING || this.selectionLocked() || this.autoSelecting ||
      (this.mode === ProxyMode.CHAINED && !isStrictLandingChainName(nodeName))) {
      return false;
    }
    const group: string = this.stickyTargetGroup.length > 0
      ? this.stickyTargetGroup : this.snapshot.activeGroup;
    if (group.length === 0) {
      return false;
    }
    const previous: string = this.snapshot.activeNode;
    const generation: number = this.lifecycleGeneration;
    const epoch: number = this.networkHandoffEpoch;
    const id: number = NetworkWatcher.currentNetId();
    const revision: number = this.selectionRevision;
    const tap: number = this.manualSelectionRevision;
    const emergency: boolean = isEmergencyFailoverReason(reason);
    const manual: boolean = reason === 'pool-replenish';
    const current = (): boolean => this.routeCurrent(generation, epoch, id) && revision === this.selectionRevision &&
      this.snapshot.activeNode === previous && tap === this.manualSelectionRevision &&
      !this.busy && !this.autoSelecting && !this.snapshot.networkTransitionPending;
    let fresh: number = await this.probeDelay(nodeName, PRIMARY_PROBE_URL, PROBE_TIMEOUT_MS, false,
      undefined, ProbePriority.ACTIVE);
    if (!validLatency(fresh) || !current()) { return false; }
    this.recordMeasuredDelay(nodeName, fresh);
    if (!emergency && previous.length > 0) {
      let baseline: number = await this.probeDelay(previous, PRIMARY_PROBE_URL, PROBE_TIMEOUT_MS, false,
        undefined, ProbePriority.ACTIVE);
      if (!current() || baseline === STICKY_PROBE_OFFLINE) { return false; }
      if (!validLatency(baseline) && manual) {
        baseline = await this.probeDelay(previous, FALLBACK_PROBE_URL, PROBE_TIMEOUT_MS, false);
        if (!current() || baseline === STICKY_PROBE_OFFLINE) { return false; }
        if (validLatency(baseline)) {
          fresh = await this.probeDelay(nodeName, FALLBACK_PROBE_URL, PROBE_TIMEOUT_MS, false);
          if (!current() || !validLatency(fresh)) { return false; }
          this.recordMeasuredDelay(nodeName, fresh);
        }
      }
      if (validLatency(baseline)) {
        this.recordMeasuredDelay(previous, baseline);
        this.updateActiveSnapshot(previous, baseline);
        const promotion: boolean = this.tierForName(previous) === PoolTier.FAR && tier === PoolTier.NEAR;
        const sample: RouteSample = { name: nodeName, delay: fresh, score: 0 };
        if (fresh >= baseline || (!manual && !this.stickyHealth.canUpgrade(previous, baseline, sample, promotion))) {
          this.publish(this.state);
          return false;
        }
      } else if (!manual) { return false; }
    }
    if (!manual && !this.stickyHealth.isAutoSwitchEnabled()) { return false; }
    const delay: number = await this.selectVerifiedRoute(group, nodeName, generation, epoch, id);
    if (delay <= 0 || !this.routeCurrent(generation, epoch, id) ||
      tap !== this.manualSelectionRevision || this.busy) { return false; }
    if (!emergency) {
      if (!manual) { this.stickyHealth.markUpgrade(previous); }
      this.stickyHealth.observeActive(nodeName, tier);
      this.stickyHealth.recordChainProbe(nodeName, fresh);
    }
    this.updateActiveSnapshot(nodeName, fresh);
    this.clearSelectionErrors();
    this.publish(ProxyRuntimeState.RUNNING, true);
    this.logInfo('sticky switch -> ' + nodeName + ' (' + reason + ')');
    if (shouldCloseConnectionsOnSwitch(reason, emergency)) {
      await this.closeConnectionsForDeadProxy(previous);
      if (!this.routeCurrent(generation, epoch, id) || revision + 1 !== this.selectionRevision ||
        tap !== this.manualSelectionRevision) { return false; }
    }
    return true;
  }

  /** Close only connections proven to traverse the dead proxy. */
  private async closeConnectionsForDeadProxy(deadName: string): Promise<void> {
    if (deadName.length === 0) {
      this.logWarn('dead-route cleanup skipped: missing proxy identity');
      return;
    }
    const result: ControlResult = await this.control('/connections', http.RequestMethod.GET);
    if (!result.ok || result.body.length === 0) {
      this.logWarn('dead-route cleanup skipped: connection inventory unavailable');
      return;
    }
    const ids: Array<string> = ProxyManagerImpl.deadProxyConnectionIds(result.body, deadName);
    if (ids.length === 0) {
      return;
    }
    for (let i = 0; i < ids.length; i++) {
      await this.control('/connections/' + ids[i], http.RequestMethod.DELETE);
    }
    this.logInfo('closed ' + ids.length.toString() + ' dead connections for ' + deadName);
  }

  /**
   * Parse a `GET /connections` body and return the ids whose `chains` array
   * contains `deadName`. Pure + defensive (malformed entries are skipped).
   */
  static deadProxyConnectionIds(body: string, deadName: string): Array<string> {
    const ids: Array<string> = [];
    try {
      const parsed = JSON.parse(body) as ConnectionsBody;
      const conns: Array<Object> = parsed.connections !== undefined &&
        parsed.connections !== null && Array.isArray(parsed.connections)
        ? parsed.connections : [];
      for (let i = 0; i < conns.length; i++) {
        const row: Record<string, Object> = conns[i] as Record<string, Object>;
        const idRaw: Object | undefined = row['id'];
        const chainsRaw: Object | undefined = row['chains'];
        if (idRaw === undefined || chainsRaw === undefined || !Array.isArray(chainsRaw)) {
          continue;
        }
        const chains: Array<Object> = chainsRaw as Array<Object>;
        for (let j = 0; j < chains.length; j++) {
          if (chains[j] === deadName) {
            ids.push(String(idRaw));
            break;
          }
        }
      }
    } catch (err) {
      // A malformed inventory is not evidence that every connection is dead.
    }
    return ids;
  }

  /**
   * Clear the transient "no verified replacement" banner once the live route
   * is healthy or has switched. Keep unrelated notices such as a dead tap.
   */
  private clearFailoverExhaustedError(): void {
    this.clearBusyError();
    if (this.lastError === FAILOVER_EXHAUSTED_ERROR) { this.lastError = ''; }
    if (this.snapshot.lastError === FAILOVER_EXHAUSTED_ERROR) { this.snapshot.lastError = ''; }
  }

  /** Project a sticky decision onto the live ProxySnapshot. */
  private applyStickyDecision(decision: StickyTickDecision): void {
    if (decision.action === STICKY_ACTION_OFFLINE || decision.delayMs === STICKY_PROBE_OFFLINE) {
      this.controllerOfflineStreak++;
      if (this.appForeground && this.controllerOfflineStreak >= 2 &&
        !this.snapshot.networkTransitionPending && !this.busy && !this.poolTasksStopped) {
        this.controllerOfflineStreak = 0;
        this.ensureKernelAlive().catch((err: Object): void => {
          this.logWarn('foreground controller heal failed: ' + this.errText(err));
        });
      }
    } else {
      this.controllerOfflineStreak = 0;
    }
    // P2-15 (emergency path): a heartbeat-confirmed DEATH of the previously
    // live route must be written as `0` even when the decision is a FAILOVER_*
    // one. The `switched` branch below returns early, and with a 1-round fail
    // threshold (`consecutiveFailThreshold === 1`) the ACTIVE_FAILING rounds
    // that normally record the 0 never happen — so without this a stale
    // positive `measuredDelays` sample would keep the dead chain counted alive
    // by `inspectChainedPoolHealth` / the ChainBuilder champion pin.
    if (shouldRecordDeadRouteOnFailover(decision.isEmergencyFailover, decision.delayMs) &&
      decision.active.length > 0) {
      this.recordMeasuredDelay(decision.active, 0);
    }
    if (decision.switched && decision.switchedTo.length > 0) {
      // The failover decision carries the FAILED route's delay (<= 0) while
      // stickySwitch() has ALREADY probed the NEW route and set a fresh
      // activeDelayMs. Only overwrite the latency when this decision carries a
      // real positive measurement; otherwise a successful emergency failover
      // would reset the hero/node list to 未测速 right after it proved the new
      // route. Node + attribution names always follow the switch.
      const adoptedDelay: number =
        resolveSwitchedActiveDelayMs(this.snapshot.activeDelayMs, decision.delayMs);
      if (adoptedDelay > 0) {
        this.updateActiveSnapshot(decision.switchedTo, adoptedDelay);
      } else {
        this.snapshot.activeNode = decision.switchedTo;
        if (this.mode === ProxyMode.CHAINED) {
          const front: string = resolveTransitNameForChain(decision.switchedTo);
          this.snapshot.attribution.activeChainName = decision.switchedTo;
          this.snapshot.attribution.activeFrontName =
            front.length > 0 ? front : decision.switchedTo;
        }
      }
      // A switch was just verified: report a healthy chain/front pair and drop
      // a previous failover-exhausted banner (the live route recovered).
      this.clearFailoverExhaustedError();
      if (this.mode === ProxyMode.CHAINED) {
        this.snapshot.attribution.status = HopAttributionStatus.OK;
        this.snapshot.attribution.checkedAt = Date.now();
      }
      this.publish(ProxyRuntimeState.RUNNING, true);
      this.logInfo('sticky ' + decision.action + ': ' + decision.detail);
      return;
    }
    // P1-7: a failed emergency failover must NEVER be silent. `failover
    // exhausted` / `switch failed` / `failover deferred` used to match no
    // branch — no log, no publish, no lastError — so the pill stayed green
    // while every page load hung on a dead route.
    if (decision.action === STICKY_ACTION_FAILOVER_EXHAUSTED ||
      decision.action === STICKY_ACTION_SWITCH_FAILED ||
      decision.action === STICKY_ACTION_FAILOVER_DEFERRED) {
      this.logWarn('sticky ' + decision.action + ': ' + decision.detail);
      if (decision.action === STICKY_ACTION_FAILOVER_EXHAUSTED) {
        // Surface the actionable failure: no verified replacement exists.
        this.lastError = FAILOVER_EXHAUSTED_ERROR;
        this.snapshot.lastError = FAILOVER_EXHAUSTED_ERROR;
        this.blockNetworkTransition();
        this.publish(ProxyRuntimeState.ERROR);
        return;
      }
      this.publish(ProxyRuntimeState.RUNNING);
    }
    const activeAction: boolean = decision.action === STICKY_ACTION_KEEP ||
      decision.action === STICKY_ACTION_RECOVERED ||
      decision.action === STICKY_ACTION_ACTIVE_FAILING;
    if (activeAction && decision.delayMs > 0) {
      this.recordMeasuredDelay(this.snapshot.activeNode, decision.delayMs);
      this.updateActiveSnapshot(this.snapshot.activeNode, decision.delayMs);
      // The live route answered: a stale "no verified replacement" banner is
      // no longer true. Scoped so deliberate notices (e.g. a dead-tap
      // OUT_OF_POOL notice) are never silently dropped.
      this.clearFailoverExhaustedError();
      this.publish(ProxyRuntimeState.RUNNING, true);
    }
    // P2-15: a fresh heartbeat DEATH of the live chain must not be masked by a
    // stale positive sample in `measuredDelays` (a boot-race / manual
    // auto-select positive that later died). Record the failure as `0` so
    // `inspectChainedPoolHealth` and the ChainBuilder champion pin see it.
    if (shouldRecordStickyFailure(decision.action, decision.delayMs)) {
      const activeName: string = this.snapshot.activeNode;
      if (activeName.length > 0) {
        this.recordMeasuredDelay(activeName, 0);
      }
    }
    // Accurate hop attribution for the UI: an exit/transit fault keeps the
    // chain red but the front hop green (and its delay is surfaced). Only
    // active-probe outcomes carry a meaningful attribution; advisory
    // decisions (no-candidate / deferred / skipped) leave it untouched.
    if (this.mode === ProxyMode.CHAINED && ProxyManagerImpl.hasAttribution(decision.action)) {
      const previousStatus: HopAttributionStatus = this.snapshot.attribution.status;
      this.applyAttribution(decision);
      // P1-8: `applyAttribution` only mutates the shared snapshot object; no
      // listener was notified, so 链路检测 kept rendering the stale `OK` until
      // the next unrelated publish. Publish when the status actually changed.
      if (this.snapshot.attribution.status !== previousStatus) {
        this.publish(ProxyRuntimeState.RUNNING);
      }
    }
    if (decision.action === STICKY_ACTION_ACTIVE_FAILING ||
      decision.action === STICKY_ACTION_OFFLINE) {
      this.logWarn('sticky ' + decision.action + ': ' + decision.detail);
    }
  }

  /** Actions produced by an active-node probe (carry a real attribution). */
  private static hasAttribution(action: string): boolean {
    return action === STICKY_ACTION_KEEP || action === STICKY_ACTION_RECOVERED ||
      action === STICKY_ACTION_ACTIVE_FAILING || action === STICKY_ACTION_OFFLINE;
  }

  /** Map the tick's attribution token onto the live HopAttributionResult. */
  private applyAttribution(decision: StickyTickDecision): void {
    let status: HopAttributionStatus = HopAttributionStatus.UNKNOWN;
    if (decision.attributionStatus === STICKY_ATTRIBUTION_OK) {
      status = HopAttributionStatus.OK;
    } else if (decision.attributionStatus === STICKY_ATTRIBUTION_FRONT_FAIL) {
      status = HopAttributionStatus.FRONT_FAIL;
    } else if (decision.attributionStatus === STICKY_ATTRIBUTION_EXIT_OR_TRANSIT_FAIL) {
      status = HopAttributionStatus.EXIT_OR_TRANSIT_FAIL;
    } else if (decision.attributionStatus === STICKY_ATTRIBUTION_OFFLINE) {
      status = HopAttributionStatus.OFFLINE;
    } else {
      return;
    }
    this.snapshot.attribution.status = status;
    this.snapshot.attribution.checkedAt = Date.now();
    if (decision.frontDelayMs > 0) {
      this.snapshot.attribution.frontDelayMs = decision.frontDelayMs;
      const chainDelay: number = this.snapshot.attribution.chainDelayMs;
      this.snapshot.attribution.overheadMs = chainDelay > decision.frontDelayMs
        ? chainDelay - decision.frontDelayMs : 0;
    }
  }

  /** Refresh activeNode/activeDelayMs/attribution after a probe or switch. */
  private updateActiveSnapshot(nodeName: string, delayMs: number): void {
    this.snapshot.activeNode = nodeName;
    this.snapshot.activeDelayMs = delayMs > 0 ? delayMs : 0;
    if (this.mode === ProxyMode.CHAINED) {
      const front: string = resolveTransitNameForChain(nodeName);
      const frontName: string = front.length > 0 ? front : nodeName;
      if (this.snapshot.attribution.activeChainName !== nodeName || !validLatency(delayMs)) {
        this.snapshot.attribution.frontDelayMs = 0;
        this.snapshot.attribution.overheadMs = 0;
        this.snapshot.attribution.chainDelayMs = 0;
        this.snapshot.attribution.status = HopAttributionStatus.UNKNOWN;
        this.snapshot.attribution.checkedAt = 0;
      }
      this.snapshot.attribution.activeChainName = nodeName;
      this.snapshot.attribution.activeFrontName = frontName;
      if (delayMs > 0) {
        this.snapshot.attribution.chainDelayMs = delayMs;
        const frontDelay: number = this.snapshot.attribution.frontDelayMs;
        this.snapshot.attribution.overheadMs = frontDelay > 0 ? Math.max(0, delayMs - frontDelay) : 0;
        this.snapshot.attribution.status = HopAttributionStatus.OK;
        this.snapshot.attribution.checkedAt = Date.now();
      }
    }
  }

  // --------------------------------------------------------------------------
  // silent timed pool refresh (30 min)
  // --------------------------------------------------------------------------

  /**
   * Kick the silent 30-minute pool refresh when due. Fire-and-forget: the
   * heartbeat never awaits network fetches or a kernel reload.
   */
  private maybeStartTimedPoolRefresh(generation: number): void {
    if (this.shutDown || this.poolTasksStopped || !this.appForeground || generation !== this.lifecycleGeneration ||
      this.state !== ProxyRuntimeState.RUNNING || this.timedRefreshRunning ||
      this.subs === null || this.busy || this.autoSelecting || this.replenishingPool) {
      return;
    }
    if (this.routeWriting || this.probeAdmissionRunning || this.snapshot.networkTransitionPending) { return; }
    const now: number = Date.now();
    if (this.pendingPoolVersion !== 0 && this.hotReloadSupported && now >= this.hotReloadCooldownUntil) {
      this.schedulePendingLifecycleDrain();
    }
    if (now - this.lastTimedPoolRefreshAt < TIMED_POOL_REFRESH_MS) {
      return;
    }
    this.lastTimedPoolRefreshAt = now;
    this.silentTimedPoolRefresh(generation).catch((err: Object): void => {
      this.logWarn('silent pool refresh failed: ' + this.errText(err));
    });
  }

  /** Download once. A displaced apply resumes from the latest local data. */
  private async silentTimedPoolRefresh(generation: number): Promise<void> {
    const subs: Subscriptions | null = this.subs;
    if (subs === null || !this.appForeground || this.timedRefreshRunning || this.poolTasksStopped ||
      generation !== this.lifecycleGeneration || this.state !== ProxyRuntimeState.RUNNING) {
      return;
    }
    this.timedRefreshRunning = true;
    const tap: number = this.manualSelectionRevision;
    const epoch: number = this.networkHandoffEpoch;
    try {
      const summary: BatchRefreshSummary =
        await subs.refreshAllSubscriptions(TIMED_REFRESH_CONCURRENCY);
      if (summary.succeeded <= 0 || generation !== this.lifecycleGeneration || this.poolTasksStopped) { return; }
      this.pendingPoolVersion = ++this.downloadedPoolVersion;
    } finally {
      this.timedRefreshRunning = false;
      this.schedulePendingLifecycleDrain();
      this.scheduleForegroundKernelHeal();
    }
    if (tap === this.manualSelectionRevision && epoch === this.networkHandoffEpoch) {
      await this.applyPendingPoolRefresh();
    }
  }

  private poolRefreshReady(): boolean {
    return !this.poolTasksStopped && this.state === ProxyRuntimeState.RUNNING && this.appForeground &&
      this.networkObservationSettled && !this.pendingAutomationEval && !this.snapshot.networkTransitionPending &&
      this.snapshot.verifiedExitReady === true && !this.pendingPoolChanged && !this.isKernelLifecycleBusy(false);
  }

  private async applyPendingPoolRefresh(): Promise<boolean> {
    const version: number = this.pendingPoolVersion;
    if (version === 0 || this.timedRefreshRunning || !this.hotReloadSupported || !this.poolRefreshReady() ||
      Date.now() < this.hotReloadCooldownUntil) { return false; }
    const generation: number = this.lifecycleGeneration;
    const tap: number = this.manualSelectionRevision;
    const epoch: number = this.networkHandoffEpoch;
    const current = (): boolean => generation === this.lifecycleGeneration && tap === this.manualSelectionRevision &&
      epoch === this.networkHandoffEpoch && version === this.pendingPoolVersion && this.poolRefreshReady();
    this.timedRefreshRunning = true;
    try {
      if (this.getLoadedConfigDigest() === this.appliedConfigDigest) {
        this.pendingPoolVersion = 0;
        return true;
      }
      const cfg: ActiveConfigResult = await this.buildActiveConfig(false, true);
      // A tap during the build invalidates the candidate, not the download.
      if (!current()) { return false; }
      if (!cfg.ok) {
        this.hotReloadCooldownUntil = Date.now() + HOT_RELOAD_FAILURE_COOLDOWN_MS;
        this.logWarn('timed pool refresh: config rebuild failed: ' +
          (cfg.error !== undefined ? cfg.error : 'unknown'));
        return false;
      }
      // The builder strips unsafe rules, remote providers and dangling
      // members. Different inputs can therefore emit exactly the live YAML.
      if (cfg.digest === this.appliedConfigDigest ||
        (cfg.standardYamlDigest.length > 0 && cfg.standardYamlDigest === this.appliedStandardYamlDigest)) {
        this.recordAppliedPool(cfg);
        this.pendingPoolVersion = 0;
        return true;
      }
      // Only the verified candidate commit advances appliedConfigDigest.
      // Never restart a healthy kernel after a rejected background PUT.
      const reloaded: boolean = await this.hotReloadConfig(cfg, true);
      if (version === this.pendingPoolVersion) {
        if (reloaded) {
          this.pendingPoolVersion = 0;
        } else if (current()) {
          this.hotReloadCooldownUntil = Date.now() + HOT_RELOAD_FAILURE_COOLDOWN_MS;
        }
      }
      return reloaded;
    } catch (err) {
      // A deterministic build failure must not spin the microtask drain.
      if (current()) { this.hotReloadCooldownUntil = Date.now() + HOT_RELOAD_FAILURE_COOLDOWN_MS; }
      this.logWarn('pool refresh apply failed: ' + this.errText(err));
      return false;
    } finally {
      this.timedRefreshRunning = false;
      this.schedulePendingLifecycleDrain();
      this.scheduleForegroundKernelHeal();
    }
  }

  private scheduleForegroundKernelHeal(): void {
    if (!this.foregroundKernelHealPending) { return; }
    this.foregroundKernelHealPending = false;
    if (!this.appForeground) { return; }
    if (this.shutDown || this.poolTasksStopped || this.state !== ProxyRuntimeState.RUNNING) { return; }
    this.ensureKernelAlive().catch((err: Object): void => {
      this.logWarn('deferred foreground kernel heal failed: ' + this.errText(err));
    });
  }

  /** `PUT /configs?force=false` with `{ path }` — zero-disconnect reload. */
  private async applyKernelConfig(path: string): Promise<boolean> {
    const result: ControlResult = await this.control('/configs?force=false', http.RequestMethod.PUT,
      JSON.stringify({ path: path }));
    this.lastApplyKernelStatusCode = result.statusCode !== undefined ? result.statusCode : 0;
    return result.ok;
  }

  private async hotReloadConfig(cfg: ActiveConfigResult, background: boolean = false): Promise<boolean> {
    const startedAt: number = Date.now();
    const generation: number = this.lifecycleGeneration;
    if (this.hotReloadCapabilityGeneration !== generation) {
      this.hotReloadCapabilityGeneration = generation;
      this.hotReloadSupported = true;
      this.hotReloadCapabilityChecked = false;
      this.lastHotReloadRejectReason = '';
      this.lastApplyKernelStatusCode = 0;
    }
    if (!this.hotReloadSupported) {
      if (background && startedAt < this.hotReloadCooldownUntil) {
        return false;
      }
      this.hotReloadCooldownUntil = startedAt + HOT_RELOAD_FAILURE_COOLDOWN_MS;
      if (this.lastHotReloadRejectReason.length === 0) {
        this.lastHotReloadRejectReason = 'unsupported' +
          this.lastApplyKernelStatusCode.toString();
        ProxyDiagnostics.record('hot_reload_unsupported', true,
          this.lastApplyKernelStatusCode, 0, this.lastHotReloadRejectReason);
      }
      return false;
    }
    if (background && startedAt < this.hotReloadCooldownUntil) {
      ProxyDiagnostics.record('hot_reload_cooldown_skip', true, 0, 0, 'cooldown');
      return false;
    }
    const epoch: number = this.networkHandoffEpoch;
    const id: number = NetworkWatcher.currentNetId();
    const old: string = this.snapshot.activeNode;
    const group: string = this.stickyTargetGroup.length > 0 ? this.stickyTargetGroup : this.snapshot.activeGroup;
    const active: string = this.filesDir + ACTIVE_CONFIG_FILENAME;
    const candidate: string = active + '.candidate';
    const snap: ProxySettingsSnapshot | undefined = cfg.candidateSettings;
    const nodes: Array<ProxyNode> | undefined = cfg.candidateNodes;
    if (!this.routeCurrent(generation, epoch, id) || this.routeWriting || this.snapshot.networkTransitionPending ||
      !this.snapshot.verifiedExitReady || !old || !group || !snap || !nodes || !cfg.candidateYaml ||
      cfg.exitGroup !== this.snapshot.activeGroup || cfg.controllerPort !== this.snapshot.controllerPort ||
      cfg.mixedPort !== this.snapshot.mixedPort || cfg.candidateRevision !== this.selectionRevision) { return false; }
    const hotReloadAt: number = monotonicNowMs();
    this.routeWriting = true;
    this.selectionRevision++;
    ProxyDiagnostics.record('hot_reload_start', true, 0, 0, background ? 'bg' : 'fg');
    let submitted: boolean = false;
    let committed: boolean = false;
    let reloadUnsupportedCode: number = 0;
    try {
      // A relative path is guaranteed to be rejected with HTTP 400 by
      // Mihomo's updateConfigs handler before ParseWithPath/ApplyConfig. In
      // embed mode PUT is not registered and the router returns 405 instead.
      // This discovers route capability without touching files, live config,
      // or the WebEgressGate.
      if (!this.hotReloadCapabilityChecked) {
        const capability: ControlResult = await this.control('/configs?force=false', http.RequestMethod.PUT,
          JSON.stringify({ path: 'codex-hot-reload-capability-probe' }), true);
        this.lastApplyKernelStatusCode = capability.statusCode !== undefined ? capability.statusCode : 0;
        if (!this.routeCurrent(generation, epoch, id)) { return false; }
        if (this.lastApplyKernelStatusCode === 405 || this.lastApplyKernelStatusCode === 501) {
          this.hotReloadSupported = false;
          this.lastHotReloadRejectReason = 'unsupported' + this.lastApplyKernelStatusCode.toString();
          ProxyDiagnostics.record('hot_reload_unsupported', true, this.lastApplyKernelStatusCode, 0,
            this.lastHotReloadRejectReason);
          reloadUnsupportedCode = this.lastApplyKernelStatusCode;
          this.hotReloadCapabilityChecked = true;
          return false;
        }
        if (this.lastApplyKernelStatusCode !== 400) {
          this.hotReloadCooldownUntil = Date.now() + HOT_RELOAD_FAILURE_COOLDOWN_MS;
          ProxyDiagnostics.record('hot_reload_capability_probe_fail', false, this.lastApplyKernelStatusCode,
            Date.now() - startedAt, 'unexpected_probe_status');
          return false;
        }
        this.hotReloadCapabilityChecked = true;
      }
      if (!this.routeCurrent(generation, epoch, id)) { return false; }
      await this.writeYamlAtomically(candidate + '.tmp', candidate, cfg.candidateYaml, true);
      WebEgressGate.beginHandoff();
      this.snapshot.verifiedExitReady = false;
      this.publish(this.state);
      submitted = true;
      this.lastApplyKernelStatusCode = 0;
      const applied: boolean = await this.applyKernelConfig(candidate);
      if (!applied) {
        if (this.lastApplyKernelStatusCode === 405 || this.lastApplyKernelStatusCode === 501) {
          this.hotReloadSupported = false;
          this.lastHotReloadRejectReason = 'unsupported' + this.lastApplyKernelStatusCode.toString();
          ProxyDiagnostics.record('hot_reload_unsupported', true, this.lastApplyKernelStatusCode, 0,
            this.lastHotReloadRejectReason);
          reloadUnsupportedCode = this.lastApplyKernelStatusCode;
        }
        return false;
      }
      if (!this.routeCurrent(generation, epoch, id)) { return false; }
      const membership: GroupMembersFetchResult = await this.fetchGroupMembersDetailed(group);
      if (!membership.ok || !this.routeCurrent(generation, epoch, id)) { return false; }
      let leaf: string = old;
      let leafDelay: number = this.snapshot.activeDelayMs;
      if (membership.members.indexOf(old) < 0) {
        const targets: Array<string> = this.raceOrder(membership.members, '');
        const outcomes: Array<NodeProbeOutcome> = await probeConcurrently(targets.slice(0, STARTUP_WAVE_SIZE),
          (name: string): Promise<number> => this.probeDelay(name, PRIMARY_PROBE_URL, STARTUP_PROBE_TIMEOUT_MS, false),
          STARTUP_PROBE_CONCURRENCY);
        if (!this.routeCurrent(generation, epoch, id)) { return false; }
        const best: RouteSample | null = this.bestLiveSample(outcomes.map((outcome: NodeProbeOutcome): RouteSample => {
          return { name: outcome.name, delay: outcome.delay, score: 0 };
        }), '');
        if (best === null) { return false; }
        leaf = best.name;
        leafDelay = best.delay;
      }
      if (leaf.length === 0) { return false; }
      const proof: number = await this.writeRoute(group, leaf, generation, epoch, id);
      if (proof <= 0 || !this.routeCurrent(generation, epoch, id)) { return false; }
      await this.renameYamlCandidate(candidate, active);
      committed = true;
      this.configRevision++;
      this.applyChainPolicy(snap.chainAdvanced);
      this.applyAutoScheduleValues(snap.autoProbeIntervalSec, snap.autoSwitchCooldownSec,
        snap.autoSwitchEnabled, snap.autoSwitchGainMs);
      this.restoreValidatedPool(nodes, this.mode);
      this.recordAppliedPool(cfg);
      if (leaf !== old) { this.recordMeasuredDelay(leaf, leafDelay); }
      this.updateActiveSnapshot(leaf, leafDelay);
      this.stickyHealth.observeActive(leaf, this.tierForName(leaf));
      this.snapshot.verifiedExitReady = true;
      this.clearSelectionErrors();
      this.hotReloadCooldownUntil = 0;
      if (leaf !== old) { this.bumpPipelinedRouteSwitchTick(); }
      ProxyDiagnostics.record('hot_reload_ok', true, 0, Date.now() - startedAt,
        background ? 'bg' : 'fg');
      this.publish(ProxyRuntimeState.RUNNING, true);
      return true;
    } catch (err) {
      if (committed && this.routeCurrent(generation, epoch, id)) { this.fail('代理配置同步失败，请重试'); }
      return false;
    } finally {
      try {
        // A timeout does not tell us which file the kernel is using. Reapply the
        // last committed file and prove its complete route before resuming.
        if (submitted && !committed && generation === this.lifecycleGeneration && !this.poolTasksStopped) {
          this.hotReloadCooldownUntil = Date.now() + HOT_RELOAD_FAILURE_COOLDOWN_MS;
          // HTTP 405/501 means embedded mihomo rejected PUT /configs before
          // touching the active config; skip futile rollback PUT retries and
          // prove the untouched route directly so a live proxy is never killed.
          let restored: boolean = reloadUnsupportedCode > 0;
          for (let attempt = 0; attempt < 3; attempt++) {
            if (attempt > 0) {
              if (!this.routeCurrent(generation, epoch, id)) { break; }
              await ProxyManagerImpl.sleep(attempt * 250);
              if (!this.routeCurrent(generation, epoch, id)) { break; }
            }
            if (!restored) {
              try { restored = await this.applyKernelConfig(active); } catch (err) { restored = false; }
            }
            if (generation !== this.lifecycleGeneration || this.poolTasksStopped) { break; }
            if (!restored) {
              if (attempt === 2 || !this.routeCurrent(generation, epoch, id)) {
                ProxyDiagnostics.record('hot_reload_fail', false, attempt + 1, Date.now() - startedAt, 'rollback_put');
                this.fail('无法确认代理配置，请重试');
                break;
              }
              continue;
            }
            if (!this.routeCurrent(generation, epoch, id)) { break; }
            const proof: number = await this.writeRoute(group, old, generation, epoch, id);
            if (!this.routeCurrent(generation, epoch, id)) { break; }
            if (proof > 0) {
              this.snapshot.verifiedExitReady = true;
              this.updateActiveSnapshot(old, this.snapshot.activeDelayMs);
              if (reloadUnsupportedCode > 0) {
                ProxyDiagnostics.record('hot_reload_unsupported', true, reloadUnsupportedCode,
                  Date.now() - startedAt, background ? 'bg_kept' : 'fg_kept');
              } else {
                ProxyDiagnostics.record('hot_reload_rollback_ok', true, attempt + 1, Date.now() - startedAt, 'restored');
              }
              this.publish(ProxyRuntimeState.RUNNING);
              break;
            }
            if (attempt === 2) {
              ProxyDiagnostics.record('hot_reload_fail', false, attempt + 1, Date.now() - startedAt, 'rollback_proof');
              this.fail('原代理出口复验失败，请重试');
            }
          }
        }
      } catch (err) {
        if (generation === this.lifecycleGeneration && !this.poolTasksStopped) { this.fail('代理恢复失败，请重试'); }
      } finally {
        if (!committed) {
          removeActiveConfigFile(candidate);
          // Cleanup consumes the staged file. Invalidate its content cache so
          // a later retry cannot skip writing a candidate that no longer exists.
          this.candidateYamlContent = '';
        }
        Wave3Telemetry.phase(4, monotonicNowMs() - hotReloadAt);
        this.routeWriting = false;
        this.reconcileNetwork();
        this.schedulePendingLifecycleDrain();
      }
    }
  }

  private async fetchGroupNow(group: string, timeoutMs?: number): Promise<string> {
    if (group.length === 0) {
      return '';
    }
    const result: ControlResult = await this.control(
      '/proxies/' + encodeURIComponent(group), http.RequestMethod.GET, '', false, timeoutMs);
    if (!result.ok) {
      return '';
    }
    try {
      const info: MihomoProxyInfo = JSON.parse(result.body) as MihomoProxyInfo;
      return info.now !== undefined ? info.now : '';
    } catch (err) {
      return '';
    }
  }

  private poolTopologyFingerprint(): string {
    const chain: string = this.settings !== null
      ? JSON.stringify(this.settings.getCached().chainAdvanced) : '';
    return poolFingerprint(chain);
  }

  private poolProbeContext(): string {
    return this.lifecycleGeneration.toString() + '|' + this.standbyProbeGeneration.toString() + '|' +
      this.networkHandoffEpoch.toString() + '|' + NetworkWatcher.currentNetId().toString() + '|' +
      this.poolRestoreContext + '|' + this.getCurrentNetwork().networkKey + '|' +
      this.effectiveProbeMode().toString() + '|' + this.poolTopologyFingerprint();
  }


  private restoreValidatedPool(nodes: Array<ProxyNode>, targetMode: ProxyMode = this.mode): void {
    const network: string = this.getCurrentNetwork().networkKey;
    const mode: string = targetMode.toString();
    const topology: string = this.poolTopologyFingerprint();
    const context: string = network + '|' + mode + '|' + topology + '|' + computePoolSignature(nodes);
    if (this.poolRestoreContext === context && this.restoredPoolNames.size > 0) { return; }
    if (this.poolRestoreContext.length > 0 && this.poolRestoreContext !== context) {
      this.measuredDelays.clear();
      this.resetSilentScreenCycle();
    }
    this.poolRestoreContext = context;
    this.restoredPoolNames.forEach((name: string): void => { this.measuredDelays.delete(name); });
    this.restoredPoolNames.clear();
    const restored: Map<string, number> = this.validatedPool.restore(nodes, network, mode, topology, Date.now());
    restored.forEach((delay: number, name: string): void => {
      if (!this.measuredDelays.has(name)) {
        this.measuredDelays.set(name, delay);
        this.restoredPoolNames.add(name);
      }
    });
    this.measuredDelaysVersion++;
    const restoredCount: number = countAliveLoadedNodes(nodes, restored);
    this.logInfo('pool cache restored candidates=' + restoredCount.toString());
  }

  /** Project the remembered route and cached RTT for the first cold-start list. */
  private projectRememberedCachedRoute(nodes: Array<ProxyNode>): void {
    if (this.snapshot.activeNode.length > 0) { return; }
    const names: Array<string> = nodes.map((node: ProxyNode): string => node.name);
    const remembered: string = resolveLastGoodInPool(this.stickyHealth.getLastGoodNode(), names);
    if (remembered.length === 0) { return; }
    const cached: number = this.measuredDelays.get(remembered) ?? 0;
    this.snapshot.activeNode = remembered;
    this.snapshot.activeDelayMs = validLatency(cached) ? cached : 0;
    this.snapshot.attribution.activeChainName = this.mode === ProxyMode.CHAINED ? remembered : '';
    this.snapshot.attribution.status = HopAttributionStatus.UNKNOWN;
    this.snapshot.verifiedExitReady = false;
  }

  private scheduleValidatedPoolSave(): void {
    if (this.poolTasksStopped) { return; }
    if (!this.appForeground) { this.persistValidatedPool(); return; }
    if (this.poolPersistTimer >= 0) { return; }
    this.poolPersistTimer = setTimeout((): void => {
      this.poolPersistTimer = -1;
      this.persistValidatedPool();
    }, POOL_PERSIST_DEBOUNCE_MS);
  }

  private persistValidatedPool(): void {
    if (this.poolPersistTimer >= 0) { clearTimeout(this.poolPersistTimer); this.poolPersistTimer = -1; }
    const prefs: IPreferencesStore | null = this.stickyPersistencePrefs;
    if (prefs === null) { return; }
    const revision: number = ++this.poolPersistRevision;
    const snapshot: string = this.validatedPool.exportJson();
    this.poolPersistTail = this.poolPersistTail.then(async (): Promise<void> => {
      // An older in-flight write finishes before the newest snapshot starts.
      if (revision !== this.poolPersistRevision) { return; }
      if (prefs.putStringDurable !== undefined) {
        await prefs.putStringDurable(VALIDATED_POOL_KEY, snapshot);
      } else {
        await prefs.putString(VALIDATED_POOL_KEY, snapshot);
      }
    }).catch((): void => {
      this.logWarn('validated pool save failed; retry on the next pool update');
    });
  }

  private async maintainValidatedPool(generation: number): Promise<void> {
    if (!this.appForeground || this.manualProbePasses > 0) { return; }
    const now: number = Date.now();
    const gap: number = Math.max(this.appForeground ? 60000 : 90000,
      this.autoProbeIntervalSec * 1000);
    if (this.poolTasksStopped || generation !== this.lifecycleGeneration || this.state !== ProxyRuntimeState.RUNNING ||
      this.busy || this.autoSelecting || this.replenishingPool || this.silentScreenRunning || this.probeAdmissionRunning ||
      this.timedRefreshRunning || now - this.poolMaintenanceAt < gap) { return; }
    this.poolMaintenanceAt = now;
    if (this.manualPoolAdmissionPending && this.mode === ProxyMode.CHAINED) {
      const admissionRevision: number = this.manualPoolAdmissionRevision;
      const admission: PoolReplenishResult = await this.replenishDepletedChainedPool(undefined, true);
      if (admission.replenished && admissionRevision === this.manualPoolAdmissionRevision) {
        this.manualPoolAdmissionPending = false;
      }
    }
    if (this.poolTasksStopped || generation !== this.lifecycleGeneration || this.state !== ProxyRuntimeState.RUNNING ||
      this.autoSelecting || this.busy || this.probeAdmissionRunning) { return; }
    const probeContext: string = this.poolProbeContext();
    const selection: number = this.selectionRevision;
    const current = (): boolean => !this.poolTasksStopped && probeContext === this.poolProbeContext() &&
      selection === this.selectionRevision && this.state === ProxyRuntimeState.RUNNING &&
      !this.autoSelecting && !this.selectionLocked() && !this.probeAdmissionRunning;
    const plan: AutoSelectPlan = await this.buildAutoSelectPlan(undefined, current);
    if (!current()) { return; }
    const reserve: Array<string> = plan.candidates.filter((name: string): boolean => name !== this.snapshot.activeNode);
    const batch: Array<string> = [];
    const fgBatch: number = Math.min(4, WARM_RESERVE_BATCH_SIZE);
    const count: number = Math.min(this.appForeground ? fgBatch : 1, reserve.length);
    for (let i = 0; i < count; i++) {
      batch.push(reserve[(this.poolMaintenanceCursor + i) % reserve.length]);
    }
    this.poolMaintenanceCursor += count;
    const outcomes: Array<NodeProbeOutcome> = await probeConcurrently(batch,
      (name: string): Promise<number> => {
        if (!current()) {
          return Promise.resolve(STICKY_PROBE_OFFLINE);
        }
        return this.probeDelay(name, FALLBACK_PROBE_URL, STARTUP_PROBE_TIMEOUT_MS, false);
      }, this.appForeground ? 2 : 1);
    if (!current()) { return; }
    for (const outcome of outcomes) {
      this.recordMeasuredDelay(outcome.name, outcome.delay);
      if (this.mode === ProxyMode.CHAINED) { this.stickyHealth.recordChainProbe(outcome.name, outcome.delay); }
      else { this.stickyHealth.recordProbe(outcome.name, outcome.delay); }
    }
    this.persistValidatedPool();
    this.publish(this.state);
  }

  /** Persist sticky reputation (best effort, throttled unless forced). */
  private persistStickyState(force: boolean): void {
    const prefs: IPreferencesStore | null = this.stickyPersistencePrefs;
    if (prefs === null) {
      return;
    }
    const now: number = Date.now();
    if (!force && now - this.stickyLastPersistAt < STICKY_PERSIST_MIN_GAP_MS) {
      return;
    }
    this.stickyLastPersistAt = now;
    try {
      const json: string = this.stickyHealth.exportStateJson();
      prefs.putString(STICKY_STATE_KEY, json).catch((): void => {
      });
    } catch (err) {
      this.logWarn('sticky state persist failed: ' + this.errText(err));
    }
  }

  // --------------------------------------------------------------------------
  // network automation internals
  // --------------------------------------------------------------------------

  private approvedNetworkKey: string = '';

  private clearNetworkApproval(): void {
    WebEgressGate.setDirectAuthority(null);
    this.snapshot.directGrant = undefined;
    this.snapshot.approvedDirectNetworkId = undefined;
    this.approvedNetworkKey = '';
  }

  private currentDirectGrant(): DirectNetworkGrant | undefined {
    const grant: DirectNetworkGrant | undefined = this.snapshot.directGrant;
    if (grant === undefined || this.shutDown || this.poolTasksStopped || this.state !== ProxyRuntimeState.IDLE ||
      this.snapshot.networkTransitionPending === true || !this.networkObservationSettled ||
      grant.handoffEpoch !== this.networkHandoffEpoch || grant.networkId !== this.snapshot.approvedDirectNetworkId ||
      grant.networkKey !== this.approvedNetworkKey ||
      !NetworkWatcher.matchesValidatedDefault(grant.networkId, grant.networkKey, grant.observation)) {
      return undefined;
    }
    return grant;
  }

  private approveDirectNetwork(epoch: number, id: number, networkKey: string, observation: number): boolean {
    if (this.shutDown || this.poolTasksStopped || !this.networkObservationSettled ||
      epoch !== this.networkHandoffEpoch || !NetworkWatcher.matchesValidatedDefault(id, networkKey, observation)) {
      return false;
    }
    const grant: DirectNetworkGrant = {
      networkId: id, networkKey: networkKey, observation: observation, handoffEpoch: epoch, validated: true
    };
    this.approvedNetworkKey = networkKey;
    this.snapshot.approvedDirectNetworkId = id;
    this.snapshot.directGrant = grant;
    WebEgressGate.setDirectAuthority((): DirectNetworkGrant | undefined => this.currentDirectGrant());
    return true;
  }

  private cancelNetworkRetry(): void {
    if (this.networkRetryTimer < 0) { return; }
    clearTimeout(this.networkRetryTimer);
    this.networkRetryTimer = -1;
    this.snapshot.networkTransitionPending = false;
  }

  private blockNetworkTransition(): void {
    this.cancelNetworkRetry();
    this.pendingAutomationEval = false;
    this.snapshot.networkTransitionPending = false;
    this.snapshot.verifiedExitReady = false;
    this.verifiedNetworkEpoch = -1;
    this.clearNetworkApproval();
    if (!this.shutDown) { WebEgressGate.block(); }
  }

  // One fresh pass after the bearer settles. Only a failed proof on a live
  // kernel may retry as RUNNING, and the gate stays closed until it passes.
  private scheduleNetworkRetry(epoch: number, id: number, key: string, retryExit: boolean): boolean {
    if (!this.watcherStarted || this.poolTasksStopped || epoch !== this.networkHandoffEpoch ||
      this.networkRetryEpoch === epoch) { return false; }
    const generation: number = this.lifecycleGeneration;
    this.networkRetryEpoch = epoch;
    const timer: number = setTimeout((): void => {
      if (this.networkRetryTimer !== timer || this.poolTasksStopped || epoch !== this.networkHandoffEpoch) { return; }
      this.networkRetryTimer = -1;
      if (!this.snapshot.networkTransitionPending) { return; }
      if (generation !== this.lifecycleGeneration) {
        this.blockNetworkTransition();
        this.publish(this.state);
        return;
      }
      if (!this.sameNetwork(epoch, id, key)) { return; }
      if (retryExit && this.state === ProxyRuntimeState.ERROR) {
        this.lastError = '';
        this.snapshot.lastError = '';
        this.publish(ProxyRuntimeState.RUNNING);
      }
      this.queueNetworkEvaluation().catch((): void => {
        if (!this.poolTasksStopped && epoch === this.networkHandoffEpoch) {
          this.fail('网络复验失败，已保持阻断');
        }
      });
    }, ProxyManagerImpl.HANDOFF_RECHECK_MS);
    this.networkRetryTimer = timer;
    this.snapshot.networkTransitionPending = true;
    return true;
  }

  /** Resolve immediately at the gate barrier, even if destroy() never invokes
   * a callback. Each owning request is still destroyed exactly once in finally.
   * The losing operation keeps both handlers so late rejection is harmless. */
  private waitForNetworkProbe(operation: Promise<http.HttpResponse>,
    deadline?: HandoffProofDeadline, pending?: Set<() => void>): Promise<http.HttpResponse | null> {
    return new Promise<http.HttpResponse | null>((resolve, reject): void => {
      const release = (task: () => void): boolean => {
        if (!this.pendingNetworkProbes.delete(task)) { return false; }
        pending?.delete(task);
        deadline?.detach(task);
        return true;
      };
      const cancel = (): void => {
        if (release(cancel)) { resolve(null); }
      };
      this.pendingNetworkProbes.add(cancel);
      pending?.add(cancel);
      if (deadline !== undefined) {
        if (deadline.remainingMs() <= 0) { cancel(); } else { deadline.attach(cancel); }
      }
      operation.then((response: http.HttpResponse): void => {
        if (release(cancel)) {
          resolve(deadline !== undefined && deadline.remainingMs() <= 0 ? null : response);
        }
      }, (err: Error): void => {
        if (release(cancel)) { reject(err); }
      });
    });
  }

  private cancelNetworkProbes(): void {
    this.probeScheduler.invalidateFlights();
    const count: number = this.pendingNetworkProbes.size;
    if (count === 0) { return; }
    this.pendingNetworkProbes.forEach((cancel: () => void): void => { cancel(); });
    this.pendingNetworkProbes.clear();
    this.logInfo('handoff canceled probes=' + count.toString());
  }

  private beginNetworkChange(settled: boolean): void {
    if (this.poolTasksStopped) { return; }
    this.cancelNetworkRetry();
    if (!this.snapshot.networkTransitionPending) { Wave3Telemetry.networkChange(); }
    if (this.snapshot.networkTransitionPending) {
      // Coalesce raw duplicates. A new raw observation during a proof must
      // invalidate that proof even when the network later bounces back.
      if (this.networkObservationSettled === settled) { return; }
      if (settled) {
        this.networkObservationSettled = true;
        this.pendingAutomationEval = true;
        return;
      }
    } else if (!WebEgressGate.isWaitingForRoute()) {
      WebEgressGate.beginHandoff();
    }
    this.networkHandoffEpoch++;
    const handoffEnvironment: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    if (this.isStandbyCrossBearerHandoff(handoffEnvironment)) {
      this.logInfo('standby probe: stopping stale ' + this.standbyProbeTransport.toString() +
        ' kernel before ' + handoffEnvironment.transport.toString() + ' handoff');
      this.stopStandbyProbeKernel();
    }
    this.cancelNetworkProbes();
    this.measuredDelays.clear();
    this.routeWallTimes.clear();
    this.transitProbeCache.clear();
    this.restoredPoolNames.clear();
    this.measuredDelaysVersion++;
    if (this.snapshot.activeNode) { this.updateActiveSnapshot(this.snapshot.activeNode, 0); }
    this.resetSilentScreenCycle();
    this.networkObservationSettled = settled;
    this.pendingAutomationEval = true;
    this.snapshot.networkTransitionPending = true;
    this.snapshot.verifiedExitReady = false;
    this.clearNetworkApproval();
    ProxyDiagnostics.record('handoff_start', true, this.networkHandoffEpoch, 0, settled ? 'settled' : 'raw');
    this.publish(this.state);
  }

  // Foreground may be the first indication of a change while the process was suspended.
  reconcileNetwork(): void {
    if (this.poolTasksStopped) { return; }
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    const currentId: number = NetworkWatcher.currentNetId();
    NetworkWatcher.observeIdentity(currentId, env.networkKey);
    if (this.watcherStarted && NetworkWatcher.reconcileWifi(env)) { return; }
    if (this.snapshot.networkTransitionPending === true) { return; }
    const id: number | undefined = this.snapshot.approvedDirectNetworkId;
    // Offline settlement revoked the old approval. A foreground refresh may
    // be the only notification that the still-running kernel is online again.
    const resumed: boolean = id === undefined && this.watcherStarted && !this.busy && !this.routeWriting &&
      this.state === ProxyRuntimeState.RUNNING && !this.snapshot.verifiedExitReady &&
      env.online;
    const changed: boolean = id !== undefined && (id !== currentId ||
      (this.approvedNetworkKey.length > 0 && this.approvedNetworkKey !== env.networkKey) ||
      (this.state === ProxyRuntimeState.IDLE && this.currentDirectGrant() === undefined));
    if (resumed || changed) {
      this.beginNetworkChange(true);
      this.schedulePendingLifecycleDrain();
    }
  }

  private sameNetwork(epoch: number, id: number, key: string): boolean {
    if (this.poolTasksStopped || epoch !== this.networkHandoffEpoch) { return false; }
    const now: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    if (this.watcherStarted && NetworkWatcher.deferReusedWifi(now)) { return false; }
    if (id === NetworkWatcher.currentNetId() && key === now.networkKey) { return true; }
    this.beginNetworkChange(false);
    if (this.watcherStarted) {
      NetworkWatcher.refreshNow();
    } else {
      this.blockNetworkTransition();
      this.publish(this.state);
    }
    return false;
  }

  private async handleNetworkChange(env: NetworkEnvironmentSnapshot): Promise<void> {
    if (this.poolTasksStopped) { return; }
    this.networkObservationSettled = true;
    await this.queueNetworkEvaluation();
  }

  /** Serialize policy applications; every queued evaluation re-reads the OS. */
  private queueNetworkEvaluation(): Promise<AutomationDecision> {
    if (this.pendingNetworkEvaluation !== null) {
      return this.pendingNetworkEvaluation;
    }
    const watcher: number = this.watcherGeneration;
    const task: Promise<AutomationDecision> = this.networkEvaluationTail.then(
      (): Promise<AutomationDecision> => {
        if (watcher !== this.watcherGeneration) {
          return Promise.resolve(evaluateNetworkPolicy(createDefaultAutomationConfig(),
            NetworkWatcher.queryCurrentEnvironment(), this.manualOverrideNetworkKey));
        }
        this.pendingNetworkEvaluation = null;
        return this.runNetworkEvaluation();
      });
    // At most one running evaluation plus one pending pass, even in a flap storm.
    this.pendingNetworkEvaluation = task;
    this.networkEvaluationTail = task.then((): void => {
    }).catch((): void => {
      this.logWarn('network policy evaluation failed; transport remains blocked');
    });
    return task;
  }

  private async runNetworkEvaluation(): Promise<AutomationDecision> {
    this.reconcileNetwork();
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    const networkId: number = NetworkWatcher.currentNetId();
    const epoch: number = this.networkHandoffEpoch;
    if (this.poolTasksStopped) {
      this.blockNetworkTransition();
      return evaluateNetworkPolicy(createDefaultAutomationConfig(), env, this.manualOverrideNetworkKey);
    }
    try {
      return await this.applyNetworkObservation(env, epoch, networkId);
    } catch (err) {
      if (!this.poolTasksStopped && epoch === this.networkHandoffEpoch) {
        this.fail('网络策略评估失败，已保持阻断');
      }
      return evaluateNetworkPolicy(createDefaultAutomationConfig(), env, this.manualOverrideNetworkKey);
    }
  }

  private async applyNetworkObservation(env: NetworkEnvironmentSnapshot, epoch: number,
    networkId: number): Promise<AutomationDecision> {
    const revision: number = this.automationRevision;
    if (this.automationSaving || (this.watcherStarted && NetworkWatcher.deferReusedWifi(env))) {
      this.pendingAutomationEval = true;
      return evaluateNetworkPolicy(createDefaultAutomationConfig(), env, '');
    }
    if (!this.networkObservationSettled || this.isKernelLifecycleBusy()) {
      this.pendingAutomationEval = true;
      const config: NetworkAutomationConfig = await this.getAutomationConfig();
      return evaluateNetworkPolicy(config, env, this.hasCurrentManualOverride(env.networkKey) ? env.networkKey : '');
    }
    this.pendingAutomationEval = false;
    // Leaving the old network clears any manual override held on it.
    if (this.manualOverrideNetworkKey.length > 0 &&
      !this.hasCurrentManualOverride(env.networkKey)) {
      this.manualOverrideNetworkKey = '';
      this.manualOverrideNetworkId = 0;
    }
    // Transport handoff (Wi-Fi <-> 5G, offline): reset the consecutive
    // failure streak and tell the sticky controller whether to probe at all.
    // Without this, the first probes after a handoff routinely fail while
    // routes settle and would accumulate towards a false quarantine.
    this.stickyHealth.onNetworkChanged(env.online);
    const observation: number = NetworkWatcher.observeIdentity(networkId, env.networkKey);
    const decision: AutomationDecision = await this.evaluateAndApply(env, epoch, networkId);
    if (this.automationSaving || revision !== this.automationRevision ||
      !this.sameNetwork(epoch, networkId, env.networkKey)) { return decision; }
    if ((decision.action === NetworkAutoAction.ENABLE_STANDARD ||
      decision.action === NetworkAutoAction.ENABLE_CHAINED) &&
      await this.recoverValidatedNetworkError(env, epoch, networkId)) {
      return decision;
    }
    if (this.state === ProxyRuntimeState.IDLE && !this.pendingAutomationEval &&
      (decision.action === NetworkAutoAction.ENABLE_STANDARD || decision.action === NetworkAutoAction.ENABLE_CHAINED)) {
      this.clearNetworkApproval();
      WebEgressGate.block();
      this.fail('当前网络需要代理，出口未就绪');
      return decision;
    }
    if (!env.online || this.state === ProxyRuntimeState.ERROR || this.state === ProxyRuntimeState.STOPPING ||
      ((decision.holdDirect === true || decision.ruleLabel === UNKNOWN_WIFI_HOLD_LABEL) && this.state === ProxyRuntimeState.IDLE)) {
      this.blockNetworkTransition();
      this.publish(this.state);
      return decision;
    }
    if (networkId <= 0) {
      this.fail('无法确认当前网络身份，已保持阻断');
      return decision;
    }
    if (this.state === ProxyRuntimeState.STARTING) {
      if (this.busy) {
        this.pendingAutomationEval = true;
      } else if (this.snapshot.networkTransitionPending && !this.scheduleNetworkRetry(epoch, networkId,
        env.networkKey, false)) {
        this.blockNetworkTransition();
        this.publish(this.state);
      }
      return decision;
    }
    if (this.snapshot.networkTransitionPending === true) {
      this.logInfo('handoff policy epoch=' + epoch.toString() + ' bearer=' + env.transport
        + ' action=' + decision.action);
    }
    if (this.snapshot.networkTransitionPending === true && (this.busy || this.routeWriting ||
      this.autoSelecting || this.replenishingPool || this.timedRefreshRunning)) {
      this.pendingAutomationEval = true;
      return decision;
    }
    if (this.state === ProxyRuntimeState.IDLE) {
      if (this.pendingAutomationEval || !this.approveDirectNetwork(epoch, networkId, env.networkKey, observation)) {
        this.blockNetworkTransition();
      } else {
        this.cancelNetworkRetry();
        this.snapshot.networkTransitionPending = false;
        this.lastVerifiedRememberedNetworkKey = '';
        if (this.pendingPoolChanged || this.pendingPoolVersion !== 0) { this.schedulePendingLifecycleDrain(); }
      }
      this.publish(this.state);
      return decision;
    }
    if (this.snapshot.networkTransitionPending !== true) {
      if (this.snapshot.verifiedExitReady) {
        this.approvedNetworkKey = env.networkKey;
        this.snapshot.approvedDirectNetworkId = networkId;
        if (this.mode === ProxyMode.DIRECT) {
          this.lastVerifiedRememberedNetworkKey = '';
        }
        if (this.pendingPoolChanged || this.pendingPoolVersion !== 0) { this.schedulePendingLifecycleDrain(); }
        this.publish(this.state);
      }
      return decision;
    }
    // A RUNNING kernel on a new bearer is not a verified new exit. Re-probe
    // it while the native ingress stays blocked; a startup just completed by
    // this evaluation already performed its own exit verification.
    if (this.state === ProxyRuntimeState.RUNNING &&
      (this.snapshot.verifiedExitReady !== true || this.verifiedNetworkEpoch !== epoch)) {
      this.busy = true;
      const generation: number = this.lifecycleGeneration;
      let verified: boolean = false;
      try {
        verified = await this.verifyAndSelectInitialExit(generation);
      } finally {
        this.busy = false;
        this.schedulePendingLifecycleDrain();
      }
      if (this.automationSaving || revision !== this.automationRevision || generation !== this.lifecycleGeneration ||
        !this.sameNetwork(epoch, networkId, env.networkKey) ||
        !this.networkObservationSettled) {
        return decision;
      }
      if (this.state !== ProxyRuntimeState.RUNNING) {
        this.blockNetworkTransition();
        this.publish(this.state);
        return decision;
      }
      if (!verified) {
        this.blockNetworkTransition();
        this.scheduleNetworkRetry(epoch, networkId, env.networkKey, true);
        this.lastError = '新网络的代理出口验证失败，已保持阻断';
        this.snapshot.lastError = this.lastError;
        this.publish(ProxyRuntimeState.ERROR);
        this.logError(this.lastError);
        return decision;
      }
      this.snapshot.verifiedExitReady = true;
      this.verifiedNetworkEpoch = epoch;
    }
    this.cancelNetworkRetry();
    this.snapshot.networkTransitionPending = false;
    this.approvedNetworkKey = env.networkKey;
    this.snapshot.approvedDirectNetworkId = networkId;
    // DIRECT approval invalidates the old proxy bearer, including when the
    // cellular netId is reused after a Wi-Fi stay. Never clear a live proxy.
    if (this.mode === ProxyMode.DIRECT) {
      this.lastVerifiedRememberedNetworkKey = '';
    }
    if (this.pendingPoolChanged || this.pendingPoolVersion !== 0) { this.schedulePendingLifecycleDrain(); }
    this.logInfo('handoff approved epoch=' + epoch.toString()
      + ' verified=' + (this.snapshot.verifiedExitReady === true ? '1' : '0'));
    if (this.state === ProxyRuntimeState.RUNNING && this.snapshot.verifiedExitReady === true) {
      this.startStickyHeartbeat();
    }
    this.publish(this.state);
    return decision;
  }

  private async recoverValidatedNetworkError(env: NetworkEnvironmentSnapshot, epoch: number,
    networkId: number): Promise<boolean> {
    if (this.state !== ProxyRuntimeState.ERROR || !env.online || networkId <= 0 ||
      !NetworkWatcher.isCurrentDefaultValidated() || this.mode === ProxyMode.DIRECT) {
      return false;
    }
    const errorText: string = this.lastError + ' ' + this.snapshot.lastError;
    if (errorText.indexOf('代理出口验证失败') < 0 && errorText.indexOf('当前网络需要代理') < 0 &&
      errorText.indexOf('网络离线') < 0) {
      return false;
    }
    const generation: number = this.lifecycleGeneration;
    const revision: number = this.automationRevision;
    const failure: number = this.failureRevision;
    const mode: ProxyMode = this.mode;
    const current = (): boolean => generation === this.lifecycleGeneration && mode === this.mode &&
      failure === this.failureRevision && revision === this.automationRevision && !this.automationSaving &&
      this.networkObservationSettled &&
      this.sameNetwork(epoch, networkId, env.networkKey);
    const controller: ControlResult = await this.control('/version', http.RequestMethod.GET, '', true, 800);
    if (!current() || this.state !== ProxyRuntimeState.ERROR || this.isKernelLifecycleBusy()) { return true; }
    if (!controller.ok || !NetworkWatcher.isCurrentDefaultValidated()) { return false; }
    this.state = ProxyRuntimeState.RUNNING;
    this.snapshot.state = ProxyRuntimeState.RUNNING;
    this.snapshot.networkTransitionPending = true;
    this.snapshot.verifiedExitReady = false;
    this.busy = true;
    let verified: boolean = false;
    try {
      verified = await this.verifyAndSelectInitialExit(generation);
    } catch (err) {
      if (!current() || this.state !== ProxyRuntimeState.RUNNING) { return true; }
      throw err;
    } finally {
      this.busy = false;
      this.schedulePendingLifecycleDrain();
    }
    if (!current() || this.state !== ProxyRuntimeState.RUNNING) { return true; }
    if (!verified || !NetworkWatcher.isCurrentDefaultValidated()) {
      this.fail(this.lastError || '代理出口验证失败，已保持阻断');
      return true;
    }
    this.snapshot.verifiedExitReady = true;
    this.verifiedNetworkEpoch = epoch;
    this.approvedNetworkKey = env.networkKey;
    this.snapshot.approvedDirectNetworkId = networkId;
    this.snapshot.networkTransitionPending = false;
    this.lastError = '';
    this.snapshot.lastError = '';
    this.startStickyHeartbeat();
    this.publish(ProxyRuntimeState.RUNNING, true);
    this.logInfo('validated bearer recovered proxy from terminal error');
    return true;
  }

  private async evaluateAndApply(env: NetworkEnvironmentSnapshot, epoch: number, networkId: number): Promise<AutomationDecision> {
    const revision: number = this.automationRevision;
    const config: NetworkAutomationConfig = await this.getAutomationConfig();
    const decision: AutomationDecision =
      evaluateNetworkPolicy(config, env, this.hasCurrentManualOverride(env.networkKey) ? env.networkKey : '');
    if (this.automationSaving || revision !== this.automationRevision ||
      !this.sameNetwork(epoch, networkId, env.networkKey)) { return decision; }
    if (decision.suppressedByManualOverride) {
      this.lastDecisionNetworkId = networkId;
      this.lastDecision = decision;
      this.logInfo('automation decision: ' + decision.action + ' matched=' +
        decision.matched.toString() + ' suppressed=true key=' + decision.networkKey);
      return decision;
    }
    // STRICT chained exit: while the chain is enabled, automation can never
    // start plain 1-hop nodes. An ENABLE_STANDARD verdict is upgraded to
    // ENABLE_CHAINED (DISABLE_PROXY stays as configured, e.g. the home router
    // `out world` SSID where the router already handles the landing).
    const snap: ProxySettingsSnapshot | null = this.settings !== null
      ? await this.settings.loadAll() : null;
    if (this.automationSaving || revision !== this.automationRevision ||
      !this.sameNetwork(epoch, networkId, env.networkKey)) { return decision; }
    const chainEnabled: boolean = snap !== null && snap.chainAdvanced.enabled;
    const action: NetworkAutoAction =
      upgradeAutomationActionForChain(decision.action, chainEnabled);
    decision.action = action;
    this.lastDecisionNetworkId = networkId;
    this.lastDecision = decision;
    this.logInfo('automation decision: ' + action + ' matched=' +
      decision.matched.toString() + ' suppressed=false key=' + decision.networkKey +
      (chainEnabled ? ' chain=enforced' : ''));
    // AUTOMATION provenance: never record a manual override here. The internal
    // variants keep this action from poisoning `manualOverrideNetworkKey`.
    if (action === NetworkAutoAction.DISABLE_PROXY) {
      if (this.state === ProxyRuntimeState.RUNNING || this.state === ProxyRuntimeState.ERROR) {
        await this.disableInternal(false);
      }
    } else if (action === NetworkAutoAction.ENABLE_STANDARD) {
      // Automation must synchronize the requested mode before an IDLE/ERROR
      // boot; skip the call only when the runtime already has that mode.
      if (this.mode !== ProxyMode.STANDARD) {
        await this.setModeInternal(ProxyMode.STANDARD, false);
      }
      if (this.state !== ProxyRuntimeState.RUNNING) {
        if (this.automationSaving || revision !== this.automationRevision ||
          !this.sameNetwork(epoch, networkId, env.networkKey)) { return decision; }
        await this.enableInternal(false);
      }
    } else if (action === NetworkAutoAction.ENABLE_CHAINED) {
      // Apply the strict chained mode before an IDLE/ERROR boot so the
      // cellular policy cannot be reduced to a plain one-hop start.
      if (this.mode !== ProxyMode.CHAINED) {
        await this.setModeInternal(ProxyMode.CHAINED, false);
      }
      if (this.state !== ProxyRuntimeState.RUNNING) {
        if (this.automationSaving || revision !== this.automationRevision ||
          !this.sameNetwork(epoch, networkId, env.networkKey)) { return decision; }
        await this.enableInternal(false);
      }
    }
    // KEEP: nothing to do.
    return decision;
  }

  /** Record the current network key as holding a manual user decision. */
  private recordManualOverride(): void {
    const id: number = NetworkWatcher.currentNetId();
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    if (id > 0 && env.online && id === NetworkWatcher.currentNetId()) {
      this.manualOverrideNetworkKey = env.networkKey;
      this.manualOverrideNetworkId = id;
      this.manualOverrideObservation = NetworkWatcher.observeIdentity(id, env.networkKey);
    } else {
      this.manualOverrideNetworkKey = '';
      this.manualOverrideNetworkId = 0;
    }
  }

  // --------------------------------------------------------------------------
  // controller HTTP + webview proxy
  // --------------------------------------------------------------------------

  /**
   * A loopback /version GET may stall across a bearer change, even when
   * the next request can reach the controller. Give each read a wall
   * deadline, with room for a genuinely slow start on later attempts.
   * The only result here is controller readiness, never egress approval.
   */
  private async waitForControllerReady(current: () => boolean): Promise<boolean> {
    const started: number = Date.now();
    const deadline: number = started + READY_PROBE_CAP_MS;
    let attempts: number = 0;
    let slow: number = 0;
    let longest: number = 0;
    let ready: boolean = false;
    while (attempts < READY_PROBE_MAX_TRIES && !this.poolTasksStopped && current()) {
      const before: number = Date.now();
      const remaining: number = deadline - before;
      if (remaining <= 0 || remaining > READY_PROBE_CAP_MS) { break; }
      const slice: number = slow === 0 ? 250 : (slow === 1 ? 500 : (slow === 2 ? 1000 : 2000));
      const budget: number = Math.min(remaining, slice);
      attempts++;
      const probe: ControlResult = await this.control('/version', http.RequestMethod.GET, '', true, budget);
      const elapsed: number = Date.now() - before;
      longest = Math.max(longest, elapsed);
      if (!current() || this.poolTasksStopped || Date.now() >= deadline || elapsed < 0) { break; }
      if (probe.ok) {
        ready = true;
        break;
      }
      if (elapsed >= budget - 5) { slow++; }
      // Keep quick retries for the bind race and back off a persistent
      // refusal. Recheck ownership before each subsequent request.
      const interval: number = attempts < 6 ? READY_PROBE_INTERVAL_MS : Math.min(100, attempts * 5);
      const pause: number = Math.min(interval, deadline - Date.now());
      if (pause > 0) { await ProxyManagerImpl.sleep(pause); }
    }
    if (attempts > 1 || longest >= 100) {
      this.logInfo('ready probes=' + attempts.toString() + ' slow=' + slow.toString() +
        ' max=' + longest.toString() + 'ms total=' + Math.max(0, Date.now() - started).toString() +
        'ms ok=' + (ready ? '1' : '0'));
    }
    return ready;
  }

  /**
   * Local controller request. ALWAYS usingProxy:false (must never route
   * through the proxy it manages) and ALWAYS Bearer-authenticated.
   */
  private async control(path: string, method: http.RequestMethod = http.RequestMethod.GET,
    body: string = '', probe: boolean = false,
    readTimeoutMs?: number, pending?: Set<() => void>): Promise<ControlResult> {
    const request = http.createHttp();
    const startedAt: number = Date.now();
    try {
      const port: number = this.snapshot.controllerPort > 0
        ? this.snapshot.controllerPort : DEFAULT_CONTROLLER_PORT;
      // Defaults preserve every non-probe caller; `readTimeoutMs` lets the
      // `/delay` probe path bound the socket read to its own probe budget.
      let readTimeout: number = probe ? 2000 : 10000;
      let connectTimeout: number = 700;
      let requestBudgetMs: number = readTimeout;
      const explicitBudget: boolean = readTimeoutMs !== undefined && readTimeoutMs > 0;
      if (readTimeoutMs !== undefined && readTimeoutMs > 0) {
        requestBudgetMs = Math.min(10000, Math.floor(readTimeoutMs));
        connectTimeout = Math.min(200, Math.max(1, Math.floor(requestBudgetMs / 4)));
        readTimeout = Math.max(1, requestBudgetMs - connectTimeout);
      }
      const readiness: boolean = probe && method === http.RequestMethod.GET && path === '/version' &&
        readTimeoutMs !== undefined && readTimeoutMs > 0;
      if (!explicitBudget && readiness) { connectTimeout = Math.min(700, readTimeout); }
      const operation: Promise<http.HttpResponse> = request.request(
        'http://127.0.0.1:' + port.toString() + path, {
        method: method,
        header: {
          'Authorization': 'Bearer ' + this.secret,
          'Content-Type': 'application/json'
        },
        extraData: body,
        connectTimeout: connectTimeout,
        readTimeout: readTimeout,
        expectDataType: http.HttpDataType.STRING,
        usingCache: false,
        usingProxy: false
      });
      const delayProbe: boolean = method === http.RequestMethod.GET && path.startsWith('/proxies/') &&
        path.indexOf('/delay?') > 0;
      // A scan explicitly supplies its own set for catalogue and delay GETs.
      // Selection PUTs and their verification reads never join that set.
      const scanRead: boolean = pending !== undefined && method === http.RequestMethod.GET &&
        path.startsWith('/proxies/');
      const limit: HandoffProofDeadline | undefined = explicitBudget || delayProbe
        ? new HandoffProofDeadline(startedAt, requestBudgetMs, requestBudgetMs) : undefined;
      const response: http.HttpResponse | null = (explicitBudget || delayProbe || scanRead)
        ? await this.waitForNetworkProbe(operation, limit, scanRead ? pending : undefined) : await operation;
      if (response === null) {
        return { ok: false, body: '', error: 'cannot reach proxy controller', statusCode: -1 };
      }
      const text: string = typeof response.result === 'string' ? response.result : '';
      const ok: boolean = response.responseCode >= 200 && response.responseCode < 300;
      if (!ok && !probe) {
        const message: string = path.indexOf('/delay?') >= 0 ? this.mihomoDelayMessage(text) : '';
        ProxyDiagnostics.record('control_fail', false, response.responseCode,
          Date.now() - startedAt, classifyControlRoute(path) +
          (message.length > 0 ? ':' + message : ''));
      }
      return {
        ok: ok,
        body: text,
        error: ok ? undefined : 'controller request failed (' +
          response.responseCode.toString() + ')',
        statusCode: response.responseCode
      };
    } catch (err) {
      if (!probe) {
        ProxyDiagnostics.record('control_fail', false, -1,
          Date.now() - startedAt, classifyControlRoute(path) + ':unreachable');
      }
      return { ok: false, body: '', error: 'cannot reach proxy controller', statusCode: -1 };
    } finally {
      request.destroy();
    }
  }

  private mihomoDelayMessage(body: string): string {
    if (body.length === 0) { return ''; }
    try {
      const parsed: DelayResponse = JSON.parse(body) as DelayResponse;
      return parsed.message !== undefined ? parsed.message : '';
    } catch (err) {
      return '';
    }
  }

  private async putSelection(group: string, name: string, timeoutMs?: number): Promise<ControlResult> {
    const payload: SelectionBody = { name: name };
    return this.control('/proxies/' + encodeURIComponent(group),
      http.RequestMethod.PUT, JSON.stringify(payload), false, timeoutMs);
  }

  private applyWebProxy(mixedPort: number): Promise<void> {
    if (mixedPort <= 0 || mixedPort > 65535) {
      return Promise.reject(new Error('invalid mixed proxy port'));
    }
    // The verified route is released by AppCoordinator, never by a half-
    // finished kernel start. ArkWeb's ingress address stays constant.
    return WebEgressGate.initialize();
  }

  private removeWebProxy(): Promise<void> {
    // Intentional DIRECT still traverses the cancellable native ingress.
    // Never removeProxyOverride during a handoff or kernel failure.
    return WebEgressGate.initialize();
  }

  // --------------------------------------------------------------------------
  // state publishing / errors
  // --------------------------------------------------------------------------

  private publish(state: ProxyRuntimeState, changed: boolean = false): void {
    if (this.shutDown) {
      return;
    }
    if (state === ProxyRuntimeState.STOPPING) {
      this.blockNetworkTransition();
    } else if (state === ProxyRuntimeState.STARTING) {
      this.cancelNetworkRetry();
    }
    this.state = state;
    this.snapshot.state = state;
    this.snapshot.mode = this.mode;
    // Isolate listener failures: one throwing listener must not break the
    // caller's try/finally (busy would otherwise stay latched).
    for (let i = 0; i < this.listeners.length; i++) {
      try {
        this.listeners[i](this.snapshot);
      } catch (err) {
        this.logError('snapshot listener exception: ' + this.errText(err));
      }
    }
    if (changed) {
      // reserved for route-change semantics in later phases
    }
  }

  private fail(message: string): void {
    this.stopStickyHeartbeat();
    this.failureRevision++;
    this.lastError = message;
    this.snapshot.lastError = message;
    this.blockNetworkTransition();
    this.publish(ProxyRuntimeState.ERROR);
    this.logError(message);
  }

  private failBool(message: string): boolean {
    this.fail(message);
    return false;
  }

  private failEnable(message: string): EnableResult {
    this.fail(message);
    return { ok: false, error: message };
  }

  private logInfo(msg: string): void {
    if (this.logger !== null) {
      this.logger.info(TAG, msg);
    } else {
      appLogger.info(TAG, msg);
    }
  }

  private logWarn(msg: string): void {
    if (this.logger !== null) {
      this.logger.warn(TAG, msg);
    } else {
      appLogger.warn(TAG, msg);
    }
  }

  private logError(msg: string): void {
    if (this.logger !== null) {
      this.logger.error(TAG, msg);
    } else {
      appLogger.error(TAG, msg);
    }
  }

  /**
   * Concise, defensive error text for logs. Never serialises a whole error
   * object graph into the log line and never throws on cyclic objects.
   */
  private errText(err: Object | null | undefined): string {
    if (err instanceof Error) {
      return err.message;
    }
    if (err === null || err === undefined) {
      return 'unknown error';
    }
    let text: string = '';
    try {
      const serialized: string = JSON.stringify(err);
      text = serialized !== undefined && serialized !== null ? serialized : '';
    } catch (serializeErr) {
      // Cyclic / unserializable error object: keep the log line meaningful.
      return 'unserializable error';
    }
    if (text.length === 0) {
      return 'unknown error';
    }
    return text.length > 512 ? text.substring(0, 512) + '…' : text;
  }

  private static emptySnapshot(): ProxySnapshot {
    return {
      state: ProxyRuntimeState.IDLE,
      mode: ProxyMode.DIRECT,
      activeSubscriptionId: '',
      activeGroup: '',
      activeNode: '',
      activeDelayMs: 0,
      mixedPort: DEFAULT_MIXED_PORT,
      controllerPort: DEFAULT_CONTROLLER_PORT,
      traffic: {
        uploadBytes: 0,
        downloadBytes: 0,
        activeConnections: 0
      },
      attribution: {
        status: HopAttributionStatus.UNKNOWN,
        chainDelayMs: 0,
        frontDelayMs: 0,
        overheadMs: 0,
        activeChainName: '',
        activeFrontName: '',
        checkedAt: 0
      },
      lastError: '',
      verifiedExitReady: false,
      gateReason: '',
      pipelinedSwitchTick: 0
    };
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve) => {
      setTimeout(resolve, ms);
    });
  }
}
