// One local generation per dispatched document. Never put a navigation tag on the wire.
const HANDOFF_MAX_HOST_LENGTH: number = 253;

/** Strict epoch validation: finite, safe, non-negative integer only. */
function isValidHandoffEpoch(epoch: number): boolean {
  return typeof epoch === 'number' && Number.isFinite(epoch)
    && Number.isSafeInteger(epoch) && epoch >= 0;
}

/** True for a non-empty all-ASCII-digit string. */
function isDigitsOnly(value: string): boolean {
  if (value.length === 0) {
    return false;
  }
  for (let i = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    if (code < 48 || code > 57) {
      return false;
    }
  }
  return true;
}

/**
 * Validates and canonicalizes one URL authority (host plus optional port).
 * Rejects empty/invalid hosts, userinfo (`@`), backslashes, malformed ports
 * and out-of-range ports. Returns '' (fail closed) on any malformed input;
 * otherwise returns the lower-cased host plus a normalized port when present.
 */
function canonicalAuthority(authority: string): string {
  if (typeof authority !== 'string' || authority.length === 0) {
    return '';
  }
  if (authority.indexOf('@') >= 0 || authority.indexOf('\\') >= 0) {
    return '';
  }
  let host: string = authority;
  let portPart: string = '';
  const colon: number = authority.indexOf(':');
  if (colon >= 0) {
    if (authority.indexOf(':', colon + 1) >= 0) {
      return '';
    }
    host = authority.substring(0, colon);
    portPart = authority.substring(colon + 1);
    if (portPart.length === 0 || portPart.length > 5 || !isDigitsOnly(portPart)) {
      return '';
    }
    const port: number = parseInt(portPart, 10);
    if (!Number.isFinite(port) || port < 1 || port > 65535) {
      return '';
    }
  }
  if (host.length === 0 || host.length > HANDOFF_MAX_HOST_LENGTH) {
    return '';
  }
  let labelStart: number = 0;
  for (let i = 0; i <= host.length; i++) {
    if (i === host.length || host.charAt(i) === '.') {
      const labelLength: number = i - labelStart;
      if (labelLength < 1 || labelLength > 63) {
        return '';
      }
      if (host.charAt(labelStart) === '-' || host.charAt(i - 1) === '-') {
        return '';
      }
      labelStart = i + 1;
    } else {
      const code: number = host.charCodeAt(i);
      const isDigit: boolean = code >= 48 && code <= 57;
      const isUpper: boolean = code >= 65 && code <= 90;
      const isLower: boolean = code >= 97 && code <= 122;
      const isHyphen: boolean = code === 45;
      if (!isDigit && !isUpper && !isLower && !isHyphen) {
        return '';
      }
    }
  }
  const lowerHost: string = host.toLowerCase();
  if (portPart.length === 0) {
    return lowerHost;
  }
  return lowerHost + ':' + parseInt(portPart, 10).toString();
}

export class HandoffNavigation {
  private target: string = '';
  private epoch: number = -1;
  private previous: string = '';
  private pendingBegin: boolean = false;
  private presented: boolean = false;
  private serial: number = 0;
  private refs: WeakMap<Object, number> = new WeakMap<Object, number>();
  private method: string = '';
  private failed: boolean = false;
  hasContent: boolean = false;

  /** Safe monotonic revision bump; wraps overflow back to 1. */
  private bumpSerial(): number {
    if (!Number.isSafeInteger(this.serial) || this.serial < 0
      || this.serial >= Number.MAX_SAFE_INTEGER) {
      this.serial = 1;
    } else {
      this.serial = this.serial + 1;
    }
    return this.serial;
  }

