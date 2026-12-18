/** DATA_TRANSFER is exclusively for real user-visible transfers with a real
 * progress notification. SDK 26.0.0 has no progress update API, so production
 * callers leave progressNotificationReady false. No idle-proxy heartbeat. */
import { common, wantAgent, WantAgent, Want } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { appLogger } from '../../core/logging/SafeLogger';

export interface KeepResult {
  ok: boolean;
  error?: string;
}

const REQUEST_CODE: number = 0x2001;
/** Match the system task mode before adopting an existing task. */
const DATA_TRANSFER_MODE: string = 'dataTransfer';

export class BackgroundKeeper {
  private static active: boolean = false;
  private static starting: boolean = false;
  private static cachedAgent: WantAgent | null = null;
  /** Continuous task id reported by the system (0 = not yet resolved). */
  private static continuousTaskId: number = 0;
  /** Invalidates delayed system-task lookups after acquire/release/cancel. */
  private static lifecycleEpoch: number = 0;
  /** Guards one-time registration of the system cancel listener. */
  private static cancelListenerBound: boolean = false;
  /** Serializes acquire/release: both await system calls; interleaving would
   *  double-request or miss cancellation. */
  private static pending: Promise<void> = Promise.resolve();

  /**
   * System-initiated cancellation (low speed, no progress, user action, ...).
   * Flip our state immediately so the next acquire() re-requests instead of
   * assuming the task still exists.
   */
  private static readonly onContinuousTaskCancel:
    (info: backgroundTaskManager.ContinuousTaskCancelInfo) => void =
    (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
      if (!BackgroundKeeper.active) {
        if (BackgroundKeeper.starting) { BackgroundKeeper.lifecycleEpoch++; }
        return;
      }
      // Ignore cancellations of other tasks owned by this ability.
      if (BackgroundKeeper.continuousTaskId !== 0
        && info.id !== BackgroundKeeper.continuousTaskId) {
        return;
      }
      BackgroundKeeper.active = false;
      BackgroundKeeper.continuousTaskId = 0;
      BackgroundKeeper.lifecycleEpoch++;
      appLogger.info('BackgroundKeeper', 'continuous task canceled by system, reason='
        + info.reason.toString());
    };

  static isActive(): boolean {
    return BackgroundKeeper.active;
  }

  /** Both conditions must be backed by the actual transfer/Live View owner. */
  static acquire(ctx: common.UIAbilityContext, hasUserVisibleTransfer: boolean = false,
    progressNotificationReady: boolean = false): Promise<KeepResult> {
    if (!hasUserVisibleTransfer || !progressNotificationReady) {
      return BackgroundKeeper.release(ctx).then((): KeepResult => {
        return { ok: false, error: 'real transfer progress notification required' };
      });
    }
    const epoch: number = BackgroundKeeper.lifecycleEpoch;
    return BackgroundKeeper.serialize(() => BackgroundKeeper.acquireInner(ctx, epoch));
  }

  static release(ctx: common.UIAbilityContext): Promise<KeepResult> {
    // Invalidate even before the queued release runs (start may still await IPC).
    BackgroundKeeper.lifecycleEpoch++;
    return BackgroundKeeper.serialize(() => BackgroundKeeper.releaseInner(ctx));
  }

  /** Queue acquire/release so overlapping calls cannot interleave. */
  private static serialize(task: () => Promise<KeepResult>): Promise<KeepResult> {
    const run: Promise<KeepResult> = BackgroundKeeper.pending.then(task, task);
    // The queue tail only cares that the previous op finished, not that it
    // succeeded — otherwise one failure would stall the whole queue.
    BackgroundKeeper.pending = run.then(() => {}, () => {});
    return run;
  }

