/**
 * AccountTabView.ets — 多开账号 tab body of the Control Hub (Phase 2C).
 *
 * Top-to-bottom order matches what the user expects: the ultra-slim
 * isolation status strip, the live switch-progress banner, the inline rename
 * bar and the compact account card list all scroll at the top; the fixed
 * compact action bar (＋ 新建账号 / 无痕浏览 / 指纹自检) stays pinned at the
 * bottom within thumb reach. This tab is injected into ControlHubSheet
 * through its accountsTabBuilder slot, so it never leaks into the hub's
 * compile surface.
 */
import { curves } from '@kit.ArkUI';
import {
  IsolationAuditState,
  MuseAccountProfile,
  ProfileSwitchProgress,
  SwitchProgressStage
} from '../../contracts/ProfileContracts';
import { animateAt120Hz, DisplaySync120HzBooster, FRAME_RATE_120HZ } from '../../core/performance/FrameRateHelper';
import {
  Palette,
  SPACE_SM,
  SPACE_MD,
  SPACE_LG,
  RADIUS_SM,
  RADIUS_MD,
  RADIUS_PILL,
  CARD_RADIUS,
  CARD_BORDER,
  FONT_BODY_SM,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI,
  WEIGHT_BOLD,
  getPalette
} from '../theme/DesignTokens';
import { AccountCard, activePillBackground } from './AccountCard';

/** Inline list-item insertion/removal window (120 Hz interpolated). */
const LIST_ITEM_ANIM_MS: number = 160;

@Component
export struct AccountTabView {
  /** All account profiles. */
  @Prop profiles: Array<MuseAccountProfile> = [];
  /** Currently active profile id. */
  @Prop activeProfileId: string = '';
  /** Live isolation audit snapshot. */
  @Prop auditState: IsolationAuditState = defaultAuditState();
  /** Live profile-switch progress (visible during switching stages). */
  @Prop switchProgress: ProfileSwitchProgress = defaultSwitchProgress();
  /** Current color mode. */
  @Prop isDark: boolean = false;

  // Callbacks wired by the host page.
  onSwitchProfile: (profileId: string) => void = (profileId: string): void => {
  };
  onCreateProfile: () => void = (): void => {
  };
  onOpenIncognito: () => void = (): void => {
  };
  onEditFingerprint: (profileId: string) => void = (profileId: string): void => {
  };
  onRenameProfile: (profileId: string, newName: string) => void =
    (profileId: string, newName: string): void => {
    };
  onRegenerateFingerprint: (profileId: string) => void = (profileId: string): void => {
  };
  onClearSession: (profileId: string) => void = (profileId: string): void => {
  };
  onDeleteProfile: (profileId: string) => void = (profileId: string): void => {
  };
  onOpenSelfTest: () => void = (): void => {
  };

  @State private renamingProfileId: string = '';
  @State private renameDraftText: string = '';
  /**
   * Same-tick re-entrancy guard for 新建账号. Deliberately NOT a debounce:
   * it releases on the next event-loop turn, so two deliberate taps 100ms
   * apart both create accounts while a duplicated click event delivered in
   * the same frame cannot double-create.
   */
  private createGuardArmed: boolean = false;

  /** Scroller for the account List — used to reveal the rename bar. */
  private listScroller: Scroller = new Scroller();
  /**
   * Holds the vsync pump at 120 Hz while the account list is scrolling; the
   * idle timeout relaxes it as soon as the finger lifts.
   */
  private scrollBooster: DisplaySync120HzBooster = new DisplaySync120HzBooster();
  private createGuardTimer: number = -1;
  private renameFocusTimer: number = -1;
  /** 250ms alert-presentation beat owned by showConfirm (P2-12). */
  private confirmTimer: number = -1;
  private disposed: boolean = false;

  aboutToAppear(): void {
    this.disposed = false;
    // A reused/re-appeared instance gets a fresh pump after teardown.
    if (this.scrollBooster.isDisposed()) {
      this.scrollBooster = new DisplaySync120HzBooster();
    }
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.scrollBooster.dispose();
    this.clearCreateGuardTimer();
    if (this.renameFocusTimer !== -1) {
      clearTimeout(this.renameFocusTimer);
      this.renameFocusTimer = -1;
    }
    if (this.confirmTimer !== -1) {
      clearTimeout(this.confirmTimer);
      this.confirmTimer = -1;
    }
  }

