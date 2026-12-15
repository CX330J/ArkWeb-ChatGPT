/**
 * StartupTimingPolicy.ets — pure, zero-PII startup timing + cookie-restore +
 * script-byte telemetry policy (Iter 38D).
 *
 * Three independent, side-effect-free contracts shared by the startup
 * integrator:
 *
 *  1. `StartupTimelineTracker` keeps one monotonic mark per `StartupPhase` and
 *     derives exact numeric deltas. It deliberately separates
 *     `ATTACH -> LOAD_DISPATCH` (pre-dispatch work) from
 *     `LOAD_DISPATCH -> PAGE_BEGIN` (post-dispatch network/TTFB), fixing the old
 *     `attachToBegin` blind spot. A missing anchor, a non-finite timestamp or a
 *     backwards clock yields `STARTUP_UNAVAILABLE_MS` (-1) instead of a bogus
 *     number. `formatStartupTimelineLog` emits ONE compact line of labels and
 *     numbers only — no URL, profile, node, cookie or script content.
 *
 *  2. `evaluateColdCookieRestorePolicy` implements the atomic two-phase
 *     clean-jar marker contract. The host writes `clean = false` BEFORE any
 *     switch/wipe/mutation and `clean = true` (plus owner + epoch) only after
 *     the FULL restore + save finished. Cold start may skip the redundant HUKS
 *     restore IFF the marker is present, clean, owned by the active profile,
 *     and carries the expected positive `jarEpoch`, and the profile is not
 *     incognito. Every missing/corrupt/mismatched input fails CLOSED.
 *
 *  3. `measureScriptBundleBytes` counts exact UTF-8 bytes per named script
 *     entry plus the total, with correct 1/2/3/4-byte code-point handling
 *     (ASCII, Latin-1, CJK, emoji/surrogate pairs, lone surrogates). Script
 *     bodies are measured only — never logged.
 *
 * Pure logic only: no HarmonyOS Kit, no I/O, no UI, no `any`/`unknown`.
 */

/** Ordered monotonic startup phases (enum value is NOT a timestamp). */
export enum StartupPhase {
  STAGE = 0,
  COORDINATOR_INIT = 1,
  WEB_MOUNT = 2,
  ATTACH = 3,
  FAST_GATE_OPEN = 4,
  LOAD_DISPATCH = 5,
  PAGE_BEGIN = 6,
  FCP = 7,
  OVERLAY_RETIRED = 8,
  PAGE_END = 9,
  INTERACTIVE = 10
}

/** Sentinel for a missing anchor or a backwards/non-monotonic interval. */
export const STARTUP_UNAVAILABLE_MS: number = -1;

/** Canonical phase order used for missing-anchor accounting. */
const STARTUP_PHASE_ORDER: Array<StartupPhase> = [
  StartupPhase.STAGE,
  StartupPhase.COORDINATOR_INIT,
  StartupPhase.WEB_MOUNT,
  StartupPhase.ATTACH,
  StartupPhase.FAST_GATE_OPEN,
  StartupPhase.LOAD_DISPATCH,
  StartupPhase.PAGE_BEGIN,
  StartupPhase.FCP,
  StartupPhase.OVERLAY_RETIRED,
  StartupPhase.PAGE_END,
  StartupPhase.INTERACTIVE
];

/**
 * Numeric-only timing summary for one launch generation. Every field is either
 * an exact non-negative millisecond delta or `STARTUP_UNAVAILABLE_MS` (-1).
 */
export interface StartupTimelineSummary {
  launchToStageMs: number;
  stageToCoordinatorInitMs: number;
  coordinatorInitToWebMountMs: number;
  webMountToAttachMs: number;
  attachToFastGateOpenMs: number;
  fastGateOpenToLoadDispatchMs: number;
  /** Pre-dispatch work between controller attach and `loadUrl`. */
  attachToLoadDispatchMs: number;
  /** Post-dispatch network/TTFB between `loadUrl` and page begin. */
  loadDispatchToPageBeginMs: number;
  pageBeginToFcpMs: number;
  fcpToOverlayRetiredMs: number;
  overlayRetiredToPageEndMs: number;
  pageEndToInteractiveMs: number;
  launchToCoordinatorInitMs: number;
  launchToAttachMs: number;
  launchToFastGateOpenMs: number;
  launchToLoadDispatchMs: number;
  launchToPageBeginMs: number;
  launchToFcpMs: number;
  launchToOverlayRetiredMs: number;
  launchToPageEndMs: number;
  launchToInteractiveMs: number;
  loadDispatchToInteractiveMs: number;
  fcpToInteractiveMs: number;
  /** Count of the 11 canonical phases with no mark yet (0..11). */
  missingPhaseCount: number;
}

