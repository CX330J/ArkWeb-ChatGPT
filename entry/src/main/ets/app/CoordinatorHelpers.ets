/**
 * CoordinatorHelpers.ets — pure, Kit-free helpers for AppCoordinator.
 *
 * This module deliberately imports ONLY the shared contracts (which have no
 * @kit dependencies), so every function here is exercisable by the local
 * Hypium JSVM without ArkWeb / AbilityKit / NotificationKit stubs.
 *
 * Owns:
 *   - runBoundedBatch: a worker-pool executor with a shared cursor and
 *     per-item error isolation (one failed item never aborts its siblings);
 *   - DelayBatchCollector: accumulates probe results and reports when a
 *     batch flush is due (every N completions);
 *   - countPositiveDelays / formatBatchPingSummary: outcome-based batch-ping
 *     alive counting (chain probe names never match plain node rows);
 *   - applyDelaysToNodes: one-pass immutable merge of probe delays into the
 *     node array (only changed nodes are cloned);
 *   - resolveNotificationTargetProfile: pure click-through resolution
 *     (active match / valid switch target / deleted-profile fallback);
 *   - planIdlePrefetchRoutes: strict post-gate / non-incognito / once-per-mount
 *     planning of the fixed Muse tab prefetch routes.
 */

import {
  ChainAdvancedConfig,
  LandingProtocol,
  NodeFilterConfig,
  ProxyMode,
  ProxyNode,
  ProxyRuntimeState,
  SubscriptionRecord
} from '../contracts/ProxyContracts';
import { MuseAccountProfile } from '../contracts/ProfileContracts';

/** Shared cursor for the bounded worker pool (ArkTS-safe mutable state). */
class BatchCursor {
  cursor: number = 0;
}

/**
 * One worker of the bounded pool: pulls the next index, runs the worker, and
 * swallows per-item failures so the remaining items still execute.
 */
async function runBatchWorker<T>(items: Array<T>,
  worker: (item: T, index: number) => Promise<void>,
  state: BatchCursor): Promise<void> {
  while (true) {
    const index: number = state.cursor;
    if (index >= items.length) {
      return;
    }
    state.cursor = index + 1;
    try {
      await worker(items[index], index);
    } catch (err) {
      // Per-item isolation: a failed probe never aborts sibling probes.
    }
  }
}

/**
 * Executes `worker` over `items` with at most `concurrency` tasks in flight.
 * Wall time is ~ceil(n / concurrency) rounds instead of n sequential awaits.
 * The worker owns result accumulation; a throw is treated as a failed item.
 */
export async function runBoundedBatch<T>(items: Array<T>, concurrency: number,
  worker: (item: T, index: number) => Promise<void>): Promise<void> {
  const total: number = items.length;
  if (total === 0) {
    return;
  }
  const limit: number = concurrency > 0 ? Math.min(concurrency, total) : 1;
  const state: BatchCursor = new BatchCursor();
  const workers: Array<Promise<void>> = [];
  for (let i = 0; i < limit; i++) {
    workers.push(runBatchWorker(items, worker, state));
  }
  await Promise.all(workers);
}

/**
 * Counts strictly-positive probe outcomes (`-1` timeout / `0` normalized
 * timeout are dead). The count is derived from the PROBE RESULTS themselves,
 * never from re-resolving the probed names against the rendered node list.
 *
 * This is the iter34a `最近测速：0 / 49 可用` fix: in CHAINED mode the batch
 * targets are structured chain names (`落地出口 | 机场 | 标签`) while
 * `this.nodes` holds PLAIN names, so any name-based recount matched ZERO rows
 * even when dozens of chains probed alive.
 */
export function countPositiveDelays(delays: Array<number>): number {
  let alive: number = 0;
  for (let i = 0; i < delays.length; i++) {
    if (delays[i] > 0) {
      alive++;
    }
  }
  return alive;
}

/**
 * User-facing `全部测速` summary line. `aliveCount` must come from
 * `countPositiveDelays()` (outcomes), not from node-name matching.
 */
export function formatBatchPingSummary(aliveCount: number, totalCount: number): string {
  const alive: number = aliveCount > 0 ? aliveCount : 0;
  return '最近测速：' + alive.toString() + ' / ' + totalCount.toString() + ' 可用';
}

/**
 * Accumulates probe results and signals when a flush is due.
 * `record()` returns true on every `flushSize`-th completion so the
 * coordinator publishes ONE snapshot per batch instead of one per ping.
 */
export class DelayBatchCollector {
  private readonly pending: Map<string, number> = new Map<string, number>();
  private readonly flushSize: number;
  private completed: number = 0;

  constructor(flushSize: number) {
    this.flushSize = flushSize > 0 ? flushSize : 1;
  }

