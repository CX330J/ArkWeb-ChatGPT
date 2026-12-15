/**
 * AccountTabView.ets — 多开账号 tab body of the Control Hub (Phase 2C).
 *
 * Top-to-bottom order matches what the user expects: the ultra-slim
 * isolation status strip, the live switch-progress banner, the inline rename
 * bar and the compact account card list all scroll at the top; the fixed
 * compact action bar (新建账号 / 无痕浏览 / 通用设置) stays pinned at the
 * bottom within thumb reach. This tab is injected into ControlHubSheet
 * through its accountsTabBuilder slot, so it never leaks into the hub's
 * compile surface.
 */
import { curves } from '@kit.ArkUI';
import {
  IsolationAuditState,
  MobileUsFingerprint,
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
  FONT_CAPTION,
  FONT_CONTROL,
  FONT_SECTION,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI,
  WEIGHT_BOLD,
  getPalette
} from '../theme/DesignTokens';
import { CAPSULE_SETTINGS_OPEN_KEY, CapsuleBackupPanel, capsuleSettingsTransition } from '../hub/CapsuleBackupPanel';
import { AccountCard } from './AccountCard';

/** Inline list-item insertion/removal window (120 Hz interpolated). */
const LIST_ITEM_ANIM_MS: number = 160;

/**
 * Duplicate-intent suppression window for account taps (Iter 51).
 *
 * The coordinator sets its `switching` lock synchronously, but the UI's
 * `switchProgress` @Prop only arrives on the NEXT parent render — a fast
 * double-tap can therefore deliver two intents inside one frame. Two taps on
 * the SAME account within this window collapse into one; a deliberate tap on
 * a DIFFERENT account is never suppressed.
 */
export const ACCOUNT_INTENT_DEDUPE_MS: number = 700;

/** True while a switch stage owns the account pipeline. */
export function isSwitchStageActive(stage: SwitchProgressStage): boolean {
  return stage === SwitchProgressStage.CAPTURING
    || stage === SwitchProgressStage.WIPING
    || stage === SwitchProgressStage.RESTORING
    || stage === SwitchProgressStage.REMOUNTING;
}

/**
 * Pure admission policy for one account intent (switch / incognito).
 *
 * Refuses when the view is disposed, when a switch is already running, or
 * when the exact same target was requested again inside the dedupe window.
 * Invalid/backwards clocks never suppress (the switch-stage guard still
 * protects the pipeline), so a clock jump cannot eat a legitimate tap.
 */
export function shouldAcceptAccountIntent(disposed: boolean, switchActive: boolean,
  profileId: string, lastProfileId: string, lastIntentAtMs: number, nowMs: number): boolean {
  if (disposed || switchActive) {
    return false;
  }
  if (profileId === lastProfileId && lastIntentAtMs > 0 && nowMs >= lastIntentAtMs
    && (nowMs - lastIntentAtMs) < ACCOUNT_INTENT_DEDUPE_MS) {
    return false;
  }
  return true;
}

/**
 * Pure, null-safe ForEach key for one account card. Every painted field
 * participates so a rename / switch / theme flip repaints exactly the rows
 * that changed; a partial profile (missing fingerprint or name) degrades to
 * stable placeholders instead of throwing on a property read.
 */
export function accountCardKey(profile: MuseAccountProfile, activeProfileId: string,
  isDark: boolean): string {
  if (profile === undefined || profile === null) {
    // A malformed profile array entry still needs a stable, non-throwing key.
    return '__missing__' + (isDark ? '_d' : '_l');
  }
  const id: string = profile.id !== undefined && profile.id !== null ? profile.id : '';
  const name: string = profile.name !== undefined && profile.name !== null ? profile.name : '';
  const fp: MobileUsFingerprint | null =
    (profile.fingerprint !== undefined && profile.fingerprint !== null) ? profile.fingerprint : null;
  const hash: string = fp !== null && fp.fingerprintHash !== undefined ? fp.fingerprintHash : '';
  const cookieCount: number = typeof profile.cookieCount === 'number'
    && Number.isFinite(profile.cookieCount) ? profile.cookieCount : 0;
  return id + '_' + name + '_' + hash + '_' + cookieCount.toString()
    + '_' + (id === activeProfileId ? 'a' : 'i')
    + '_' + (isDark ? 'd' : 'l');
}