/** Sanitises an absolute monotonic timestamp; invalid/overflow -> -1. */
function sanitizeTimestampMsValue(value: number): number {
  if (typeof value !== 'number' || !Number.isFinite(value) || value < 0) {
    return STARTUP_UNAVAILABLE_MS;
  }
  const rounded: number = Math.round(value);
  if (!Number.isFinite(rounded) || !Number.isSafeInteger(rounded)) {
    return STARTUP_UNAVAILABLE_MS;
  }
  return rounded;
}

/** Exact delta, or -1 when an anchor is missing, invalid or backwards. */
function deltaBetweenMs(startMs: number, endMs: number): number {
  if (!Number.isFinite(startMs) || !Number.isFinite(endMs)
    || !Number.isSafeInteger(startMs) || !Number.isSafeInteger(endMs)
    || startMs < 0 || endMs < 0 || endMs < startMs) {
    return STARTUP_UNAVAILABLE_MS;
  }
  const delta: number = endMs - startMs;
  return Number.isSafeInteger(delta) ? delta : STARTUP_UNAVAILABLE_MS;
}

/** True for one of the canonical numeric phase enum values. */
function isValidStartupPhase(phase: StartupPhase): boolean {
  return typeof phase === 'number' && Number.isSafeInteger(phase)
    && phase >= StartupPhase.STAGE && phase <= StartupPhase.INTERACTIVE;
}

/**
 * Monotonic launch timeline tracker. Call `mark(phase, nowMs)` with a
 * `Date.now()`/monotonic millisecond clock. Marks are exact; deltas guard
 * against missing anchors and backwards clocks by returning -1.
 */
export class StartupTimelineTracker {
  private launchAtMs: number = STARTUP_UNAVAILABLE_MS;
  private marks: Map<StartupPhase, number> = new Map<StartupPhase, number>();

  constructor(launchAtMs: number = STARTUP_UNAVAILABLE_MS) {
    this.launchAtMs = sanitizeTimestampMsValue(launchAtMs);
  }

  /** Record the launch origin. Invalid input leaves the origin unset (-1). */
  markLaunch(nowMs: number): void {
    this.launchAtMs = sanitizeTimestampMsValue(nowMs);
  }

  /**
   * Record one phase. Returns false (and stores nothing) for a non-finite or
   * negative timestamp; a later mark for the same phase overwrites the old one.
   */
  mark(phase: StartupPhase, nowMs: number): boolean {
    if (!isValidStartupPhase(phase)) {
      return false;
    }
    const at: number = sanitizeTimestampMsValue(nowMs);
    if (at < 0) {
      return false;
    }
    this.marks.set(phase, at);
    return true;
  }

  /**
   * Derive the FCP mark from the engine-reported navigation-relative duration.
   * `PAGE_BEGIN` is treated as the navigation-start anchor. Returns false when
   * PAGE_BEGIN is missing or the relative duration is invalid/overflows.
   */
  markFcpRelative(fcpRelativeMs: number): boolean {
    const begin: number | undefined = this.marks.get(StartupPhase.PAGE_BEGIN);
    if (begin === undefined || typeof fcpRelativeMs !== 'number'
      || !Number.isFinite(fcpRelativeMs) || fcpRelativeMs < 0) {
      return false;
    }
    const rounded: number = Math.round(fcpRelativeMs);
    if (!Number.isSafeInteger(rounded)) {
      return false;
    }
    const absolute: number = begin + rounded;
    if (!Number.isSafeInteger(absolute)) {
      return false;
    }
    return this.mark(StartupPhase.FCP, absolute);
  }

