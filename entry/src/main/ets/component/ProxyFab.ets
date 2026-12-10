/**
 * ProxyFab.ets — HarmonyOS 7 immersive light-sensing edge capsule.
 *
 * Interaction contract (kept compatible with Index.ets):
 *   collapsed 26x48: a glass capsule docked to the right edge with a 3vp
 *     status light bar and a pulsing halo while the proxy is RUNNING.
 *   first tap: spring-expand to 106x50 showing the state label + “设置 ›”;
 *     auto-collapses after 2800ms (paused while dragging).
 *   second tap while expanded OR swipe-left (offsetX <= -24): open settings.
 *   vertical drag: reposition the capsule. The top is strictly clamped to
 *     [topInset + 56, screenHeight - bottomInset - pillHeight - 56] so it can
 *     never escape below the screen (fixes the old ProxyFab defect) and the
 *     settled position is persisted across cold starts.
 *
 * Hit testing stays HitTestMode.Default on purpose: HitTestMode.Transparent
 * makes the capsule itself un-clickable (the event goes to the Web below).
 */

import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { ProxyState } from '../mihomo/ProxyManager';
import { getThemePalette, ThemePalette, RADIUS_BUTTON, SPACE_SM, SPACE_XS, springMotion } from './DesignTokens';

/** Collapsed capsule size (vp). */
const PILL_COLLAPSED_WIDTH: number = 26;
const PILL_COLLAPSED_HEIGHT: number = 48;
/** Expanded capsule size (vp). */
const PILL_EXPANDED_WIDTH: number = 106;
const PILL_EXPANDED_HEIGHT: number = 50;
/** Minimum clearance above (below the top inset) and below the capsule (vp). */
const EDGE_MARGIN_VP: number = 56;
/** Auto-collapse delay after expanding (ms). */
const AUTO_COLLAPSE_MS: number = 2800;
/** Horizontal swipe-left threshold that opens settings (vp). */
const SWIPE_OPEN_THRESHOLD_VP: number = 24;
/** Fallback screen height when the window size is not published yet (vp). */
const DEFAULT_SCREEN_HEIGHT_VP: number = 800;
/** Fallback top inset when EntryAbility has not published one yet (vp). */
const DEFAULT_TOP_INSET_VP: number = 24;
const DEFAULT_FAB_TOP: number = 150;
const FAB_PREF_NAME: string = 'proxy_fab_state';
const FAB_TOP_KEY: string = 'fab_top_vp';

/**
 * Strictly clamps a candidate capsule top to the visible screen area:
 * [topInsetVp + 56, max(topInsetVp + 56,
 *  screenHeightVp - bottomInsetVp - pillHeightVp - 56)].
 */
export function clampFabTop(candidateTop: number, topInsetVp: number, bottomInsetVp: number,
  screenHeightVp: number, pillHeightVp: number): number {
  const minTop: number = topInsetVp + EDGE_MARGIN_VP;
  const rawMaxTop: number = screenHeightVp - bottomInsetVp - pillHeightVp - EDGE_MARGIN_VP;
  const maxTop: number = Math.max(minTop, rawMaxTop);
  let clamped: number = candidateTop;
  if (!Number.isFinite(clamped)) {
    clamped = minTop;
  }
  if (clamped < minTop) {
    return minTop;
  }
  if (clamped > maxTop) {
    return maxTop;
  }
  return clamped;
}

@Component
export struct ProxyFab {
  @Prop @Watch('onProxyStateChanged') proxyState: ProxyState = ProxyState.IDLE;
  @Prop isDark: boolean = false;
  onOpenSettings: () => void = () => {};

  /** Shared, persisted capsule top (vp). @StorageLink keeps sibling reads in sync. */
  @StorageLink('proxyFabTopVp') private fabTop: number = DEFAULT_FAB_TOP;
  @State private expanded: boolean = false;
  /** Drives the halo pulse; flipped after mount so the infinite animation starts. */
  @State private pulseOn: boolean = false;

  private autoCollapseTimer: number = 0;
  private pulseTimer: number = 0;
  private dragStartTop: number = DEFAULT_FAB_TOP;
  private dragging: boolean = false;
  /** Once the user drags, the async persisted load must not overwrite the new top. */
  private positionTouched: boolean = false;
  private disposed: boolean = false;
  private ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;

  aboutToAppear(): void {
    this.disposed = false;
    this.fabTop = this.clampTop(this.fabTop);
    this.restartPulse();
    this.loadPersistedTop().catch(() => {});
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.clearAutoCollapse();
    this.clearPulseTimer();
  }

  private onProxyStateChanged(): void {
    this.restartPulse();
  }

  // ---------- theme ----------
  private palette(): ThemePalette {
    return getThemePalette(this.isDark);
  }

