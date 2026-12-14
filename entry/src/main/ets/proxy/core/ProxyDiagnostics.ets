/**
 * ProxyDiagnostics.ets — bounded, local-only, sanitized proxy diagnostics log.
 *
 * Privacy contract:
 *  - Only whitelisted event codes, numeric status/duration fields and short
 *    whitelisted/sanitized ASCII tags are accepted.
 *  - Never records node names, server addresses, IPs, URLs, credentials,
 *    subscription links, file paths or user chat content.
 *  - Stored locally inside the app's private `filesDir` with strict entry and
 *    byte caps; never uploaded and never runs background timers.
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
  private loaded: boolean = false;

  configure(filesDir: string): void {
    const nextPath: string = filesDir.length > 0 ? filesDir + PROXY_DIAG_FILENAME : '';
    if (nextPath === this.filePath && this.loaded) {
      return;
    }
    this.filePath = nextPath;
    this.entries = [];
    this.loaded = false;
    this.loadFromDisk();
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
    this.entries.push(entry);
    if (this.entries.length > PROXY_DIAG_MAX_ENTRIES) {
      this.entries.splice(0, this.entries.length - PROXY_DIAG_MAX_ENTRIES);
    }
    this.persistToDisk();
  }

  /** Newest entries first. */
  list(limit: number = 40): Array<ProxyDiagEntry> {
    if (!this.loaded && this.filePath.length > 0) {
      this.loadFromDisk();
    }
    const maxCount: number = limit > 0 ? Math.min(limit, this.entries.length) : this.entries.length;
    const out: Array<ProxyDiagEntry> = [];
    for (let i = this.entries.length - 1; i >= 0 && out.length < maxCount; i--) {
      out.push(this.entries[i]);
    }
    return out;
  }

  count(): number {
    if (!this.loaded && this.filePath.length > 0) {
      this.loadFromDisk();
    }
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
    this.loaded = true;
    if (this.filePath.length === 0) {
      return;
    }
    try {
      fileIo.unlinkSync(this.filePath);
    } catch (err) {
      // Missing file or transient I/O error: best effort.
    }
  }

  /**
   * Evicts the oldest in-memory entries under system memory pressure. The
   * on-disk journal keeps its own strict byte cap; this only bounds the live
   * array while the app is under pressure.
   */
  trimForMemoryPressure(maxEntries: number = PROXY_DIAG_MEMORY_TRIM_ENTRIES): void {
    if (!this.loaded && this.filePath.length > 0) {
      this.loadFromDisk();
    }
    let safeMax: number = PROXY_DIAG_MEMORY_TRIM_ENTRIES;
    if (Number.isFinite(maxEntries) && maxEntries > 0) {
      safeMax = Math.min(Math.floor(maxEntries), PROXY_DIAG_MAX_ENTRIES);
    }
    if (this.entries.length > safeMax) {
      this.entries.splice(0, this.entries.length - safeMax);
    }
  }

  private loadFromDisk(): void {
    this.loaded = true;
    if (this.filePath.length === 0) {
      return;
    }
    try {
      const text: string = fileIo.readTextSync(this.filePath);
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
      if (parsed.length > PROXY_DIAG_MAX_ENTRIES) {
        parsed.splice(0, parsed.length - PROXY_DIAG_MAX_ENTRIES);
      }
      this.entries = parsed;
    } catch (err) {
      // File absent on first run or unreadable: keep empty store.
    }
  }

  private persistToDisk(): void {
    if (this.filePath.length === 0) {
      return;
    }
    try {
      let startIdx: number = 0;
      let payload: string = this.serializeRange(startIdx);
      while (payload.length > PROXY_DIAG_MAX_BYTES && startIdx < this.entries.length - 1) {
        startIdx += Math.max(1, Math.floor((this.entries.length - startIdx) / 4));
        payload = this.serializeRange(startIdx);
      }
      if (startIdx > 0) {
        this.entries.splice(0, startIdx);
      }
      const f = fileIo.openSync(this.filePath,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(f.fd, payload);
      } finally {
        fileIo.closeSync(f);
      }
    } catch (err) {
      // Never allow diagnostics persistence failures to affect proxy runtime.
    }
  }

  private serializeRange(startIdx: number): string {
    const lines: Array<string> = [];
    for (let i = startIdx; i < this.entries.length; i++) {
      lines.push(JSON.stringify(this.entries[i]));
    }
    return lines.join('\n');
  }
}

export const ProxyDiagnostics: ProxyDiagnosticsStore = new ProxyDiagnosticsStore();
