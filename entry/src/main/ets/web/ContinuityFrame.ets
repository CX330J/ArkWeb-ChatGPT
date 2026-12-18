import { FrameCallback } from '@kit.ArkUI';

/** One native frame boundary after the Web meaningful-paint notification. */
export class ContinuityFrame extends FrameCallback {
  private readonly complete: () => void;
  constructor(complete: () => void) { super(); this.complete = complete; }
  onFrame(frameTimeInNano: number): void { this.complete(); }
}
