/**
 * ShellPanels.ets — thin host components that bind the Phase 2 tab views and
 * modal sheets to AppCoordinator. Keeps pages/Index.ets under its 280-line
 * budget while still wiring every callback explicitly.
 *
 * Stage 2 boundary: the web-host-specific panels (`MuseWebHostPanel`,
 * `OAuthSheetHost`, `ContextMenuHost`) compose `web/**` components that are
 * owned by the parallel web-host workstream and do not exist in this
 * worktree yet. Every tab/sheet host below is a 1:1 copy of the reference;
 * the web-host panels land in Stage 3 together with `web/MuseWebHost.ets`
 * and `pages/Index.ets`, without changing any of these components.
 */
import { WebLoadState, WebNavCommand } from '../contracts/WebContracts';
import {
  MobileUsFingerprint,
  MuseAccountProfile
} from '../contracts/ProfileContracts';
import {
  AutoSelectScoreWeights,
  ChainAdvancedConfig,
  NodeFilterConfig,
  ProxyMode,
  ProxyRuntimeState
} from '../contracts/ProxyContracts';
import { UiWifiSsidRule } from '../ui/proxy/ProxyUiModels';
import { normalizeLandingRoleName } from '../proxy/chain/ChainModel';
import { US_MOBILE_DEVICE_PRESETS } from '../fingerprint/UsPersonaPresets';
import { AccountTabView } from '../ui/accounts/AccountTabView';
import { FingerprintDetailSheet } from '../ui/accounts/FingerprintDetailSheet';
import { AdvancedProxyTabView } from '../ui/advanced/AdvancedProxyTabView';
import { ControlHubSheet, HubTab } from '../ui/hub/ControlHubSheet';
import { ProxyTabView } from '../ui/proxy/ProxyTabView';
import { SubscriptionSheet } from '../ui/proxy/SubscriptionSheet';
import { AppCoordinator, AppUiSnapshot, buildDefaultAppUiSnapshot } from './AppCoordinator';
import { isOAuthPopupTarget } from './CoordinatorHelpers';


/** Account tab host: profile list, isolation audit, switch progress. */
@Component
export struct AccountTabHost {
  @Prop ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  @Prop isDark: boolean = false;
  coordinator: AppCoordinator | null = null;
  onEditFingerprint: (profileId: string) => void = (profileId: string): void => {
  };
  onOpenSelfTest: () => void = (): void => {
  };
  onCloseHub: () => void = (): void => {
  };

  build() {
    AccountTabView({
      profiles: this.ui.profiles,
      activeProfileId: this.ui.activeProfile.id,
      auditState: this.ui.auditState,
      switchProgress: this.ui.switchProgress,
      isDark: this.isDark,
      onSwitchProfile: (profileId: string): void => {
        this.coordinator?.switchProfile(profileId);
      },
      onCreateProfile: (): void => {
        this.coordinator?.createProfile();
      },
      onOpenIncognito: (): void => {
        this.onCloseHub();
        this.coordinator?.openIncognitoSession();
      },
      onEditFingerprint: (profileId: string): void => {
        this.onEditFingerprint(profileId);
      },
      onRenameProfile: (profileId: string, newName: string): void => {
        this.coordinator?.renameProfile(profileId, newName);
      },
      onRegenerateFingerprint: (profileId: string): void => {
        this.coordinator?.regenerateFingerprint(profileId);
      },
      onClearSession: (profileId: string): void => {
        this.coordinator?.clearProfileSession(profileId);
      },
      onDeleteProfile: (profileId: string): void => {
        this.coordinator?.deleteProfile(profileId);
      },
      onOpenSelfTest: (): void => {
        this.onCloseHub();
        this.onOpenSelfTest();
      }
    })
  }
}

/** Proxy network tab host. */
@Component
export struct ProxyTabHost {
  @Prop ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  @Prop isDark: boolean = false;
  coordinator: AppCoordinator | null = null;
  onManageSubscriptions: () => void = (): void => {
  };