  /**
   * Records one finished probe; true when a batch flush is due.
   *
   * A probe failure / timeout arrives as `-1` and is normalized to `0` so
   * applyDelaysToNodes paints a red 超时 row instead of a grey 未测速 row.
   */
  record(nodeName: string, delayMs: number): boolean {
    this.pending.set(nodeName, delayMs < 0 ? 0 : delayMs);
    this.completed++;
    return this.completed % this.flushSize === 0;
  }

  /** Copies and clears the pending delays for one applyDelaysToNodes pass. */
  take(): Map<string, number> {
    const out: Map<string, number> = new Map<string, number>();
    this.pending.forEach((delayMs: number, nodeName: string): void => {
      out.set(nodeName, delayMs);
    });
    this.pending.clear();
    return out;
  }

  hasPending(): boolean {
    return this.pending.size > 0;
  }

  completedCount(): number {
    return this.completed;
  }
}

/** Defensive copy of one node (optional fields preserved only when present). */
export function copyProxyNode(source: ProxyNode): ProxyNode {
  const copy: ProxyNode = {
    name: source.name,
    type: source.type,
    server: source.server,
    port: source.port,
    lines: source.lines,
    airport: source.airport,
    regionCode: source.regionCode,
    regionLabel: source.regionLabel,
    regionTier: source.regionTier,
    isNativeTag: source.isNativeTag,
    delayMs: source.delayMs,
    alive: source.alive
  };
  if (source.multiplier !== undefined) {
    copy.multiplier = source.multiplier;
  }
  if (source.ispTag !== undefined) {
    copy.ispTag = source.ispTag;
  }
  return copy;
}

/**
 * Merges probe delays into the node array in ONE pass.
 * Only nodes present in `delays` are cloned/updated (`delayMs` + `alive`);
 * every other node keeps its identity. The input array is never mutated.
 */
export function applyDelaysToNodes(nodes: Array<ProxyNode>,
  delays: Map<string, number>): Array<ProxyNode> {
  const next: Array<ProxyNode> = [];
  for (let i = 0; i < nodes.length; i++) {
    const node: ProxyNode = nodes[i];
    const delayMs: number | undefined = delays.get(node.name);
    if (delayMs === undefined) {
      next.push(node);
      continue;
    }
    const copy: ProxyNode = copyProxyNode(node);
    copy.delayMs = delayMs;
    copy.alive = delayMs > 0;
    next.push(copy);
  }
  return next;
}

/** Outcome of resolving a notification route against the profile list. */
export interface NotificationProfileResolution {
  /** Profile the route should land on (the active one when it cannot). */
  targetProfileId: string;
  /** True only when a real profile switch is required. */
  shouldSwitch: boolean;
  /** True when a non-empty requested id no longer exists (deleted account). */
  missingTarget: boolean;
}

/**
 * Resolves a notification route's profile id:
 *  - empty request (or already active) keeps the active profile;
 *  - a known, different profile is a valid switch target;
 *  - a non-empty id that is absent from a LOADED profile list is reported
 *    as `missingTarget` so the caller can toast and stay put;
 *  - an empty profile list means profile data has not loaded yet, so an
 *    unknown id is never reported as deleted (conservative no-toast).
 */
export function resolveNotificationTargetProfile(profiles: Array<MuseAccountProfile>,
  activeId: string, requestedId: string): NotificationProfileResolution {
  const requested: string = requestedId.trim();
  if (requested.length === 0 || requested === activeId) {
    const keep: NotificationProfileResolution = {
      targetProfileId: activeId,
      shouldSwitch: false,
      missingTarget: false
    };
    return keep;
  }
  if (profiles.length === 0) {
    const unresolved: NotificationProfileResolution = {
      targetProfileId: activeId,
      shouldSwitch: false,
      missingTarget: false
    };
    return unresolved;
  }
  for (let i = 0; i < profiles.length; i++) {
    if (profiles[i].id === requested) {
      const found: NotificationProfileResolution = {
        targetProfileId: requested,
        shouldSwitch: true,
        missingTarget: false
      };
      return found;
    }
  }
  const missing: NotificationProfileResolution = {
    targetProfileId: activeId,
    shouldSwitch: false,
    missingTarget: true
  };
  return missing;
}

// --------------------------------------------------------------------------
// fail-closed requirement projection (pure)
// --------------------------------------------------------------------------

/** Saved-manual-setting projection consumed by AppCoordinator. */
export interface ManualProxyRequirement {
  required: boolean;
  targetMode: ProxyMode;
}

/**
 * Resolve the fall-through (automation KEEP / disabled) saved-setting policy.
 *
 * STRICT chained exit healing: an enabled proxy whose persisted mode is a
 * legacy DIRECT but whose chain is enabled is STILL required and boots
 * CHAINED — the old disableInternal bug must never downgrade the chain to a
 * plain 1-hop airport exit (or to direct).
 */
