@Component
export struct StartupLoadingView {
  @Prop dark: boolean = false;
  @Prop connecting: boolean = false;
  @Prop topInset: number = 0;
  @Prop failed: boolean = false;
  @Prop retryLoadsHome: boolean = false;
  onSettings?: () => void;
  onRetry?: () => void;

  build() {
    Column({ space: 12 }) {
      if (!this.failed) {
        LoadingProgress()
          .width(40).height(40)
          .color(this.dark ? '#9DB8FF' : '#2A54C7')
          .accessibilityText(this.connecting ? '正在连接代理' : '正在加载网页')
      }
      Text(this.failed ? '网页加载失败' : (this.connecting ? '正在连接代理…' : '正在加载网页…'))
        .fontSize(15).fontWeight(FontWeight.Medium)
        .fontColor(this.dark ? '#E5E5E5' : '#182431')
        .textAlign(TextAlign.Center)
      if (this.failed) {
        Button(this.retryLoadsHome ? '返回首页' : '重新加载').height(40).fontSize(14).fontColor('#FFFFFF')
          .backgroundColor('#2A54C7').onClick((): void => { this.onRetry?.(); })
      } else if (this.connecting && this.onSettings !== undefined) {
        Button('代理设置').height(38).fontSize(14)
          .fontColor(this.dark ? '#9DB8FF' : '#2A54C7')
          .backgroundColor(this.dark ? '#1F2A44' : '#EEF3FF')
          .onClick((): void => { this.onSettings?.(); })
      }
    }
    .width('100%').height('100%')
    .padding({ top: this.topInset, left: 24, right: 24 })
    .justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
    .backgroundColor(this.dark ? '#111317' : '#FFFFFF')
  }
}