  private stateColor(): string {
    const palette: ThemePalette = this.palette();
    if (this.proxyState === ProxyState.RUNNING) {
      return palette.accent;
    }
    if (this.proxyState === ProxyState.STARTING || this.proxyState === ProxyState.STOPPING) {
      return palette.warning;
    }
    if (this.proxyState === ProxyState.ERROR) {
      return palette.danger;
    }
    return palette.idle;
  }

  /** Expanded-state label: 已连接 / 连接中 / 直连 / 异常. */
  private stateLabel(): string {
    if (this.proxyState === ProxyState.RUNNING) {
      return '已连接';
    }
    if (this.proxyState === ProxyState.STARTING || this.proxyState === ProxyState.STOPPING) {
      return '连接中';
    }
    if (this.proxyState === ProxyState.ERROR) {
      return '异常';
    }
    return '直连';
  }

  // ---------- geometry / clamping ----------
  private pillWidth(): number {
    return this.expanded ? PILL_EXPANDED_WIDTH : PILL_COLLAPSED_WIDTH;
  }

  private pillHeight(): number {
    return this.expanded ? PILL_EXPANDED_HEIGHT : PILL_COLLAPSED_HEIGHT;
  }

  /**
   * Reads the AppStorage inset contract published by EntryAbility (all px)
   * and clamps with safe vp fallbacks. win.heightPx may not be published on
   * the very first frame, so a conservative 800vp screen is assumed until it is.
   */
  private clampTop(candidateTop: number): number {
    const topPx: number = AppStorage.get<number>('insets.top') ?? 0;
    const bottomPx: number = AppStorage.get<number>('insets.bottom') ?? 0;
    const heightPx: number = AppStorage.get<number>('win.heightPx') ?? 0;
    const topInsetVp: number = topPx > 0 ? this.getUIContext().px2vp(topPx) : DEFAULT_TOP_INSET_VP;
    const bottomInsetVp: number = bottomPx > 0 ? this.getUIContext().px2vp(bottomPx) : 0;
    const screenHeightVp: number =
      heightPx > 0 ? this.getUIContext().px2vp(heightPx) : DEFAULT_SCREEN_HEIGHT_VP;
    return clampFabTop(candidateTop, topInsetVp, bottomInsetVp, screenHeightVp, PILL_EXPANDED_HEIGHT);
  }

  // ---------- persisted position ----------
  private async loadPersistedTop(): Promise<void> {
    try {
      const store: preferences.Preferences = await preferences.getPreferences(this.ctx, FAB_PREF_NAME);
      const savedTop: number = (await store.get(FAB_TOP_KEY, -1)) as number;
      if (this.disposed || this.positionTouched) {
        return;
      }
      if (savedTop >= 0) {
        this.fabTop = this.clampTop(savedTop);
      }
    } catch (err) {
      console.warn('ProxyFab 读取悬浮位置失败: ' + JSON.stringify(err));
    }
  }

  private persistTop(): void {
    try {
      preferences.getPreferences(this.ctx, FAB_PREF_NAME).then((store: preferences.Preferences) => {
        store.put(FAB_TOP_KEY, this.fabTop).then(() => {
          store.flush().catch((err: Object) => {
            console.warn('ProxyFab 写入悬浮位置失败: ' + JSON.stringify(err));
          });
        }).catch((err: Object) => {
          console.warn('ProxyFab 写入悬浮位置失败: ' + JSON.stringify(err));
        });
      }).catch((err: Object) => {
        console.warn('ProxyFab 打开偏好存储失败: ' + JSON.stringify(err));
      });
    } catch (err) {
      console.warn('ProxyFab 保存悬浮位置异常: ' + JSON.stringify(err));
    }
  }

  // ---------- expansion / timers ----------
  private clearAutoCollapse(): void {
    if (this.autoCollapseTimer !== 0) {
      clearTimeout(this.autoCollapseTimer);
      this.autoCollapseTimer = 0;
    }
  }

  private startAutoCollapse(): void {
    this.clearAutoCollapse();
    this.autoCollapseTimer = setTimeout(() => {
      this.autoCollapseTimer = 0;
      if (!this.disposed && !this.dragging) {
        this.setExpanded(false);
      }
    }, AUTO_COLLAPSE_MS);
  }

  private clearPulseTimer(): void {
    if (this.pulseTimer !== 0) {
      clearTimeout(this.pulseTimer);
      this.pulseTimer = 0;
    }
  }

  /** Restarts the halo pulse from its low point so the loop always runs. */
  private restartPulse(): void {
    this.clearPulseTimer();
    this.pulseOn = false;
    if (this.proxyState !== ProxyState.RUNNING) {
      return;
    }
    this.pulseTimer = setTimeout(() => {
      this.pulseTimer = 0;
      if (!this.disposed && this.proxyState === ProxyState.RUNNING) {
        this.pulseOn = true;
      }
    }, 60);
  }