export function resolveManualProxyRequirement(enabled: boolean, mode: ProxyMode,
  chainEnabled: boolean): ManualProxyRequirement {
  if (!enabled) {
    const off: ManualProxyRequirement = {
      required: false,
      targetMode: ProxyMode.DIRECT
    };
    return off;
  }
  const required: boolean = chainEnabled || mode !== ProxyMode.DIRECT;
  let target: ProxyMode = mode;
  if (chainEnabled) {
    target = ProxyMode.CHAINED;
  } else if (mode === ProxyMode.DIRECT) {
    // An enabled proxy with a stale DIRECT mode boots STANDARD (healing).
    target = ProxyMode.STANDARD;
  }
  const out: ManualProxyRequirement = {
    required: required,
    targetMode: target
  };
  return out;
}

/**
 * P0-APP-1: STARTING / STOPPING / ERROR must never leave the gate open on a
 * stale `proxyRequired === false`. Any non-DIRECT mode in a transitional
 * state keeps the requirement armed unless the user explicitly chose DIRECT.
 */
export function transitionKeepsProxyRequired(mode: ProxyMode,
  manualDirectIntent: boolean): boolean {
  return mode !== ProxyMode.DIRECT && !manualDirectIntent;
}

// --------------------------------------------------------------------------
// audit-wave-2 coordinator lifecycle decisions (pure)
// --------------------------------------------------------------------------

/** P1-12: outcome of a user-requested 关闭代理 after disable() settled. */
export interface ManualDirectDisableOutcome {
  /** True only when disable() was admitted AND drove the runtime to IDLE. */
  commitDirectIntent: boolean;
  /** Fail-closed policy flag the coordinator publishes after the attempt. */
  proxyRequired: boolean;
  /** Honest busy/failure toast; empty when the disable completed. */
  toast: string;
}

/**
 * P1-12: `toggleProxy(false)` may record "manual direct" ONLY after the
 * runtime really reached IDLE. A busy rejection (`busyBefore === true`) can
 * leave an IDLE-looking snapshot that a concurrent enable is about to start,
 * so busy is disqualifying even when the state happens to read IDLE. Every
 * other non-IDLE state means the tunnel may still be live: the intent is NOT
 * recorded and the fail-closed requirement stays armed.
 */
export function resolveManualDirectDisable(state: ProxyRuntimeState,
  busyBefore: boolean): ManualDirectDisableOutcome {
  if (!busyBefore && state === ProxyRuntimeState.IDLE) {
    const committed: ManualDirectDisableOutcome = {
      commitDirectIntent: true,
      proxyRequired: false,
      toast: ''
    };
    return committed;
  }
  const rejected: ManualDirectDisableOutcome = {
    commitDirectIntent: false,
    proxyRequired: true,
    toast: '代理关闭未完成，请稍后再试'
  };
  return rejected;
}

/**
 * P2-21: honest save toast. The config IS persisted either way; only the live
 * kernel switch/restart may have been refused (busy) or failed.
 */
export function formatConfigSavedToast(label: string, modeApplied: boolean,
  restarted: boolean): string {
  if (modeApplied && restarted) {
    return label + '已保存';
  }
  return label + '已保存，尚未应用到代理，请稍后重试';
}

/** P2-21: honest subscription-activation toast (the switch itself persisted). */
export function formatSubscriptionActivatedToast(restarted: boolean): string {
  return restarted ? '已切换当前订阅'
    : '已切换当前订阅，但内核重启未完成（请稍后重试）';
}

/**
 * P2-22: 重试连接 must ALWAYS attempt a real acquisition. After automation
 * evaluates (its default KEEP action leaves a dead/idle runtime untouched),
 * fall back to enable() while the requirement is still armed and nothing is
 * RUNNING.
 */
export function shouldFallbackEnableOnRetry(proxyRequired: boolean,
  state: ProxyRuntimeState): boolean {
  return proxyRequired && state !== ProxyRuntimeState.RUNNING;
}

/**
 * P2-19: Subscriptions returns `ok: true` WITH an error when the provider
 * fetch failed and the last-known-good local cache was kept. That is NOT a
 * fresh update and must never be reported as one.
 */
export function isSubscriptionCacheFallback(ok: boolean, errorText: string): boolean {
  return ok && errorText.trim().length > 0;
}

/**
 * P2-19: honest single-subscription refresh toast. `errorText` must already
 * be URL-redacted by the caller (it may embed a provider URL/token).
 */
export function formatSubscriptionRefreshToast(ok: boolean, errorText: string): string {
  const detail: string = errorText.trim().length > 0 ? errorText.trim() : '未知错误';
  if (!ok) {
    return '订阅更新失败：' + detail;
  }
  if (isSubscriptionCacheFallback(ok, errorText)) {
    return '已保留本地缓存（更新失败：' + detail + '）';
  }
  return '订阅已更新';
}

