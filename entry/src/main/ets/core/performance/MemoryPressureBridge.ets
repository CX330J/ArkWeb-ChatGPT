/**
 * Lightweight module-level bridge for AbilityStage/UIAbility memory callbacks.
 *
 * AbilityStage is loaded before the UIAbility. Keeping this bridge separate
 * avoids importing the large AppCoordinator into the stage's startup path.
 * The process-wide policy also coalesces duplicate callbacks from both
 * lifecycle owners while no coordinator is registered.
 */

import { AbilityConstant } from '@kit.AbilityKit';
import { appLogger } from '../logging/SafeLogger';
import { MemoryPressurePolicy, MemoryTrimPlan } from './MemoryPressurePolicy';
import { resetDocumentStartScriptCache } from '../../fingerprint/DocumentStartScriptCache';
import { resetFingerprintScriptCache } from '../../fingerprint/FingerprintScriptBuilder';
import { WebMemoryTrimSink } from '../../web/WebMemoryTrim';

export class MemoryPressureBridge {
  private static sink: ((level: AbilityConstant.MemoryLevel) => void) | null = null;
  private static readonly fallbackPolicy: MemoryPressurePolicy = new MemoryPressurePolicy();

  static attach(sink: (level: AbilityConstant.MemoryLevel) => void): void {
    MemoryPressureBridge.sink = sink;
  }

  static detach(sink: (level: AbilityConstant.MemoryLevel) => void): void {
    if (MemoryPressureBridge.sink === sink) {
      MemoryPressureBridge.sink = null;
    }
  }

  static dispatch(level: AbilityConstant.MemoryLevel): void {
    const sink: ((level: AbilityConstant.MemoryLevel) => void) | null = MemoryPressureBridge.sink;
    if (sink !== null) {
      try {
        sink(level);
      } catch (err) {
        appLogger.warn('MemoryPressureBridge', 'memory-level handler failed');
      }
      return;
    }

    const plan: MemoryTrimPlan | null = MemoryPressureBridge.fallbackPolicy.evaluate(level, Date.now());
    if (plan === null) {
      return;
    }
    if (plan.trimUiCaches) {
      resetDocumentStartScriptCache();
    }
    if (plan.trimFingerprintCache) {
      resetFingerprintScriptCache();
    }
    if (plan.trimWebBackForwardCache || plan.purgeInactiveWebCaches) {
      WebMemoryTrimSink.apply(plan);
    }
  }
}
