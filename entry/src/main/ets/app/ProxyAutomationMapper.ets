/**
 * ProxyAutomationMapper.ets — strict 1:1 converters between the network
 * automation contracts (NetworkAutomationContracts) and the UI view-model
 * types (ui/proxy/ProxyUiModels). Phase 3 shell wiring only: every function
 * is pure (no I/O, no state), with zero `any`/`unknown` and no `as` casts.
 */

import {
  AutomationDecision,
  NetworkAutoAction,
  NetworkAutomationConfig,
  NetworkEnvironmentSnapshot,
  NetworkTransportType,
  SsidMatchMode,
  WifiSsidRule
} from '../contracts/NetworkAutomationContracts';
import {
  UiNetworkAutoAction,
  UiNetworkAutomationState,
  UiNetworkEnv,
  UiNetworkTransport,
  UiSsidMatchMode,
  UiWifiSsidRule
} from '../ui/proxy/ProxyUiModels';

/** Contract transport -> UI transport literal. */
export function mapTransportToUi(value: NetworkTransportType): UiNetworkTransport {
  if (value === NetworkTransportType.WIFI) {
    return 'wifi';
  }
  if (value === NetworkTransportType.CELLULAR) {
    return 'cellular';
  }
  if (value === NetworkTransportType.ETHERNET) {
    return 'ethernet';
  }
  if (value === NetworkTransportType.OFFLINE) {
    return 'offline';
  }
  return 'unknown';
}

/** Contract action -> UI action literal. */
export function mapActionToUi(value: NetworkAutoAction): UiNetworkAutoAction {
  if (value === NetworkAutoAction.DISABLE_PROXY) {
    return 'disable_proxy';
  }
  if (value === NetworkAutoAction.ENABLE_STANDARD) {
    return 'enable_standard';
  }
  if (value === NetworkAutoAction.ENABLE_CHAINED) {
    return 'enable_chained';
  }
  return 'keep';
}

/** UI action literal -> contract action enum. */
export function mapActionFromUi(value: UiNetworkAutoAction): NetworkAutoAction {
  if (value === 'disable_proxy') {
    return NetworkAutoAction.DISABLE_PROXY;
  }
  if (value === 'enable_standard') {
    return NetworkAutoAction.ENABLE_STANDARD;
  }
  if (value === 'enable_chained') {
    return NetworkAutoAction.ENABLE_CHAINED;
  }
  return NetworkAutoAction.KEEP;
}

/** Contract match mode -> UI match mode literal. */
export function mapMatchModeToUi(value: SsidMatchMode): UiSsidMatchMode {
  if (value === SsidMatchMode.PREFIX) {
    return 'prefix';
  }
  if (value === SsidMatchMode.CONTAINS) {
    return 'contains';
  }
  if (value === SsidMatchMode.WILDCARD) {
    return 'wildcard';
  }
  return 'exact';
}

/** UI match mode literal -> contract match mode enum. */
export function mapMatchModeFromUi(value: UiSsidMatchMode): SsidMatchMode {
  if (value === 'prefix') {
    return SsidMatchMode.PREFIX;
  }
  if (value === 'contains') {
    return SsidMatchMode.CONTAINS;
  }
  if (value === 'wildcard') {
    return SsidMatchMode.WILDCARD;
  }
  return SsidMatchMode.EXACT;
}

/** One contract SSID rule -> one UI SSID rule (field-for-field). */
export function mapSsidRuleToUi(rule: WifiSsidRule): UiWifiSsidRule {
  const mapped: UiWifiSsidRule = {
    id: rule.id,
    pattern: rule.pattern,
    matchMode: mapMatchModeToUi(rule.matchMode),
    action: mapActionToUi(rule.action),
    enabled: rule.enabled,
    note: rule.note
  };
  return mapped;
}

/** One UI SSID rule -> one contract SSID rule (field-for-field). */
export function mapSsidRuleFromUi(rule: UiWifiSsidRule): WifiSsidRule {
  const mapped: WifiSsidRule = {
    id: rule.id,
    pattern: rule.pattern,
    matchMode: mapMatchModeFromUi(rule.matchMode),
    action: mapActionFromUi(rule.action),
    enabled: rule.enabled,
    note: rule.note
  };
  return mapped;
}