  build() {
    ProxyTabView({
      snapshot: this.ui.proxySnapshot,
      subscriptions: this.ui.subscriptions,
      enabledSubscriptionIds: this.ui.enabledSubscriptionIds,
      activeSubscriptionName: this.ui.activeSubName,
      activeSubscriptionNodeCount: this.ui.activeSubNodeCount,
      batchTesting: this.ui.batchTesting,
      batchTestStatusText: this.ui.batchTestStatusText,
      batchResumeText: this.ui.batchResumeText,
      autoSelecting: this.ui.autoSelecting,
      pingingNodeName: this.ui.pingingNodeName,
      nodes: this.ui.nodes,
      purityEntries: this.ui.purityEntries,
      automationState: this.ui.automationState,
      networkEnv: this.ui.networkEnv,
      // P1-UI-10/P1-UI-11: live chained-pool membership + mode so node rows
      // badge the ~60 pool members and the explorer can refuse outside taps.
      chainedEligibleNames: this.ui.chainedEligibleNames,
      isChainedMode: this.ui.proxySnapshot.mode === ProxyMode.CHAINED
        || this.ui.chainConfig.enabled,
      // Dual-mode hero: STANDARD reads 普通 · Clash, CHAINED reads
      // 链式 · <landing name or server IP>, DIRECT reads 直连 only without a
      // saved chain. A legacy `落地出口` prefix never leaks into the pill.
      chainConfigured: this.ui.chainConfig.enabled,
      landingDisplayName: normalizeLandingRoleName(this.ui.chainConfig.landing.name,
        this.ui.chainConfig.landing.server),
      autoProbeIntervalSec: this.ui.autoProbeIntervalSec,
      autoSwitchCooldownSec: this.ui.autoSwitchCooldownSec,
      autoSwitchEnabled: this.ui.autoSwitchEnabled,
      autoSwitchGainMs: this.ui.autoSwitchGainMs,
      refreshAfterSwitch: this.ui.refreshAfterSwitch,
      autoSelectOnStart: this.ui.autoSelectOnStart,
      autoScheduleSaving: this.ui.autoScheduleSaving,
      onAutoScheduleChange: (probeSec: number, cooldownSec: number, enabled: boolean, gainMs: number): void => {
        this.coordinator?.updateAutoSchedule(probeSec, cooldownSec, enabled, gainMs);
      },
      onRefreshAfterSwitchChange: (enabled: boolean): void => {
        this.coordinator?.saveRefreshAfterSwitch(enabled);
      },
      onAutoSelectOnStartChange: (enabled: boolean): void => {
        this.coordinator?.saveAutoSelectOnStart(enabled);
      },
      onToggleProxy: (): void => {
        this.coordinator?.toggleProxy(
          this.ui.proxySnapshot.state !== ProxyRuntimeState.RUNNING);
      },
      onSmartSelect: (): void => {
        this.coordinator?.runSmartAutoSelect();
      },
      onBatchTest: (): void => {
        this.coordinator?.batchPingVisibleNodes();
      },
      // Iter 51: the empty-state recovery CTA runs the gentle silent pool
      // screen (bounded concurrency) instead of a full 60-target batch.
      onRequestAutoScreen: (): void => {
        this.coordinator?.batchPingVisibleNodes();
      },
      onRefreshSubscription: (): void => {
        this.coordinator?.refreshActiveSubscription();
      },
      onSelectNode: (nodeName: string): void => {
        this.coordinator?.selectNode(this.ui.proxySnapshot.activeGroup, nodeName);
      },
      onPingNode: (nodeName: string): void => {
        this.coordinator?.pingSingleNode(nodeName);
      },
      onAutomationMasterToggle: (enabled: boolean): void => {
        this.coordinator?.setAutomationEnabled(enabled);
      },
      onAutomationBaseChange: (transport: string, action: string): void => {
        this.coordinator?.setAutomationBaseAction(transport, action);
      },
      onAutomationSaveRule: (rule: UiWifiSsidRule): void => {
        this.coordinator?.upsertSsidRule(rule);
      },
      onAutomationDeleteRule: (ruleId: string): void => {
        this.coordinator?.deleteSsidRule(ruleId);
      },
      onAutomationToggleRule: (ruleId: string, enabled: boolean): void => {
        this.coordinator?.toggleSsidRule(ruleId, enabled);
      },
      onAutomationOverrideToggle: (enabled: boolean): void => {
        this.coordinator?.setManualOverride(enabled);
      },
      onAutomationRunOnce: (): void => {
        this.coordinator?.runAutomationNow();
      },
      onManageSubscriptions: (): void => {
        this.onManageSubscriptions();
      }
    })
  }
}