  private clearCreateGuardTimer(): void {
    if (this.createGuardTimer !== -1) {
      clearTimeout(this.createGuardTimer);
      this.createGuardTimer = -1;
    }
  }

  /**
   * Creates one account per deliberate tap. The guard is released on the
   * next event-loop turn, so it never disables the button and never eats a
   * normal second tap — it only collapses duplicate click events that land
   * inside the same frame.
   */
  private handleCreateProfile(): void {
    if (this.createGuardArmed) {
      return;
    }
    this.createGuardArmed = true;
    this.onCreateProfile();
    this.clearCreateGuardTimer();
    this.createGuardTimer = setTimeout(() => {
      this.createGuardTimer = -1;
      this.createGuardArmed = false;
    }, 0);
  }

  /**
   * Scrolls the rename bar into view and focuses its input. The bar is a
   * ListItem near the top, so a scrolled-down list used to hide it.
   */
  private revealRenameBar(): void {
    if (this.renameFocusTimer !== -1) {
      clearTimeout(this.renameFocusTimer);
    }
    this.renameFocusTimer = setTimeout(() => {
      this.renameFocusTimer = -1;
      if (this.disposed) {
        return;
      }
      // The rename bar is a ListItem right after the status strip (index 1),
      // so index 0 reveals it at the top of the list viewport.
      try {
        this.listScroller.scrollToIndex(0);
      } catch (err) {
        // List not laid out yet — the bar still renders at the top.
      }
      try {
        this.getUIContext().getFocusController().requestFocus('accountRenameInput');
      } catch (err) {
        // Focus is best-effort; the input remains tappable.
      }
    }, 120);
  }

  /** Confirmation dialog shared by 清空会话 / 删除账号. */
  private showConfirm(title: string, message: string, confirmLabel: string,
    onConfirm: () => void): void {
    const params: AlertDialogParamWithButtons = {
      title: title,
      message: message,
      autoCancel: true,
      primaryButton: {
        value: '取消',
        action: (): void => {
        }
      },
      secondaryButton: {
        value: confirmLabel,
        fontColor: this.palette().danger,
        action: onConfirm
      }
    };
    // The action sheet is still dismissing when its action callback fires;
    // present the alert on the next beat so the two surfaces never race.
    this.confirmTimer = setTimeout(() => {
      this.confirmTimer = -1;
      if (this.disposed) {
        return;
      }
      this.getUIContext().showAlertDialog(params);
    }, 250);
  }

  private confirmClearSession(profile: MuseAccountProfile): void {
    this.showConfirm('清空会话', '确定清空「' + profile.name + '」的全部会话数据？该账号将退出登录。',
      '清空', (): void => {
        this.onClearSession(profile.id);
      });
  }

  private confirmDeleteProfile(profile: MuseAccountProfile): void {
    this.showConfirm('删除账号', '确定删除「' + profile.name + '」？该账号的隔离会话与指纹将一并移除。',
      '删除', (): void => {
        this.onDeleteProfile(profile.id);
      });
  }

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  /**
   * Link-style accent that keeps WCAG AA on the elevated strip in BOTH
   * themes. The dark-mode accent `#3B82F6` only reaches ~3.9:1 on
   * bgElevated, so dark mode uses a lighter step of the same blue ramp.
   */
  private linkAccent(): string {
    return this.isDark ? '#93C5FD' : this.palette().accent;
  }

  private isSwitchInProgress(): boolean {
    return this.switchProgress.stage === SwitchProgressStage.CAPTURING
      || this.switchProgress.stage === SwitchProgressStage.WIPING
      || this.switchProgress.stage === SwitchProgressStage.RESTORING
      || this.switchProgress.stage === SwitchProgressStage.REMOUNTING;
  }

  /** True when every isolation guarantee currently holds. */
  private isolationHealthy(): boolean {
    return this.auditState.cookieIsolated
      && this.auditState.storageIsolated
      && this.auditState.usMobileFingerprintActive
      && this.auditState.webrtcUdpBlocked;
  }

