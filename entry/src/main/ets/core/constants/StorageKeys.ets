/**
 * StorageKeys.ets — centralized AppStorage & Preferences key names.
 *
 * Single source of truth for every cross-module key. Phase 1+ modules must
 * reference these constants instead of inlining string literals, so renames
 * or collisions are caught at compile time.
 *
 * Every key carries the `chatgpt.` / `chatgpt_` namespace so it can never
 * collide with the legacy `mihomo/` facade (which keeps its own
 * `proxy_settings` / `proxy_subs_v2` preferences files and un-prefixed keys).
 *
 * Naming convention:
 * - `KEY_APPSTORAGE_*`  → volatile/reactive UI state (AppStorage).
 * - `KEY_PREFS_*`       → persisted key-value pairs (PreferencesStore).
 */

// ==================== AppStorage: window & safe-area (vp units) ====================

/** Top safe-area inset (status bar) in vp. */
export const INSET_TOP_VP: string = 'chatgpt.core.inset.topVp';

/** Bottom safe-area inset (navigation indicator) in vp. */
export const INSET_BOTTOM_VP: string = 'chatgpt.core.inset.bottomVp';

/** Current window width in vp. */
export const SCREEN_WIDTH_VP: string = 'chatgpt.core.screen.widthVp';

/** Current window height in vp. */
export const SCREEN_HEIGHT_VP: string = 'chatgpt.core.screen.heightVp';

/**
 * Current soft keyboard (IME) height in vp; 0 while the keyboard is closed.
 * Written by EntryAbility from `window.on('keyboardHeightChange')` and read
 * by the shell so the floating edge pill can glide above the open keyboard.
 */
export const IME_HEIGHT_VP: string = 'chatgpt_ime_height_vp';

// ==================== Preferences: edge pill docking ====================
//
// Persisted through PreferencesStore (NOT AppStorage) by AppCoordinator, so
// they live in the `chatgpt.ui.edge_pill.*` namespace rather than `chatgpt.core.*`.

/** Edge pill docked side (`left` | `right`, persisted string, default right). */
export const EDGE_PILL_SIDE: string = 'chatgpt.ui.edge_pill.side';

/** Edge pill vertical ratio (0.10..0.84, persisted number, default 0.24). */
export const EDGE_PILL_Y_RATIO: string = 'chatgpt.ui.edge_pill.y_ratio';

// ==================== AppStorage: theme & deep link ====================

/** Whether the system/app is in dark mode. */
export const IS_DARK_MODE: string = 'chatgpt.core.isDarkMode';

/** Effective main-document appearance beneath the transparent status bar. */
export const WEB_DARK_MODE: string = 'chatgpt.web.isDark';
export const WEB_THEME_EVENT: string = 'chatgpt.web.themeChanged';
/** The native surface currently covering the status-bar safe area, if any. */
export const STATUS_BAR_OVERLAY_COVERS_KEY: string = 'chatgpt.chrome.overlayCoversStatusBar';
/** Dark/light contrast required by the opaque native overlay over the status bar. */
export const STATUS_BAR_OVERLAY_DARK_KEY: string = 'chatgpt.chrome.overlayIsDark';
export const STATUS_BAR_OVERLAY_EVENT: string = 'chatgpt.chrome.overlayChanged';
export const TRANSIENT_TAIL_COMPLETED_EVENT: string = 'chatgpt.lifecycle.transientTailCompleted';
export const HIGH_REFRESH_REQUESTS_KEY: string = 'chatgpt.highRefreshRequests';
export const DEFER_INACTIVE_BACKGROUND_KEY: string = 'chatgpt.deferInactiveOnBackground';
export const CONTINUITY_SNAPSHOT_REVISION_KEY: string = 'chatgpt.web.continuitySnapshotRevision';

/** Validated ChatGPT deep-link URL pending navigation (empty = none). */
export const DEEP_LINK_URL: string = 'chatgpt.core.deepLinkUrl';

// ==================== Preferences: proxy runtime ====================
//
// NOTE: `chatgpt.proxy.*` and `chatgpt.subs.*` keys are owned by their stores
// (ProxySettings owns `chatgpt.proxy.*`, Subscriptions owns `chatgpt.subs.*`).
// They are declared there, not here, so there is exactly one writer per key.

/**
 * Node filter configuration, JSON-serialized (persisted).
 * The ONLY filter-config key; read/written by AppCoordinator.
 */
export const FILTER_CONFIG_JSON: string = 'chatgpt.prefs.filterConfigJson';

// ==================== Preferences: last-exit memory (Iter 51) ====================

