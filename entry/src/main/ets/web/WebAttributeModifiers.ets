/**
 * WebAttributeModifiers.ets — device-gated Web attributes.
 *
 * Ported from ArkWeb-Muse `web/WebAttributeModifiers.ets`.
 *
 * These attributes are flagged "unavailable to 2in1" by the static analyzer.
 * Routing them through an `AttributeModifier` keeps the phone/tablet
 * behaviour EXACTLY as before (the attributes are still applied) while the
 * 2in1 path simply never applies them — the platform ignores them there
 * anyway. No warning, no behaviour change on supported devices.
 */
import { deviceInfo, SuppressWarnings, SuppressWarningsType } from '@kit.BasicServicesKit';

/**
 * Applies `metaViewport(true)` on non-2in1 devices.
 *
 * Kept EXPLICIT (rather than relying on the documented default) because the
 * SDK only honours the viewport meta tag when the UA contains `Mobile`;
 * explicitly setting it to true overrides that heuristic. The app's spoofed
 * UA is mobile, but the override makes the layout deterministic.
 */
export class MetaViewportModifier implements AttributeModifier<WebAttribute> {
  @SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
  applyNormalAttribute(instance: WebAttribute): void {
    if (deviceInfo.deviceType !== '2in1') {
      instance.metaViewport(true);
    }
  }
}

/** Applies `enableFullscreenVideoOverlay(true)` on non-2in1 devices only. */
export class FullscreenVideoOverlayModifier implements AttributeModifier<WebAttribute> {
  @SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
  applyNormalAttribute(instance: WebAttribute): void {
    if (deviceInfo.deviceType !== '2in1') {
      instance.enableFullscreenVideoOverlay(true);
    }
  }
}

/** Shared singleton — mirrors the ArkWeb-Muse wiring. */
export const FULLSCREEN_VIDEO_OVERLAY: FullscreenVideoOverlayModifier =
  new FullscreenVideoOverlayModifier();

/**
 * Registers `.onConsole` ONLY when the fluency benchmark is active.
 *
 * Registering `onConsole` at all makes every page console message cross the
 * ArkWeb → ArkTS bridge; the production chat page must not pay that cost.
 * In benchMode the local `chatgpt_fluency_bench.html` emits
 * `CHATGPT_BENCH_RESULT:` / `CHATGPT_BENCH_COORDS:` / `CHATGPT_BENCH_RESET:`
 * lines, which Stage 3 captures from hilog. Returning true marks the line as
 * consumed (no duplicate engine print); every other message keeps the
 * engine default.
 */
export class BenchConsoleModifier implements AttributeModifier<WebAttribute> {
  private readonly enabled: boolean;

  constructor(enabled: boolean) {
    this.enabled = enabled;
  }

  applyNormalAttribute(instance: WebAttribute): void {
    if (!this.enabled) {
      return;
    }
    instance.onConsole((event: OnConsoleEvent): boolean => {
      try {
        const line: string = event.message.getMessage();
        if (line.indexOf('CHATGPT_BENCH_') === 0) {
          console.info(line);
          return true;
        }
      } catch (err) {
        // A malformed console message must never break the page.
      }
      return false;
    });
  }
}