/** Live contract environment -> UI environment (drops detectedAt). */
export function mapNetworkEnvironment(env: NetworkEnvironmentSnapshot): UiNetworkEnv {
  const mapped: UiNetworkEnv = {
    transport: mapTransportToUi(env.transport),
    ssid: env.ssid,
    networkKey: env.networkKey,
    online: env.online
  };
  return mapped;
}

/** Human action label used by the automation decision banner. */
function decisionActionLabel(action: NetworkAutoAction): string {
  if (action === NetworkAutoAction.DISABLE_PROXY) {
    return '关闭代理（直连）';
  }
  if (action === NetworkAutoAction.ENABLE_STANDARD) {
    return '开启普通代理';
  }
  if (action === NetworkAutoAction.ENABLE_CHAINED) {
    return '开启链式代理';
  }
  return '保持现状';
}

/**
 * Builds the one-line decision text shown by NetworkAutomationCard.
 * Null (never evaluated) yields a neutral hint; manual override and
 * rule-match states are spelled out explicitly.
 */
export function formatDecisionText(decision: AutomationDecision | null): string {
  if (decision === null) {
    return '尚未评估当前网络';
  }
  if (decision.suppressedByManualOverride) {
    return '手动操作优先，自动化在本网络暂停';
  }
  if (decision.matched && decision.ruleLabel.length > 0) {
    return '匹配 ' + decision.ruleLabel + ' → ' + decisionActionLabel(decision.action);
  }
  // Unmatched decisions can still carry a meaningful label, e.g. the
  // unknown-SSID hold 'Wi-Fi SSID 待识别'. Surfacing it explains why the
  // default action was not applied instead of hiding it behind 默认策略.
  if (!decision.matched && decision.ruleLabel.length > 0) {
    return decision.ruleLabel + ' → ' + decisionActionLabel(decision.action);
  }
  return '默认策略 → ' + decisionActionLabel(decision.action);
}

/**
 * Full automation config (+ optional latest decision) -> UI state.
 * The config fields map 1:1; `lastDecisionText` is derived from the decision.
 */
export function mapAutomationConfig(config: NetworkAutomationConfig,
  decision: AutomationDecision | null): UiNetworkAutomationState {
  const rules: Array<UiWifiSsidRule> = [];
  for (let i = 0; i < config.ssidRules.length; i++) {
    rules.push(mapSsidRuleToUi(config.ssidRules[i]));
  }
  const state: UiNetworkAutomationState = {
    enabled: config.enabled,
    respectManualOverrideUntilNetworkChanges: config.respectManualOverrideUntilNetworkChanges,
    cellularAction: mapActionToUi(config.cellularAction),
    defaultWifiAction: mapActionToUi(config.defaultWifiAction),
    ethernetAction: mapActionToUi(config.ethernetAction),
    offlineAction: mapActionToUi(config.offlineAction),
    ssidRules: rules,
    lastDecisionText: formatDecisionText(decision),
    suppressedByManualOverride: decision !== null && decision.suppressedByManualOverride
  };
  return state;
}

/** UI automation state -> persistable contract config (drops decision text). */
export function mapUiAutomationState(state: UiNetworkAutomationState): NetworkAutomationConfig {
  const rules: Array<WifiSsidRule> = [];
  for (let i = 0; i < state.ssidRules.length; i++) {
    rules.push(mapSsidRuleFromUi(state.ssidRules[i]));
  }
  const config: NetworkAutomationConfig = {
    enabled: state.enabled,
    respectManualOverrideUntilNetworkChanges: state.respectManualOverrideUntilNetworkChanges,
    cellularAction: mapActionFromUi(state.cellularAction),
    defaultWifiAction: mapActionFromUi(state.defaultWifiAction),
    ethernetAction: mapActionFromUi(state.ethernetAction),
    offlineAction: mapActionFromUi(state.offlineAction),
    ssidRules: rules
  };
  return config;
}