  /** Absolute mark for a phase, or -1 when it has not been recorded. */
  timestampOf(phase: StartupPhase): number {
    const at: number | undefined = this.marks.get(phase);
    return at === undefined ? STARTUP_UNAVAILABLE_MS : at;
  }

  /** True once a valid mark exists for the phase. */
  hasPhase(phase: StartupPhase): boolean {
    return this.marks.has(phase);
  }

  /** Count canonical phases without a mark (used by the compact log line). */
  missingPhaseCount(): number {
    let missing: number = 0;
    for (let i = 0; i < STARTUP_PHASE_ORDER.length; i++) {
      if (!this.marks.has(STARTUP_PHASE_ORDER[i])) {
        missing++;
      }
    }
    return missing;
  }

  /** Clear every mark and the launch origin. */
  reset(): void {
    this.marks.clear();
    this.launchAtMs = STARTUP_UNAVAILABLE_MS;
  }

  /** Current immutable numeric snapshot (numbers only, never labels). */
  snapshot(): StartupTimelineSummary {
    const stage: number = this.timestampOf(StartupPhase.STAGE);
    const coordinatorInit: number = this.timestampOf(StartupPhase.COORDINATOR_INIT);
    const webMount: number = this.timestampOf(StartupPhase.WEB_MOUNT);
    const attach: number = this.timestampOf(StartupPhase.ATTACH);
    const fastGateOpen: number = this.timestampOf(StartupPhase.FAST_GATE_OPEN);
    const loadDispatch: number = this.timestampOf(StartupPhase.LOAD_DISPATCH);
    const pageBegin: number = this.timestampOf(StartupPhase.PAGE_BEGIN);
    const fcp: number = this.timestampOf(StartupPhase.FCP);
    const overlayRetired: number = this.timestampOf(StartupPhase.OVERLAY_RETIRED);
    const pageEnd: number = this.timestampOf(StartupPhase.PAGE_END);
    const interactive: number = this.timestampOf(StartupPhase.INTERACTIVE);
    const summary: StartupTimelineSummary = {
      launchToStageMs: deltaBetweenMs(this.launchAtMs, stage),
      stageToCoordinatorInitMs: deltaBetweenMs(stage, coordinatorInit),
      coordinatorInitToWebMountMs: deltaBetweenMs(coordinatorInit, webMount),
      webMountToAttachMs: deltaBetweenMs(webMount, attach),
      attachToFastGateOpenMs: deltaBetweenMs(attach, fastGateOpen),
      fastGateOpenToLoadDispatchMs: deltaBetweenMs(fastGateOpen, loadDispatch),
      attachToLoadDispatchMs: deltaBetweenMs(attach, loadDispatch),
      loadDispatchToPageBeginMs: deltaBetweenMs(loadDispatch, pageBegin),
      pageBeginToFcpMs: deltaBetweenMs(pageBegin, fcp),
      fcpToOverlayRetiredMs: deltaBetweenMs(fcp, overlayRetired),
      overlayRetiredToPageEndMs: deltaBetweenMs(overlayRetired, pageEnd),
      pageEndToInteractiveMs: deltaBetweenMs(pageEnd, interactive),
      launchToCoordinatorInitMs: deltaBetweenMs(this.launchAtMs, coordinatorInit),
      launchToAttachMs: deltaBetweenMs(this.launchAtMs, attach),
      launchToFastGateOpenMs: deltaBetweenMs(this.launchAtMs, fastGateOpen),
      launchToLoadDispatchMs: deltaBetweenMs(this.launchAtMs, loadDispatch),
      launchToPageBeginMs: deltaBetweenMs(this.launchAtMs, pageBegin),
      launchToFcpMs: deltaBetweenMs(this.launchAtMs, fcp),
      launchToOverlayRetiredMs: deltaBetweenMs(this.launchAtMs, overlayRetired),
      launchToPageEndMs: deltaBetweenMs(this.launchAtMs, pageEnd),
      launchToInteractiveMs: deltaBetweenMs(this.launchAtMs, interactive),
      loadDispatchToInteractiveMs: deltaBetweenMs(loadDispatch, interactive),
      fcpToInteractiveMs: deltaBetweenMs(fcp, interactive),
      missingPhaseCount: this.missingPhaseCount()
    };
    return summary;
  }