/** Advanced proxy tab host (chained proxy + smart screening). */
@Component
export struct AdvancedTabHost {
  @Prop ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  @Prop isDark: boolean = false;
  coordinator: AppCoordinator | null = null;

  build() {
    AdvancedProxyTabView({
      chainEnabled: this.ui.chainConfig.enabled,
      chainConfig: this.ui.chainConfig,
      attribution: this.ui.proxySnapshot.attribution,
      transitCandidates: this.ui.nodes,
      eligibleNames: this.ui.chainedEligibleNames,
      // P2-APP-2: the editor sees the DRAFT; only 保存 commits it.
      filterConfig: this.ui.filterDraft,
      screeningProgress: this.ui.screeningProgress,
      screeningActive: this.ui.screeningActive,
      screeningTopNodes: this.ui.screeningTopNodes,
      hasPendingResult: this.ui.hasPendingScreeningResult,
      chainSaving: this.ui.chainSaving,
      filterSaving: this.ui.filterSaving,
      chainError: this.ui.chainError,
      filterError: this.ui.filterError,
      // P0-UI-1: the attribution probe is only meaningful on a live kernel.
      proxyRunning: this.ui.proxySnapshot.state === ProxyRuntimeState.RUNNING,
      // Iter 51: unmistakable STANDARD vs CHAINED banner + screening toggles.
      // `chainEnabled` alone could disagree with the live runtime during a
      // transition, so both signals feed the view.
      isChainedMode: this.ui.proxySnapshot.mode === ProxyMode.CHAINED
        || this.ui.chainConfig.enabled,
      autoSilentScreen: this.ui.filterDraft.autoSilentScreen !== false,
      enableMultiVerify: this.ui.filterDraft.enableMultiVerify === true,
      enableScoring: this.ui.filterDraft.enableScoring === true,
      enableAdvancedRules: this.ui.filterDraft.enableAdvancedRules === true,
      onChainToggle: (enabled: boolean): void => {
        this.coordinator?.setChainEnabled(enabled);
      },
      onRunAttributionProbe: (): void => {
        this.coordinator?.runHopAttributionProbe();
      },
      onChainConfigChange: (config: ChainAdvancedConfig): void => {
        this.coordinator?.updateChainConfigDraft(config);
      },
      // P0-UI-2: persist the EXACT config the card just emitted (a zero-arg
      // call falls back to the host draft) so a typed landing secret is not
      // dropped between the editor and the save.
      onChainSave: (config?: ChainAdvancedConfig): void => {
        this.coordinator?.saveChainConfig(
          config !== undefined ? config : this.ui.chainConfig, '');
      },
      // Iter 51: forward the EXACT draft the panel emitted (zero-arg stays
      // assignable; the coordinator then falls back to its own draft).
      onStartScreening: (config?: NodeFilterConfig): void => {
        this.coordinator?.startSmartScreening(config);
      },
      onCancelScreening: (): void => {
        this.coordinator?.cancelSmartScreening();
      },
      onApplyResult: (): void => {
        this.coordinator?.applyScreeningResult();
      },
      onApplyScreenedNode: (nodeName: string): void => {
        this.coordinator?.applyScreeningResult(nodeName);
      },
      onFilterConfigChange: (config: NodeFilterConfig): void => {
        this.coordinator?.updateFilterConfigDraft(config);
      },
      // Same zero-stale-draft pattern as onChainSave.
      onFilterSave: (config?: NodeFilterConfig): void => {
        // Save projects in memory synchronously; persistence and chained apply
        // continue in the coordinator without holding this UI callback.
        this.coordinator?.saveFilterConfig(config !== undefined ? config : this.ui.filterDraft);
      },
      // Iter 51 toggles. autoSilentScreen is a LIVE runtime policy (applied +
      // persisted immediately); the other three stay draft-only until save.
      onToggleAutoSilentScreen: (enabled: boolean): void => {
        this.coordinator?.setAutoSilentScreenEnabled(enabled);
      },
      onPoolTargetSave: (count: number): void => {
        this.coordinator?.setMinAliveThreshold(count);
      },
      onAutoSelectWeightsSave: (weights: AutoSelectScoreWeights): void => {
        this.coordinator?.setAutoSelectScoreWeights(weights);
      },
      onToggleMultiVerify: (enabled: boolean): void => {
        this.coordinator?.updateFilterToggle('enableMultiVerify', enabled);
      },
      onToggleScoring: (enabled: boolean): void => {
        this.coordinator?.updateFilterToggle('enableScoring', enabled);
      },
      onToggleAdvancedRules: (enabled: boolean): void => {
        this.coordinator?.updateFilterToggle('enableAdvancedRules', enabled);
      }
    })
  }
}

