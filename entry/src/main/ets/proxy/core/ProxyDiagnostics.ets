/**
 * ProxyDiagnostics.ets — bounded, local-only, sanitized proxy diagnostics log.
 *
 * Privacy contract:
 *  - Only whitelisted event codes, numeric status/duration fields and short
 *    whitelisted/sanitized ASCII tags are accepted.
 *  - Never records node names, server addresses, IPs, URLs, credentials,
 *    subscription links, file paths or user chat content.
 *  - Stored locally inside the app's private `filesDir` with strict entry and
 *    byte caps; never uploaded, with one-shot debounced writes.
 */

import { fileIo } from '@kit.CoreFileKit';

export const PROXY_DIAG_FILENAME: string = '/proxy_diagnostics.jsonl';
export const PROXY_DIAG_MAX_ENTRIES: number = 200;
export const PROXY_DIAG_MAX_BYTES: number = 32768;
/** In-memory retention after a system memory-pressure trim. */
export const PROXY_DIAG_MEMORY_TRIM_ENTRIES: number = 50;

/** Whitelisted event identifiers (anything else is rejected to `'unknown'`). */
const ALLOWED_EVENTS: Set<string> = new Set<string>([
  'enable_start',
  'enable_ok',
  'enable_fail',
  'disable_ok',
  'handoff_start',
  'handoff_ok',
  'handoff_fail',
  'hot_reload_start',
  'hot_reload_ok',
  'hot_reload_rollback_ok',
  'hot_reload_fail',
  'hot_reload_unsupported',
  'hot_reload_cooldown_skip',
  'control_fail',
  'auto_select_ok',
  'auto_select_fail',
  'manual_select_ok',
  'manual_select_fail',
  'failover_switch',
  'failover_exhausted',
  'kernel_recovery_ok',
  'kernel_recovery_fail'
]);

export interface ProxyDiagEntry {
  ts: number;
  event: string;
  ok: boolean;
  code: number;
  durationMs: number;
  detail: string;
}