/**
 * P2-24: CHAINED screening verdicts carry structured chain names
 * (`落地出口 | 机场 | 标签`) while NodeExplorer rows are keyed by PLAIN node
 * names. Map every verdict through the coordinator-resolved chain→plain
 * table; an unresolved name keeps its own key so the chip stays hidden
 * instead of lighting up an unrelated row.
 */
export function mapPurityNamesToPlain(evaluatedNames: Array<string>,
  plainNameByChain: Map<string, string>): Array<string> {
  const out: Array<string> = [];
  for (let i = 0; i < evaluatedNames.length; i++) {
    const mapped: string | undefined = plainNameByChain.get(evaluatedNames[i]);
    if (mapped !== undefined && mapped.length > 0) {
      out.push(mapped);
    } else {
      out.push(evaluatedNames[i]);
    }
  }
  return out;
}

/**
 * P1-APP-2: a plain NodeExplorer row may only be single-probed while it is a
 * member of the LIVE chained pool. Unknown pool state (no live names yet) is
 * permissive so a just-booted kernel is never blocked; once the pool is known,
 * nodes outside it are refused instead of recording a meaningless -1.
 */
export function isChainedProbeEligible(mode: ProxyMode, eligibleNames: Array<string>,
  nodeName: string): boolean {
  if (mode !== ProxyMode.CHAINED || eligibleNames.length === 0) {
    return true;
  }
  return eligibleNames.indexOf(nodeName) >= 0;
}

// --------------------------------------------------------------------------
// stable-reference projections (120Hz churn guards)
// --------------------------------------------------------------------------

/** Content equality for a string→number Map (null-safe). */
export function stringNumberMapsEqual(a: Map<string, number> | null,
  b: Map<string, number> | null): boolean {
  if (a === null || b === null) {
    return a === b;
  }
  if (a.size !== b.size) {
    return false;
  }
  let equal: boolean = true;
  a.forEach((value: number, key: string): void => {
    if (!equal) {
      return;
    }
    if (b.get(key) !== value) {
      equal = false;
    }
  });
  return equal;
}

/** Element-wise equality for two string arrays (reference fast path). */
export function stringArraysEqual(a: Array<string>, b: Array<string>): boolean {
  if (a === b) {
    return true;
  }
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      return false;
    }
  }
  return true;
}

/**
 * True only when the visible node list must be rebuilt.
 *
 * The 5 s live-traffic poller re-reads the manager snapshot; on a traffic-only
 * tick the loaded pool reference AND every measured delay are unchanged, so
 * the coordinator keeps the EXACT same `nodes` array. NodeExplorerView's
 * `@Watch('nodes')` therefore never fires, and its 228-row filter/sort pass
 * stays off the scrolling/tapping critical path.
 */
export function shouldRebuildNodeList(previousLoaded: Array<ProxyNode> | null,
  previousDelays: Map<string, number> | null,
  loaded: Array<ProxyNode>, delays: Map<string, number>): boolean {
  if (previousLoaded !== loaded) {
    return true;
  }
  return !stringNumberMapsEqual(previousDelays, delays);
}

/**
 * Identity-preserving node projection: unchanged inputs return the previous
 * array untouched; a real pool/delay change produces a fresh merged array.
 */
export function reuseOrRebuildNodeList(previousNodes: Array<ProxyNode>,
  previousLoaded: Array<ProxyNode> | null, previousDelays: Map<string, number> | null,
  loaded: Array<ProxyNode>, delays: Map<string, number>): Array<ProxyNode> {
  if (!shouldRebuildNodeList(previousLoaded, previousDelays, loaded, delays)) {
    return previousNodes;
  }
  if (delays.size > 0) {
    return applyDelaysToNodes(loaded, delays);
  }
  return loaded.slice();
}

/**
 * Stable subscription-list signature. Deliberately excludes `url` (it may
 * embed a provider token); every field the sheet paints participates.
 */
export function subscriptionsSignature(records: Array<SubscriptionRecord>,
  activeId: string): string {
  let signature: string = activeId + '|' + records.length.toString();
  for (let i = 0; i < records.length; i++) {
    const record: SubscriptionRecord = records[i];
    // Chained-pool membership is user-visible (pool bar + toggles), so an
    // enabled-flag flip MUST invalidate the stable subscription projection.
    const enabledFlag: string = record.enabled !== false ? '1' : '0';
    signature = signature + '|' + record.id + ':' + record.name + ':'
      + record.updatedAt.toString() + ':' + record.nodeCount.toString() + ':'
      + record.updateIntervalHours.toString() + ':' + (record.active ? '1' : '0') + ':'
      + enabledFlag;
  }
  return signature;
}

/** Subscription projection that keeps the previous array when nothing changed. */
export interface StableSubscriptionList {
  records: Array<SubscriptionRecord>;
  signature: string;
}

