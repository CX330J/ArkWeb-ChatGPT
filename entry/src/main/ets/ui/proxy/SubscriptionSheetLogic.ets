/**
 * SubscriptionSheetLogic.ets — pure ArkTS helpers for the subscription
 * manager sheet (no UI state, no side effects, safe to unit-test).
 *
 * The sheet distinguishes two very different proxy modes:
 *   - STANDARD: exactly one subscription is the active single-hop exit;
 *   - CHAINED:  every saved subscription is a member of the front-transit
 *               pool and each card owns an include/exclude toggle.
 *
 * These helpers centralize the "empty list means default-all-enabled"
 * compatibility rule and the two header sentences so the sheet, the Stage-2
 * coordinator wiring and the unit tests can never disagree.
 */

import { SubscriptionRecord } from '../../contracts/ProxyContracts';

/** Header shown when no subscription is saved yet (both modes). */
export const EMPTY_SUBSCRIPTION_HEADER: string = '已保存订阅';

/**
 * Restricts an explicit selection to ids that still exist, preserving the
 * subscription registry order (stable rendering + stable card keys).
 */
function knownEnabledIds(subscriptions: Array<SubscriptionRecord>,
  enabledIds: Array<string>): Array<string> {
  const out: Array<string> = [];
  for (let i = 0; i < subscriptions.length; i++) {
    const id: string = subscriptions[i].id;
    if (enabledIds.indexOf(id) >= 0) {
      out.push(id);
    }
  }
  return out;
}

/**
 * Resolves the authoritative enabled-id list for the chained pool.
 *
 * Backward compatibility: `enabledIds` is EMPTY when the host has not wired
 * Stage-2 selection yet, so an empty list means "every saved subscription is
 * enabled" (the pre-toggle behaviour). A non-empty list is filtered down to
 * ids that still exist; unknown/deleted ids are dropped instead of being
 * resurrected by a later default-all.
 */
export function resolveEnabledSubscriptionIds(subscriptions: Array<SubscriptionRecord>,
  enabledIds: Array<string>): Array<string> {
  if (enabledIds.length === 0) {
    const all: Array<string> = [];
    for (let i = 0; i < subscriptions.length; i++) {
      all.push(subscriptions[i].id);
    }
    return all;
  }
  return knownEnabledIds(subscriptions, enabledIds);
}

/**
 * True when `id` belongs to the chained front-transit pool.
 *
 * `defaultAllWhenEmpty` lets the sheet pass an already-resolved (possibly
 * empty = user disabled everything) selection without the empty list being
 * mistaken for the un-wired default-all state.
 */
export function isSubscriptionEnabledInPool(id: string,
  subscriptions: Array<SubscriptionRecord>,
  enabledIds: Array<string>,
  defaultAllWhenEmpty: boolean = true): boolean {
  const resolved: Array<string> = defaultAllWhenEmpty
    ? resolveEnabledSubscriptionIds(subscriptions, enabledIds)
    : knownEnabledIds(subscriptions, enabledIds);
  return resolved.indexOf(id) >= 0;
}

/**
 * Sum of node counts across the enabled subscriptions only (the exact size
 * of the merged chained front-transit pool the kernel will build).
 */
export function computePooledNodeCount(subscriptions: Array<SubscriptionRecord>,
  enabledIds: Array<string>,
  defaultAllWhenEmpty: boolean = true): number {
  const resolved: Array<string> = defaultAllWhenEmpty
    ? resolveEnabledSubscriptionIds(subscriptions, enabledIds)
    : knownEnabledIds(subscriptions, enabledIds);
  let total: number = 0;
  for (let i = 0; i < subscriptions.length; i++) {
    if (resolved.indexOf(subscriptions[i].id) >= 0) {
      total += subscriptions[i].nodeCount;
    }
  }
  return total;
}

/**
 * Add-form URL gate: absolute http(s) only, scheme comparison case-insensitive
 * (`HTTPS://host/sub` is a valid link and must not be rejected).
 */
export function isAcceptableSubscriptionUrl(raw: string): boolean {
  const lower: string = raw.trim().toLowerCase();
  return lower.startsWith('http://') || lower.startsWith('https://');
}

/**
 * True once the host snapshot proves a per-row refresh finished: the record's
 * node count OR its updatedAt moved. The timestamp covers a provider that
 * returned the same number of nodes with rotated credentials — the spinner
 * used to stay up until the 6 s safety timeout in that case.
 */
export function didSubscriptionRefreshComplete(startNodeCount: number,
  startUpdatedAt: number, record: SubscriptionRecord): boolean {
  return record.nodeCount !== startNodeCount || record.updatedAt !== startUpdatedAt;
}

/**
 * The one header sentence for the saved-subscription section.
 *
 * CHAINED: `链式前置池 · 已启用 X/Y 个订阅 · 共 N 节点`
 * STANDARD: `普通代理 · 单选 1 个订阅（当前 N 节点）`
 *
 * `defaultAllWhenEmpty` mirrors `resolveEnabledSubscriptionIds`; the sheet
 * passes false once it holds an authoritative (possibly empty) selection.
 */
export function formatSubscriptionHeaderSummary(isChainedMode: boolean,
  subscriptions: Array<SubscriptionRecord>,
  enabledIds: Array<string>,
  activeSubscriptionId: string,
  defaultAllWhenEmpty: boolean = true): string {
  if (isChainedMode) {
    const resolved: Array<string> = defaultAllWhenEmpty
      ? resolveEnabledSubscriptionIds(subscriptions, enabledIds)
      : knownEnabledIds(subscriptions, enabledIds);
    const nodeCount: number = computePooledNodeCount(subscriptions, resolved, false);
    return '链式前置池 · 已启用 ' + resolved.length.toString() + '/'
      + subscriptions.length.toString() + ' 个订阅 · 共 '
      + nodeCount.toString() + ' 节点';
  }
  let activeNodeCount: number = 0;
  for (let i = 0; i < subscriptions.length; i++) {
    if (subscriptions[i].id === activeSubscriptionId) {
      activeNodeCount = subscriptions[i].nodeCount;
      break;
    }
  }
  return '普通代理 · 单选 1 个订阅（当前 ' + activeNodeCount.toString() + ' 节点）';
}
