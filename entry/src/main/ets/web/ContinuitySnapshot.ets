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

  cancelCapture(): void {
    this.generation++;
    this.capturing = false;
  }

  invalidate(): void {
    this.generation++;
    this.capturing = false;
    try { AppStorage.setOrCreate(CONTINUITY_SNAPSHOT_REVISION_KEY, this.generation); } catch (_) {}
    this.clearPixels();
  }

  private clearPixels(): void {
    const old: image.PixelMap | undefined = this.pixels;
    this.pixels = undefined;
    this.profileId = '';
    this.routeEpoch = -1;
    this.capturedAt = -1;
    if (old !== undefined) {
      void old.release().catch(() => {});
    }
  }

  memoryPressure(low: boolean): void {
    // SDK memory levels have no NORMAL event. Lesser pressure is not recovery.
    if (low) { this.pressureBlocked = true; this.invalidate(); }
  }

  matching(profileId: string, routeEpoch: number, now: number): image.PixelMap | undefined {
    if (this.profileId !== profileId || this.routeEpoch !== routeEpoch ||
      now - this.capturedAt > 120000 || now < this.capturedAt) {
      this.clearPixels();
      return undefined;
    }
    return this.pixels;
  }

  async capture(profileId: string, routeEpoch: number, incognito: boolean,
    now: number, get: () => Promise<image.PixelMap>, stillValid: () => boolean): Promise<boolean> {
    if (incognito || this.pressureBlocked || this.capturing) { return false; }
    this.capturing = true;
    const generation: number = this.generation;
    let pixels: image.PixelMap | undefined = undefined;
    try {
      if (!stillValid()) { return false; }
      pixels = await get();
      if (generation !== this.generation || this.pressureBlocked || !stillValid()) {
        return false;
      }
      this.invalidate();
      this.pixels = pixels;
      this.profileId = profileId;
      this.routeEpoch = routeEpoch;
      this.capturedAt = now;
      pixels = undefined;
      return true;
    } catch (_) {
      // Web surfaces can be unsupported; the themed native skeleton is sufficient.
      return false;
    } finally {
      if (pixels !== undefined) { void pixels.release().catch(() => {}); }
      if (generation === this.generation) { this.capturing = false; }
    }
  }
}

export const continuitySnapshot: ContinuitySnapshot = new ContinuitySnapshot();