export function stabilizeSubscriptions(previous: Array<SubscriptionRecord>,
  previousSignature: string, next: Array<SubscriptionRecord>,
  activeId: string): StableSubscriptionList {
  const signature: string = subscriptionsSignature(next, activeId);
  if (signature === previousSignature) {
    const stable: StableSubscriptionList = { records: previous, signature: signature };
    return stable;
  }
  const changed: StableSubscriptionList = { records: next.slice(), signature: signature };
  return changed;
}

/** String-array projection that keeps the previous array when unchanged. */
export function stabilizeNames(previous: Array<string>, next: Array<string>): Array<string> {
  if (stringArraysEqual(previous, next)) {
    return previous;
  }
  return next.slice();
}

/**
 * UI signals that must still reach the shell while the Control Hub is closed.
 * Traffic byte counters are deliberately absent: the edge pill never paints
 * them, so a background traffic tick must cost zero ArkUI state churn.
 */
export interface ProxyUiPublishSignals {
  state: ProxyRuntimeState;
  mode: ProxyMode;
  activeNode: string;
  /**
   * NOTE: latency is deliberately NOT a signal. The edge capsule renders no
   * delay text, so a heartbeat latency tick must never repaint it while the
   * hub is closed (the open hub refreshes on demand).
   */
  verifiedExitReady: boolean;
  lastError: string;
  gateReady: boolean;
  gateStatusText: string;
  gateError: string;
  /** Native callers (context menu image save) read this fail-closed flag. */
  proxyRequired: boolean;
  screeningPhase?: string;
  autoSelecting: boolean;
  batchTesting: boolean;
  pingingNodeName: string;
}

/** True when a hub-closed snapshot would actually change something visible. */
export function shouldPublishWhileHubHidden(previous: ProxyUiPublishSignals,
  next: ProxyUiPublishSignals): boolean {
  return previous.state !== next.state
    || previous.mode !== next.mode
    || previous.activeNode !== next.activeNode
    || previous.verifiedExitReady !== next.verifiedExitReady
    || previous.lastError !== next.lastError
    || previous.gateReady !== next.gateReady
    || previous.gateStatusText !== next.gateStatusText
    || previous.gateError !== next.gateError
    || previous.proxyRequired !== next.proxyRequired
    || previous.screeningPhase !== next.screeningPhase
    || previous.autoSelecting !== next.autoSelecting
    || previous.batchTesting !== next.batchTesting
    || previous.pingingNodeName !== next.pingingNodeName;
}

/**
 * P1-APP-14 recovery predicate: a failed bootstrap must render the retry
 * surface (not an endless spinner) whenever init never completed and the
 * coordinator reported a concrete (already redacted) error.
 */
export function shouldShowInitRecovery(initialized: boolean, gateError: string): boolean {
  return !initialized && gateError.trim().length > 0;
}

/**
 * P2-APP-3: a chained config is only persistable when its landing endpoint is
 * complete. The same gate is enforced again by buildChainInjection() (fail
 * closed), so a saved config can never silently boot an unusable chain.
 */
export function chainLandingComplete(config: ChainAdvancedConfig): boolean {
  if (!config.enabled) {
    return true;
  }
  const landing = config.landing;
  return landing.enabled && landing.server.trim().length > 0 &&
    landing.port >= 1 && landing.port <= 65535;
}

/** P2-APP-3: structural config equality (skip a pointless kernel restart). */
export function chainConfigsEqual(a: ChainAdvancedConfig, b: ChainAdvancedConfig): boolean {
  return JSON.stringify(a) === JSON.stringify(b);
}

/**
 * Whether a saved filter changes the generated chained-routing pool. Scoring
 * and screening-only preferences are deliberately excluded: they update live
 * policy but must not rebuild Mihomo or invalidate an in-flight probe.
 */
export function filterConfigChangesChainedRouting(previous: NodeFilterConfig,
  next: NodeFilterConfig): boolean {
  return previous.excludeMetadataNodes !== next.excludeMetadataNodes ||
    !stringArraysEqual(previous.allowedProtocols, next.allowedProtocols) ||
    !stringArraysEqual(previous.blockedRegions, next.blockedRegions) ||
    !stringArraysEqual(previous.preferredRegions, next.preferredRegions) ||
    previous.dedupeMode !== next.dedupeMode ||
    previous.maxMultiplier !== next.maxMultiplier ||
    previous.ispFilter !== next.ispFilter ||
    previous.nativeOnly !== next.nativeOnly ||
    (previous.autoSilentScreen !== false) !== (next.autoSilentScreen !== false) ||
    previous.minAliveThreshold !== next.minAliveThreshold ||
    (previous.enableAdvancedRules !== false) !== (next.enableAdvancedRules !== false);
}

// --------------------------------------------------------------------------
// cross-layer apply decisions (connected audit)
// --------------------------------------------------------------------------

