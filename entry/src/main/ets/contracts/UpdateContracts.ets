/**
 * UpdateContracts.ets — shared contracts for the GitHub Release update checker.
 *
 * Pure data model only: no Kit APIs, no I/O, no side effects, so this module
 * is safe to import from the UI layer and from the local JSVM unit tests.
 * The runtime implementation lives in `core/update/GitHubUpdateChecker.ets`.
 *
 * STRICT ARKTS RULES: explicit field types, named interfaces only, no `any` /
 * `unknown`, no index signatures.
 */

/** Lifecycle status of one update check. */
export enum UpdateCheckStatus {
  IDLE = 'idle',
  CHECKING = 'checking',
  UP_TO_DATE = 'up_to_date',
  AVAILABLE = 'available',
  ERROR = 'error'
}

/** One published GitHub release, normalized for the UI. */
export interface AppUpdateReleaseInfo {
  /** Raw release tag as published (e.g. `v1.0.1`). */
  tagName: string;
  /** Normalized version without the leading `v` (e.g. `1.0.1`). */
  version: string;
  /** Release title; falls back to the tag when GitHub returns no title. */
  title: string;
  /** Raw release notes (Markdown). Preview via formatReleaseNotesPreview. */
  notes: string;
  /** ISO-8601 publish timestamp as returned by GitHub ('' when absent). */
  publishedAt: string;
  /** Release page URL; always an `https://github.com/...` URL. */
  htmlUrl: string;
  /** File name of the preferred `.hap` asset ('' when the release has none). */
  hapAssetName: string;
  /** Download URL of the preferred `.hap` asset ('' when none is usable). */
  hapDownloadUrl: string;
  /** Size of the preferred `.hap` asset in bytes (0 when unknown). */
  hapSizeBytes: number;
}

/** Full update-checker state, safe to persist and publish to the UI. */
export interface AppUpdateState {
  /** Current lifecycle status of the last/active check. */
  status: UpdateCheckStatus;
  /** Local app version the remote release is compared against. */
  currentVersion: string;
  /** True when the remote release is strictly newer than currentVersion. */
  hasUpdate: boolean;
  /** Tag the user dismissed; suppresses the badge, never the check itself. */
  dismissedTag: string;
  /** Epoch ms of the last SUCCESSFUL check (0 = never checked). */
  lastCheckedAt: number;
  /** Friendly, user-facing failure text ('' unless status is ERROR). */
  errorMessage: string;
  /** Latest release details, or null when none could be parsed. */
  release: AppUpdateReleaseInfo | null;
}

/**
 * Fresh IDLE state for a given local version: no update, no error, never
 * checked, no release. Callers own persistence of `dismissedTag` and
 * `lastCheckedAt` across sessions.
 */
export function buildDefaultAppUpdateState(currentVersion: string): AppUpdateState {
  const state: AppUpdateState = {
    status: UpdateCheckStatus.IDLE,
    currentVersion: currentVersion,
    hasUpdate: false,
    dismissedTag: '',
    lastCheckedAt: 0,
    errorMessage: '',
    release: null
  };
  return state;
}