  private static async acquireInner(ctx: common.UIAbilityContext, epoch: number): Promise<KeepResult> {
    if (epoch !== BackgroundKeeper.lifecycleEpoch) { return { ok: false }; }
    BackgroundKeeper.ensureCancelListener();
    if (BackgroundKeeper.active) {
      return { ok: true };
    }
    try {
      const agent: WantAgent | null = await BackgroundKeeper.buildAgent(ctx);
      if (agent === null) {
        // No tap target available: background keep-alive is best-effort.
        return { ok: false, error: 'want agent unavailable' };
      }
      if (epoch !== BackgroundKeeper.lifecycleEpoch) { return { ok: false }; }
      BackgroundKeeper.starting = true;
      try {
        await backgroundTaskManager.startBackgroundRunning(ctx,
          backgroundTaskManager.BackgroundMode.DATA_TRANSFER, agent);
      } finally {
        BackgroundKeeper.starting = false;
      }
      BackgroundKeeper.active = true;
      if (epoch !== BackgroundKeeper.lifecycleEpoch) {
        await BackgroundKeeper.releaseInner(ctx);
        return { ok: false };
      }
      const acquisitionEpoch: number = BackgroundKeeper.lifecycleEpoch;
      // Resolve our task id so a system cancel of an unrelated task cannot
      // clear our state (and vice versa).
      const task: backgroundTaskManager.ContinuousTaskInfo | null =
        await BackgroundKeeper.findSystemTask(ctx);
      // A cancel event can arrive while task discovery is awaiting the system.
      // Do not resurrect the keeper after that cancellation.
      if (!BackgroundKeeper.active || BackgroundKeeper.lifecycleEpoch !== acquisitionEpoch) {
        return { ok: false, error: 'continuous task canceled during acquisition' };
      }
      BackgroundKeeper.continuousTaskId = task !== null ? task.continuousTaskId : 0;
      appLogger.info('BackgroundKeeper', 'continuous task started');
      return { ok: true };
    } catch (err) {
      // Missing permission / missing backgroundModes / system policy refusal
      // all land here. Non-fatal: background keep-alive is best-effort.
      const text: string = BackgroundKeeper.errText(err);
      // One failure cause is "task already exists" (the process was recycled
      // while a system-side task was still registered). The desired state IS
      // "task exists", so treat it as acquired — authoritative check below.
      const existing: backgroundTaskManager.ContinuousTaskInfo | null =
        await BackgroundKeeper.findSystemTask(ctx);
      if (existing !== null && epoch === BackgroundKeeper.lifecycleEpoch) {
        BackgroundKeeper.active = true;
        BackgroundKeeper.lifecycleEpoch++;
        BackgroundKeeper.continuousTaskId = existing.continuousTaskId;
        appLogger.info('BackgroundKeeper', 'system-side task exists, treating as active');
        return { ok: true };
      }
      appLogger.warn('BackgroundKeeper', 'start failed ' + text);
      return { ok: false, error: text };
    }
  }

  /**
   * Finds OUR continuous task: same UIAbility name, same dataTransfer mode
   * (and the same bundle when the system reports one). Never treats an
   * unrelated continuous task as ours.
   */
  private static async findSystemTask(ctx: common.UIAbilityContext):
    Promise<backgroundTaskManager.ContinuousTaskInfo | null> {
    try {
      const tasks: backgroundTaskManager.ContinuousTaskInfo[] =
        await backgroundTaskManager.getAllContinuousTasks(ctx);
      if (tasks === undefined || tasks === null) {
        return null;
      }
      const abilityName: string = ctx.abilityInfo.name;
      const bundleName: string = ctx.abilityInfo.bundleName;
      for (let i = 0; i < tasks.length; i++) {
        const task: backgroundTaskManager.ContinuousTaskInfo = tasks[i];
        if (task.abilityName !== abilityName) {
          continue;
        }
        if (task.backgroundModes.indexOf(DATA_TRANSFER_MODE) < 0) {
          continue;
        }
        if (task.bundleName !== undefined && task.bundleName.length > 0
          && task.bundleName !== bundleName) {
          continue;
        }
        return task;
      }
      return null;
    } catch (err) {
      return null;
    }
  }

  /** Register the system-cancel listener exactly once per process. */
  private static ensureCancelListener(): void {
    if (BackgroundKeeper.cancelListenerBound) {
      return;
    }
    try {
      backgroundTaskManager.on('continuousTaskCancel',
        BackgroundKeeper.onContinuousTaskCancel);
      BackgroundKeeper.cancelListenerBound = true;
    } catch (err) {
      // Missing permission or unsupported device: state stays best-effort.
    }
  }

  private static async releaseInner(ctx: common.UIAbilityContext): Promise<KeepResult> {
    if (!BackgroundKeeper.active) {
      return { ok: true };
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(ctx);
      BackgroundKeeper.active = false;
      BackgroundKeeper.continuousTaskId = 0;
      BackgroundKeeper.lifecycleEpoch++;
      appLogger.info('BackgroundKeeper', 'continuous task stopped');
      return { ok: true };
    } catch (err) {
      const text: string = BackgroundKeeper.errText(err);
      appLogger.warn('BackgroundKeeper', 'stop failed ' + text);
      return { ok: false, error: text };
    }
  }

  /** Build (and cache) the notification-tap WantAgent back into the app. */
  private static async buildAgent(ctx: common.UIAbilityContext): Promise<WantAgent | null> {
    if (BackgroundKeeper.cachedAgent !== null) {
      return BackgroundKeeper.cachedAgent;
    }
    const want: Want = {
      bundleName: ctx.abilityInfo.bundleName,
      abilityName: ctx.abilityInfo.name
    };
    const info: wantAgent.WantAgentInfo = {
      wants: [want],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: REQUEST_CODE,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    // getWantAgent can reject on unsupported builds / invalid ability info.
    // A missing tap target must not crash the keeper: callers handle null.
    let agent: WantAgent | null = null;
    try {
      agent = await wantAgent.getWantAgent(info);
    } catch (err) {
      BackgroundKeeper.cachedAgent = null;
      return null;
    }
    BackgroundKeeper.cachedAgent = agent;
    return agent;
  }

  private static errText(err: Object | null | undefined): string {
    return err instanceof Error ? err.message : JSON.stringify(err);
  }
}