/**
 * Resolve the persisted `enableAdvancedRules` toggle with its documented
 * TRI-STATE semantics:
 *  - explicit `true`  → strict rules ON;
 *  - explicit `false` → relaxed (the shipped default, always written by new
 *    saves);
 *  - field ABSENT / invalid (a registry persisted before the toggle existed)
 *    → strict rules ON, exactly like `FilterEngine.strictRulesActive()`.
 *
 * The old load path folded "absent" into the shipped default (`false`), so a
 * legacy install silently LOST its blocked-region / multiplier / ambiguity
 * rules after upgrading while the in-memory engine contract still promised
 * strict behavior for configs that omit the field.
 */
export function resolveAdvancedRulesOnLoad(value: boolean | undefined): boolean {
  return typeof value === 'boolean' ? value : true;
}

/**
 * Whether saving the node-filter config requires a LIVE kernel restart.
 *
 * Only CHAINED configs embed the filter (via `buildChainInjection` →
 * `applyStaticFiltersNeverEmpty` → `ChainBuilder`). In STANDARD / DIRECT the
 * generated mihomo config never reads the filter, so the old unconditional
 * `applyKernelConfigChange()` restart dropped every live connection for a
 * pure preference write. ERROR / IDLE still flow through the regular recovery
 * path in the caller (this helper only suppresses the RUNNING restart).
 */
export function filterSaveRequiresKernelRestart(mode: ProxyMode,
  state: ProxyRuntimeState): boolean {
  return mode === ProxyMode.CHAINED && state === ProxyRuntimeState.RUNNING;
}

/**
 * Whether an active-subscription switch must go through the SIGNATURE-GUARDED
 * pool reload (`ProxyManager.notifyPoolChanged()`) instead of an unconditional
 * kernel restart.
 *
 * In CHAINED mode the built config is composed from the ENABLED pool, not the
 * single active subscription, so switching the active record normally changes
 * nothing in the kernel config — the old unconditional restart dropped live
 * connections for a pure UI preference. `notifyPoolChanged()` compares the
 * real candidate-pool signature and only reloads when the (rare) duplicate-
 * name disambiguation ordering actually changed. STANDARD still needs the
 * restart (the active subscription IS the node pool), and a non-RUNNING
 * runtime keeps the existing ERROR/IDLE recovery path.
 */
export function subscriptionActivationUsesPoolSignatureGuard(mode: ProxyMode,
  state: ProxyRuntimeState): boolean {
  return mode === ProxyMode.CHAINED && state === ProxyRuntimeState.RUNNING;
}

// --------------------------------------------------------------------------
// Landing credential policy (pure)
// --------------------------------------------------------------------------

/** Which HUKS-encrypted landing field carries the protocol secret. */
export enum ChainSecretField {
  /** VLESS UUID (`uuidOrSecretEncrypted`). */
  UUID = 'uuid',
  /** Trojan / HTTP / SOCKS5 password (`passwordEncrypted`). */
  PASSWORD = 'password'
}

/**
 * Trim the landing username. Copy-pasted proxy credentials routinely carry a
 * trailing space/newline; an untrimmed value corrupts the HTTP basic-auth
 * header and silently fails the landing hop. The SECRET is never trimmed —
 * spaces are legal password characters.
 */
export function normalizeLandingUsername(raw: string): string {
  return raw.trim();
}

/**
 * Single source of truth for the protocol→field mapping shared by
 * `saveChainConfig()` and `buildChainInjection()`: VLESS keeps its UUID in
 * `uuidOrSecretEncrypted`; every other landing protocol keeps the password in
 * `passwordEncrypted` (the mapping existing persisted configs already use).
 */
export function chainSecretFieldFor(protocol: LandingProtocol): ChainSecretField {
  return protocol === LandingProtocol.VLESS ? ChainSecretField.UUID : ChainSecretField.PASSWORD;
}

/**
 * P1-PROXY-9: VLESS/Trojan ALWAYS need their protocol secret; HTTP/SOCKS5
 * need one only when a username is configured. An empty credential produces
 * a silently broken landing, so the caller must fail closed.
 */
export function chainLandingSecretRequired(protocol: LandingProtocol, username: string): boolean {
  if (protocol === LandingProtocol.VLESS || protocol === LandingProtocol.TROJAN) {
    return true;
  }
  return username.trim().length > 0;
}

/** Outcome of planning one `saveChainConfig()` secret update. */
export interface ChainSecretSavePlan {
  /**
   * Plaintext that must be HUKS-encrypted into `targetField`. Empty means
   * "leave the existing envelope untouched".
   */
  plaintextToEncrypt: string;
  /** True when a persisted HUKS envelope must be preserved byte-for-byte. */
  preserveExisting: boolean;
  /** Protocol-appropriate destination field. */
  targetField: ChainSecretField;
  /**
   * True when the field the active protocol does NOT read currently holds
   * plaintext (the editor mirrors a typed secret into both draft fields) and
   * must be cleared so plaintext never reaches the preferences store.
   */
  clearUnusedPlaintextField: boolean;
}

