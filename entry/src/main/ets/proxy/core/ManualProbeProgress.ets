import { IPreferencesStore } from '../../contracts/CoreContracts';

// Only fingerprints, counts and measurements are saved. No route labels,
// providers, SSIDs or credentials. This file never writes to the routing cache.
const PROGRESS_KEY: string = 'proxy.manual_scan_progress_v1';
const MAX_AGE_MS: number = 24 * 60 * 60 * 1000;
const SAVE_GAP_MS: number = 4000;
const MAX_SOURCES: number = 4;
const MAX_RESULTS: number = 16384;
const MAX_JSON_BYTES: number = 4 * 1024 * 1024;
const FINGERPRINT: RegExp = /^[a-f0-9]{1,8}:[a-f0-9]{1,8}$/;

interface SavedMeasurement {
  id: string;
  delay: number;
}

interface SavedScan {
  source: string;
  total: number;
  updated: number;
  rows: Array<SavedMeasurement>;
}

/** Progress belongs to a user-initiated sweep, independent of the live exit.
 * A previous network can satisfy coverage but can never certify a new route. */
export class ManualProbeProgress {
  private prefs: IPreferencesStore | null = null;
  private scans: Map<string, SavedScan> = new Map<string, SavedScan>();
  private lastSave: number = 0;
  private revision: number = 0;
  private saving: Promise<void> = Promise.resolve();
  private dirty: boolean = false;
  private failed: boolean = false;

  attach(prefs: IPreferencesStore): void {
    this.prefs = prefs;
    this.scans.clear();
    try {
      const raw: string = prefs.getString(PROGRESS_KEY, '');
      if (!raw || raw.length > MAX_JSON_BYTES) { return; }
      const scans: Array<SavedScan> = JSON.parse(raw);
      if (!Array.isArray(scans) || scans.length > MAX_SOURCES) { return; }
      for (const scan of scans) {
        if (!scan || typeof scan.source !== 'string' || !FINGERPRINT.test(scan.source) ||
          !Number.isSafeInteger(scan.total) || scan.total <= 0 || !this.fresh(scan) ||
          !Array.isArray(scan.rows) || scan.rows.length === 0 || scan.rows.length >= scan.total ||
          scan.rows.length > MAX_RESULTS) { continue; }
        const seen: Set<string> = new Set<string>();
        const valid: boolean = scan.rows.every((row: SavedMeasurement): boolean => {
          if (!row || typeof row.id !== 'string' || !FINGERPRINT.test(row.id) || seen.has(row.id) ||
            !Number.isSafeInteger(row.delay) || row.delay <= 0) { return false; }
          seen.add(row.id);
          return true;
        });
        if (valid) { this.scans.set(scan.source, scan); }
      }
    } catch (_) {
      // A damaged optional checkpoint must not prevent proxy startup.
      this.scans.clear();
    }
  }

  private fresh(scan: SavedScan): boolean {
    const age: number = Date.now() - scan.updated;
    return Number.isSafeInteger(scan.updated) && age >= 0 && age < MAX_AGE_MS;
  }

  hasProgress(): boolean { return this.scans.size > 0; }

  summary(source: string): string {
    const scan: SavedScan | undefined = this.scans.get(source);
    if (!scan || !this.fresh(scan) || scan.rows.length === 0) { return ''; }
    return '已测 ' + scan.rows.length.toString() + '/' + scan.total.toString() +
      (this.failed ? ' · 仅本次运行保留' : '');
  }

  /** Reconcile by actual route identity, independent of pool order and size. */
  resume(source: string, identities: Set<string>, total: number): Set<string> {
    const done: Set<string> = new Set<string>();
    const scan: SavedScan | undefined = this.scans.get(source);
    if (!scan || total === 0) { return done; }
    const rows: Array<SavedMeasurement> = this.fresh(scan)
      ? scan.rows.filter((row: SavedMeasurement): boolean => identities.has(row.id)) : [];
    if (rows.length !== scan.rows.length || total !== scan.total) {
      scan.rows = rows;
      scan.total = total;
      this.dirty = true;
    }
    if (rows.length === 0 || rows.length === total) { this.scans.delete(source); }
    rows.forEach((row: SavedMeasurement): void => { done.add(row.id); });
    return done;
  }

  // The plan's eligible.delete(name) guard admits each identity only once.
  record(source: string, total: number, id: string, delay: number): void {
    // A timeout describes this attempt only. Retrying after a radio change or
    // an ability restart must include every unsuccessful route.
    if (!Number.isSafeInteger(delay) || delay <= 0) { return; }
    const now: number = Date.now();
    let scan: SavedScan | undefined = this.scans.get(source);
    if (!scan) {
      scan = { source: source, total: total, updated: now, rows: [] };
      if (this.scans.size >= MAX_SOURCES) {
        let oldest: number = Number.MAX_VALUE;
        let key: string = '';
        this.scans.forEach((item: SavedScan): void => {
          if (item.updated < oldest) { oldest = item.updated; key = item.source; }
        });
        this.scans.delete(key);
      }
      this.scans.set(source, scan);
    }
    scan.updated = now;
    scan.rows.push({ id: id, delay: delay });
    if (scan.rows.length === total) { this.scans.delete(source); }
    this.dirty = true;
    if (now - this.lastSave >= SAVE_GAP_MS) { this.flush(); }
  }

  /** Serialize foreground, interruption and lifecycle writes. Superseded
   * queued snapshots cannot resurrect a completed sweep. */
  flush(): void {
    const prefs: IPreferencesStore | null = this.prefs;
    if (!this.dirty || prefs === null) { return; }
    this.dirty = false;
    this.lastSave = Date.now();
    const revision: number = ++this.revision;
    this.saving = this.saving.then(async (): Promise<void> => {
      if (revision !== this.revision) { return; }
      const saved: Array<SavedScan> = [];
      this.scans.forEach((scan: SavedScan): void => {
        if (this.fresh(scan)) {
          saved.push({ source: scan.source, updated: scan.updated, total: scan.total,
            rows: scan.rows.slice(0, MAX_RESULTS) });
        }
      });
      const raw: string = saved.length > 0 ? JSON.stringify(saved) : '';
      if (prefs.putStringDurable !== undefined) { await prefs.putStringDurable(PROGRESS_KEY, raw); }
      else { await prefs.putString(PROGRESS_KEY, raw); }
      if (revision === this.revision) { this.failed = false; }
    }).catch((): void => {
      if (revision === this.revision) { this.dirty = true; this.failed = true; }
    });
  }
}