  /**
   * Canonicalizes an http(s) URL to `scheme://host[:port]/path[?query]`:
   * fragments are dropped, an empty path becomes `/`, a missing `/` before a
   * query is inserted, the host is lower-cased and the authority is strictly
   * validated. Malformed/non-http(s) URLs return '' (fail closed).
   */
  private documentUrl(url: string): string {
    if (typeof url !== 'string' || url.length === 0) {
      return '';
    }
    let prefixLength: number = 0;
    if (url.startsWith('https://')) {
      prefixLength = 8;
    } else if (url.startsWith('http://')) {
      prefixLength = 7;
    } else {
      return '';
    }
    const fragment: number = url.indexOf('#');
    const clean: string = fragment < 0 ? url : url.substring(0, fragment);
    for (let i = 0; i < clean.length; i++) {
      const code: number = clean.charCodeAt(i);
      // Whitespace, control characters and backslashes never belong in a
      // document URL and are common parser-differential smuggling vectors.
      if (code <= 0x20 || code === 0x7F || code === 0x5C) {
        return '';
      }
    }
    const remainder: string = clean.substring(prefixLength);
    if (remainder.length === 0) {
      return '';
    }
    let authorityEnd: number = remainder.length;
    for (let i = 0; i < remainder.length; i++) {
      const ch: string = remainder.charAt(i);
      if (ch === '/' || ch === '?') {
        authorityEnd = i;
        break;
      }
    }
    const authority: string = remainder.substring(0, authorityEnd);
    const canonicalHost: string = canonicalAuthority(authority);
    if (canonicalHost.length === 0) {
      return '';
    }
    const afterAuthority: string = remainder.substring(authorityEnd);
    let pathAndQuery: string = afterAuthority;
    if (pathAndQuery.length === 0) {
      pathAndQuery = '/';
    } else if (pathAndQuery.charAt(0) === '?') {
      pathAndQuery = '/' + pathAndQuery;
    }
    return clean.substring(0, prefixLength) + canonicalHost + pathAndQuery;
  }

  private readMethod(request: WebResourceRequest): string {
    try {
      const value: string = request.getRequestMethod();
      return typeof value === 'string' ? value.trim().toUpperCase() : '';
    } catch (err) {
      return '';
    }
  }

  // A host loadUrl is a known GET. An unobserved redirect or pageBegin has
  // no method information and must never silently turn a form into a GET.
  request(url: string, epoch: number, request?: WebResourceRequest, hostGet: boolean = false): boolean {
    const normalized: string = this.documentUrl(url);
    if (normalized.length === 0 || !isValidHandoffEpoch(epoch)) {
      return false;
    }
    if (request !== undefined) {
      if (request === null || typeof request !== 'object') {
        return false;
      }
      const seen: number | undefined = this.refs.get(request);
      if (seen !== undefined && (seen !== this.serial || this.failed)) {
        return false;
      }
    }
    const same: boolean = this.matches(url) && this.epoch === epoch;
    if (same && this.failed && request === undefined) {
      return false;
    }
    if (!same || this.presented || this.failed) {
      this.bumpSerial();
      this.pendingBegin = this.previous === normalized || (same && this.failed);
      if (!same && this.target.length > 0) { this.previous = this.documentUrl(this.target); }
      this.presented = false;
      this.failed = false;
      this.method = hostGet ? 'GET' : '';
    }
    this.target = url;
    this.epoch = epoch;
    if (request !== undefined) {
      this.refs.set(request, this.serial);
      this.method = this.readMethod(request);
    }
    return true;
  }

  requestedUrl(): string { return this.target; }
  revision(): number { return this.serial; }
  hasFailed(): boolean { return this.failed; }
  wasPrevious(url: string): boolean {
    return this.previous.length > 0 && this.previous === this.documentUrl(url);
  }

  canReplay(request?: WebResourceRequest): boolean {
    return !this.failed && this.method === 'GET' && this.documentUrl(this.target).length > 0 &&
      (request === undefined || this.readMethod(request) === 'GET');
  }

  // Freeze this revision before scheduling any recovery. ArkWeb may emit
  // both pageEnd and FCP for an error document. Neither may acknowledge it.
  // Keep prior content intact if an in-page navigation failed over a live chat.
  fail(url: string, epoch: number, request: WebResourceRequest): boolean {
    if (!this.acceptsError(url, epoch, request)) { return false; }
    this.refs.set(request, this.serial);
    this.failed = true;
    return true;
  }

  matches(url: string): boolean {
    if (typeof url !== 'string') {
      return false;
    }
    const target: string = this.documentUrl(this.target);
    return target.length > 0 && this.documentUrl(url) === target;
  }

