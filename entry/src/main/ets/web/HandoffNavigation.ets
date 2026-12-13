// One local generation per dispatched document. Never put a navigation tag on the wire.
export class HandoffNavigation {
  private target: string = '';
  private epoch: number = -1;
  private previous: string = '';
  private pendingBegin: boolean = false;
  private presented: boolean = false;
  private serial: number = 0;
  private refs: WeakMap<Object, number> = new WeakMap<Object, number>();
  private method: string = 'GET';
  hasContent: boolean = false;

  private documentUrl(url: string): string {
    if (!url.startsWith('https://') && !url.startsWith('http://')) { return ''; }
    const fragment: number = url.indexOf('#');
    const clean: string = fragment < 0 ? url : url.substring(0, fragment);
    return clean.indexOf('/', clean.indexOf('://') + 3) < 0 ? clean + '/' : clean;
  }

  request(url: string, epoch: number, request?: WebResourceRequest): void {
    if (request !== undefined) {
      const seen: number | undefined = this.refs.get(request);
      if (seen !== undefined && seen !== this.serial) { return; }
    }
    if (!this.matches(url) || this.epoch !== epoch || this.presented) {
      this.serial++;
      this.pendingBegin = this.previous.length > 0 && this.previous === this.documentUrl(url);
      this.presented = false;
      this.method = 'GET';
    }
    this.target = url;
    this.epoch = epoch;
    if (request !== undefined) {
      this.refs.set(request, this.serial);
      try { this.method = request.getRequestMethod().toUpperCase(); } catch (err) { this.method = ''; }
    }
  }

  requestedUrl(): string { return this.target; }
  revision(): number { return this.serial; }
  canReplay(): boolean { return this.method === 'GET' && this.documentUrl(this.target).length > 0; }

  matches(url: string): boolean {
    const target: string = this.documentUrl(this.target);
    return target.length > 0 && this.documentUrl(url) === target;
  }

  begin(url: string, epoch: number): void {
    if (this.matches(url) && this.epoch === epoch) { this.pendingBegin = false; }
  }

  present(url: string): void {
    if (this.matches(url) && !this.pendingBegin) {
      this.hasContent = true;
      this.presented = true;
    }
  }

  acceptsError(url: string, epoch: number, request?: WebResourceRequest): boolean {
    const serial: number | undefined = request === undefined ? undefined : this.refs.get(request);
    return (serial === undefined || serial === this.serial) && !this.presented && !this.pendingBegin &&
      this.epoch === epoch && this.matches(url);
  }

  clear(): void {
    if (this.target.length > 0) { this.previous = this.documentUrl(this.target); }
    this.serial++;
    this.target = '';
    this.epoch = -1;
    this.hasContent = false;
    this.presented = false;
    this.pendingBegin = false;
    this.method = 'GET';
  }
}
