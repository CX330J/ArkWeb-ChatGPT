/**
 * ProxyRecoveryPolicy.ets — pure, zero-Kit kernel recovery policy helpers.
 *
 * These functions are deliberately free of any HarmonyOS Kit import (no
 * @kit.ArkWeb / @kit.NetworkKit / libmihomo.so) so the local JSVM unit test
 * runner can import them directly. ProxyManager.ets owns the side effects
 * (HTTP probes, kernel stop/start, ArkWeb proxy override); this file owns the
 * decisions, which keeps them deterministic and 100% unit-testable.
 */

import {
  ProxyMode,
  ProxyNode,
  ProxyRuntimeState,
  ProxySnapshot
} from '../../contracts/ProxyContracts';

/**
 * UI projection of the fail-closed proxy gate.
 *
 * `ready` is the ONLY value ArkWeb is allowed to consult before issuing a
 * network request: while false every http(s) load is hard-blocked. The two
 * text fields are pre-localized for the native overlay.
 */
export interface ProxyGateView {
  ready: boolean;
  statusText: string;
  errorText: string;
}

/**
 * Fail-closed startup / network-handoff gate decision (pure).
 *
 * Rules:
 *  - before the coordinator finished loading settings the gate is CLOSED with
 *    an initialization message (never a silent direct connection);
 *  - intentional DIRECT (`proxyRequired === false`, e.g. the dorm router
 *    `out world` SSID rule maps to DISABLE_PROXY, or the user turned the proxy
 *    off) opens the gate immediately;
 *  - otherwise the gate opens ONLY for a RUNNING runtime whose exit was
 *    verified reachable (`verifiedExitReady === true`);
 *  - ERROR surfaces `lastError` (with a leak-prevention fallback);
 *  - every other state (IDLE / STARTING / STOPPING / RUNNING-but-unverified)
 *    keeps the gate closed with a mode-aware progress line.
 */
export function computeProxyGateView(initialized: boolean, proxyRequired: boolean,
  snapshot: ProxySnapshot, targetMode: ProxyMode): ProxyGateView {
  if (!initialized) {
    const booting: ProxyGateView = {
      ready: false,
      statusText: '正在初始化安全代理环境…',
      errorText: ''
    };
    return booting;
  }
  if (!proxyRequired) {
    const direct: ProxyGateView = { ready: true, statusText: '', errorText: '' };
    return direct;
  }
  if (snapshot.state === ProxyRuntimeState.RUNNING && snapshot.verifiedExitReady === true) {
    const ready: ProxyGateView = { ready: true, statusText: '', errorText: '' };
    return ready;
  }
  if (snapshot.state === ProxyRuntimeState.ERROR) {
    const failed: ProxyGateView = {
      ready: false,
      statusText: '安全代理连接失败',
      errorText: snapshot.lastError.length > 0
        ? snapshot.lastError : '代理启动或出口验证失败，已拦截直连防止 IP 泄露'
    };
    return failed;
  }
  const waiting: ProxyGateView = {
    ready: false,
    statusText: targetMode === ProxyMode.CHAINED
      ? '正在建立链式代理并验证出口…' : '正在建立安全代理并验证节点…',
    errorText: ''
  };
  return waiting;
}

/**
 * True ONLY for an emergency dead-node failover. Proactive latency upgrades,
 * fast upgrades, far->near promotions, auto-select and manual node switches
 * must keep live connections alive (`无感切换`), so they return false.
 */
export function shouldCloseConnectionsOnSwitch(reason: string, isEmergencyFailover: boolean): boolean {
  return isEmergencyFailover || reason.startsWith('failover');
}

/**
 * Recognises the exact reason strings `StickyHealthController.performFailover`
 * emits (it cannot pass an explicit flag through `StickySwitchFn`):
 *  - `active failed 3 consecutive rounds; verified nearby replacement`
 *  - `nearby checks failed; verified remote replacement`
 * Proactive/promotion reasons (`sustained composite score advantage`,
 * `stable nearby connection recovered`, `significantly faster proven
 * candidate`) deliberately return false so they never drop a live stream.
 */
