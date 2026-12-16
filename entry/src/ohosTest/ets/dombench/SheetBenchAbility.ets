import { UIAbility } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';

/** Isolated test feature only. No service coordinator or real subscriptions. */
export default class SheetBenchAbility extends UIAbility {
  onWindowStageCreate(stage: window.WindowStage): void {
    try {
      stage.loadContent('pages/SheetBench').catch((): void => {
        console.error('Subscription fixture could not load');
      });
    } catch (_err) {
      console.error('Subscription fixture could not start');
    }
  }
}
