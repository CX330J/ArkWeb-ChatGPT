import { systemDateTime } from '@kit.BasicServicesKit';
import { appLogger } from '../logging/SafeLogger';

export function monotonicNowMs(): number {
  try { return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP); } catch (_) { return 0; }
}

/** Fixed numeric schema only; no URLs, account identifiers or user content. */
export class Wave3Telemetry {
  private static resumeAt: number = -1;
  private static networkAt: number = -1;
  private static gateAt: number = -1;
  private static renderExits: number = 0;

  static resume(): void {
    Wave3Telemetry.resumeAt = monotonicNowMs();
  }

  static networkChange(): void {
    Wave3Telemetry.networkAt = monotonicNowMs();
    Wave3Telemetry.gateAt = -1;
  }

  static gateOpened(): void {
    const now: number = monotonicNowMs();
    Wave3Telemetry.gateAt = now;
    if (Wave3Telemetry.resumeAt >= 0) {
      Wave3Telemetry.phase(1, now - Wave3Telemetry.resumeAt);
      Wave3Telemetry.resumeAt = -1;
    }
    if (Wave3Telemetry.networkAt >= 0) {
      Wave3Telemetry.phase(5, now - Wave3Telemetry.networkAt);
      Wave3Telemetry.networkAt = -1;
    }
  }

  static gateReadyOnResume(): void {
    // A synchronous gate transition may already have consumed this resume.
    if (Wave3Telemetry.resumeAt >= 0) { Wave3Telemetry.gateOpened(); }
  }

  static renderExited(): void {
    Wave3Telemetry.renderExits++;
    Wave3Telemetry.phase(7, Wave3Telemetry.renderExits);
  }

  static meaningfulPaint(): void {
    Wave3Telemetry.phase(8, monotonicNowMs());
  }

  static nativeFrame(): void {
    if (Wave3Telemetry.gateAt >= 0) {
      // A native frame callback is a proxy. RenderService Present needs device trace.
      Wave3Telemetry.phase(6, monotonicNowMs() - Wave3Telemetry.gateAt);
      Wave3Telemetry.gateAt = -1;
    }
  }

  /** 1 resumeToGateMs; 2 coreLoadMs; 3 kernelStartMs; 4 hotReloadMs;
   * 5 netChangeToGateOpenMs; 6 gateOpenToPresentMs (native-frame proxy);
   * 7 renderExitCount; 8 FMP monotonic time; 9 inactiveToActiveMs. */
  static phase(phase: number, value: number): void {
    if (!Number.isFinite(value) || value < 0) { return; }
    appLogger.info('Wave3', 'phase=' + phase.toString() + ' value=' + Math.round(value).toString());
  }
}