  begin(url: string, epoch: number): boolean {
    if (this.failed || !isValidHandoffEpoch(epoch) || !this.matches(url) || this.epoch !== epoch) {
      return false;
    }
    this.pendingBegin = false;
    return true;
  }

  present(url: string, epoch: number = this.epoch): boolean {
    if (this.failed || this.pendingBegin || !isValidHandoffEpoch(epoch) ||
      this.epoch !== epoch || !this.matches(url)) {
      return false;
    }
    this.hasContent = true;
    this.presented = true;
    return true;
  }

  acceptsError(url: string, epoch: number, request?: WebResourceRequest): boolean {
    if (typeof url !== 'string' || url.length === 0 || !isValidHandoffEpoch(epoch)) {
      return false;
    }
    let serial: number | undefined = undefined;
    if (request !== undefined) {
      if (request === null || typeof request !== 'object') {
        return false;
      }
      try {
        serial = this.refs.get(request);
      } catch (err) {
        return false;
      }
    }
    // A fresh request can fail before pageBegin. Only its exact intercepted
    // object proves ownership during a same-URL retry. URL-only late errors
    // and stale objects still cannot consume the new attempt.
    return (serial === undefined || serial === this.serial) && !this.presented && !this.failed
      && (!this.pendingBegin || serial === this.serial) && this.epoch === epoch && this.matches(url);
  }

  clear(): void {
    const current: string = this.documentUrl(this.target);
    if (current.length > 0) {
      this.previous = current;
    }
    this.bumpSerial();
    this.target = '';
    this.epoch = -1;
    this.hasContent = false;
    this.presented = false;
    this.pendingBegin = false;
    this.failed = false;
    this.method = '';
  }
}

/**
 * Network-handoff document retention policy (pure).
 *
 * Keep the live document ONLY when it is already on screen AND the native
 * ingress took over every socket (fail-closed). A cold start (no document) or
 * an ingress that is not installed must never pretend to retain anything.
 */
export function shouldPreserveDocumentAcrossHandoff(hasVisibleDocument: boolean,
  protectedIngress: boolean): boolean {
  return hasVisibleDocument === true && protectedIngress === true;
}

/**
 * Gate-open reload policy (pure).
 *
 * A retained document resumes in place: its DOM was never destroyed, so a
 * reload would only throw away the conversation / stream that survived the
 * handoff. Only an unpainted, cut navigation that has no visible document to
 * protect is replayed.
 */
export function shouldReloadOnGateOpen(needsReload: boolean, retainedDocument: boolean,
  hasVisibleDocument: boolean): boolean {
  return needsReload === true && retainedDocument !== true && hasVisibleDocument !== true;
}

/**
 * Web-side offline signal policy (pure).
 *
 * While the native ingress is WAITING for a new route it already suspends every
 * request in place, so publishing `setNetworkAvailable(false)` to the page is
 * both unnecessary and harmful (the page may abort its in-flight stream). Only
 * a retained document whose route is no longer waiting gets the offline hint.
 */
export function shouldPublishWebNetworkOffline(retainedDocument: boolean,
  waitingForRoute: boolean): boolean {
  return retainedDocument === true && waitingForRoute !== true;
}

/**
 * Startup loading overlay admission policy (pure).
 *
 * A retained (already loaded) document must NEVER be covered by the opaque
 * full-screen `StartupLoadingView` while there is no gate error: the loaded
 * conversation stays visible through the whole handoff. `benchMode` and a real
 * gate error have their own surfaces and never use this overlay either.
 */
export function shouldShowStartupLoading(benchMode: boolean, gateErrorLength: number,
  retainedDocument: boolean, proxyGateReady: boolean, firstPaintSeen: boolean,
  showingPreview: boolean, dispatchFailed: boolean): boolean {
  const hasGateError: boolean = typeof gateErrorLength === 'number'
    && Number.isFinite(gateErrorLength) && gateErrorLength > 0;
  if (benchMode === true || hasGateError || retainedDocument === true) {
    return false;
  }
  return proxyGateReady !== true || (firstPaintSeen !== true && showingPreview !== true)
    || dispatchFailed === true;
}
