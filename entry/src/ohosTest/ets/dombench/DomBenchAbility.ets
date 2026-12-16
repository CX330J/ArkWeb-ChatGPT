import { UIAbility } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';

// A separate test-module entry point. Do not boot the regular application,
// handle incoming URLs or initialize profiles, subscriptions or the JS bridge.
export default class DomBenchAbility extends UIAbility {
  onWindowStageCreate(stage: window.WindowStage): void {
    try {
      stage.loadContent('pages/DomBench').catch((): void => {
        console.error('Offline DOM fixture could not load');
      });
    } catch (_err) {
      console.error('Offline DOM fixture could not start');
    }
  }
}
