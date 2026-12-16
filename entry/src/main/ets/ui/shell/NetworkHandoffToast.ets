import { systemToastOptions } from './SystemToast';
import { PromptAction, UIContext } from '@kit.ArkUI';

/** One native, app-scoped toast per transition, independent of Web host count. */
export class NetworkHandoffToast {
  private visible: boolean = false;
  private wasReady: boolean = false;
  private switching: boolean = false;
  private ticket: number = 0;
  private prompt: PromptAction | null = null;
  private toastId: number = -1;

  setVisible(value: boolean): void {
    this.visible = value;
    if (!value) { this.dismiss(); }
  }

  update(context: UIContext, ready: boolean, pending: boolean, error: boolean): void {
    if (!pending || ready || error) {
      if (ready) { this.wasReady = true; }
      if (this.switching) {
        this.switching = false;
        this.dismiss();
      }
      return;
    }
    if (this.switching) { return; }
    this.switching = true;
    // Initial boot has its own recovery UI. A background transition must
    // never queue a notification for the next time the page is shown.
    if (!this.visible || !this.wasReady) { return; }
    const ticket: number = ++this.ticket;
    try {
      const prompt: PromptAction = context.getPromptAction();
      // Leave position, shape, theme, animation and keyboard avoidance to ArkUI.
      prompt.openToast(systemToastOptions('正在切换网络…', 3000)).then((id: number): void => {
        if (ticket !== this.ticket || !this.visible || !this.switching) {
          if (this.toastId !== id || this.prompt !== prompt) { this.close(prompt, id); }
          return;
        }
        this.prompt = prompt;
        this.toastId = id;
      }).catch((): void => {});
    } catch (_err) {
      // A disappearing UI context must not interrupt the network policy.
    }
  }

  dispose(): void {
    this.visible = false;
    this.wasReady = false;
    this.switching = false;
    this.dismiss();
  }

  private dismiss(): void {
    this.ticket++;
    const prompt: PromptAction | null = this.prompt;
    const id: number = this.toastId;
    this.prompt = null;
    this.toastId = -1;
    if (prompt !== null && id >= 0) { this.close(prompt, id); }
  }

  private close(prompt: PromptAction, id: number): void {
    try { prompt.closeToast(id); } catch (_err) { /* Already timed out or detached. */ }
  }
}