/**
 * Last EXPLICIT proxy mode the user exited in: `'direct' | 'standard' |
 * 'chained'`. Read on cold start so the app restores exactly the mode the
 * user left, instead of letting a stale saved landing server flip STANDARD
 * back to CHAINED. Missing / unknown = legacy install → old behavior.
 */
export const LAST_PROXY_MODE: string = 'chatgpt.prefs.lastProxyMode';

/**
 * Network key (`wifi:<ssid>` / `cellular` / …) the LAST_PROXY_MODE was chosen
 * on. A cold start on the SAME network always honors the last mode; moving to
 * a DIFFERENT network lets only an explicit matching Wi-Fi SSID automation
 * rule override it.
 */
export const LAST_PROXY_NETWORK_KEY: string = 'chatgpt.prefs.lastProxyNetworkKey';

/**
 * `'1'` when the user's last session was an incognito one, `'0'` for a normal
 * account. A cold start with `'1'` restores directly into a CLEAN ephemeral
 * incognito profile (stale shared-jar cookies/storage wiped on boot, saved
 * normal-account vaults untouched).
 */
export const LAST_SESSION_INCOGNITO: string = 'chatgpt.prefs.lastSessionIncognito';

// ==================== Preferences: GitHub app update ====================

/**
 * Tag of the GitHub release the user dismissed (`v1.0.1`; persisted string,
 * '' = none). Suppresses the badge for that exact tag only — checks keep
 * running, so a later release still surfaces normally.
 */
export const UPDATE_DISMISSED_TAG: string = 'chatgpt.prefs.update.dismissedTag';

/**
 * Epoch ms of the last SUCCESSFUL GitHub update check (persisted number,
 * 0 = never). Drives the 24-hour silent auto-check cooldown; a failed check
 * never advances it, so a transient network error does not suppress retries.
 */
export const UPDATE_LAST_CHECKED_AT: string = 'chatgpt.prefs.update.lastCheckedAt';
export const SUBSCRIPTION_LAST_CHECKED_AT: string = 'chatgpt.prefs.subscription.lastCheckedAt';

// ==================== Preferences: locale & behavior ====================

/**
 * Whether the app forces the en-US preferred language (persisted boolean,
 * default true) so the Web HTTP `Accept-Language` aligns with the
 * mobile-US persona.
 */
export const US_LOCALE_FORCE_ENABLED: string = 'chatgpt.prefs.usLocaleForceEnabled';

// ==================== Preferences: atomic clean-jar cookie marker (Iter 39) ====================

/**
 * JSON-serialized `CookieJarStateMarker` (ownerProfileId / clean / jarEpoch /
 * updatedAtMs). Written `clean:false` BEFORE any cookie mutation and
 * `clean:true` only after a full vault restore + save completed, so a cold
 * start can skip the redundant HUKS restore only for a clean same-profile jar.
 */
export const COOKIE_JAR_MARKER_JSON: string = 'chatgpt.prefs.cookieJar.markerJson';

/**
 * Monotonic positive cookie-jar epoch (persisted number, 0 = never cleanly
 * persisted). Initialized to 1 on the first clean restore and incremented on
 * every account switch / incognito entry / logout / session wipe / delete.
 */
export const COOKIE_JAR_EPOCH: string = 'chatgpt.prefs.cookieJar.epoch';

// ==================== Preferences: Blankless session epoch (Iter 39) ====================

/**
 * Per-profile Blankless session epoch (persisted number, base key). The full
 * key is `BLANKLESS_SESSION_EPOCH + '.' + profileId` (see
 * `blanklessSessionEpochKey`). 0 means "first-ever session" and is
 * ineligible; it becomes >= 1 after the first clean ChatGPT page end and is
 * incremented on every privacy/visual transition.
 */
export const BLANKLESS_SESSION_EPOCH: string = 'chatgpt.prefs.blankless.sessionEpoch';

/** Builds the per-profile Blankless epoch key (never a raw URL or secret). */
export function blanklessSessionEpochKey(profileId: string): string {
  return BLANKLESS_SESSION_EPOCH + '.' + profileId;
}

// ==================== AppStorage: startup timeline anchor (Iter 39) ====================

/**
 * `Date.now()` captured at `MyAbilityStage.onCreate()` (AppStorage). The
 * coordinator seeds its monotonic `StartupTimelineTracker` with this anchor so
 * `stageTo*` deltas measure from real AbilityStage entry, not module load.
 */
export const STAGE_STARTED_AT_MS: string = 'chatgpt_stage_started_at_ms';