  private setExpanded(expanded: boolean): void {
    if (this.expanded === expanded) {
      return;
    }
    this.getUIContext().animateTo({ curve: springMotion() }, () => {
      this.expanded = expanded;
    });
  }

  /** Public helper kept for interface compatibility with the old ProxyFab. */
  collapse(): void {
    this.clearAutoCollapse();
    this.setExpanded(false);
  }

  private handleTap(): void {
    if (!this.expanded) {
      this.setExpanded(true);
      this.startAutoCollapse();
      return;
    }
    this.clearAutoCollapse();
    this.setExpanded(false);
    this.onOpenSettings();
  }

  private openSettings(): void {
    this.clearAutoCollapse();
    this.setExpanded(false);
    this.onOpenSettings();
  }

  @Builder
  private statusHalo() {
    // Only rendered while RUNNING; the infinite alternate animation gives the
    // “呼吸灯” halo. pulseOn flips once after mount so the loop actually starts.
    Circle()
      .width(14)
      .height(14)
      .fill(this.stateColor())
      .opacity(this.pulseOn ? 0.06 : 0.34)
      .scale({ x: this.pulseOn ? 1.8 : 1.0, y: this.pulseOn ? 1.8 : 1.0 })
      .animation({
        duration: 1300,
        curve: Curve.EaseInOut,
        iterations: -1,
        playMode: PlayMode.Alternate
      })
  }

  build() {
    Row() {
      // 3vp status light bar hugging the left edge of the capsule.
      Column()
        .width(3)
        .height('100%')
        .backgroundColor(this.stateColor())
        .borderRadius({ topLeft: RADIUS_BUTTON, bottomLeft: RADIUS_BUTTON })

      if (this.expanded) {
        Column({ space: 1 }) {
          Row({ space: SPACE_XS + 1 }) {
            Circle().width(6).height(6).fill(this.stateColor())
            Text(this.stateLabel())
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.palette().textPrimary)
              .maxLines(1)
          }
          Text('设置 ›')
            .fontSize(10)
            .fontColor(this.palette().textSecondary)
            .maxLines(1)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .justifyContent(FlexAlign.Center)
        .padding({ left: SPACE_SM, right: SPACE_XS })
      } else {
        Stack() {
          if (this.proxyState === ProxyState.RUNNING) {
            this.statusHalo()
          }
          Circle().width(6).height(6).fill(this.stateColor())
        }
        .layoutWeight(1)
        .height('100%')
      }
    }
    .width(this.pillWidth())
    .height(this.pillHeight())
    .backgroundColor(this.palette().glassCardBg)
    .borderRadius({ topLeft: RADIUS_BUTTON, bottomLeft: RADIUS_BUTTON, topRight: 0, bottomRight: 0 })
    .border({
      width: { left: 1, top: 1, bottom: 1, right: 0 },
      color: this.palette().glassBorder
    })
    .shadow({
      radius: 14,
      color: this.isDark ? '#66000000' : '#1F0F172A',
      offsetX: -2,
      offsetY: 3
    })
    .clip(true)
    .hitTestBehavior(HitTestMode.Default)
    // Dock to the right edge: x=100% with markAnchor 100% keeps the capsule
    // flush with the parent's right edge regardless of Stack alignment.
    .position({ x: '100%', y: this.fabTop })
    .markAnchor({ x: '100%', y: 0 })
    .onClick(() => this.handleTap())
    .accessibilityText('代理悬浮条，当前' + this.stateLabel() +
      (this.expanded ? '，再次点击打开代理设置' : '，点击展开'))
    .gesture(
      PanGesture({ direction: PanDirection.Vertical, distance: 5 })
        .onActionStart(() => {
          this.dragging = true;
          this.positionTouched = true;
          this.dragStartTop = this.fabTop;
          // Pause auto-collapse while the user is positioning the capsule.
          this.clearAutoCollapse();
        })
        .onActionUpdate((event: GestureEvent) => {
          if (!this.dragging) {
            return;
          }
          this.fabTop = this.clampTop(this.dragStartTop + event.offsetY);
        })
        .onActionEnd(() => {
          this.dragging = false;
          this.fabTop = this.clampTop(this.fabTop);
          this.persistTop();
          if (this.expanded) {
            this.startAutoCollapse();
          }
        })
        .onActionCancel(() => {
          this.dragging = false;
          this.fabTop = this.clampTop(this.fabTop);
          if (this.expanded) {
            this.startAutoCollapse();
          }
        })
    )
    .parallelGesture(
      PanGesture({ direction: PanDirection.Left, distance: 10 })
        .onActionEnd((event: GestureEvent) => {
          if (event.offsetX <= -SWIPE_OPEN_THRESHOLD_VP) {
            this.openSettings();
          }
        })
    )
  }
}
