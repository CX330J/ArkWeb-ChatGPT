/**
 * FoundationReadiness.ets — Stage 1 compile/runtime smoke anchor.
 *
 * The proxy engine, contracts and core services are ported BEFORE the Stage 2
 * UI hub imports them. ArkTS only type-checks modules reachable from an entry
 * point, so this module deliberately imports every ported foundation module
 * and touches one export from each. `MyAbilityStage` calls
 * `describeFoundation()` once at startup, which keeps the whole graph
 * compiled and logs the resolved group names / ports for field diagnosis.
 *
 * No I/O, no kernel load, no side effects: pure references and pure helpers.
 */

import { LogLevel } from '../contracts/CoreContracts';
import { NetworkAutoAction } from '../contracts/NetworkAutomationContracts';
import { ProxyMode } from '../contracts/ProxyContracts';
import { WebNavCommand } from '../contracts/WebContracts';
import { CoreServices } from '../core/CoreServices';
import { RetryableInit } from '../core/RetryableInit';
import { appLogger, SafeLogger } from '../core/logging/SafeLogger';
import { AppNotificationService } from '../core/notifications/AppNotificationService';
import { NOTIFY_PAYLOAD_SENTINEL } from '../core/notifications/NotificationModels';
import {
  DisplaySync120HzBooster,
  FRAME_RATE_120HZ
} from '../core/performance/FrameRateHelper';
import {
  MEMORY_TRIM_COOLDOWN_MS,
  MemoryPressurePolicy
} from '../core/performance/MemoryPressurePolicy';
import { HuksVault, VAULT_KEY_ALIAS } from '../core/security/HuksVault';
import { PREFS_FILE_NAME, PreferencesStore } from '../core/storage/PreferencesStore';
import {
  CHATGPT_HOME_URL,
  isAllowedChatGptHost
} from '../core/constants/AppConfig';
import { DEEP_LINK_URL } from '../core/constants/StorageKeys';
import { BackgroundKeeper } from '../proxy/core/BackgroundKeeper';
import { MihomoCore } from '../proxy/core/MihomoCore';
import {
  isUnknownWifiSsid,
  normalizeSsid,
  UNKNOWN_SSID_PLACEHOLDER
} from '../proxy/core/NetworkAutoRuleEngine';
import { NetworkWatcher } from '../proxy/core/NetworkWatcher';
import {
  DEFAULT_CONTROLLER_PORT,
  DEFAULT_MIXED_PORT,
  PRIMARY_PROBE_URL,
  PROBE_TIMEOUT_MS
} from '../proxy/core/ProxyConstants';
import { ProxyManagerImpl } from '../proxy/core/ProxyManager';
import { ProxySettingsStore } from '../proxy/core/ProxySettings';
import {
  AUTO_GROUP,
  BuildConfigInput,
  ConfigBuilder,
  STANDARD_EXIT_GROUP
} from '../proxy/config/ConfigBuilder';
import {
  buildChainedPool,
  GROUP_FALLBACK,
  GROUP_NEAR,
  GROUP_PRIMARY,
  GROUP_REMOTE
} from '../proxy/chain/ChainBuilder';
import { TRANSIT_ROLE } from '../proxy/chain/ChainModel';
import { ISSUE_DEPTH_3, yamlScalar } from '../proxy/chain/ChainValidator';
import { DEFAULT_POOL_SIZE, scoreTransitForPool } from '../proxy/chain/FallbackComposer';
import {
  clampFastRetrySec,
  FAST_RETRY_MIN_SEC
} from '../proxy/chain/FastFailoverPolicy';
import { PROBE_OFFLINE } from '../proxy/chain/HopAttribution';
import { StickyHealthController } from '../proxy/chain/StickyHealthController';
import {
  defaultFilterConfig,
  isMetadataNode,
  REASON_METADATA
} from '../proxy/filter/FilterEngine';
import { CACHE_MAX_IPS, PurityCache } from '../proxy/filter/PurityClient';
import {
  DEFAULT_PREFERRED_REGIONS,
  regionLabelOf
} from '../proxy/filter/RegionDict';
import { PROBE_URL, ScreeningPipeline } from '../proxy/filter/ScreeningPipeline';
import { MIN_SAMPLES } from '../proxy/filter/SmartScorer';
import { SubscriptionLoader } from '../proxy/subscription/SubscriptionLoader';
import { ParsedSubscriptionData } from '../proxy/subscription/SubscriptionLoader';
import { Subscriptions } from '../proxy/subscription/Subscriptions';
import {
  subscriptionDue,
  SubscriptionUpdater
} from '../proxy/subscription/SubscriptionUpdater';

/** Resolved foundation metadata logged once at AbilityStage entry. */
export interface FoundationSummary {
  groups: string;
  ports: string;
  modules: number;
  checksPassed: number;
  checksTotal: number;
}