  /** ONE compact numeric/label-only log line for `snapshot()`. */
  formatLog(): string {
    return formatStartupTimelineLog(this.snapshot());
  }
}

/** Formats one millisecond value: digits plus `ms`, or `-1ms` when unknown. */
function formatMs(value: number): string {
  if (typeof value !== 'number' || !Number.isFinite(value)) {
    return STARTUP_UNAVAILABLE_MS.toString() + 'ms';
  }
  const rounded: number = Math.round(value);
  if (!Number.isSafeInteger(rounded)) {
    return STARTUP_UNAVAILABLE_MS.toString() + 'ms';
  }
  return rounded.toString() + 'ms';
}

/**
 * Formats the key timeline deltas as ONE line of labels and numbers only.
 * This must never include a URL, profile id, node name, cookie or secret.
 */
export function formatStartupTimelineLog(summary: StartupTimelineSummary): string {
  return 'startup' +
    ' launchToStage=' + formatMs(summary.launchToStageMs) +
    ' stageToInit=' + formatMs(summary.stageToCoordinatorInitMs) +
    ' initToMount=' + formatMs(summary.coordinatorInitToWebMountMs) +
    ' mountToAttach=' + formatMs(summary.webMountToAttachMs) +
    ' attachToGate=' + formatMs(summary.attachToFastGateOpenMs) +
    ' gateToDispatch=' + formatMs(summary.fastGateOpenToLoadDispatchMs) +
    ' launchToDispatch=' + formatMs(summary.launchToLoadDispatchMs) +
    ' attachToDispatch=' + formatMs(summary.attachToLoadDispatchMs) +
    ' dispatchToBegin=' + formatMs(summary.loadDispatchToPageBeginMs) +
    ' beginToFcp=' + formatMs(summary.pageBeginToFcpMs) +
    ' launchToFcp=' + formatMs(summary.launchToFcpMs) +
    ' fcpToOverlay=' + formatMs(summary.fcpToOverlayRetiredMs) +
    ' launchToInteractive=' + formatMs(summary.launchToInteractiveMs) +
    ' dispatchToInteractive=' + formatMs(summary.loadDispatchToInteractiveMs) +
    ' missing=' + summary.missingPhaseCount.toString();
}

/** Persisted cookie-jar ownership/cleanliness marker. */
export interface CookieJarStateMarker {
  /** Opaque profile id that owned the jar at the last clean save. */
  ownerProfileId: string;
  /** True only after a FULL restore + save completed cleanly. */
  clean: boolean;
  /** Monotonic session/wipe epoch; 0 means "never cleanly persisted". */
  jarEpoch: number;
  /** Wall-clock write time, for diagnostics only (never trusted for policy). */
  updatedAtMs: number;
}

/** Fail-closed cold-start decision for the cookie jar. */
export interface CookieRestoreDecision {
  /** True only when the redundant cold restore can be skipped safely. */
  shouldSkipRestore: boolean;
  /** The inverse of `shouldSkipRestore`, spelled out for callers. */
  fullRestoreRequired: boolean;
  /** Stable label-only reason code (never contains PII). */
  reason: string;
}

export const COOKIE_RESTORE_REASON_CLEAN_MATCH: string = 'clean-match';
export const COOKIE_RESTORE_REASON_DIRTY_MARKER: string = 'dirty-marker';
export const COOKIE_RESTORE_REASON_MISSING_MARKER: string = 'missing-marker';
export const COOKIE_RESTORE_REASON_INCOGNITO: string = 'incognito';
export const COOKIE_RESTORE_REASON_PROFILE_MISMATCH: string = 'profile-mismatch';
export const COOKIE_RESTORE_REASON_EPOCH_MISMATCH: string = 'epoch-mismatch';
export const COOKIE_RESTORE_REASON_INVALID_MARKER: string = 'invalid-marker';
export const COOKIE_RESTORE_REASON_INVALID_INPUT: string = 'invalid-input';
/**
 * Iter 44B: the marker says clean, but the LIVE ArkWeb jar holds no ChatGPT
 * cookies (external wipe / OS cache clear / crash). Always fail CLOSED and
 * restore from the HUKS vault.
 */
