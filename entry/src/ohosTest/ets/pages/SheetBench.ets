import { uiMaterial } from '@kit.ArkUI';
import { SubscriptionRecord } from '../../../main/ets/contracts/ProxyContracts';
import { SubscriptionSheet } from '../../../main/ets/ui/proxy/SubscriptionSheet';
import { systemToastOptions } from '../../../main/ets/ui/shell/SystemToast';

function sample(id: string, name: string, count: number): SubscriptionRecord {
  return { id: id, name: name, url: '', nodeCount: count, updatedAt: 1,
    updateIntervalHours: 0, active: id === 'one' };
}

@Entry
@Component
struct SheetBench {
  @State private rows: Array<SubscriptionRecord> = [
    sample('one', '短名称', 8), sample('two', '这是一个非常长的订阅名称 · Test 02', 202),
    sample('three', 'Example 03', 999)
  ];
  @State private active: string = 'one';
  @State private poolIds: Array<string> = ['one', 'two'];
  @State private status: string = 'sheet/ready';
  @State private material: string = 'material/unknown';
  @State private narrow: boolean = false;

  aboutToAppear(): void {
    try {
      const info: uiMaterial.MaterialInfo = uiMaterial.getMaterialInfo();
      this.material = 'material/' + Number(uiMaterial.isImmersiveMaterialSupported()).toString() +
        '/' + uiMaterial.getGlobalMaterialLevel().toString() + '/' + info.state.toString() + '/' + info.type.toString();
    } catch (_err) { this.material = 'material/unavailable'; }
  }

  private prompt(): void {
    try {
      const options = systemToastOptions('正在切换网络…', 3000);
      const material: string = options.systemMaterial === undefined ? 'plain' : 'immersive';
      this.getUIContext().getPromptAction().openToast(options).then((): void => {
        this.status = 'sheet/toast/' + material;
      }).catch((): void => { this.status = 'sheet/toast/rejected'; });
    } catch (_err) { this.status = 'sheet/toast/exception'; }
  }

  build() {
    Column() {
      Row({ space: 6 }) {
        Button('320vp').onClick(() => { this.narrow = !this.narrow; })
        Button('Toast').onClick(() => { this.prompt(); })
        Text(this.material).fontSize(11)
      }.width('100%').justifyContent(FlexAlign.Center)
      Text(this.status).fontSize(12)
      Column() {
        SubscriptionSheet({
          subscriptions: this.rows,
          activeSubscriptionId: this.active,
          enabledSubscriptionIds: this.poolIds,
          onActivateSubscription: (id: string): void => {
            this.active = id;
            this.status = 'sheet/active/' + id;
          },
          onToggleSubscriptionEnabled: (id: string, on: boolean): void => {
            this.poolIds = on ? this.poolIds.concat([id]) : this.poolIds.filter((key: string): boolean => key !== id);
            this.status = 'sheet/chain/' + id + '/' + Number(on).toString();
          },
          onRefreshSubscription: (id: string): void => { this.status = 'sheet/refresh/' + id; },
          onDeleteSubscription: (id: string): void => {
            this.rows = this.rows.filter((row: SubscriptionRecord): boolean => row.id !== id);
            this.status = 'sheet/delete/' + id;
          },
          onAddSubscription: async (): Promise<string> => '仅供离线测试',
          onClose: (): void => { this.status = 'sheet/close'; }
        })
      }.width(this.narrow ? 320 : '100%').layoutWeight(1)
    }.width('100%').height('100%').padding({ top: 36 })
  }
}
