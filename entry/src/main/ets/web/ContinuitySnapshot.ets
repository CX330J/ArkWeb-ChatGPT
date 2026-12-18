import { CONTINUITY_SNAPSHOT_REVISION_KEY } from '../core/constants/StorageKeys';
import { image } from '@kit.ImageKit';

/** Single in-memory PixelMap, never encoded, serialized or written to disk. */
export class ContinuitySnapshot {
  private pixels: image.PixelMap | undefined = undefined;
  private profileId: string = '';
  private routeEpoch: number = -1;
  private capturedAt: number = -1;
  private generation: number = 0;
  private capturing: boolean = false;
  private pressureBlocked: boolean = false;

  cancelCapture(): void { this.generation++; }

  invalidate(): void {
    this.generation++;
    try { AppStorage.setOrCreate(CONTINUITY_SNAPSHOT_REVISION_KEY, this.generation); } catch (_) {}
    const old: image.PixelMap | undefined = this.pixels;
    this.pixels = undefined;
    this.profileId = '';
    this.routeEpoch = -1;
    this.capturedAt = -1;
    if (old !== undefined) {
      try { old.release(); } catch (_) { /* Already released by the engine. */ }
    }
  }

  memoryPressure(low: boolean): void {
    this.pressureBlocked = low;
    if (low) { this.invalidate(); }
  }

  matching(profileId: string, routeEpoch: number, now: number): image.PixelMap | undefined {
    if (this.profileId !== profileId || this.routeEpoch !== routeEpoch ||
      now - this.capturedAt > 120000 || now < this.capturedAt) {
      this.invalidate();
      return undefined;
    }
    return this.pixels;
  }

  async capture(profileId: string, routeEpoch: number, incognito: boolean,
    now: number, get: () => Promise<image.PixelMap>, stillValid: () => boolean): Promise<void> {
    if (incognito || this.pressureBlocked || this.capturing || !stillValid()) { return; }
    this.capturing = true;
    const generation: number = this.generation;
    try {
      const pixels: image.PixelMap = await get();
      if (generation !== this.generation || this.pressureBlocked || !stillValid()) {
        pixels.release();
        return;
      }
      this.invalidate();
      this.pixels = pixels;
      this.profileId = profileId;
      this.routeEpoch = routeEpoch;
      this.capturedAt = now;
    } catch (_) {
      // Web surfaces can be unsupported; the themed native skeleton is sufficient.
    } finally {
      this.capturing = false;
    }
  }
}

export const continuitySnapshot: ContinuitySnapshot = new ContinuitySnapshot();