export const COOKIE_RESTORE_REASON_JAR_EMPTY_MISMATCH: string = 'jar-empty-mismatch';

/** Serialises a marker to stable JSON. Invalid numbers are written as 0. */
export function serializeCookieJarMarker(marker: CookieJarStateMarker): string {
  if (marker === null || typeof marker !== 'object') {
    const empty: CookieJarStateMarker = {
      ownerProfileId: '',
      clean: false,
      jarEpoch: 0,
      updatedAtMs: 0
    };
    return JSON.stringify(empty);
  }
  const rawOwner: string = marker.ownerProfileId;
  const owner: string = typeof rawOwner === 'string' ? rawOwner : '';
  const rawEpoch: number = marker.jarEpoch;
  const roundedEpoch: number = Number.isFinite(rawEpoch) && rawEpoch >= 0
    ? Math.round(rawEpoch) : 0;
  const epoch: number = Number.isSafeInteger(roundedEpoch) && roundedEpoch >= 0
    ? roundedEpoch : 0;
  const rawUpdated: number = marker.updatedAtMs;
  const roundedUpdated: number = Number.isFinite(rawUpdated) && rawUpdated >= 0
    ? Math.round(rawUpdated) : 0;
  const updated: number = Number.isSafeInteger(roundedUpdated) && roundedUpdated >= 0
    ? roundedUpdated : 0;
  const persisted: CookieJarStateMarker = {
    ownerProfileId: owner,
    clean: marker.clean === true,
    jarEpoch: epoch,
    updatedAtMs: updated
  };
  return JSON.stringify(persisted);
}