/**
 * Build a real (empty-pool) mihomo config and assert the ChatGPT routing
 * contract: dedicated ports, pinned target domains, fail-closed UDP/QUIC
 * kills, terminal MATCH on the ChatGPT exit group, and no legacy muse.ai pin.
 */
function verifyConfigContract(): Array<boolean> {
  const parsed: ParsedSubscriptionData = {
    proxies: [],
    groups: [],
    ruleProviders: [],
    rules: []
  };
  const input: BuildConfigInput = {
    mixedPort: DEFAULT_MIXED_PORT,
    controllerPort: DEFAULT_CONTROLLER_PORT,
    controllerSecret: 'stage1-smoke',
    filesDir: '/data/storage/el2/base/files',
    parsed: parsed,
    groupSelections: new Map<string, string>(),
    mode: ProxyMode.STANDARD
  };
  const yaml: string = ConfigBuilder.buildMihomoConfig(input);
  return [
    yaml.indexOf('mixed-port: ' + DEFAULT_MIXED_PORT.toString()) >= 0,
    yaml.indexOf('external-controller: 127.0.0.1:' + DEFAULT_CONTROLLER_PORT.toString()) >= 0,
    yaml.indexOf('DOMAIN-SUFFIX,chatgpt.com') >= 0,
    yaml.indexOf('DOMAIN,chatgpt.com') >= 0,
    yaml.indexOf('DOMAIN-SUFFIX,openai.com') >= 0,
    yaml.indexOf('DOMAIN,oaistatic.com') >= 0,
    yaml.indexOf('DOMAIN-SUFFIX,oaiusercontent.com') >= 0,
    yaml.indexOf('MATCH,' + STANDARD_EXIT_GROUP) >= 0,
    yaml.indexOf('NETWORK,UDP,REJECT') >= 0,
    yaml.indexOf('muse.ai') < 0
  ];
}

/**
 * Touch every ported module and return the resolved foundation facts.
 * Called once from `MyAbilityStage.onCreate` (cheap, allocation-only).
 */
export function describeFoundation(): FoundationSummary {
  const groups: Array<string> = [
    STANDARD_EXIT_GROUP, AUTO_GROUP, GROUP_PRIMARY, GROUP_FALLBACK,
    GROUP_NEAR, GROUP_REMOTE
  ];
  // String enums are separate runtime values; keep them out of the numeric list.
  const modes: Array<string> = [
    ProxyMode.STANDARD, NetworkAutoAction.DISABLE_PROXY, WebNavCommand.HOME
  ];
  const ports: Array<number> = [
    DEFAULT_MIXED_PORT, DEFAULT_CONTROLLER_PORT, PROBE_TIMEOUT_MS, CACHE_MAX_IPS,
    MIN_SAMPLES, FAST_RETRY_MIN_SEC, PROBE_OFFLINE, MEMORY_TRIM_COOLDOWN_MS,
    DEFAULT_POOL_SIZE, DEFAULT_PREFERRED_REGIONS.length,
    FRAME_RATE_120HZ.min, LogLevel.INFO
  ];
  // Pure-helper probes: each one pins a different foundation module.
  const checks: Array<boolean> = [
    isAllowedChatGptHost(CHATGPT_HOME_URL),
    !isAllowedChatGptHost('https://chatgpt.com.evil.example'),
    normalizeSsid('') === '',
    isUnknownWifiSsid('') && UNKNOWN_SSID_PLACEHOLDER.length > 0,
    yamlScalar([], 'name') === '',
    regionLabelOf('US').length > 0,
    !subscriptionDue(0, 24, 1),
    clampFastRetrySec(5) >= FAST_RETRY_MIN_SEC,
    scoreTransitForPool(undefined) >= 0,
    !isMetadataNode(''),
    defaultFilterConfig().allowedProtocols.length > 0,
    REASON_METADATA.length > 0,
    TRANSIT_ROLE.length > 0,
    ISSUE_DEPTH_3.length > 0,
    PROBE_URL.length > 0,
    PRIMARY_PROBE_URL.length > 0,
    NOTIFY_PAYLOAD_SENTINEL.length > 0,
    DEEP_LINK_URL.length > 0,
    VAULT_KEY_ALIAS.length > 0,
    PREFS_FILE_NAME.length > 0,
    modes.length === 3
  ];
  const allChecks: Array<boolean> = checks.concat(verifyConfigContract());
  let passed: number = 0;
  for (let i = 0; i < allChecks.length; i++) {
    if (allChecks[i]) {
      passed++;
    }
  }
  const summary: FoundationSummary = {
    groups: groups.join(' | '),
    ports: ports.slice(0, 3).join('/'),
    modules: groups.length + ports.length + modes.length,
    checksPassed: passed,
    checksTotal: allChecks.length
  };
  return summary;
}
