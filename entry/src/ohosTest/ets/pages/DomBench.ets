import { webview } from '@kit.ArkWeb';
import { buildDomFixture } from '../dombench/DomFixture';

@Entry
@Component
struct DomBench {
  private controller: webview.WebviewController = new webview.WebviewController();
  @State private nested: boolean = true;
  @State private fixed: boolean = true;
  @State private header: string = 'qa/loading';
  @State private taps: string = 'tap/0/0/0/0';
  @State private scrolling: string = 'scroll/0/0/0/0/0';
  @State private diagnostics: string = 'diag/0/0/0/0/0/0';
  @State private phases: string = 'input/0/0/0/0/0/0/0';
  @State private trial: number = 0;
  @State private interaction: string = 'trial/0/0/0/0/0';
  @State private paintOnly: boolean = false;
  @State private ready: boolean = false;
  private generation: number = 0;

  private loadFixture(): void {
    this.generation++;
    this.ready = false;
    this.header = 'qa/loading';
    this.phases = 'input/0/0/0/0/0/0/0';
    this.interaction = 'trial/' + this.trial.toString() + '/0/0/0/0';
    this.diagnostics = 'diag/0/0/0/0/0/0';
    this.taps = 'tap/0/0/0/0';
    this.scrolling = 'scroll/0/0/0/0/0';
    try {
      const html: string = buildDomFixture(this.fixed, this.nested, this.generation, this.paintOnly, this.trial);
      this.controller.loadData(encodeURIComponent(html), 'text/html', 'UTF-8');
    } catch (_err) {
      this.header = 'qa/load-error';
    }
  }

  private readMetrics(title: string): void {
    // Ignore automatic data: URL titles, stale frames and any non-metric input.
    if (title.length > 240 ||
      !/^\d+\|qa\/(fixed|base)\/(nested|flat)\/(ready|running|done|error)(\/\d+){4}\|tap(\/\d+){4}\|scroll(\/\d+){5}\|diag(\/\d+){6}\|input\/[012]\/[01]\/[01](\/\d+){4}\|trial\/[0-7]\/[01]\/[01](\/\d+){2}$/.test(title)) {
      return;
    }
    const rows: Array<string> = title.split('|');
    if (Number(rows[0]) !== this.generation || Number(rows[6].split('/')[1]) !== this.trial) { return; }
    this.header = rows[1];
    this.taps = rows[2];
    this.scrolling = rows[3];
    this.diagnostics = rows[4];
    this.phases = rows[5];
    this.interaction = rows[6];
    this.ready = this.header.includes('/ready/') || this.header.includes('/done/');
  }

  private runAction(batch: boolean): void {
    if (!this.ready) { return; }
    this.ready = false;
    const generation: number = this.generation;
    try {
      this.controller.runJavaScript(batch ? 'window.runDomBatch()' : 'window.runDomSingle()').catch((): void => {
        if (generation === this.generation) { this.header = 'qa/run-error'; }
      });
    } catch (_err) {
      this.header = 'qa/run-error';
    }
  }

  build() {
    Column({ space: 3 }) {
      Text(this.header).fontSize(12).maxLines(1).id('dom-summary')
      Text(this.taps).fontSize(13).maxLines(1).id('dom-taps')
      Text(this.scrolling).fontSize(13).maxLines(1).id('dom-scroll')
      Text(this.diagnostics).fontSize(12).maxLines(1).id('dom-diagnostics')
      Row({ space: 7 }) {
        Button(this.nested ? 'Flat' : 'Nested').fontSize(14).height(40)
          .onClick((): void => {
            this.nested = !this.nested;
            this.loadFixture();
          })
        Button(this.fixed ? 'Baseline' : 'Fixed').fontSize(14).height(40)
          .onClick((): void => {
            this.fixed = !this.fixed;
            this.loadFixture();
          })
        Button('Run 8').fontSize(14).height(40).enabled(this.ready)
          .onClick((): void => { this.runAction(true); })
      }.height(48)
      Row({ space: 5 }) {
        Text(this.phases).fontSize(11).maxLines(1).layoutWeight(1).id('dom-phases')
        Button(this.paintOnly ? 'Width' : 'Paint').fontSize(12).height(32)
          .onClick((): void => {
            this.paintOnly = !this.paintOnly;
            this.loadFixture();
          })
        Button('Run 1').fontSize(12).height(32).enabled(this.ready)
          .onClick((): void => { this.runAction(false); })
      }.width('100%').padding({ left: 6, right: 6 })
      Row({ space: 5 }) {
        Text(this.interaction).fontSize(12).maxLines(1).layoutWeight(1).id('dom-trial')
        Button('Next case').fontSize(12).height(32).onClick((): void => {
          this.trial = (this.trial + 1) % 8;
          this.loadFixture();
        })
        Button('Reload').fontSize(12).height(32).onClick((): void => { this.loadFixture(); })
      }.width('100%').padding({ left: 6, right: 6 })
      Web({ src: '', controller: this.controller, incognitoMode: true, renderMode: RenderMode.ASYNC_RENDER })
        .width('100%').layoutWeight(1)
        .javaScriptAccess(true)
        .domStorageAccess(false)
        .fileAccess(false)
        .blockNetwork(true)
        .onControllerAttached((): void => { this.loadFixture(); })
        .onTitleReceive((event: OnTitleReceiveEvent): void => { this.readMetrics(event.title); })
    }.padding({ top: 6 }).width('100%').height('100%')
  }
}
