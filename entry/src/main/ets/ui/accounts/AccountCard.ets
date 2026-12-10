/**
 * AccountCard.ets — one multi-account card in the account list (Phase 2C).
 *
 * Compact elevated card (~56vp, unified CARD_RADIUS / CARD_BORDER): fixed-
 * height colored accent bar when active, 28vp avatar badge, 15fp semibold
 * name, ONE 12fp metadata line (device model · Cookie count) and a compact
 * quick-menu button with a 44vp hit target. The accent bar deliberately uses
 * a fixed height — a percentage height stretched every card to the full list
 * viewport.
 *
 * Active vs inactive reads at a glance without shouting, and without any
 * text badge: the active card keeps a 1.5vp accent border + left accent bar
 * + soft tinted surface, while inactive cards stay on the neutral card
 * surface with a hairline border. An incognito card still carries its
 * explicit `无痕` text badge (never color-only).
 */
import { MobileUsFingerprint, MuseAccountProfile, SecChBrandVersion } from '../../contracts/ProfileContracts';
import { readableForegroundOn } from '../proxy/ProxyUiModels';
import {
  Palette,
  SPACE_SM,
  CARD_RADIUS,
  CARD_BORDER,
  FONT_BODY_SM,
  FONT_BADGE,
  FONT_CONTROL,
  FONT_ICON,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI,
  WEIGHT_BOLD,
  getPalette
} from '../theme/DesignTokens';

/**
 * Strict `#RRGGBB` (optionally `#AARRGGBB`) validator. A malformed accent is
 * replaced by the palette accent before it ever reaches a color API.
 */
export function isHexColor(color: string): boolean {
  const text: string = color.trim();
  if (text.length !== 7 && text.length !== 9) {
    return false;
  }
  if (text.charAt(0) !== '#') {
    return false;
  }
  for (let i = 1; i < text.length; i++) {
    const code: number = text.charCodeAt(i);
    const isDigit: boolean = code >= 0x30 && code <= 0x39;
    const isUpper: boolean = code >= 0x41 && code <= 0x46;
    const isLower: boolean = code >= 0x61 && code <= 0x66;
    if (!isDigit && !isUpper && !isLower) {
      return false;
    }
  }
  return true;
}

/**
 * One concise Chinese metadata line: `Pixel 9 Pro · 3 条 Cookie` or
 * `Pixel 9 Pro · 无会话`. Never leaks the old English `0 Cookies` phrasing.
 */
export function accountMetaText(deviceModel: string, cookieCount: number): string {
  const trimmed: string = typeof deviceModel === 'string' ? deviceModel.trim() : '';
  const model: string = trimmed.length > 0 ? trimmed : '未知机型';
  // Invalid / negative counts read as "no session" rather than a bogus number.
  const count: number = typeof cookieCount === 'number' && Number.isFinite(cookieCount)
    && cookieCount > 0 ? Math.floor(cookieCount) : 0;
  if (count > 0) {
    return model + ' · ' + count.toString() + ' 条 Cookie';
  }
  return model + ' · 无会话';
}

/**
 * 当前 pill fill. The dark-mode accent `#3B82F6` only reaches ~3.7:1 against
 * white 11sp text; the deeper `#2563EB` keeps the pill >= 4.5:1 (WCAG AA)
 * while staying visually on the same blue accent ramp. Delegates to the shared
 * `accentSolid` token (light `#0A59F7` / dark `#2563EB`) — the AA-safe
 * solid-button fill — so this can never drift from the rest of the shell.
 */
export function activePillBackground(isDark: boolean): string {
  return getPalette(isDark).accentSolid;
}

/**
 * Tinted active-card surface. The active card used to share bgElevated with
 * the inactive cards, so the only cue was a thin accent border. A soft accent
 * wash (8% light / 18% dark) makes 使用中 unmistakable without a loud fill.
 * ArkUI 8-digit colors are #AARRGGBB (alpha FIRST) — hence the prefix. A
 * malformed accent falls back to the plain elevated card surface.
 */
export function activeCardBackground(accentColor: string, isDark: boolean): string {
  const accent: string = typeof accentColor === 'string' ? accentColor.trim() : '';
  if (accent.length !== 7 || accent.charAt(0) !== '#') {
    return getPalette(isDark).bgElevated;
  }
  return (isDark ? '#2E' : '#14') + accent;
}