  private listKeyFor(profile: MuseAccountProfile): string {
    // Every field a card paints participates in the key, including the
    // active flag and the theme, so a switch/rename/theme flip repaints the
    // exact rows that changed instead of reusing a stale card.
    return profile.id + '_' + profile.name + '_' + profile.fingerprint.fingerprintHash
      + '_' + profile.cookieCount.toString()
      + '_' + (profile.id === this.activeProfileId ? 'a' : 'i')
      + '_' + (this.isDark ? 'd' : 'l');
  }

  private openQuickMenu(profile: MuseAccountProfile): void {
    this.getUIContext().showActionSheet({
      title: profile.name,
      message: '指纹与会话管理',
      sheets: [
        {
          title: '指纹详情与修改',
          action: (): void => {
            this.onEditFingerprint(profile.id);
          }
        },
        {
          title: '重命名',
          action: (): void => {
            animateAt120Hz(this.getUIContext(), LIST_ITEM_ANIM_MS,
              curves.responsiveSpringMotion(0.3, 0.9), (): void => {
                this.renamingProfileId = profile.id;
                this.renameDraftText = profile.name;
              });
            this.revealRenameBar();
          }
        },
        {
          title: '随机新指纹',
          action: (): void => {
            this.onRegenerateFingerprint(profile.id);
          }
        },
        {
          title: '清空会话',
          action: (): void => {
            this.confirmClearSession(profile);
          }
        },
        {
          title: '删除账号',
          action: (): void => {
            this.confirmDeleteProfile(profile);
          }
        }
      ],
      cancel: (): void => {
      }
    });
  }

  private commitRename(): void {
    const profileId: string = this.renamingProfileId;
    const trimmedName: string = this.renameDraftText.trim();
    // Visual state first: the bar closes on the tap frame, then the host
    // rename runs — a heavy host update can never hold the bar open.
    this.hideRenameBar();
    if (profileId !== '' && trimmedName !== '') {
      this.onRenameProfile(profileId, trimmedName);
    }
  }

  private cancelRename(): void {
    this.hideRenameBar();
  }

  /** Clears the rename bar synchronously (120 Hz settle for dependent UI). */
  private hideRenameBar(): void {
    animateAt120Hz(this.getUIContext(), LIST_ITEM_ANIM_MS,
      curves.responsiveSpringMotion(0.3, 0.9), (): void => {
        this.renamingProfileId = '';
        this.renameDraftText = '';
      });
  }

