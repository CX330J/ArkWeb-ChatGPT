/**
 * HopAttribution.ets — 1-hop vs 2-hop failure attribution.
 *
 * Ports `attribute_active` (`webshare-health-v3.1.rb:696-716`,
 * analysis-openwrt.md §2.6.1): a chain health model that only probes the
 * 2-hop endpoint cannot distinguish "my transit is dead" from "the shared
 * landing exit is dead" — so the front (transit) is probed separately and
 * the failure is attributed:
 *
 * - both ok                → OK (overhead = chain − front)
 * - chain fail, front ok   → EXIT_OR_TRANSIT_FAIL (landing/exit down)
 * - chain fail, front fail → FRONT_FAIL (transit down)
 * - chain ok, front fail   → TRANSIENT (inconsistent evidence)
 * - offline flag           → OFFLINE
 */

import { HopAttributionResult, HopAttributionStatus } from '../../contracts/ProxyContracts';

/**
 * Injectable probe: returns delay in ms, -1 on probe failure,
 * -2 on device-offline detection.
 */
export type HopProbeFn = (name: string) => Promise<number>;

/** Sentinel value of the injectable probe: device-offline detection. */
export const PROBE_OFFLINE = -2;

/**
 * Attribute a chain result to its hops.
 *
 * @param activeChainName the 2-hop chain (landing) proxy name
 * @param activeFrontName the 1-hop transit proxy name
 * @param probeFn injectable probe over proxy names
 */
export async function attributeChainHealth(activeChainName: string, activeFrontName: string,
  probeFn: HopProbeFn): Promise<HopAttributionResult> {
  const chainDelay = await probeFn(activeChainName);
  const frontDelay = await probeFn(activeFrontName);

  let status: HopAttributionStatus;
  if (chainDelay === PROBE_OFFLINE || frontDelay === PROBE_OFFLINE) {
    status = HopAttributionStatus.OFFLINE;
  } else if (chainDelay >= 0 && frontDelay >= 0) {
    status = HopAttributionStatus.OK;
  } else if (chainDelay < 0 && frontDelay < 0) {
    status = HopAttributionStatus.FRONT_FAIL;
  } else if (chainDelay < 0 && frontDelay >= 0) {
    status = HopAttributionStatus.EXIT_OR_TRANSIT_FAIL;
  } else {
    status = HopAttributionStatus.TRANSIENT;
  }

  const overhead = chainDelay >= 0 && frontDelay >= 0 ? chainDelay - frontDelay : 0;
  const result: HopAttributionResult = {
    status: status,
    chainDelayMs: chainDelay,
    frontDelayMs: frontDelay,
    overheadMs: overhead,
    activeChainName: activeChainName,
    activeFrontName: activeFrontName,
    checkedAt: Date.now()
  };
  return result;
}