/**
 * Control Hub modal host (phone bindSheet + tablet docked panel).
 *
 * CRITICAL ArkUI fix: `ControlHubSheet({ accountsTabBuilder: this.someBuilder })`
 * used to rebind `this` inside the @Builder to ControlHubSheet, so the tab
 * bodies read `this.ui` / `this.coordinator` from the WRONG instance (both
 * undefined) — every tab rendered empty defaults (暂无账号 / 离线) and every
 * button was dead. This host owns the live @State snapshot and passes the
 * tab slots as ARROW WRAPPERS, which preserve the lexical `this` of this
 * component. Each tab has its own snapshot so only the visible body and
 * the always-visible header depend on the latest publish.
 */
@Component
export struct ControlHubModalHost {
  // Keep IME updates off the page root while the hub is closed.
  @StorageProp('ime.heightPx') @Watch('reportHubKeyboard') private keyboardSample: number = 0;
  @StorageProp('insets.top') private insetsTopPx: number = 0;
  @StorageProp('insets.bottom') private insetsBottomPx: number = 0;
  @StorageProp('win.widthPx') private windowWidthPx: number = 0;
  onHubKeyboard: (height: number) => void = (): void => {};
  coordinator: AppCoordinator | null = null;
  @Prop isDark: boolean = false;
  @Prop surfaceWidthVp: number = 400;
  @Prop webLoadState: WebLoadState = buildEmptyWebLoadState();
  /** Two-way bound active tab (shared with the page). */
  @Link @Watch('syncVisibleTab') currentTab: HubTab;

  onNavCommand: (cmd: WebNavCommand) => void = (cmd: WebNavCommand): void => {
  };
  onClose: () => void = (): void => {
  };
  onEditFingerprint: (profileId: string) => void = (profileId: string): void => {
  };
  onManageSubscriptions: () => void = (): void => {
  };

  @State private ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  @State private accountsUi: AppUiSnapshot = this.ui;
  @State private proxyUi: AppUiSnapshot = this.ui;
  @State private advancedUi: AppUiSnapshot = this.ui;
  private unsub: (() => void) | null = null;
  private reportingKeyboard: boolean = false;

  private reportHubKeyboard(): void {
    if (!this.reportingKeyboard || !Number.isFinite(this.keyboardSample)) { return; }
    this.onHubKeyboard(Math.max(0, this.keyboardSample));
  }

  // A tab switch must catch up synchronously, even if no more ticks arrive.
  private syncVisibleTab(): void {
    if (this.currentTab === HubTab.ACCOUNTS) {
      this.accountsUi = this.ui;
    } else if (this.currentTab === HubTab.PROXY) {
      this.proxyUi = this.ui;
    } else if (this.currentTab === HubTab.ADVANCED) {
      this.advancedUi = this.ui;
    }
  }