/**
 * Pure save-time secret decision.
 *
 *  - Explicit `newPlainSecret` → ALWAYS encrypt into the protocol field
 *    (even if the text happens to start with the HUKS prefix).
 *  - Empty `newPlainSecret` + plaintext draft in the protocol field → encrypt
 *    that draft (the UI mirrors a typed secret into both fields).
 *  - Empty `newPlainSecret` + existing HUKS envelope → preserve it 100%
 *    intact (changing only transitMode / pool size must never drop it).
 *  - Empty field → nothing to encrypt; the injection gate fails closed if the
 *    protocol requires a secret.
 */
export function planChainSecretSave(protocol: LandingProtocol, newPlainSecret: string,
  passwordEncrypted: string, uuidOrSecretEncrypted: string,
  huksPrefix: string): ChainSecretSavePlan {
  const targetField: ChainSecretField = chainSecretFieldFor(protocol);
  const existing: string = targetField === ChainSecretField.UUID
    ? uuidOrSecretEncrypted : passwordEncrypted;
  const unused: string = targetField === ChainSecretField.UUID
    ? passwordEncrypted : uuidOrSecretEncrypted;
  const unusedHoldsPlaintext: boolean = unused.length > 0 && !unused.startsWith(huksPrefix);
  if (newPlainSecret.length > 0) {
    const explicitPlan: ChainSecretSavePlan = {
      plaintextToEncrypt: newPlainSecret,
      preserveExisting: false,
      targetField: targetField,
      clearUnusedPlaintextField: unusedHoldsPlaintext
    };
    return explicitPlan;
  }
  if (existing.length > 0 && !existing.startsWith(huksPrefix)) {
    const draftPlan: ChainSecretSavePlan = {
      plaintextToEncrypt: existing,
      preserveExisting: false,
      targetField: targetField,
      clearUnusedPlaintextField: unusedHoldsPlaintext
    };
    return draftPlan;
  }
  const preservePlan: ChainSecretSavePlan = {
    plaintextToEncrypt: '',
    preserveExisting: existing.length > 0,
    targetField: targetField,
    clearUnusedPlaintextField: unusedHoldsPlaintext
  };
  return preservePlan;
}

// --------------------------------------------------------------------------
// OAuth popup classification (pure)
// --------------------------------------------------------------------------

/**
 * Host markers that identify a genuine OAuth/SSO popup. Matching is EXACT or
 * DOT-BOUNDARY SUFFIX only (`host === marker || host.endsWith('.' + marker)`),
 * so `accounts.google.com.evil.com` can never keep an opener bound.
 */
const OAUTH_POPUP_HOST_MARKERS: Array<string> = [
  'accounts.google.com',
  'appleid.apple.com',
  'facebook.com',
  'meta.com',
  'github.com',
  'login.microsoftonline.com',
  'auth.openai.com'
];

/** Muse-owned hosts: a path segment `oauth` marks their SSO flows. */
const MUSE_HOST_SUFFIX: string = 'chatgpt.com';

/** Lowercased host + path of an http(s) URL (userinfo/port/query dropped). */
interface PopupTarget {
  host: string;
  path: string;
}

function parsePopupTarget(lowerUrl: string): PopupTarget {
  const schemeEnd: number = lowerUrl.indexOf('://');
  if (schemeEnd < 0) {
    const invalid: PopupTarget = { host: '', path: '' };
    return invalid;
  }
  let rest: string = lowerUrl.substring(schemeEnd + 3);
  const hash: number = rest.indexOf('#');
  if (hash >= 0) {
    rest = rest.substring(0, hash);
  }
  const question: number = rest.indexOf('?');
  if (question >= 0) {
    rest = rest.substring(0, question);
  }
  const slash: number = rest.indexOf('/');
  let authority: string = slash >= 0 ? rest.substring(0, slash) : rest;
  const path: string = slash >= 0 ? rest.substring(slash) : '';
  const at: number = authority.lastIndexOf('@');
  if (at >= 0) {
    authority = authority.substring(at + 1);
  }
  // Drop the port. DNS host markers only, so the simple colon split is safe.
  const colon: number = authority.indexOf(':');
  if (colon >= 0) {
    authority = authority.substring(0, colon);
  }
  const target: PopupTarget = { host: authority, path: path };
  return target;
}

function hostMatchesMarker(host: string, marker: string): boolean {
  return host === marker || host.endsWith('.' + marker);
}

/**
 * P2-APP-11: true only for windows that genuinely need their opener bound:
 * empty/about:blank windows (the opener script writes the document) and
 * known OAuth/SSO hosts. The `oauth` substring check is restricted to the
 * PATH of Muse-owned hosts, so `https://evil.com/oauth` is a plain link and
 * `https://accounts.google.com.evil.com` is never treated as Google.
 */