export function isEmergencyFailoverReason(reason: string): boolean {
  if (reason.startsWith('failover')) {
    return true;
  }
  return reason.indexOf('consecutive rounds') >= 0 ||
    reason.indexOf('nearby checks failed') >= 0;
}

/**
 * Deterministic FNV-1a hash of a node's verbatim YAML lines.
 *
 * Rotated passwords / UUIDs / SNIs keep the same `name|server|port|type`
 * tuple, so without the line hash a provider credential rotation looked like
 * a no-op refresh and the kernel kept serving the OLD credentials until the
 * next cold start.
 */
function hashNodeLines(lines: Array<string>): string {
  let hash: number = 2166136261;
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    for (let k = 0; k < line.length; k++) {
      hash = hash ^ line.charCodeAt(k);
      hash = Math.imul(hash, 16777619);
    }
    // Line separator so ["ab","c"] and ["a","bc"] differ.
    hash = hash ^ 10;
    hash = Math.imul(hash, 16777619);
  }
  return (hash >>> 0).toString(16);
}

/**
 * Deterministic signature of the real candidate pool
 * (`name|server|port|type|linesHash`).
 * A timed silent refresh compares this before touching the kernel: an
 * identical node list means ZERO reload (and therefore zero disconnect).
 * The line hash makes rotated passwords/UUIDs/SNIs trigger the reload.
 */
export function computePoolSignature(nodes: Array<ProxyNode>): string {
  const rows: Array<string> = [];
  for (let i = 0; i < nodes.length; i++) {
    const node: ProxyNode = nodes[i];
    rows.push(node.name + '|' + node.server + '|' + node.port.toString() + '|' + node.type +
      '|' + hashNodeLines(node.lines));
  }
  rows.sort();
  return rows.join('\n');
}

/**
 * True when a kernel start failure message describes a port bind conflict
 * (`address already in use`, `bind: ...`, `EADDRINUSE`, `port in use`).
 * Case-insensitive: the Go kernel and the NAPI bridge word it differently.
 */
export function isPortConflictError(message: string): boolean {
  if (message.length === 0) {
    return false;
  }
  const lower: string = message.toLowerCase();
  return lower.indexOf('address already in use') >= 0 ||
    lower.indexOf('bind:') >= 0 ||
    lower.indexOf('eaddrinuse') >= 0 ||
    lower.indexOf('port in use') >= 0;
}

/**
 * Foreground liveness decision: recover ONLY when the runtime claims RUNNING,
 * no lifecycle op owns the kernel, and either the controller `/version` probe
 * failed or the native kernel reports it is not running.
 *
 * A busy manager is never fought: enable/disable/restart/select own the
 * lifecycle and will surface their own result.
 */
export function shouldAutoRecoverKernel(state: ProxyRuntimeState, busy: boolean,
  versionProbeOk: boolean, coreRunning: boolean): boolean {
  return state === ProxyRuntimeState.RUNNING && !busy && (!versionProbeOk || !coreRunning);
}

/**
 * Concise Chinese toast for a batch subscription refresh round:
 *  - every provider refreshed -> `已刷新全部 N 个订阅`
 *  - partial success           -> `已刷新 X/N 个订阅`
 *  - nothing refreshed         -> `订阅刷新失败`
 * A zero/negative total counts as failure (nothing was refreshed).
 */
export function formatBatchRefreshSummary(succeeded: number, total: number): string {
  if (total > 0 && succeeded >= total) {
    return '已刷新全部 ' + total.toString() + ' 个订阅';
  }
  if (succeeded > 0 && total > 0) {
    return '已刷新 ' + succeeded.toString() + '/' + total.toString() + ' 个订阅';
  }
  return '订阅刷新失败';
}