  aboutToAppear(): void {
    this.reportingKeyboard = true;
    this.reportHubKeyboard();
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator !== null) {
      this.unsub = coordinator.subscribe((snap: AppUiSnapshot): void => {
        this.ui = snap;
        this.syncVisibleTab();
      });
    }
  }

  aboutToDisappear(): void {
    this.reportingKeyboard = false;
    if (this.unsub !== null) {
      this.unsub();
      this.unsub = null;
    }
  }

  @Builder
  private renderAccountsTab() {
    AccountTabHost({
      ui: this.accountsUi,
      isDark: this.isDark,
      coordinator: this.coordinator,
      onEditFingerprint: (profileId: string): void => {
        this.onEditFingerprint(profileId);
      },
      onOpenSelfTest: (): void => {
        this.onNavCommand(WebNavCommand.OPEN_FP_TEST);
      },
      onCloseHub: (): void => {
        this.onClose();
      }
    })
  }

  @Builder
  private renderProxyTab() {
    ProxyTabHost({
      ui: this.proxyUi,
      isDark: this.isDark,
      coordinator: this.coordinator,
      onManageSubscriptions: (): void => {
        this.onManageSubscriptions();
      }
    })
  }

  @Builder
  private renderAdvancedTab() {
    AdvancedTabHost({
      ui: this.advancedUi,
      isDark: this.isDark,
      coordinator: this.coordinator
    })
  }

  private dockedSafeAreaInsetVp(insetPx: number): number {
    if (this.windowWidthPx <= 0 || this.surfaceWidthVp <= 0 || insetPx <= 0 ||
      this.getUIContext().px2vp(this.windowWidthPx) <= this.surfaceWidthVp) {
      return 0;
    }
    return this.getUIContext().px2vp(insetPx);
  }

  build() {
    ControlHubSheet({
      activeProfile: this.ui.activeProfile,
      proxySnapshot: this.ui.proxySnapshot,
      webLoadState: this.webLoadState,
      // P0-UI-1: the hub header must show the strict chain state.
      chainConfigured: this.ui.chainConfig.enabled,
      isDark: this.isDark,
      currentTab: this.currentTab,
      surfaceWidthVp: this.surfaceWidthVp,
      // GitHub Release update checker: the hub renders the version chip,
      // inline banner and expanded card from this live state.
      updateState: this.ui.updateState,
      onCheckAppUpdate: (): void => {
        this.coordinator?.checkForAppUpdate(true);
      },
      onDismissAppUpdate: (tagName: string): void => {
        this.coordinator?.dismissAppUpdate(tagName);
      },
      onOpenUpdateUrl: (url: string): void => {
        this.coordinator?.openAppUpdateUrl(url);
      },
      onNavCommand: (command: WebNavCommand): void => {
        this.onNavCommand(command);
      },
      onToggleProxy: (enable: boolean): void => {
        this.coordinator?.toggleProxy(enable);
      },
      onOpenIncognito: (): void => {
        this.onClose();
        this.coordinator?.openIncognitoSession();
      },
      onClose: (): void => {
        this.onClose();
      },
      // Arrow wrappers keep `this === ControlHubModalHost` inside the tab
      // bodies (never ControlHubSheet), so this.ui / this.coordinator are
      // always defined and always reactive.
      accountsTabBuilder: (): void => {
        this.renderAccountsTab();
      },
      proxyTabBuilder: (): void => {
        this.renderProxyTab();
      },
      advancedTabBuilder: (): void => {
        this.renderAdvancedTab();
      }
    })
      .padding({
        top: this.dockedSafeAreaInsetVp(this.insetsTopPx),
        bottom: this.dockedSafeAreaInsetVp(this.insetsBottomPx)
      })
  }
}

/** Editable mobile-US fingerprint sheet host. */
@Component
export struct FingerprintSheetHost {
  @State private ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  @Prop @Watch('profileChanged') profileId: string = '';
  @Prop isDark: boolean = false;
  coordinator: AppCoordinator | null = null;
  onDone: () => void = (): void => {
  };
  onSelfTest: () => void = (): void => {
  };

