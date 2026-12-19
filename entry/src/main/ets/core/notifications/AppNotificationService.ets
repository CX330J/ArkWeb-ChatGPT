/**
 * AppNotificationService.ets — native HarmonyOS notification bridge (Phase A).
 *
 * Responsibilities:
 *  1. Publish structured NotificationPayloads with per-kind SlotType,
 *     per-profile grouping, badge numbers, appMessageId dedup and a fresh
 *     WantAgent (validated URL + profileId + monotonic tap nonce) per
 *     publish, so every tap is distinguishable downstream.
 *  2. Keep the legacy publishNotification(title, text, tag) API working by
 *     delegating into publishPayload().
 *  3. Deferred permission UX: ask at most once (persisted), retry only when
 *     the system dialog was not ready, and guide the user to the system
 *     notification settings after a denial.
 *  4. Clear a profile's notifications / badge when the user returns to the app.
 *
 * API surface verified against the local API 26 SDK d.ts:
 *  - notificationManager.isNotificationEnabled(): Promise<boolean>
 *  - notificationManager.requestEnableNotification(context): Promise<void>
 *  - notificationManager.publish(request): Promise<void>
 *  - notificationManager.cancel(id): Promise<void>
 *  - notificationManager.cancelGroup(groupName): Promise<void>
 *  - notificationManager.setBadgeNumber(badgeNumber): Promise<void>
 *  - notificationManager.openNotificationSettingsWithResult(context) (API 26)
 *  - notificationManager.openNotificationSettings(context) (API 13 fallback)
 *  - NotificationRequest: id, notificationSlotType, content, wantAgent,
 *    groupName, isAlertOnce, badgeNumber, appMessageId
 *  - Want.parameters: Record<string, Object>
 */