@Component
export struct AccountCard {
  /** The account this card renders. */
  @Prop profile: MuseAccountProfile = incognitolessProfile();
  /** Whether this profile is the currently active account. */
  @Prop isActive: boolean = false;
  /** Current color mode. */
  @Prop isDark: boolean = false;

  /** Tapping the card body switches to this account. */
  onCardTapped: () => void = (): void => {
  };
  /** Tapping the action button opens the fingerprint quick menu. */
  onActionTapped: () => void = (): void => {
  };

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  /**
   * Defensive accent read (Iter 51): a partial/legacy profile can carry a
   * missing `accentColor`; every `.backgroundColor` / border / contrast read
   * below must get a valid `#RRGGBB` instead of `undefined`.
   */
  private accentColor(): string {
    const accent: string = (this.profile !== undefined && this.profile !== null
      && this.profile.accentColor !== undefined && this.profile.accentColor !== null)
      ? this.profile.accentColor : '';
    return isHexColor(accent) ? accent : getPalette(this.isDark).accentSolid;
  }

  /** Defensive badge text read. */
  private badgeText(): string {
    const badge: string = (this.profile !== undefined && this.profile !== null
      && this.profile.badgeText !== undefined && this.profile.badgeText !== null)
      ? this.profile.badgeText : '';
    return badge.length > 0 ? badge : 'G';
  }

  /** Defensive display name read. */
  private displayName(): string {
    const name: string = (this.profile !== undefined && this.profile !== null
      && this.profile.name !== undefined && this.profile.name !== null)
      ? this.profile.name : '';
    return name.length > 0 ? name : 'ChatGPT 账号';
  }

  /** Defensive metadata line (fingerprint + cookie count may be partial). */
  private metaText(): string {
    let deviceModel: string = '';
    if (this.profile !== undefined && this.profile !== null
      && this.profile.fingerprint !== undefined && this.profile.fingerprint !== null
      && this.profile.fingerprint.deviceModel !== undefined
      && this.profile.fingerprint.deviceModel !== null) {
      deviceModel = this.profile.fingerprint.deviceModel;
    }
    const cookieCount: number = (this.profile !== undefined && this.profile !== null
      && typeof this.profile.cookieCount === 'number'
      && Number.isFinite(this.profile.cookieCount)) ? this.profile.cookieCount : 0;
    return accountMetaText(deviceModel, cookieCount);
  }

  /** Defensive incognito flag read. */
  private isIncognitoProfile(): boolean {
    return this.profile !== undefined && this.profile !== null
      && this.profile.isIncognito === true;
  }

  /**
   * The active state is expressed ONLY by the outer accent frame, the left
   * vertical accent bar and the soft tinted surface — no `使用中` text badge.
   * An incognito profile keeps its explicit `无痕` badge so the account type
   * is never color-only.
   */

