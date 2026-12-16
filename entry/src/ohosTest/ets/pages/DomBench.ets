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
  @State private ready: boolean = false;
  private generation: number = 0;

  private loadFixture(): void {
    this.generation++;
    this.ready = false;
    this.header = 'qa/loading';
    this.diagnostics = 'diag/0/0/0/0/0/0';
    this.taps = 'tap/0/0/0/0';
    this.scrolling = 'scroll/0/0/0/0/0';
    try {
      const html: string = buildDomFixture(this.fixed, this.nested, this.generation);
      this.controller.loadData(encodeURIComponent(html), 'text/html', 'UTF-8');
    } catch (_err) {
      this.header = 'qa/load-error';
    }
  }

  private readMetrics(title: string): void {
    // Ignore automatic data: URL titles, stale frames and any non-metric input.
    if (title.length > 240 ||
      !/^\d+\|qa\/(fixed|base)\/(nested|flat)\/(ready|running|done|error)(\/\d+){4}\|tap(\/\d+){4}\|scroll(\/\d+){5}\|diag(\/\d+){6}$/.test(title)) {
      return;
    }
    const rows: Array<string> = title.split('|');
    if (Number(rows[0]) !== this.generation) { return; }
    this.header = rows[1];
    this.taps = rows[2];
    this.scrolling = rows[3];
    this.diagnostics = rows[4];
    this.ready = this.header.includes('/ready/') || this.header.includes('/done/');
  }

  private runBatch(): void {
    if (!this.ready) { return; }
    this.ready = false;
    const generation: number = this.generation;
    try {
      this.controller.runJavaScript('window.runDomBatch()').catch((): void => {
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
          .onClick((): void => { this.runBatch(); })
      }.height(48)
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