function utf8ByteLength(text: string): number {
  let bytes: number = 0;
  for (let i = 0; i < text.length; i++) {
    const code: number = text.charCodeAt(i);
    if (code < 0x80) {
      bytes++;
    } else if (code < 0x800) {
      bytes += 2;
    } else if (code >= 0xD800 && code <= 0xDBFF && i + 1 < text.length &&
      text.charCodeAt(i + 1) >= 0xDC00 && text.charCodeAt(i + 1) <= 0xDFFF) {
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

interface RawDiagEntry {
  ts?: number;
  event?: string;
  ok?: boolean;
  code?: number;
  durationMs?: number;
  detail?: string;
}

/** Normalize a local controller path to a safe route category (never a node name). */
export function classifyControlRoute(path: string): string {
  const lower: string = path.trim().toLowerCase();
  if (lower.startsWith('/configs')) {
    return 'configs';
  }
  if (lower.indexOf('/delay') >= 0) {
    return 'delay';
  }
  if (lower.startsWith('/proxies')) {
    return 'proxies';
  }
  if (lower.startsWith('/version')) {
    return 'version';
  }
  if (lower.startsWith('/connections')) {
    return 'connections';
  }
  return 'other';
}

/**
 * Strip anything that could resemble a URL, IP, path, credential or non-ASCII
 * node/chat string, leaving only a short ASCII diagnostic tag.
 */
export function sanitizeDiagDetail(raw: string): string {
  if (raw.length === 0) {
    return '';
  }
  const lower: string = raw.toLowerCase();
  if (lower.indexOf('http://') >= 0 || lower.indexOf('https://') >= 0 ||
    lower.indexOf('://') >= 0 || lower.indexOf('bearer ') >= 0 ||
    lower.indexOf('token') >= 0 || lower.indexOf('password') >= 0 ||
    lower.indexOf('secret') >= 0) {
    return 'redacted';
  }
  // Reject IPv4-like patterns.
  if (/\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b/.test(raw)) {
    return 'redacted';
  }
  let out: string = '';
  for (let i = 0; i < raw.length && out.length < 48; i++) {
    const ch: string = raw.charAt(i);
    const code: number = raw.charCodeAt(i);
    const isAlphaNum: boolean = (code >= 48 && code <= 57) ||
      (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
    if (isAlphaNum || ch === '_' || ch === '-' || ch === ':' || ch === ' ') {
      out += ch;
    }
  }
  return out.trim();
}

function pad2(n: number): string {
  return n < 10 ? '0' + n.toString() : n.toString();
}

/** Human-readable local timestamp `MM-DD HH:mm:ss`. */
export function formatDiagTime(ts: number): string {
  const d: Date = new Date(ts);
  return pad2(d.getMonth() + 1) + '-' + pad2(d.getDate()) + ' ' +
    pad2(d.getHours()) + ':' + pad2(d.getMinutes()) + ':' + pad2(d.getSeconds());
}

/** Compact single-line representation for UI / clipboard export. */
export function formatDiagEntryLine(entry: ProxyDiagEntry): string {
  let line: string = formatDiagTime(entry.ts) + ' [' + (entry.ok ? 'OK' : 'ERR') + '] ' + entry.event;
  if (entry.code !== 0) {
    line += ' code=' + entry.code.toString();
  }
  if (entry.durationMs > 0) {
    line += ' ' + Math.round(entry.durationMs).toString() + 'ms';
  }
  if (entry.detail.length > 0) {
    line += ' (' + entry.detail + ')';
  }
  return line;
}

class ProxyDiagnosticsStore {
  private filePath: string = '';
  private entries: Array<ProxyDiagEntry> = [];
  private epoch: number = 0;
  private bytes: number = 0;
  private timer: number = -1;
  private hydration: Promise<void> = Promise.resolve();
  private writes: Promise<void> = Promise.resolve();

  configure(filesDir: string): Promise<void> {
    const path: string = filesDir.length > 0 ? filesDir + PROXY_DIAG_FILENAME : '';
    if (path === this.filePath) { return this.hydration; }
    if (this.filePath.length > 0) {
      this.flush();
      this.entries = [];
      this.bytes = 0;
    }
    this.filePath = path;
    const epoch: number = ++this.epoch;
    this.hydration = path.length > 0 ? this.loadFromDisk(path, epoch) : Promise.resolve();
    if (this.entries.length > 0) { this.schedule(); }
    return this.hydration;
  }

  record(event: string, ok: boolean, code: number = 0, durationMs: number = 0,
    detail: string = ''): void {
    const safeEvent: string = ALLOWED_EVENTS.has(event) ? event : 'unknown';
    const entry: ProxyDiagEntry = {
      ts: Date.now(),
      event: safeEvent,
      ok: ok,
      code: Number.isFinite(code) ? Math.trunc(code) : 0,
      durationMs: Number.isFinite(durationMs) && durationMs > 0 ? Math.round(durationMs) : 0,
      detail: sanitizeDiagDetail(detail)
    };
    this.append(entry);
    this.schedule();
  }

  private append(entry: ProxyDiagEntry): void {
    this.entries.push(entry);
    this.bytes += utf8ByteLength(JSON.stringify(entry)) + 1;
    while (this.entries.length > PROXY_DIAG_MAX_ENTRIES || this.bytes > PROXY_DIAG_MAX_BYTES + 1) {
      this.evictOldest();
    }
  }

  private evictOldest(): void {
    this.bytes -= utf8ByteLength(JSON.stringify(this.entries[0])) + 1;
    this.entries.shift();
  }

  /** Newest entries first. */
  list(limit: number = 40): Array<ProxyDiagEntry> {
    const maxCount: number = limit > 0 ? Math.min(limit, this.entries.length) : this.entries.length;
    const out: Array<ProxyDiagEntry> = [];
    for (let i = this.entries.length - 1; i >= 0 && out.length < maxCount; i--) {
      out.push(this.entries[i]);
    }
    return out;
  }

  count(): number {
    return this.entries.length;
  }

  exportText(limit: number = 80): string {
    const rows: Array<ProxyDiagEntry> = this.list(limit);
    const lines: Array<string> = [];
    for (let i = 0; i < rows.length; i++) {
      lines.push(formatDiagEntryLine(rows[i]));
    }
    return lines.join('\n');
  }

  clear(): void {
    this.entries = [];
    this.bytes = 0;
    this.epoch++;
    if (this.timer !== -1) { clearTimeout(this.timer); }
    this.timer = -1;
    const path: string = this.filePath;
    if (path.length > 0) {
      // Queue behind any write already in progress, without waiting for hydration.
      this.writes = this.writes.then(() => this.persistToDisk(path, []));
    }
  }

  /**
   * Evicts the oldest in-memory entries under system memory pressure. The
   * on-disk journal follows the trimmed snapshot on the next bounded flush.
   */
  trimForMemoryPressure(maxEntries: number = PROXY_DIAG_MEMORY_TRIM_ENTRIES): void {
    let safeMax: number = PROXY_DIAG_MEMORY_TRIM_ENTRIES;
    if (Number.isFinite(maxEntries) && maxEntries > 0) {
      safeMax = Math.min(Math.floor(maxEntries), PROXY_DIAG_MAX_ENTRIES);
    }
    if (this.entries.length > safeMax) {
      while (this.entries.length > safeMax) { this.evictOldest(); }
      this.schedule();
    }
  }

  private async loadFromDisk(path: string, epoch: number): Promise<void> {
    try {
      await this.writes;
      if (epoch !== this.epoch) { return; }
      const text: string = await fileIo.readText(path);
      if (epoch !== this.epoch || utf8ByteLength(text) > PROXY_DIAG_MAX_BYTES) { return; }
      if (text.length === 0) {
        return;
      }
      const lines: Array<string> = text.split('\n');
      const parsed: Array<ProxyDiagEntry> = [];
      for (let i = 0; i < lines.length; i++) {
        const line: string = lines[i].trim();
        if (line.length === 0) {
          continue;
        }
        try {
          const obj: RawDiagEntry = JSON.parse(line) as RawDiagEntry;
          const ev: string = typeof obj.event === 'string' ? obj.event : '';
          if (!ALLOWED_EVENTS.has(ev) && ev !== 'unknown') {
            continue;
          }
          const tsVal: number = typeof obj.ts === 'number' ? obj.ts : 0;
          const okVal: boolean = obj.ok === true;
          const codeVal: number = typeof obj.code === 'number' ? obj.code : 0;
          const durVal: number = typeof obj.durationMs === 'number' ? obj.durationMs : 0;
          const detVal: string = typeof obj.detail === 'string'
            ? sanitizeDiagDetail(obj.detail) : '';
          parsed.push({
            ts: tsVal,
            event: ev,
            ok: okVal,
            code: codeVal,
            durationMs: durVal,
            detail: detVal
          });
        } catch (parseErr) {
          // Skip malformed line.
        }
      }
      const early: Array<ProxyDiagEntry> = this.entries;
      this.entries = [];
      this.bytes = 0;
      for (const row of parsed.concat(early)) { this.append(row); }
    } catch (err) {
      // First run or unreadable file. Keep records captured during the read.
    }
  }

  private schedule(): void {
    if (this.filePath.length === 0 || this.timer !== -1) { return; }
    this.timer = setTimeout(() => { this.flush(); }, 500);
  }

  flush(): Promise<void> {
    if (this.timer === -1) { return this.writes; }
    clearTimeout(this.timer);
    this.timer = -1;
    const path: string = this.filePath;
    const epoch: number = this.epoch;
    const ready: Promise<void> = this.hydration;
    const pending: Array<ProxyDiagEntry> = this.entries;
    this.writes = this.writes.then(async () => {
      await ready;
      const rows: Array<ProxyDiagEntry> = epoch === this.epoch ? this.entries : pending;
      await this.persistToDisk(path, rows);
    });
    return this.writes;
  }

  private async persistToDisk(path: string, rows: Array<ProxyDiagEntry>): Promise<void> {
    const temp: string = path + '.tmp';
    try {
      if (rows.length === 0) {
        await fileIo.unlink(path);
        return;
      }
      const payload: string = rows.map((row: ProxyDiagEntry): string => JSON.stringify(row)).join('\n');
      const file: fileIo.File = await fileIo.open(temp,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      try {
        if (await fileIo.write(file.fd, payload) !== utf8ByteLength(payload)) { throw new Error('Short write'); }
        await fileIo.fsync(file.fd);
      } finally {
        await fileIo.close(file);
      }
      await fileIo.rename(temp, path);
    } catch (err) {
      try { await fileIo.unlink(temp); } catch (_) { /* best effort */ }
    }
  }
}

export const ProxyDiagnostics: ProxyDiagnosticsStore = new ProxyDiagnosticsStore();