import { common, wantAgent, WantAgent, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { notificationManager } from '@kit.NotificationKit';
import { IPreferencesStore } from '../../contracts/CoreContracts';
import {
  FormattedNotificationContent,
  NotificationKind,
  NotificationPayload,
  formatNotificationDisplay,
  nextNotificationNonce,
  notificationGroupName,
  notificationHash,
  notificationIdForPayload,
  notificationIdForSession,
  sanitizeNotificationTargetUrl
} from './NotificationModels';

/** Preference key: the user already answered the system permission dialog. */
const PERMISSION_ASKED_KEY: string = 'notif.permission_asked';
/** Fallback request code when a hash somehow yields 0. */
const WANT_AGENT_REQUEST_CODE: number = 0x3001;
/** First id used for untagged (rolling-counter) legacy notifications. */
const ROLLING_ID_START: number = 1000;
/** Upper bound so ids stay in the positive signed 32-bit range. */
const MAX_NOTIFICATION_ID: number = 2147483647;
/** Bound process-local notification bookkeeping across profiles and sessions. */
const MAX_TRACKED_PROFILES: number = 32;
const MAX_TRACKED_IDS_PER_PROFILE: number = 64;
const MAX_SESSION_IDS: number = 256;
/** System error: the user rejected notification authorization. */
const ERROR_NOTIFICATION_DISABLED: number = 1600004;
/** System error: a notification dialog box is already displayed. */
const ERROR_DIALOG_ALREADY_SHOWN: number = 1600013;

export class AppNotificationService {
  /** In-memory guard so a denial is never re-prompted this session. */
  private permissionPrompted: boolean = false;
  /**
   * Cached native permission state for the synchronous `window.Notification`
   * bridge probe. Optimistic (true) until a check/user answer proves denied,
   * so a transient "UI not ready" failure never flips the page to 'denied'.
   */
  private permissionEnabled: boolean = true;
  private nextRollingId: number = ROLLING_ID_START;
  private readonly trackedIds: Map<string, Array<number>> = new Map<string, Array<number>>();
  /**
   * Published notification id per (profileId, session-or-kind) key.
   * `cancelByTag()` consults this map first so a close() carrying the
   * sessionId cancels the exact published id even when the payload's id was
   * derived from the kind fallback (P2-APP-22).
   */
  private readonly sessionIds: Map<string, number> = new Map<string, number>();

  /** Synchronous snapshot for `ChatGptNotifyBridge.isEnabled()`. */
  isPermissionEnabled(): boolean {
    return this.permissionEnabled;
  }

  /**
   * Deferred permission UX. Returns true when notifications are enabled.
   *
   * Only calls requestEnableNotification() when the user has never answered
   * (persisted `notif.permission_asked`). A denial (1600004) or an already
   * visible dialog (1600013) counts as answered and is persisted; any other
   * failure (UI not loaded yet, service unavailable) is retryable on the next
   * onPageShow().
   */
  async ensurePermissionOnce(context: common.UIAbilityContext,
    prefs: IPreferencesStore | null): Promise<boolean> {
    try {
      if (await notificationManager.isNotificationEnabled()) {
        this.permissionEnabled = true;
        return true;
      }
    } catch (err) {
      return false;
    }
    let asked: boolean = this.permissionPrompted;
    if (!asked && prefs !== null) {
      try {
        asked = prefs.getBoolean(PERMISSION_ASKED_KEY, false);
      } catch (err) {
        asked = false;
      }
    }
    if (asked) {
      // The system says disabled and the user already answered: a real denial.
      this.permissionEnabled = false;
      return false;
    }
    try {
      await notificationManager.requestEnableNotification(context);
      this.permissionPrompted = true;
      await this.persistAsked(prefs);
      const enabled: boolean = await notificationManager.isNotificationEnabled();
      this.permissionEnabled = enabled;
      return enabled;
    } catch (err) {
      const code: number = this.errCode(err);
      const userDecided: boolean = code === ERROR_NOTIFICATION_DISABLED
        || code === ERROR_DIALOG_ALREADY_SHOWN;
      this.permissionPrompted = userDecided;
      if (userDecided) {
        this.permissionEnabled = false;
        await this.persistAsked(prefs);
      }
      return false;
    }
  }

  /** Legacy per-session permission prompt (no persistence). */
  async ensurePermission(context: common.UIAbilityContext): Promise<boolean> {
    return this.ensurePermissionOnce(context, null);
  }

  /**
   * Opens the system notification settings for this app. Prefers the API 26
   * variant that reports the user's final setting; falls back to the API 13
   * variant on devices that do not expose it.
   */
  async openSystemNotificationSettings(context: common.UIAbilityContext): Promise<void> {
    try {
      await notificationManager.openNotificationSettingsWithResult(context);
      return;
    } catch (err) {
      // Fall through to the older API (801 capability-not-supported etc.).
    }
    try {
      await notificationManager.openNotificationSettings(context);
    } catch (err) {
      // Settings UI unavailable — best-effort guidance only.
    }
  }

  /**
   * Publishes a structured payload. Returns false when permission is missing,
   * the publish call fails, or the event carries no information at all (bare
   * brand-only title fallback). Never throws into the UI.
   *
   * Long real previews (or multiline text) are published as
   * NOTIFICATION_CONTENT_LONG_TEXT so the shade renders an expandable,
   * readable body instead of a truncated single line. PRIVACY: title/body are
   * display-only — they are never logged and never enter Want.parameters.
   */
  async publishPayload(context: common.UIAbilityContext,
    payload: NotificationPayload): Promise<boolean> {
    const formatted: FormattedNotificationContent = formatNotificationDisplay(payload);
    if (formatted.suppress) {
      // Empty "ChatGPT" title-only noise must never reach the shade.
      return false;
    }
    const notificationId: number = notificationIdForPayload(payload);
    try {
      const agent: WantAgent = await this.resolveWantAgent(context, payload, notificationId);
      const request: notificationManager.NotificationRequest = {
        id: notificationId,
        notificationSlotType: this.slotTypeForKind(payload.kind),
        content: this.buildNotificationContent(formatted),
        wantAgent: agent,
        groupName: notificationGroupName(payload.profileId),
        isAlertOnce: true,
        // The system accumulates badgeNumber per publish; unread events show
        // their count, every other event still raises the badge by one.
        badgeNumber: payload.unreadCount > 0 ? payload.unreadCount : 1,
        appMessageId: payload.eventId
      };
      await notificationManager.publish(request);
      this.trackId(payload.profileId, notificationId);
      // Map BOTH the published session key (sessionId, else kind) and the raw
      // sessionId (possibly empty) so any close() variant resolves the exact
      // published id instead of hashing a different suffix.
      const suffix: string = payload.sessionId.length > 0 ? payload.sessionId : payload.kind;
      this.rememberSessionId(this.sessionKey(payload.profileId, suffix), notificationId);
      this.rememberSessionId(this.sessionKey(payload.profileId, payload.sessionId), notificationId);
      return true;
    } catch (err) {
      // Missing permission / publish rejection: never propagate to the UI.
      return false;
    }
  }

  /**
   * Legacy API kept intact for existing callers (screening completion etc.).
   * The tag becomes the session key so repeated alerts from the same tag
   * update one notification instead of spamming the shade.
   */
  async publishNotification(context: common.UIAbilityContext, title: string,
    text: string, tag?: string): Promise<boolean> {
    const tagText: string = tag !== undefined ? tag : '';
    const now: number = Date.now();
    const payload: NotificationPayload = {
      eventId: 'legacy:' + tagText + ':' + now.toString() + ':'
        + this.nextRollingId.toString(),
      source: 'local-task',
      profileId: '',
      sessionId: tagText,
      messageId: tagText,
      title: title,
      body: text,
      url: '',
      kind: 'system',
      silent: false,
      unreadCount: 0,
      timestamp: now
    };
    this.nextRollingId = this.nextRollingId >= MAX_NOTIFICATION_ID
      ? ROLLING_ID_START : this.nextRollingId + 1;
    return this.publishPayload(context, payload);
  }

  /**
   * Cancels every notification of a profile (group + individually tracked
   * ids) and resets the app badge. Called when the app returns to the
   * foreground or after a notification click routes the user.
   *
   * P2-21: legacy local-task notifications (`publishNotification()`, e.g.
   * 智能筛查完成) are published with an EMPTY profileId and therefore land in
   * the `chatgpt:default` group, not the active profile's group. They must be
   * cleared here as well or they survive every return to the foreground.
   */
  async clearProfileNotifications(profileId: string): Promise<void> {
    try {
      await notificationManager.cancelGroup(notificationGroupName(profileId));
    } catch (err) {
      // No notifications in the group / permission missing.
    }
    // The untagged legacy group is cleared for EVERY profile clear.
    try {
      await notificationManager.cancelGroup(notificationGroupName(''));
    } catch (err) {
      // No legacy notifications / permission missing.
    }
    await this.cancelTrackedIds(profileId);
    await this.cancelTrackedIds('');
    this.dropSessionKeys(profileId + ':');
    this.dropSessionKeys(':');
    try {
      await notificationManager.setBadgeNumber(0);
    } catch (err) {
      // Badge API unavailable — nothing else to do.
    }
  }

  /** Cancels and forgets every tracked id of one profile bucket. */
  private async cancelTrackedIds(profileId: string): Promise<void> {
    const ids: Array<number> | undefined = this.trackedIds.get(profileId);
    if (ids === undefined) {
      return;
    }
    for (let i = 0; i < ids.length; i++) {
      try {
        await notificationManager.cancel(ids[i]);
      } catch (err) {
        // Already dismissed by the user.
      }
    }
    this.trackedIds.delete(profileId);
  }

  /** Drops every published-id mapping whose key starts with `prefix`. */
  private dropSessionKeys(prefix: string): void {
    const staleKeys: Array<string> = [];
    this.sessionIds.forEach((value: number, key: string): void => {
      if (key.startsWith(prefix)) {
        staleKeys.push(key);
      }
    });
    for (let i = 0; i < staleKeys.length; i++) {
      this.sessionIds.delete(staleKeys[i]);
    }
  }

  /** Cancels the notification a tag maps to (Web Notification close()). */
  async cancelByTag(profileId: string, tag: string): Promise<void> {
    const key: string = this.sessionKey(profileId, tag);
    const mapped: number | undefined = this.sessionIds.get(key);
    const id: number = mapped !== undefined ? mapped : notificationIdForSession(profileId, tag);
    try {
      await notificationManager.cancel(id);
    } catch (err) {
      // Already dismissed / no such notification.
    }
    this.sessionIds.delete(key);
    const ids: Array<number> | undefined = this.trackedIds.get(profileId);
    if (ids !== undefined) {
      const index: number = ids.indexOf(id);
      if (index >= 0) {
        ids.splice(index, 1);
      }
    }
  }

  // --------------------------------------------------------------------------
  // internals
  // --------------------------------------------------------------------------

  private async persistAsked(prefs: IPreferencesStore | null): Promise<void> {
    if (prefs === null) {
      return;
    }
    try {
      await prefs.putBoolean(PERMISSION_ASKED_KEY, true);
    } catch (err) {
      // Persistence is best-effort; the in-memory flag still prevents nagging.
    }
  }

  private slotTypeForKind(kind: NotificationKind): notificationManager.SlotType {
    if (kind === 'chat' || kind === 'approval') {
      return notificationManager.SlotType.SOCIAL_COMMUNICATION;
    }
    if (kind === 'task') {
      return notificationManager.SlotType.SERVICE_INFORMATION;
    }
    return notificationManager.SlotType.CONTENT_INFORMATION;
  }

  /**
   * Maps the formatted projection onto the exact API 26 content shapes.
   * Long previews use NOTIFICATION_CONTENT_LONG_TEXT (expandable in the
   * shade); short ones stay a compact BASIC_TEXT row.
   */
  private buildNotificationContent(
    formatted: FormattedNotificationContent): notificationManager.NotificationContent {
    if (formatted.useLongText) {
      const longContent: notificationManager.NotificationLongTextContent = {
        title: formatted.title,
        text: formatted.text,
        additionalText: formatted.additionalText,
        longText: formatted.longText,
        briefText: formatted.briefText,
        expandedTitle: formatted.expandedTitle
      };
      const longContentWrapper: notificationManager.NotificationContent = {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_LONG_TEXT,
        longText: longContent
      };
      return longContentWrapper;
    }
    const basicContent: notificationManager.NotificationBasicContent = {
      title: formatted.title,
      text: formatted.text,
      additionalText: formatted.additionalText
    };
    const basicContentWrapper: notificationManager.NotificationContent = {
      notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
      normal: basicContent
    };
    return basicContentWrapper;
  }

  /**
   * Builds a FRESH WantAgent per publish with validated `chatgpt.*` routing
   * parameters consumed by EntryAbility.
   *
   * Deliberately not cached: a cached agent would freeze the first tap's
   * nonce, so a later notification to the same (profileId, sessionId, url)
   * would serialize an identical route and be swallowed by
   * EntryAbility.onNewWant's unchanged-route guard. The notification itself
   * still collapses by id/appMessageId, so the extra getWantAgent() call
   * costs nothing user-visible.
   */
  private async resolveWantAgent(context: common.UIAbilityContext,
    payload: NotificationPayload, notificationId: number): Promise<WantAgent> {
    // Never trust the caller: re-validate the target and keep only safe
    // routing ids/hash (OAuth codes, tokens and userinfo are stripped).
    const safeUrl: string = sanitizeNotificationTargetUrl(payload.url);
    const key: string = payload.profileId + '|' + payload.sessionId + '|' + safeUrl;
    const parameters: Record<string, Object> = {
      'chatgpt.profileId': payload.profileId,
      'chatgpt.sessionId': payload.sessionId,
      'chatgpt.url': safeUrl,
      'chatgpt.notificationId': notificationId,
      'chatgpt.action': 'open',
      // Monotonic per publish: every tap produces a distinct route payload.
      'chatgpt.nonce': nextNotificationNonce()
    };
    const want: Want = {
      bundleName: context.abilityInfo.bundleName,
      abilityName: context.abilityInfo.name,
      parameters: parameters
    };
    const info: wantAgent.WantAgentInfo = {
      wants: [want],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: this.requestCodeFor(key),
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    let agent: WantAgent;
    try {
      agent = await wantAgent.getWantAgent(info);
    } catch (err) {
      // Rethrow unchanged: publishPayload() owns the user-facing fallback
      // and there is no agent cache to poison.
      throw err as Error;
    }
    return agent;
  }

  /** Stable positive request code per routing key. */
  private requestCodeFor(key: string): number {
    const hash: number = notificationHash(key);
    return hash > 0 ? hash : WANT_AGENT_REQUEST_CODE;
  }

  /** Key for the published-id map: profile + session-or-kind. */
  private sessionKey(profileId: string, sessionOrKind: string): string {
    return profileId + ':' + sessionOrKind;
  }

  /** Inserts a session mapping in FIFO order while keeping the cache bounded. */
  private rememberSessionId(key: string, id: number): void {
    if (!this.sessionIds.has(key) && this.sessionIds.size >= MAX_SESSION_IDS) {
      const oldestKey: string | undefined = this.sessionIds.keys().next().value;
      if (oldestKey !== undefined) {
        this.sessionIds.delete(oldestKey);
      }
    }
    this.sessionIds.set(key, id);
  }

  private trackId(profileId: string, id: number): void {
    let ids: Array<number> | undefined = this.trackedIds.get(profileId);
    if (ids === undefined) {
      if (this.trackedIds.size >= MAX_TRACKED_PROFILES) {
        const oldestProfileId: string | undefined = this.trackedIds.keys().next().value;
        if (oldestProfileId !== undefined) {
          this.trackedIds.delete(oldestProfileId);
        }
      }
      ids = [];
      this.trackedIds.set(profileId, ids);
    }
    if (ids.indexOf(id) < 0) {
      if (ids.length >= MAX_TRACKED_IDS_PER_PROFILE) {
        ids.shift();
      }
      ids.push(id);
    }
  }

  private errCode(err: Object | null | undefined): number {
    if (err === null || err === undefined) {
      return 0;
    }
    const business: BusinessError = err as BusinessError;
    return typeof business.code === 'number' ? business.code : 0;
  }
}