  /**
   * Slim isolation status strip (30vp) — replaces the old multi-row shield
   * card that ate half of the half-screen sheet. It stays a secondary
   * 指纹自检 shortcut; the fixed bottom bar keeps the primary actions
   * within thumb reach.
   */
  @Builder
  private statusStrip() {
    Row() {
      Text(this.isolationHealthy() ? '✓' : '!')
        .fontSize(12)
        .fontWeight(WEIGHT_BOLD)
        .fontColor(this.isolationHealthy() ? this.palette().success : this.palette().warning)

      Text('独立会话 · 美区移动指纹 · 防泄漏')
        .fontSize(12)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.palette().textSecondary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
        .margin({ left: SPACE_SM })

      Text('自检 ›')
        .fontSize(12)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.linkAccent())
        .maxLines(1)
        .margin({ left: SPACE_SM })
    }
    .width('100%')
    .height(30)
    .padding({ left: SPACE_MD, right: SPACE_MD })
    .borderRadius(RADIUS_PILL)
    .backgroundColor(this.palette().bgElevated)
    .alignItems(VerticalAlign.Center)
    // 30vp visual, 44vp touch band (7vp above/below).
    .responseRegion({ x: 0, y: -7, width: '100%', height: 44 })
    // Touch-down feedback precedes the self-test page navigation.
    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
    .onClick(() => {
      this.onOpenSelfTest();
    })
    .accessibilityText('隔离防护状态，' + (this.isolationHealthy() ? '全部正常' : '存在异常')
      + '，点击打开指纹自检')
  }

  @Builder
  private switchBanner() {
    Row() {
      Text('⏳')
        .fontSize(12)
      Text(this.switchProgress.message)
        .fontSize(12)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.linkAccent())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ left: SPACE_SM })
        .layoutWeight(1)
    }
    .width('100%')
    .height(30)
    .padding({ left: SPACE_MD, right: SPACE_MD })
    .borderRadius(RADIUS_SM)
    .backgroundColor(this.palette().bgElevated)
    .alignItems(VerticalAlign.Center)
    .accessibilityText('切换进度 ' + this.switchProgress.message)
  }

  /**
   * Fixed compact bottom action bar (38vp buttons + safe bottom padding):
   * ＋ 新建账号 (primary) / 无痕浏览 / 指纹自检. Pinned below the scrolling
   * list so the primary actions are always within thumb reach.
   */
  @Builder
  private bottomActionBar() {
    Column() {
      Divider()
        .width('100%')
        .strokeWidth(CARD_BORDER)
        .color(this.palette().border)

      Row({ space: SPACE_SM }) {
        Button('＋ 新建账号')
          .fontSize(FONT_BODY_SM)
          .fontWeight(WEIGHT_SEMI)
          .fontColor('#FFFFFF')
          // White on the dark-mode accent `#3B82F6` is only ~3.7:1; the
          // AA-safe `#2563EB` step keeps the label >= 4.5:1 in both modes.
          .backgroundColor(activePillBackground(this.isDark))
          .height(38)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .padding({ left: 0, right: 0 })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .onClick(() => {
            this.handleCreateProfile();
          })
          .accessibilityText('新建独立美区账号')

        Button('无痕浏览')
          .fontSize(FONT_BODY_SM)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .backgroundColor(this.palette().bgElevated)
          .height(38)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .padding({ left: 0, right: 0 })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .border({ width: CARD_BORDER, color: this.palette().border })
          .onClick(() => {
            this.onOpenIncognito();
          })
          .accessibilityText('打开无痕会话')

        Button('指纹自检')
          .fontSize(FONT_BODY_SM)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .backgroundColor(this.palette().bgElevated)
          .height(38)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .padding({ left: 0, right: 0 })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .border({ width: CARD_BORDER, color: this.palette().border })
          .onClick(() => {
            this.onOpenSelfTest();
          })
          .accessibilityText('打开指纹自检页')
      }
      .width('100%')
      .padding({ left: SPACE_LG, right: SPACE_LG, top: SPACE_SM, bottom: SPACE_MD })
    }
    .width('100%')
    .backgroundColor(this.palette().bgPage)
  }

  @Builder
  private renameBar() {
    Column() {
      Text('重命名账号')
        .fontSize(FONT_BODY_SM)
        .fontWeight(WEIGHT_SEMI)
        .fontColor(this.palette().textPrimary)

      TextInput({ text: this.renameDraftText, placeholder: '输入新名称' })
        .id('accountRenameInput')
        .fontSize(FONT_BODY_SM)
        .fontColor(this.palette().textPrimary)
        .placeholderColor(this.palette().textMuted)
        .backgroundColor(this.palette().bgElevated)
        .borderRadius(RADIUS_SM)
        .height(36)
        .maxLength(24)
        .margin({ top: SPACE_SM })
        .onChange((value: string) => {
          this.renameDraftText = value;
        })
        .onSubmit(() => {
          this.commitRename();
        })
        .accessibilityText('重命名输入框')

      Row() {
        Button('取消')
          .fontSize(FONT_BODY_SM)
          .fontColor(this.palette().textSecondary)
          .backgroundColor(this.palette().bgElevated)
          .height(40)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .padding({ left: 0, right: 0 })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .onClick(() => {
            this.cancelRename();
          })
          .accessibilityText('取消重命名')

        Button('保存')
          .fontSize(FONT_BODY_SM)
          .fontColor('#FFFFFF')
          // White ink needs the solid (AA-safe) accent, not the link accent.
          .backgroundColor(this.palette().accentSolid)
          .height(40)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .padding({ left: 0, right: 0 })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .margin({ left: SPACE_SM })
          .onClick(() => {
            this.commitRename();
          })
          .accessibilityText('保存重命名')
      }
      .margin({ top: SPACE_SM })
    }
    .width('100%')
    .padding(SPACE_MD)
    .borderRadius(CARD_RADIUS)
    .backgroundColor(this.palette().bgCard)
    .border({ width: CARD_BORDER, color: this.palette().accent })
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Column() {
      List({ space: 8, scroller: this.listScroller }) {
        // --- Slim isolation status strip (carries the 自检 entry) ---
        ListItem() {
          this.statusStrip()
        }
        .width('100%')

        // --- Inline switch progress banner ---
        if (this.isSwitchInProgress()) {
          ListItem() {
            this.switchBanner()
          }
          .width('100%')
          .transition(TransitionEffect.OPACITY.animation({
            duration: LIST_ITEM_ANIM_MS,
            curve: curves.responsiveSpringMotion(0.3, 0.9),
            expectedFrameRateRange: FRAME_RATE_120HZ
          }))
        }

        // --- Inline rename bar ---
        if (this.renamingProfileId !== '') {
          ListItem() {
            this.renameBar()
          }
          .width('100%')
          .transition(TransitionEffect.OPACITY.animation({
            duration: LIST_ITEM_ANIM_MS,
            curve: curves.responsiveSpringMotion(0.3, 0.9),
            expectedFrameRateRange: FRAME_RATE_120HZ
          }))
        }

        // --- Compact account cards ---
        ForEach(this.profiles, (profile: MuseAccountProfile) => {
          ListItem() {
            AccountCard({
              profile: profile,
              isActive: profile.id === this.activeProfileId,
              isDark: this.isDark,
              onCardTapped: (): void => {
                this.onSwitchProfile(profile.id);
              },
              onActionTapped: (): void => {
                this.openQuickMenu(profile);
              }
            })
          }
          .width('100%')
        }, (profile: MuseAccountProfile) => {
          return this.listKeyFor(profile);
        })

        if (this.profiles.length === 0) {
          ListItem() {
            Text('暂无账号')
              .fontSize(FONT_BODY_SM)
              .fontColor(this.palette().textTertiary)
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ top: SPACE_LG })
          }
          .width('100%')
        }
      }
      .scrollBar(BarState.Off)
      // Pre-lay out up to 6 cards above/below the viewport during idle
      // frames, so a long account list never paints a blank row mid-fling.
      .cachedCount(6)
      // Official sheet gesture handoff: a swipe-up in the half-screen sheet
      // expands the sheet to full-screen first, then scrolls the tab content.
      .nestedScroll({
        scrollForward: NestedScrollMode.PARENT_FIRST,
        scrollBackward: NestedScrollMode.SELF_FIRST
      })
      // Continuous scrolling keeps the 120 Hz pump alive; 120 ms after the
      // last scroll frame the booster relaxes to the idle rate. Coalesced so
      // a 120 Hz scroll callback re-arms at most once per rearm window instead
      // of cancelling + recreating the idle timeout on every frame.
      .onDidScroll(() => {
        this.scrollBooster.coalescedBoostFor(120);
      })
      .width('100%')
      // The list owns the whole top area: status strip + banner + rename bar
      // + cards all sit directly below the hub's segmented switcher.
      .layoutWeight(1)
      .padding({ left: SPACE_LG, right: SPACE_LG, top: 6, bottom: SPACE_SM })

      // --- Fixed bottom action bar: always within thumb reach ---
      this.bottomActionBar()
    }
    .width('100%')
    .height('100%')
  }
}

/** Fallback audit state used only before the host supplies one. */
function defaultAuditState(): IsolationAuditState {
  const state: IsolationAuditState = {
    cookieIsolated: false,
    storageIsolated: false,
    usMobileFingerprintActive: false,
    webrtcUdpBlocked: false,
    serviceWorkerDisabled: false,
    activeProfileId: '',
    activeFingerprintHash: ''
  };
  return state;
}

/** Fallback switch progress used only before the host supplies one. */
function defaultSwitchProgress(): ProfileSwitchProgress {
  const progress: ProfileSwitchProgress = {
    stage: SwitchProgressStage.IDLE,
    message: '',
    targetProfileId: ''
  };
  return progress;
}
