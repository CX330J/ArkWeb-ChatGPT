import { window } from '@kit.ArkUI';

/** One system-bar IPC at a time; newer intent always runs after older intent. */
export class SystemBarStyleQueue {
  private epoch: number = 0;
  private writing: boolean = false;
  private target: window.Window | null = null;
  private dark: boolean = false;
  private appliedTarget: window.Window | null = null;
  private appliedDark: boolean | undefined = undefined;

  request(target: window.Window, dark: boolean): void {
    if (this.target === target && this.dark === dark &&
      (this.writing || (this.appliedTarget === target && this.appliedDark === dark))) {
      return;
    }
    this.target = target;
    this.dark = dark;
    this.epoch++;
    this.drain();
  }

  invalidate(): void {
    this.epoch++;
    this.target = null;
    this.appliedTarget = null;
    this.appliedDark = undefined;
  }

  private async drain(): Promise<void> {
    if (this.writing) { return; }
    this.writing = true;
    try {
      while (this.target !== null) {
        const target: window.Window = this.target;
        const dark: boolean = this.dark;
        const epoch: number = this.epoch;
        const properties: window.SystemBarProperties = {
          statusBarColor: '#00000000',
          navigationBarColor: '#00000000',
          statusBarContentColor: dark ? '#FFFFFF' : '#000000'
        };
        try {
          await target.setWindowSystemBarProperties(properties);
          if (epoch === this.epoch && target === this.target) {
            this.appliedTarget = target;
            this.appliedDark = dark;
          }
        } catch (_) {
          // Unsupported/destroyed windows retry on the next real chrome event.
          this.appliedTarget = null;
        }
        if (epoch === this.epoch) { break; }
      }
    } finally {
      this.writing = false;
    }
  }
}

export function resolveChromeDark(webDark: boolean, nativeCover: boolean, systemDark: boolean): boolean {
  return nativeCover ? systemDark : webDark;
}