@Component
export struct AccountTabView {
  /** All account profiles. */
  @Prop profiles: Array<MuseAccountProfile> = [];
  /** Currently active profile id. */
  @Prop activeProfileId: string = '';
  @StorageLink(CAPSULE_SETTINGS_OPEN_KEY) private generalSettingsOpen: boolean = false;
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
  /** Monotonic lifecycle epoch guarding timers, animations and async callbacks. */
  private lifecycleEpoch: number = 0;
  /** Last accepted account intent (dedupe of same-frame duplicate taps). */
  private lastIntentProfileId: string = '';
  private lastIntentAtMs: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
    this.createGuardArmed = false;
    this.lastIntentProfileId = '';
    this.lastIntentAtMs = 0;
    // A reused/re-appeared instance gets a fresh pump after teardown.
    if (this.scrollBooster.isDisposed()) {
      this.scrollBooster = new DisplaySync120HzBooster();
    }
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
    this.setGeneralSettingsOpen(false);
    this.setRenamingProfileId('');
    this.setRenameDraftText('');
    this.scrollBooster.dispose();
    this.clearCreateGuardTimer();
    this.clearRenameFocusTimer();
    this.clearConfirmTimer();
    // A disposed view must never dispatch a stashed intent.
    this.createGuardArmed = false;
    this.lastIntentProfileId = '';
    this.lastIntentAtMs = 0;
  }

  private clearCreateGuardTimer(): void {
    if (this.createGuardTimer !== -1) {
      clearTimeout(this.createGuardTimer);
      this.createGuardTimer = -1;
    }
  }

  private clearRenameFocusTimer(): void {
    if (this.renameFocusTimer !== -1) {
      clearTimeout(this.renameFocusTimer);
      this.renameFocusTimer = -1;
    }
  }

  private clearConfirmTimer(): void {
    if (this.confirmTimer !== -1) {
      clearTimeout(this.confirmTimer);
      this.confirmTimer = -1;
    }
  }

  /** Equality-guarded rendered state writes (no redundant repaint churn). */
  private setGeneralSettingsOpen(value: boolean): void {
    if (this.generalSettingsOpen !== value) {
      this.generalSettingsOpen = value;
    }
  }

  private setRenamingProfileId(value: string): void {
    if (this.renamingProfileId !== value) {
      this.renamingProfileId = value;
    }
  }

  private setRenameDraftText(value: string): void {
    if (this.renameDraftText !== value) {
      this.renameDraftText = value;
    }
  }

  /** Guarded 120 Hz animation helper: stale lanes never mutate state. */
  private animateGuarded(durationMs: number, action: () => void): void {
    if (this.disposed) {
      return;
    }
    const epoch: number = this.lifecycleEpoch;
    animateAt120Hz(this.getUIContext(), durationMs,
      curves.responsiveSpringMotion(0.3, 0.9), (): void => {
        if (this.disposed || epoch !== this.lifecycleEpoch) {
          return;
        }
        action();
      });
  }

  /**
   * Creates one account per deliberate tap. The guard is released on the
   * next event-loop turn, so it never disables the button and never eats a
   * normal second tap — it only collapses duplicate click events that land
   * inside the same frame.
   */
  private handleCreateProfile(): void {
    if (this.disposed || this.createGuardArmed) {
      return;
    }
    // A new account is created + switched in one coordinator flow: never
    // start it on top of a running switch.
    if (this.isSwitchInProgress()) {
      return;
    }
    this.createGuardArmed = true;
    this.onCreateProfile();
    this.clearCreateGuardTimer();
    const epoch: number = this.lifecycleEpoch;
    const timerId: number = setTimeout(() => {
      // A stale timer from an earlier lifecycle must never release the
      // current guard or clobber a freshly armed timer slot.
      if (this.disposed || epoch !== this.lifecycleEpoch) {
        return;
      }
      if (this.createGuardTimer !== timerId) {
        return;
      }
      this.createGuardTimer = -1;
      this.createGuardArmed = false;
    }, 0);
    this.createGuardTimer = timerId;
  }

  /**
   * One guarded entry point for every account intent (card tap / incognito).
   * Collapses same-frame duplicate taps and refuses to start a second switch
   * while one is visibly in progress, so the coordinator is never asked to
   * run two overlapping capture → wipe → restore pipelines.
   */
  private dispatchAccountIntent(profileId: string, action: () => void): void {
    const nowMs: number = Date.now();
    if (!shouldAcceptAccountIntent(this.disposed, this.isSwitchInProgress(), profileId,
      this.lastIntentProfileId, this.lastIntentAtMs, nowMs)) {
      return;
    }
    this.lastIntentProfileId = profileId;
    this.lastIntentAtMs = nowMs;
    action();
  }

  /**
   * Scrolls the rename bar into view and focuses its input. The bar is a
   * ListItem near the top, so a scrolled-down list used to hide it.
   */
  private revealRenameBar(): void {
    this.clearRenameFocusTimer();
    if (this.disposed) {
      return;
    }
    const epoch: number = this.lifecycleEpoch;
    const timerId: number = setTimeout(() => {
      if (this.disposed || epoch !== this.lifecycleEpoch) {
        return;
      }
      if (this.renameFocusTimer !== timerId) {
        return;
      }
      this.renameFocusTimer = -1;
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
    this.renameFocusTimer = timerId;
  }

  /** Confirmation dialog shared by 清空会话 / 删除账号. */
  private showConfirm(title: string, message: string, confirmLabel: string,
    onConfirm: () => void): void {
    if (this.disposed) {
      return;
    }
    const epoch: number = this.lifecycleEpoch;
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
        action: (): void => {
          // Iter 51: the alert can outlive the tab (sheet closed mid-dialog);
          // a detached or recycled view must never fire a host callback.
          if (!this.disposed && epoch === this.lifecycleEpoch) {
            onConfirm();
          }
        }
      }
    };
    // The action sheet is still dismissing when its action callback fires;
    // present the alert on the next beat so the two surfaces never race.
    this.clearConfirmTimer();
    const timerId: number = setTimeout(() => {
      if (this.disposed || epoch !== this.lifecycleEpoch) {
        return;
      }
      if (this.confirmTimer !== timerId) {
        return;
      }
      this.confirmTimer = -1;
      try {
        this.getUIContext().showAlertDialog(params);
      } catch (err) {
        // UIContext torn down (sheet dismissed) — the action is dropped.
      }
    }, 250);
    this.confirmTimer = timerId;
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

  /**
   * Tonal accent surface behind the primary 新建账号 pill. Matches the hub's
   * update-accent wash so the two accent surfaces read as one system, and
   * stays soft enough that the accent ink below clears AA in both modes.
   */
  private pillAccentSurface(): string {
    return this.isDark ? '#1B2A44' : '#EAF1FF';
  }

  /** Accent ink/icon color: >= 4.5:1 on `pillAccentSurface()` in both modes. */
  private pillAccentInk(): string {
    return this.isDark ? '#93C5FD' : this.palette().accent;
  }

  /** Subtle accent hairline that defines the tonal pill edge. */
  private pillAccentBorder(): string {
    return this.isDark ? '#2C4570' : '#C9DCFF';
  }

  private isSwitchInProgress(): boolean {
    return isSwitchStageActive(this.switchProgress.stage);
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
    return accountCardKey(profile, this.activeProfileId, this.isDark);
  }

  private openQuickMenu(profile: MuseAccountProfile): void {
    if (this.disposed || profile === undefined || profile === null) {
      return;
    }
    const epoch: number = this.lifecycleEpoch;
    try {
      this.getUIContext().showActionSheet({
        title: profile.name,
        message: '指纹与会话管理',
        sheets: [
          {
            title: '指纹详情与修改',
            action: (): void => {
              if (!this.disposed && epoch === this.lifecycleEpoch) {
                this.onEditFingerprint(profile.id);
              }
            }
          },
          {
            title: '重命名',
            action: (): void => {
              if (this.disposed || epoch !== this.lifecycleEpoch) {
                return;
              }
              this.animateGuarded(LIST_ITEM_ANIM_MS, (): void => {
                this.setRenamingProfileId(profile.id);
                this.setRenameDraftText(profile.name);
              });
              this.revealRenameBar();
            }
          },
          {
            title: '随机新指纹',
            action: (): void => {
              if (!this.disposed && epoch === this.lifecycleEpoch) {
                this.onRegenerateFingerprint(profile.id);
              }
            }
          },
          {
            title: '清空会话',
            action: (): void => {
              if (!this.disposed && epoch === this.lifecycleEpoch) {
                this.confirmClearSession(profile);
              }
            }
          },
          {
            title: '删除账号',
            action: (): void => {
              if (!this.disposed && epoch === this.lifecycleEpoch) {
                this.confirmDeleteProfile(profile);
              }
            }
          }
        ],
        cancel: (): void => {
        }
      });
    } catch (err) {
      // UIContext torn down while the sheet was opening — menu dropped.
    }
  }

  private commitRename(): void {
    if (this.disposed) {
      return;
    }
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
    if (this.disposed) {
      return;
    }
    this.animateGuarded(LIST_ITEM_ANIM_MS, (): void => {
      this.setRenamingProfileId('');
      this.setRenameDraftText('');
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
        // Status glyph tier (12fp) — compact control size.
        .fontSize(FONT_CONTROL)
        .fontWeight(WEIGHT_BOLD)
        .fontColor(this.isolationHealthy() ? this.palette().success : this.palette().warning)

      Text('独立会话 · 美区移动指纹 · 防泄漏')
        // Status description tier (11fp caption).
        .fontSize(FONT_CAPTION)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.palette().textSecondary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
        .margin({ left: SPACE_SM })

      Text('自检 ›')
        // Compact inline action tier (12fp).
        .fontSize(FONT_CONTROL)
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
        // Status glyph tier (12fp).
        .fontSize(FONT_CONTROL)
      Text(this.switchProgress.message)
        // Live progress line tier (11fp caption).
        .fontSize(FONT_CAPTION)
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
   * Fixed bottom action bar: 新建账号 (primary) / 无痕浏览 / 通用设置.
   *
   * All three buttons are `ButtonType.Capsule` sharing ONE HarmonyOS 7
   * capsule morphology — full-pill 19vp radius on a 38vp height, 12fp
   * medium label, official `sys.symbol.*` vector icon + text inside a
   * strictly centered `Row({ space: 5 })`. 新建账号 carries the tonal
   * accent pill (primarySoft fill + accent ink + accent hairline); the
   * other two use the elevated card surface with a neutral hairline
   * border.
   *
   * API 26 bug guard: `.border()` WITHOUT `radius` after `.borderRadius()`
   * silently resets the shape to sharp corners. Every pill therefore puts
   * `radius: 19` on `.border()` itself AND re-asserts `.borderRadius(19)`
   * after `.border()` + `.clip(true)`, so fill, hairline and press ripple
   * all render as one smooth pill.
   *
   * The 32vp bottom padding keeps the whole bar safely ABOVE the gesture
   * home indicator ("小白条"), so no pill ever overlaps the system bar.
   */
  @Builder
  private bottomActionBar() {
    Column() {
      Divider()
        .width('100%')
        .strokeWidth(CARD_BORDER)
        .color(this.palette().border)

      Row({ space: 8 }) {
        Button({ type: ButtonType.Capsule, stateEffect: true }) {
          Row({ space: 5 }) {
            SymbolGlyph($r('sys.symbol.person_badge_plus'))
              .fontSize(FONT_SECTION)
              .fontColor([this.pillAccentInk()])
            Text('新建账号')
              .fontSize(FONT_CONTROL)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(this.pillAccentInk())
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
        .backgroundColor(this.pillAccentSurface())
        .height(38)
        .layoutWeight(1)
        .padding({ left: 0, right: 0 })
        // API 26: a border WITHOUT radius resets borderRadius to sharp
        // corners, so the radius must ride on `.border` itself and the
        // final `.borderRadius` must come after `.border` + `.clip`.
        .border({ width: CARD_BORDER, color: this.pillAccentBorder(), radius: 19 })
        .clip(true)
        .borderRadius(19)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick(() => {
          // NOT routed through dispatchAccountIntent: creating an account is
          // deliberately allowed on consecutive taps (the same-frame guard
          // in handleCreateProfile is enough), and the switch-stage guard
          // inside it already refuses to create on top of a running switch.
          this.handleCreateProfile();
        })
        .accessibilityText('新建独立美区账号')

        Button({ type: ButtonType.Capsule, stateEffect: true }) {
          Row({ space: 5 }) {
            SymbolGlyph($r('sys.symbol.eye_slash'))
              .fontSize(FONT_SECTION)
              .fontColor([this.palette().textPrimary])
            Text('无痕浏览')
              .fontSize(FONT_CONTROL)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(this.palette().textPrimary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
        .backgroundColor(this.palette().bgElevated)
        .height(38)
        .layoutWeight(1)
        .padding({ left: 0, right: 0 })
        // Same API 26 rule as 新建账号: radius on `.border` + final
        // `.borderRadius` AFTER `.border`/`.clip`, else corners go sharp.
        .border({ width: CARD_BORDER, color: this.palette().border, radius: 19 })
        .clip(true)
        .borderRadius(19)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick(() => {
          this.dispatchAccountIntent('__incognito__', (): void => {
            this.onOpenIncognito();
          });
        })
        .accessibilityText('打开无痕会话')

        Button({ type: ButtonType.Capsule, stateEffect: true }) {
          Row({ space: 5 }) {
            SymbolGlyph($r('sys.symbol.gearshape'))
              .fontSize(FONT_SECTION)
              .fontColor([this.palette().textPrimary])
            Text('通用设置')
              .fontSize(FONT_CONTROL)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(this.palette().textPrimary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
        .backgroundColor(this.palette().bgElevated)
        .height(38)
        .layoutWeight(1)
        .padding({ left: 0, right: 0 })
        // Same API 26 rule as 新建账号: radius on `.border` + final
        // `.borderRadius` AFTER `.border`/`.clip`, else corners go sharp.
        .border({ width: CARD_BORDER, color: this.palette().border, radius: 19 })
        .clip(true)
        .borderRadius(19)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick(() => {
          this.setGeneralSettingsOpen(true);
        })
        .accessibilityText('打开通用设置')
      }
      .width('100%')
      // Vertical centering keeps every icon/label pair on one optical line.
      .alignItems(VerticalAlign.Center)
      // 32vp bottom clearance: the bar sits fully above the home indicator.
      .padding({ left: SPACE_LG, right: SPACE_LG, top: SPACE_SM, bottom: 32 })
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
          this.setRenameDraftText(value);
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

  @Builder
  private accountList() {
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
                this.dispatchAccountIntent(profile.id, (): void => {
                  this.onSwitchProfile(profile.id);
                });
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

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        this.accountList()
      }
      .width('100%')
      .height('100%')
      .accessibilityLevel(this.generalSettingsOpen ? 'no-hide-descendants' : 'auto')
      .hitTestBehavior(this.generalSettingsOpen ? HitTestMode.None : HitTestMode.Default)
      if (this.generalSettingsOpen) {
        CapsuleBackupPanel({
          isDark: this.isDark,
          onBack: (): void => { this.setGeneralSettingsOpen(false); }
        })
        .transition(capsuleSettingsTransition())
      }
    }
    .width('100%')
    .height('100%')
    .clip(true)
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
