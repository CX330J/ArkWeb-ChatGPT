import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { monotonicNowMs } from '../core/performance/Wave3Telemetry';

/** Owned exclusively by UIAbility.onBackground/onForeground. No renewals. */
export class TransientTailTask {
  private epoch: number = 0;
  private requestId: number = -1;
  private timer: number = -1;

  cancel(): void {
    this.epoch++;
    if (this.timer >= 0) { clearTimeout(this.timer); this.timer = -1; }
    const id: number = this.requestId;
    this.requestId = -1;
    if (id >= 0) {
      try { backgroundTaskManager.cancelSuspendDelay(id); } catch (_) { /* Best effort. */ }
    }
  }

  async onBackground(hasWork: () => boolean): Promise<void> {
    this.cancel();
    const epoch: number = this.epoch;
    try {
      if (!hasWork()) { return; }
      const quota: backgroundTaskManager.TransientTaskInfo = await backgroundTaskManager.getTransientTaskInfo();
      if (epoch !== this.epoch || !hasWork() || !Number.isFinite(quota.remainingQuota) || quota.remainingQuota <= 0 || quota.transientTasks.length > 0) { return; }
      const startedAt: number = monotonicNowMs();
      const task: backgroundTaskManager.DelaySuspendInfo = backgroundTaskManager.requestSuspendDelay(
        'Finish active network handoff', (): void => { if (epoch === this.epoch) { this.cancel(); } });
      if (epoch !== this.epoch) {
        backgroundTaskManager.cancelSuspendDelay(task.requestId);
        return;
      }
      this.requestId = task.requestId;
      if (!Number.isFinite(task.actualDelayTime) || task.actualDelayTime <= 0 || !hasWork()) {
        this.cancel(); return;
      }
      const cap: number = Math.max(0, Math.min(30000, task.actualDelayTime, quota.remainingQuota));
      this.timer = setTimeout((): void => { if (epoch === this.epoch) { this.cancel(); } }, cap);
      const remaining: number = await backgroundTaskManager.getRemainingDelayTime(task.requestId);
      if (epoch !== this.epoch) { return; }
      if (!hasWork() || !Number.isFinite(remaining) || remaining <= 0) { this.cancel(); return; }
      clearTimeout(this.timer);
      this.timer = setTimeout((): void => { if (epoch === this.epoch) { this.cancel(); } },
        Math.max(0, Math.min(remaining, cap - (monotonicNowMs() - startedAt))));
    } catch (_) {
      if (epoch === this.epoch) { this.cancel(); }
    }
  }
}