  build() {
    Row() {
      // Clickable card body: accent bar + avatar + name/status. The quick
      // menu is a SIBLING of this row (not a child), so opening it can never
      // bubble into the switch-account tap — the card's onClick is simply
      // not on its ancestor path.
      Row() {
        // Fixed-height accent bar (only on the active card). NEVER '100%':
        // percentage height resolved against the list viewport and stretched
        // every card to the full screen height.
        Column()
          .width(3)
          .height(26)
          .borderRadius(2)
          .backgroundColor(this.isActive ? this.accentColor() : Color.Transparent)

        // Compact 28vp avatar badge circle.
        Text(this.badgeText())
          // Compact control tier: 2-char badge inside a 28vp circle.
          .fontSize(FONT_CONTROL)
          .fontWeight(WEIGHT_BOLD)
          // Ink follows the badge fill so ANY accent (legacy or new) stays AA.
          .fontColor(readableForegroundOn(this.accentColor()))
          .textAlign(TextAlign.Center)
          .width(28)
          .height(28)
          .borderRadius(14)
          .backgroundColor(this.accentColor())
          .margin({ left: SPACE_SM })
          .accessibilityText('账号徽标 ' + this.badgeText())

        // Name (+ 无痕 badge for incognito profiles), one concise metadata
        // line underneath. The active card carries no text badge at all.
        Column() {
          Row() {
            Text(this.displayName())
              // Account row primary name → body-sm tier (13fp semibold).
              .fontSize(FONT_BODY_SM)
              .fontWeight(WEIGHT_SEMI)
              .fontColor(this.palette().textPrimary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)

            if (this.isIncognitoProfile()) {
              Text('无痕')
                // Tiny tag tier (11fp).
                .fontSize(FONT_BADGE)
                .fontWeight(WEIGHT_MEDIUM)
                .fontColor(this.palette().textSecondary)
                .maxLines(1)
                .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                .borderRadius(8)
                .backgroundColor(this.palette().bgElevated)
                .margin({ left: SPACE_SM })
                .accessibilityText('无痕账号')
            }
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          // One concise metadata line — fingerprint hash & timezone live in
          // the Fingerprint Detail sheet, not on the list card.
          Text(this.metaText())
            // Secondary metadata line → compact control tier (12fp).
            .fontSize(FONT_CONTROL)
            .fontColor(this.palette().textSecondary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 1 })
        }
        .alignItems(HorizontalAlign.Start)
        .margin({ left: SPACE_SM })
        .layoutWeight(1)
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Center)
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
      // The card body stays a compact row; the tap band is a full 44vp.
      .responseRegion({ x: 0, y: -4, width: '100%', height: 44 })
      .onClick(() => {
        this.onCardTapped();
      })
      .accessibilityText('账号 ' + this.displayName() + (this.isActive ? '，当前使用中' : '') +
        '，点击切换到该账号')

      // Compact 28vp quick-menu button (sibling of the clickable body).
      // The visual stays compact; the effective hit target is 44vp.
      Text('⋯')
        // Icon glyph tier (16fp) — a menu glyph, not body text.
        .fontSize(FONT_ICON)
        .fontWeight(WEIGHT_BOLD)
        .fontColor(this.palette().textSecondary)
        .textAlign(TextAlign.Center)
        .width(28)
        .height(28)
        .borderRadius(8)
        .backgroundColor(this.palette().bgElevated)
        .margin({ left: SPACE_SM })
        .responseRegion({ x: -8, y: -8, width: 44, height: 44 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick(() => {
          this.onActionTapped();
        })
        .accessibilityText('账号操作菜单 ' + this.displayName())
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ top: 7, bottom: 7, left: 8, right: 8 })
    .borderRadius(CARD_RADIUS)
    .backgroundColor(this.isActive
      ? activeCardBackground(this.accentColor(), this.isDark)
      : this.palette().bgCard)
    .border({
      // 1.5vp outer accent frame is the sole active-state outline cue; the
      // 3×26vp left bar and soft tint complete it without any text badge.
      width: this.isActive ? 1.5 : CARD_BORDER,
      color: this.isActive ? this.accentColor() : this.palette().border
    })
    .clip(true)
    .alignItems(VerticalAlign.Center)
  }
}

/** Fallback profile used only when the host supplies none. */
function incognitolessProfile(): MuseAccountProfile {
  const profile: MuseAccountProfile = {
    id: 'placeholder',
    name: 'GPT 账号',
    badgeText: 'G1',
    accentColor: '#0A59F7',
    createdAt: 0,
    lastUsedAt: 0,
    cookieCount: 0,
    lastUrl: '',
    fingerprint: placeholderCardFingerprint(),
    isIncognito: false
  };
  return profile;
}

/** Typed placeholder fingerprint for the fallback profile. */
function placeholderCardFingerprint(): MobileUsFingerprint {
  const brands: Array<SecChBrandVersion> = [];
  const fp: MobileUsFingerprint = {
    presetId: 'placeholder',
    deviceLabel: 'GPT Device (US)',
    deviceModel: 'Pixel 8',
    androidVersion: '14',
    buildId: 'UD1A.230803.024',
    chromeMajor: 131,
    chromeFullVersion: '131.0.6778.81',
    isMobile: true,
    userAgent: 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) ' +
      'Chrome/131.0.0.0 Mobile Safari/537.36',
    brands: brands,
    platform: 'Android',
    platformVersion: '14.0.0',
    screenWidth: 1080,
    screenHeight: 2400,
    devicePixelRatio: 2.625,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Qualcomm',
    webglRenderer: 'Adreno (TM) 740',
    timezone: 'America/New_York',
    timezoneOffsetMinutes: 300,
    locale: 'en-US',
    languages: ['en-US', 'en'],
    acceptLanguage: 'en-US,en;q=0.9',
    seed: 123456789,
    fingerprintHash: '00000000',
    canvasNoiseEnabled: true,
    webglNoiseEnabled: true,
    audioNoiseEnabled: true,
    clientRectsNoiseEnabled: true,
    webrtcProtectionEnabled: true,
    hideWebViewArtifacts: true
  };
  return fp;
}