  private unsub: (() => void) | null = null;
  private disposed: boolean = true;
  private lifecycleEpoch: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator !== null) {
      this.unsub = coordinator.subscribe((snap: AppUiSnapshot): void => {
        if (!this.disposed) { this.ui = snap; }
      });
    }
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
    if (this.unsub !== null) {
      this.unsub();
      this.unsub = null;
    }
  }

  private profileChanged(): void {
    this.lifecycleEpoch++;
  }

  private finishEdit(epoch: number, profileId: string): void {
    if (!this.disposed && epoch === this.lifecycleEpoch && profileId === this.profileId) {
      this.onDone();
    }
  }

  private resolvedProfile(): MuseAccountProfile {
    for (let i = 0; i < this.ui.profiles.length; i++) {
      if (this.ui.profiles[i].id === this.profileId) {
        return this.ui.profiles[i];
      }
    }
    return this.ui.activeProfile;
  }

  build() {
    FingerprintDetailSheet({
      profile: this.resolvedProfile(),
      presets: US_MOBILE_DEVICE_PRESETS,
      isDark: this.isDark,
      onSave: (updated: MobileUsFingerprint): void => {
        if (this.disposed) { return; }
        const coordinator: AppCoordinator | null = this.coordinator;
        if (coordinator === null) {
          this.onDone();
          return;
        }
        const epoch: number = this.lifecycleEpoch;
        const profileId: string = this.profileId;
        // Settle this edit only while its original sheet and target are current.
        coordinator.saveEditedFingerprint(profileId, updated)
          .then((): void => {
            this.finishEdit(epoch, profileId);
          }, (): void => {
            this.finishEdit(epoch, profileId);
          });
      },
      onRandomize: (): void => {
        if (this.disposed) { return; }
        const coordinator: AppCoordinator | null = this.coordinator;
        if (coordinator === null) {
          this.onDone();
          return;
        }
        const epoch: number = this.lifecycleEpoch;
        const profileId: string = this.profileId;
        coordinator.regenerateFingerprint(profileId)
          .then((): void => {
            this.finishEdit(epoch, profileId);
          }, (): void => {
            this.finishEdit(epoch, profileId);
          });
      },
      onOpenSelfTest: (): void => {
        this.onDone();
        this.onSelfTest();
      },
      onCancel: (): void => {
        this.onDone();
      }
    })
  }
}

/** Multi-subscription manager sheet host. */
@Component
export struct SubscriptionSheetHost {
  @State private ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  coordinator: AppCoordinator | null = null;
  onClose: () => void = (): void => {
  };

  private unsub: (() => void) | null = null;

  aboutToAppear(): void {
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator !== null) {
      this.unsub = coordinator.subscribe((snap: AppUiSnapshot): void => {
        this.ui = snap;
      });
    }
  }

  aboutToDisappear(): void {
    if (this.unsub !== null) {
      this.unsub();
      this.unsub = null;
    }
  }

  build() {
    SubscriptionSheet({
      subscriptions: this.ui.subscriptions,
      activeSubscriptionId: this.ui.proxySnapshot.activeSubscriptionId,
      // CHAINED (live or saved) = pool membership sheet; otherwise a strict
      // single-subscription picker. The enabled ids drive the per-card toggles.
      isChainedMode: this.ui.proxySnapshot.mode === ProxyMode.CHAINED
        || this.ui.chainConfig.enabled,
      enabledSubscriptionIds: this.ui.enabledSubscriptionIds,
      onRefreshSubscription: (id: string): void => {
        this.coordinator?.refreshSubscription(id);
      },
      onActivateSubscription: (id: string): void => {
        this.coordinator?.activateSubscription(id);
      },
      onDeleteSubscription: (id: string): void => {
        this.coordinator?.deleteSubscription(id);
      },
      onToggleSubscriptionEnabled: (id: string, enabled: boolean): void => {
        // Fire-and-forget is safe: AppCoordinator catches and toasts internally.
        this.coordinator?.setSubscriptionEnabled(id, enabled);
      },
      onAddSubscription: (name: string, url: string, pastePayload: string): Promise<string> => {
        return this.coordinator !== null
          ? this.coordinator.addSubscription(name, url.length > 0 ? url : pastePayload,
            url.length === 0)
          : Promise.resolve('服务未初始化');
      },
      onClose: (): void => {
        this.onClose();
      }
    })
  }
}

/**
 * P2-APP-11: true when a window.open target needs its opener left bound:
 * empty / about:blank windows (the opener script writes the document) and
 * genuine OAuth/SSO hosts. Matching is EXACT host or dot-boundary suffix, so
 * `accounts.google.com.evil.com` / `github.com.evil.com` can never keep an
 * opener; the bare `oauth` substring only counts on a ChatGPT host's path.
 * Plain http(s) article links return false — the host releases the opener
 * with setWebController(null) and the in-app browser sheet loads the URL
 * itself, which can never deadlock OnWindowNew.
 */
export function isOAuthPopupUrl(rawUrl: string): boolean {
  return isOAuthPopupTarget(rawUrl);
}

function buildEmptyWebLoadState(): WebLoadState {
  const state: WebLoadState = {
    currentUrl: '', title: '', progress: 0, isLoading: false,
    canGoBack: false, canGoForward: false, hasError: false, errorDescription: ''
  };
  return state;
}