export function isOAuthPopupTarget(rawUrl: string): boolean {
  const trimmed: string = rawUrl.trim();
  if (trimmed.length === 0) {
    return true;
  }
  const lower: string = trimmed.toLowerCase();
  if (lower.startsWith('about:')) {
    return true;
  }
  const target: PopupTarget = parsePopupTarget(lower);
  if (target.host.length === 0) {
    return false;
  }
  for (let i = 0; i < OAUTH_POPUP_HOST_MARKERS.length; i++) {
    if (hostMatchesMarker(target.host, OAUTH_POPUP_HOST_MARKERS[i])) {
      return true;
    }
  }
  const museHost: boolean = target.host === MUSE_HOST_SUFFIX ||
    target.host.endsWith('.' + MUSE_HOST_SUFFIX);
  return museHost && target.path.indexOf('oauth') >= 0;
}

// --------------------------------------------------------------------------
// post-load idle route prefetch (pure)
// --------------------------------------------------------------------------

/**
 * Fixed `chatgpt.com` tab destinations (verified in the emu_v6 walkthrough),
 * warmed at most ONCE per web mount, strictly after the fail-closed gate
 * opened and the first Muse page finished loading. Kept here — not in the
 * web layer — so the planning policy stays exercisable by the pure suite.
 */
export const MUSE_IDLE_PREFETCH_ROUTES: Array<string> = [
  'https://chatgpt.com/feed',
  'https://chatgpt.com/ideas',
  'https://chatgpt.com/goals',
  'https://chatgpt.com/library/artifacts'
];

/**
 * Lowercased URL with query/fragment and any trailing slash removed, so
 * `https://chatgpt.com/feed/?tab=1` still compares equal to `https://chatgpt.com/feed`.
 */
function normalizedMuseRoute(rawUrl: string): string {
  let rest: string = rawUrl.trim().toLowerCase();
  const hash: number = rest.indexOf('#');
  if (hash >= 0) {
    rest = rest.substring(0, hash);
  }
  const query: number = rest.indexOf('?');
  if (query >= 0) {
    rest = rest.substring(0, query);
  }
  while (rest.length > 1 && rest.endsWith('/')) {
    rest = rest.substring(0, rest.length - 1);
  }
  return rest;
}

/**
 * True only for `https://chatgpt.com` and its HTTPS subdomains. Local mirror of
 * WebLifecycle.isMuseOrigin: this module must stay @kit-free so the local
 * Hypium JSVM can exercise it without ArkWeb stubs.
 */
function isMusePrefetchOrigin(rawUrl: string): boolean {
  const trimmed: string = rawUrl.trim().toLowerCase();
  const schemePrefix: string = 'https://';
  if (!trimmed.startsWith(schemePrefix)) {
    return false;
  }
  let authority: string = trimmed.substring(schemePrefix.length);
  const slash: number = authority.indexOf('/');
  if (slash >= 0) {
    authority = authority.substring(0, slash);
  }
  const query: number = authority.indexOf('?');
  if (query >= 0) {
    authority = authority.substring(0, query);
  }
  const hash: number = authority.indexOf('#');
  if (hash >= 0) {
    authority = authority.substring(0, hash);
  }
  if (authority.length === 0 || authority.indexOf('@') >= 0) {
    return false;
  }
  const portColon: number = authority.lastIndexOf(':');
  if (portColon >= 0) {
    const port: string = authority.substring(portColon + 1);
    if (port.length === 0) {
      return false;
    }
    for (let i = 0; i < port.length; i++) {
      const code: number = port.charCodeAt(i);
      if (code < 48 || code > 57) {
        return false;
      }
    }
    authority = authority.substring(0, portColon);
  }
  return authority === MUSE_HOST_SUFFIX || authority.endsWith('.' + MUSE_HOST_SUFFIX);
}

/**
 * Plans the ONE post-load idle prefetch pass for the fixed Muse tab routes.
 *
 * Returns [] when:
 *  - the fail-closed proxy gate is not ready (a prefetch opens a REAL socket
 *    through the tunnel — never before the gate opens),
 *  - the session is incognito (strictly zero prefetch / minimal footprint),
 *  - a pass already ran for this mount (at most once per session/mount),
 *  - the current page is not an HTTPS Muse origin.
 *
 * Otherwise returns every fixed tab route except the page already shown.
 */
export function planIdlePrefetchRoutes(currentUrl: string, proxyGateReady: boolean,
  isIncognito: boolean, alreadyPrefetched: boolean): Array<string> {
  const routes: Array<string> = [];
  if (!proxyGateReady || isIncognito || alreadyPrefetched ||
    !isMusePrefetchOrigin(currentUrl)) {
    return routes;
  }
  const current: string = normalizedMuseRoute(currentUrl);
  for (let i = 0; i < MUSE_IDLE_PREFETCH_ROUTES.length; i++) {
    const route: string = MUSE_IDLE_PREFETCH_ROUTES[i];
    if (normalizedMuseRoute(route) !== current) {
      routes.push(route);
    }
  }
  return routes;
}