/** True for a plain JSON object (not null, not an array). */
function isPlainJsonObject(value: Object | null): boolean {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

/**
 * Parses a marker, returning null for missing, corrupt or malformed JSON. A
 * null result must be treated as "full restore required" by the caller.
 */
export function parseCookieJarMarker(json: string): CookieJarStateMarker | null {
  if (typeof json !== 'string') {
    return null;
  }
  const text: string = json.trim();
  if (text.length === 0) {
    return null;
  }
  let parsed: Object | null = null;
  try {
    parsed = JSON.parse(text) as Object | null;
  } catch (err) {
    return null;
  }
  if (!isPlainJsonObject(parsed)) {
    return null;
  }
  const record: Record<string, Object> = parsed as Record<string, Object>;
  const ownerRaw: Object | undefined = record['ownerProfileId'];
  const cleanRaw: Object | undefined = record['clean'];
  const epochRaw: Object | undefined = record['jarEpoch'];
  const updatedRaw: Object | undefined = record['updatedAtMs'];
  if (typeof ownerRaw !== 'string' || typeof cleanRaw !== 'boolean') {
    return null;
  }
  if (typeof epochRaw !== 'number' || typeof updatedRaw !== 'number') {
    return null;
  }
  const owner: string = ownerRaw as string;
  const clean: boolean = cleanRaw as boolean;
  const epoch: number = epochRaw as number;
  const updated: number = updatedRaw as number;
  if (!Number.isFinite(epoch) || !Number.isSafeInteger(epoch) || epoch < 0) {
    return null;
  }
  if (!Number.isFinite(updated) || updated < 0 || updated > Number.MAX_SAFE_INTEGER) {
    return null;
  }
  const marker: CookieJarStateMarker = {
    ownerProfileId: owner,
    clean: clean,
    jarEpoch: epoch,
    updatedAtMs: updated
  };
  return marker;
}

/** Builds a fail-closed decision with an explicit stable reason label. */
function cookieRestoreDecision(shouldSkip: boolean, reason: string): CookieRestoreDecision {
  const decision: CookieRestoreDecision = {
    shouldSkipRestore: shouldSkip,
    fullRestoreRequired: !shouldSkip,
    reason: reason
  };
  return decision;
}

/** Structural validation for a directly constructed (non-parsed) marker. */
function isWellFormedMarker(marker: CookieJarStateMarker): boolean {
  if (marker === null || typeof marker !== 'object') {
    return false;
  }
  if (typeof marker.ownerProfileId !== 'string') {
    return false;
  }
  if (typeof marker.clean !== 'boolean') {
    return false;
  }
  if (!Number.isFinite(marker.jarEpoch) || !Number.isSafeInteger(marker.jarEpoch) ||
    marker.jarEpoch < 0) {
    return false;
  }
  if (!Number.isFinite(marker.updatedAtMs) || marker.updatedAtMs < 0
    || marker.updatedAtMs > Number.MAX_SAFE_INTEGER) {
    return false;
  }
  return true;
}

/**
 * Atomic two-phase clean-jar policy. Skip the redundant cold HUKS restore IFF:
 *
 *  1. not incognito (incognito NEVER trusts the normal jar);
 *  2. marker present, well formed and `clean === true` (a crash mid-switch
 *     leaves `clean = false` -> full restore);
 *  3. `ownerProfileId.length > 0 && ownerProfileId === activeProfileId`;
 *  4. `jarEpoch > 0 && jarEpoch === expectedJarEpoch`.
 *
 * Anything else — missing/corrupt marker, profile mismatch, epoch mismatch,
 * zero/negative epoch, invalid expected input — fails CLOSED.
 */
export function evaluateColdCookieRestorePolicy(marker: CookieJarStateMarker | null,
  activeProfileId: string, isIncognito: boolean, expectedJarEpoch: number): CookieRestoreDecision {
  if (isIncognito === true) {
    return cookieRestoreDecision(false, COOKIE_RESTORE_REASON_INCOGNITO);
  }
  if (marker === null || marker === undefined) {
    return cookieRestoreDecision(false, COOKIE_RESTORE_REASON_MISSING_MARKER);
  }
  if (!isWellFormedMarker(marker)) {
    return cookieRestoreDecision(false, COOKIE_RESTORE_REASON_INVALID_MARKER);
  }
  if (marker.clean !== true) {
    return cookieRestoreDecision(false, COOKIE_RESTORE_REASON_DIRTY_MARKER);
  }
  if (typeof activeProfileId !== 'string' || activeProfileId.length === 0
    || marker.ownerProfileId.length === 0 || marker.ownerProfileId !== activeProfileId) {
    return cookieRestoreDecision(false, COOKIE_RESTORE_REASON_PROFILE_MISMATCH);
  }
  if (!Number.isFinite(expectedJarEpoch) || !Number.isSafeInteger(expectedJarEpoch)
    || expectedJarEpoch <= 0) {
    return cookieRestoreDecision(false, COOKIE_RESTORE_REASON_INVALID_INPUT);
  }
  if (marker.jarEpoch <= 0 || marker.jarEpoch !== expectedJarEpoch) {
    return cookieRestoreDecision(false, COOKIE_RESTORE_REASON_EPOCH_MISMATCH);
  }
  return cookieRestoreDecision(true, COOKIE_RESTORE_REASON_CLEAN_MATCH);
}

/**
 * Boolean convenience wrapper: true only when the redundant cold restore can
 * be skipped. Every failure mode returns false (restore).
 */
export function shouldSkipRedundantColdCookieRestore(marker: CookieJarStateMarker | null,
  activeProfileId: string, isIncognito: boolean, expectedJarEpoch: number): boolean {
  return evaluateColdCookieRestorePolicy(marker, activeProfileId, isIncognito,
    expectedJarEpoch).shouldSkipRestore;
}

/**
 * Iter 44B fail-closed LIVE-JAR sanity check layered on top of the clean-marker
 * policy.
 *
 * A clean marker proves the jar was healthy at the LAST write, but an external
 * wipe (OS cache clear, another process, a crash, or an out-of-band device
 * test) can empty the live ArkWeb jar while the marker still reads `clean`.
 * Skipping the HUKS restore in that state shows ChatGPT's logged-out landing page
 * and (worse) lets the next switch overwrite the vault.
 *
 * This wrapper therefore:
 *  1. first evaluates the existing policy (unchanged, backward compatible);
 *  2. if — and only if — that would skip the restore, additionally requires
 *     that the live jar actually holds ChatGPT cookies whenever the profile is
 *     known to store `expectedProfileCookieCount > 0` cookies;
 *  3. otherwise fails CLOSED with `jar-empty-mismatch` so the FULL HUKS vault
 *     restore runs and the session self-heals.
 *
 * A profile that legitimately stores 0 cookies, or an incognito/dirty marker
 * that already forces a restore, is unaffected.
 */
export function evaluateColdCookieRestoreWithLiveJar(marker: CookieJarStateMarker | null,
  activeProfileId: string, isIncognito: boolean, expectedJarEpoch: number,
  expectedProfileCookieCount: number, liveJarHasGptCookies: boolean): CookieRestoreDecision {
  const base: CookieRestoreDecision = evaluateColdCookieRestorePolicy(marker,
    activeProfileId, isIncognito, expectedJarEpoch);
  if (!base.shouldSkipRestore) {
    return base;
  }
  const expected: number = Number.isFinite(expectedProfileCookieCount)
    && expectedProfileCookieCount > 0 ? Math.floor(expectedProfileCookieCount) : 0;
  if (expected > 0 && liveJarHasGptCookies !== true) {
    return cookieRestoreDecision(false, COOKIE_RESTORE_REASON_JAR_EMPTY_MISMATCH);
  }
  return base;
}

/** One named script's source, measured but never logged. */
export interface ScriptSourceEntry {
  /** Stable label (for example `FINGERPRINT` or `ICON_BOOST`). */
  label: string;
  /** Raw script body; only its UTF-8 byte length is retained. */
  script: string;
}

/** One measured script entry (label + exact UTF-8 byte count). */
export interface ScriptByteEntry {
  label: string;
  utf8Bytes: number;
}

/** Full per-script breakdown plus the total startup script bytes. */
export interface ScriptBundleReport {
  entries: Array<ScriptByteEntry>;
  totalBytes: number;
}

/**
 * Exact UTF-8 byte length of a string, without any platform encoder.
 *
 * Code points are read with `codePointAt`, which returns the full scalar for a
 * surrogate pair; lone surrogates are counted as the 3-byte U+FFFD replacement
 * (the same thing a standards-compliant UTF-8 encoder emits).
 */
export function utf8ByteLength(text: string): number {
  if (typeof text !== 'string' || text.length === 0) {
    return 0;
  }
  let bytes: number = 0;
  let index: number = 0;
  while (index < text.length) {
    const raw: number | undefined = text.codePointAt(index);
    const code: number = raw === undefined ? 0 : raw;
    if (code < 0x80) {
      bytes += 1;
      index += 1;
    } else if (code < 0x800) {
      bytes += 2;
      index += 1;
    } else if (code < 0x10000) {
      // Includes lone surrogate code units -> U+FFFD replacement (3 bytes).
      bytes += 3;
      index += 1;
    } else {
      // Valid surrogate pair -> 4-byte UTF-8 sequence.
      bytes += 4;
      index += 2;
    }
  }
  return bytes;
}

/**
 * Measures every named script entry and the bundle total. The returned report
 * keeps labels and byte counts only; script bodies are never copied out.
 */
export function measureScriptBundleBytes(entries: Array<ScriptSourceEntry>): ScriptBundleReport {
  const measured: Array<ScriptByteEntry> = [];
  if (!Array.isArray(entries)) {
    const emptyReport: ScriptBundleReport = {
      entries: measured,
      totalBytes: 0
    };
    return emptyReport;
  }
  let total: number = 0;
  for (let i = 0; i < entries.length; i++) {
    const source: ScriptSourceEntry = entries[i];
    if (source === null || source === undefined || typeof source !== 'object') {
      continue;
    }
    const label: string = typeof source.label === 'string' ? source.label : '';
    const script: string = typeof source.script === 'string' ? source.script : '';
    const size: number = utf8ByteLength(script);
    const entry: ScriptByteEntry = {
      label: label,
      utf8Bytes: size
    };
    measured.push(entry);
    total += size;
    if (!Number.isSafeInteger(total)) {
      total = Number.MAX_SAFE_INTEGER;
    }
  }
  const report: ScriptBundleReport = {
    entries: measured,
    totalBytes: total
  };
  return report;
}
