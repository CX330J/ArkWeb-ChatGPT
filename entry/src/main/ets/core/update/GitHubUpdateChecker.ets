/**
 * GitHubUpdateChecker.ets — privacy-safe GitHub Releases update checker.
 *
 * Resolves the latest published release (tag/version/title/notes/published
 * date/release page/.hap asset) and compares it with the installed app
 * version using a dependency-free semver comparison. The network call routes
 * through the local mihomo mixed port only when proxy egress is required and
 * the gate is open; intentional DIRECT mode is explicit and remains direct.
 *
 * FOUR-TIER ZERO-RATE-LIMIT CHAIN: unauthenticated `api.github.com` allows
 * only 60 requests/hour per IP, and shared proxy exit IPs exhaust that
 * instantly (HTTP 403/429). A direct connection from Mainland China is also
 * unreliable. The checker therefore walks these sources in order and returns
 * the FIRST usable answer (UP_TO_DATE or AVAILABLE), stamping `lastCheckedAt`:
 *
 *   1. `cdn.jsdelivr.net/gh/.../release.json`   — CDN manifest, no API quota
 *   2. `fastly.jsdelivr.net/gh/.../release.json` — same file, second edge
 *   3. `github.com/.../releases.atom`           — public feed, no API quota
 *   4. `github.com/.../releases/latest` with `Accept: application/json`
 *      — web-frontend JSON, no REST quota
 *   5. `api.github.com/repos/.../releases/latest` — standard REST fallback
 *
 * ERROR is returned ONLY when every source fails. The CDN tiers read the
 * hand-maintained `release.json` at the repo root, so a release is announced
 * by updating that file alongside the GitHub Release.
 *
 * Every failure mode (timeout, offline, rate limit, HTTP 404 no-release-yet,
 * malformed payload) resolves to an `AppUpdateState` — this module NEVER
 * throws to its caller and never blocks the caller's thread.
 *
 * Security notes:
 *  - Only `https://github.com/...` and `https://objects.githubusercontent.com/...`
 *    URLs are ever surfaced as clickable/downloadable links; anything else is
 *    dropped (release page falls back to the known-good releases page).
 *  - No URL, header, token or response body is logged by this module.
 *
 * Pure helpers are exported for the local JSVM unit tests.
 */

import { connection, http } from '@kit.NetworkKit';
import {
  AppUpdateReleaseInfo,
  AppUpdateState,
  buildDefaultAppUpdateState,
  UpdateCheckStatus
} from '../../contracts/UpdateContracts';

/** GitHub repository whose Releases drive the update check. */
export const GITHUB_UPDATE_REPO: string = 'CX330J/ArkWeb-ChatGPT';

/** GitHub REST endpoint returning the latest non-draft, non-prerelease release. */
export const GITHUB_LATEST_RELEASE_API: string =
  'https://api.github.com/repos/CX330J/ArkWeb-ChatGPT/releases/latest';

/** Human-facing releases page used as the safe HTML URL fallback. */
export const GITHUB_RELEASES_PAGE_URL: string =
  'https://github.com/CX330J/ArkWeb-ChatGPT/releases';

/**
 * Public Atom feed of the repository releases. Served by `github.com` (NOT
 * `api.github.com`), so it carries ZERO REST API rate-limit quota and keeps
 * working from shared proxy exit IPs that already exhausted the 60 req/h
 * unauthenticated API budget. Tier 3 of the update chain.
 */
export const GITHUB_RELEASES_ATOM_URL: string =
  'https://github.com/CX330J/ArkWeb-ChatGPT/releases.atom';

/**
 * Tier 1: jsDelivr CDN copy of the repo-root `release.json` manifest. No API
 * quota at all, and reachable from Mainland China without a proxy, so it is
 * the primary source for DIRECT-mode users.
 */
export const GITHUB_MANIFEST_JSDELIVR_URL: string =
  'https://cdn.jsdelivr.net/gh/CX330J/ArkWeb-ChatGPT@main/release.json';

/** Tier 2: same `release.json`, served by the Fastly-backed jsDelivr edge. */
export const GITHUB_MANIFEST_FASTLY_URL: string =
  'https://fastly.jsdelivr.net/gh/CX330J/ArkWeb-ChatGPT@main/release.json';

/**
 * Tier 4: GitHub web frontend JSON. Requesting the HTML releases page with
 * `Accept: application/json` yields `{"tag_name":"v1.0.0", ...}` and carries
 * ZERO REST API quota (it is the web UI, not `api.github.com`).
 */
export const GITHUB_WEB_LATEST_URL: string =
  'https://github.com/CX330J/ArkWeb-ChatGPT/releases/latest';

/**
 * Silent auto-check cooldown: 24 hours (once per day).
 *
 * The startup check is a quiet background probe, so one check per day keeps
 * the GitHub release sources out of the startup path without ever leaving the
 * user on a stale build for long. A manual 检查更新 tap bypasses it entirely.
 */
export const UPDATE_CHECK_COOLDOWN_MS: number = 24 * 60 * 60 * 1000;

/** Default connect/read timeout for one update check. */
export const UPDATE_CHECK_TIMEOUT_MS: number = 10000;

/** Hard upper bound for one update-check connect/read timeout (ms). */
export const UPDATE_CHECK_MAX_TIMEOUT_MS: number = 30000;

/**
 * Hard response body cap (bytes) passed to the HTTP stack as `maxLimit` and
 * enforced again on the decoded text before parsing. Release manifests/feeds
 * are a few KB; 256 KB leaves generous headroom while rejecting abuse.
 */
export const UPDATE_RESPONSE_MAX_BYTES: number = 256 * 1024;

/** Only these HTTPS origins may reach the UI as release/download links. */
const GITHUB_WEB_PREFIX: string = 'https://github.com/';
const GITHUB_OBJECTS_PREFIX: string = 'https://objects.githubusercontent.com/';

/** Default preview length for release notes. */
const RELEASE_NOTES_PREVIEW_CHARS: number = 280;

const MSG_PARSE_FAILED: string = '更新信息解析失败';
const MSG_EMPTY_BODY: string = '更新信息为空';
const MSG_RATE_LIMITED: string = 'GitHub API 请求受限，请稍后重试';
const MSG_NETWORK_FAILED: string = '网络连接失败，请检查网络后重试';

// --------------------------------------------------------------------------
// GitHub JSON payload shape (every field optional: JSON is untrusted input)
// --------------------------------------------------------------------------

interface GitHubReleaseAssetJson {
  name?: string;
  browser_download_url?: string;
  size?: number;
}

interface GitHubReleaseJson {
  tag_name?: string;
  name?: string;
  body?: string;
  published_at?: string;
  html_url?: string;
  draft?: boolean;
  assets?: Array<GitHubReleaseAssetJson | null>;
}

/**
 * Shape of the repo-root `release.json` manifest served by the CDN tiers.
 * Every field optional: the file is untrusted input from a remote edge.
 */
interface ReleaseManifestJson {
  tagName?: string;
  version?: string;
  title?: string;
  notes?: string;
  publishedAt?: string;
  htmlUrl?: string;
  hapAssetName?: string;
  hapDownloadUrl?: string;
  hapSizeBytes?: number;
}

/** Normalized `.hap` asset selection. */
interface HapAssetSelection {
  name: string;
  downloadUrl: string;
  sizeBytes: number;
}

/** Parsed semver parts: numeric core + prerelease identifiers. */
interface SemverParts {
  core: Array<number>;
  prerelease: Array<string>;
}

// --------------------------------------------------------------------------
// Small runtime-safe readers (JSON can violate the declared types)
// --------------------------------------------------------------------------

/** Reads a string field; absent/mistyped values degrade to ''. */
function readJsonString(value: string | undefined): string {
  return typeof value === 'string' ? value : '';
}

/** Reads a non-negative asset size in whole bytes; invalid -> 0. */
function readJsonSize(value: number | undefined): number {
  if (typeof value !== 'number' || !Number.isFinite(value) || value <= 0) {
    return 0;
  }
  return Math.floor(value);
}

/** True for a non-empty all-digit identifier (semver prerelease numeric). */
function isNumericIdentifier(value: string): boolean {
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
 * Numeric value of a version token's leading digits, or 0 when the token has
 * no numeric prefix. Huge values clamp to MAX_SAFE_INTEGER so comparisons stay
 * deterministic instead of collapsing to Infinity.
 */
function parseLeadingNumeric(token: string): number {
  const text: string = token.trim();
  let digits: number = 0;
  while (digits < text.length) {
    const code: number = text.charCodeAt(digits);
    if (code < 48 || code > 57) {
      break;
    }
    digits++;
  }
  if (digits === 0) {
    return 0;
  }
  const value: number = Number(text.substring(0, digits));
  if (!Number.isFinite(value) || value > Number.MAX_SAFE_INTEGER) {
    return Number.MAX_SAFE_INTEGER;
  }
  return value;
}

// --------------------------------------------------------------------------
// Pure version helpers
// --------------------------------------------------------------------------

/**
 * Strips surrounding whitespace and ONE leading `v`/`V` from a release tag:
 * `" v1.0.1 "` -> `"1.0.1"`, `"1.2.0"` -> `"1.2.0"`, `""` -> `""`.
 */
export function normalizeVersionTag(raw: string): string {
  const trimmed: string = raw.trim();
  if (trimmed.length === 0) {
    return '';
  }
  const first: string = trimmed.charAt(0);
  if (first === 'v' || first === 'V') {
    return trimmed.substring(1).trim();
  }
  return trimmed;
}

/** Splits a version string into numeric core + prerelease identifiers. */
function parseSemverParts(raw: string): SemverParts {
  let text: string = normalizeVersionTag(raw);
  // Build metadata never participates in precedence.
  const buildIndex: number = text.indexOf('+');
  if (buildIndex >= 0) {
    text = text.substring(0, buildIndex);
  }
  // The FIRST '-' starts the prerelease; later '-' belong to identifiers.
  let prereleaseText: string = '';
  const dashIndex: number = text.indexOf('-');
  if (dashIndex >= 0) {
    prereleaseText = text.substring(dashIndex + 1);
    text = text.substring(0, dashIndex);
  }
  const coreTokens: Array<string> = text.split('.');
  const core: Array<number> = [];
  for (let i = 0; i < coreTokens.length; i++) {
    core.push(parseLeadingNumeric(coreTokens[i]));
  }
  const prerelease: Array<string> = prereleaseText.length > 0
    ? prereleaseText.split('.') : [];
  const parts: SemverParts = {
    core: core,
    prerelease: prerelease
  };
  return parts;
}

/**
 * Semver prerelease identifier precedence: numeric identifiers compare
 * numerically and rank BELOW alphanumeric identifiers; alphanumerics compare
 * by ASCII order. Garbage identifiers are compared as opaque strings.
 */
function comparePrereleaseIdentifier(a: string, b: string): number {
  const aNumeric: boolean = isNumericIdentifier(a);
  const bNumeric: boolean = isNumericIdentifier(b);
  if (aNumeric && bNumeric) {
    const aValue: number = parseLeadingNumeric(a);
    const bValue: number = parseLeadingNumeric(b);
    if (aValue > bValue) {
      return 1;
    }
    if (aValue < bValue) {
      return -1;
    }
    return 0;
  }
  if (aNumeric) {
    return -1;
  }
  if (bNumeric) {
    return 1;
  }
  if (a < b) {
    return -1;
  }
  if (a > b) {
    return 1;
  }
  return 0;
}

/**
 * Compares two version strings semver-style.
 *
 * Returns `> 0` when `a` is newer, `0` when equal, `< 0` when `a` is older.
 * Handles `1.0.0`, `v1.0.1`, `1.2`, `1.2.0-beta.1`, `1.2.0+build`, missing
 * components (treated as 0) and non-numeric garbage (treated as 0.0.0).
 * Never throws.
 */
export function compareSemver(a: string, b: string): number {
  const partsA: SemverParts = parseSemverParts(a);
  const partsB: SemverParts = parseSemverParts(b);
  const coreLength: number = Math.max(partsA.core.length, partsB.core.length);
  for (let i = 0; i < coreLength; i++) {
    const valueA: number = i < partsA.core.length ? partsA.core[i] : 0;
    const valueB: number = i < partsB.core.length ? partsB.core[i] : 0;
    if (valueA > valueB) {
      return 1;
    }
    if (valueA < valueB) {
      return -1;
    }
  }
  // Equal numeric cores: a release outranks its prereleases.
  const preA: Array<string> = partsA.prerelease;
  const preB: Array<string> = partsB.prerelease;
  if (preA.length === 0 && preB.length === 0) {
    return 0;
  }
  if (preA.length === 0) {
    return 1;
  }
  if (preB.length === 0) {
    return -1;
  }
  const shared: number = Math.min(preA.length, preB.length);
  for (let i = 0; i < shared; i++) {
    const cmp: number = comparePrereleaseIdentifier(preA[i], preB[i]);
    if (cmp !== 0) {
      return cmp;
    }
  }
  if (preA.length === preB.length) {
    return 0;
  }
  return preA.length > preB.length ? 1 : -1;
}

// --------------------------------------------------------------------------
// Pure policy helpers
// --------------------------------------------------------------------------

/**
 * Whether a silent auto-check may run now.
 *
 * - Never checked (`lastCheckedAt <= 0`) or an invalid persisted value -> true.
 * - `elapsed >= cooldownMs` -> true.
 * - A backwards clock (`nowMs < lastCheckedAt`) -> true so a corrected clock
 *   cannot suppress updates indefinitely.
 * - Invalid `nowMs` -> false (never act on a broken clock).
 * - Invalid/negative cooldown -> the 24-hour default.
 */
export function shouldAutoCheckUpdate(lastCheckedAt: number, nowMs: number,
  cooldownMs: number = UPDATE_CHECK_COOLDOWN_MS): boolean {
  if (!Number.isFinite(nowMs)) {
    return false;
  }
  if (!Number.isFinite(lastCheckedAt) || lastCheckedAt <= 0) {
    return true;
  }
  let cooldown: number = cooldownMs;
  if (!Number.isFinite(cooldown) || cooldown < 0) {
    cooldown = UPDATE_CHECK_COOLDOWN_MS;
  }
  const elapsed: number = nowMs - lastCheckedAt;
  if (elapsed < 0) {
    return true;
  }
  return elapsed >= cooldown;
}

/**
 * Whether the update badge should be visible: an actionable update exists,
 * release details are present, and the user has not dismissed that exact tag.
 */
export function shouldShowUpdateBadge(state: AppUpdateState): boolean {
  return state.hasUpdate && state.release !== null &&
    state.release.tagName !== state.dismissedTag;
}

/**
 * Single-paragraph-safe preview of GitHub release notes.
 *
 * Normalizes CRLF/CR to LF, collapses runs of 3+ newlines to one blank line,
 * trims surrounding whitespace, and caps the result at `maxChars` characters
 * (default 280) including the trailing ellipsis. Never splits a surrogate
 * pair. Invalid/`< 1` limits fall back to the default.
 */
export function formatReleaseNotesPreview(rawNotes: string,
  maxChars: number = RELEASE_NOTES_PREVIEW_CHARS): string {
  let limit: number = RELEASE_NOTES_PREVIEW_CHARS;
  if (Number.isFinite(maxChars) && maxChars >= 1) {
    limit = Math.floor(maxChars);
  }
  let text: string = rawNotes.split('\r\n').join('\n').split('\r').join('\n');
  // At most one blank line between paragraphs.
  text = text.replace(/\n{3,}/g, '\n\n');
  text = text.trim();
  if (text.length <= limit) {
    return text;
  }
  if (limit <= 1) {
    return '…';
  }
  // Reserve one character for the ellipsis.
  let cut: number = limit - 1;
  if (cut > 0) {
    const lastCode: number = text.charCodeAt(cut - 1);
    // Do not leave a lone high surrogate at the cut point.
    if (lastCode >= 0xD800 && lastCode <= 0xDBFF) {
      cut--;
    }
  }
  const head: string = text.substring(0, cut).trim();
  if (head.length === 0) {
    return '…';
  }
  return head + '…';
}

// --------------------------------------------------------------------------
// Pure payload parsing
// --------------------------------------------------------------------------

/** True only for HTTPS GitHub release/download URLs. */
function isAllowedGitHubUrl(url: string): boolean {
  return url.startsWith(GITHUB_WEB_PREFIX) || url.startsWith(GITHUB_OBJECTS_PREFIX);
}

/** Picks the first `.hap` asset with a safe download URL. */
function selectHapAsset(assets: Array<GitHubReleaseAssetJson | null> | undefined):
  HapAssetSelection {
  const selection: HapAssetSelection = {
    name: '',
    downloadUrl: '',
    sizeBytes: 0
  };
  if (assets === undefined || !Array.isArray(assets)) {
    return selection;
  }
  for (let i = 0; i < assets.length; i++) {
    const asset: GitHubReleaseAssetJson | null = assets[i];
    if (asset === null || typeof asset !== 'object') {
      continue;
    }
    const name: string = readJsonString(asset.name).trim();
    if (!name.toLowerCase().endsWith('.hap')) {
      continue;
    }
    const downloadUrl: string = readJsonString(asset.browser_download_url).trim();
    if (!isAllowedGitHubUrl(downloadUrl)) {
      continue;
    }
    selection.name = name;
    selection.downloadUrl = downloadUrl;
    selection.sizeBytes = readJsonSize(asset.size);
    break;
  }
  return selection;
}

/**
 * Parses one GitHub `/releases/latest` response body into an AppUpdateState.
 *
 * - Malformed/empty JSON -> ERROR (never throws).
 * - `draft: true` or a missing tag -> UP_TO_DATE with no release (fail safe:
 *   a draft or shapeless payload must never offer a download).
 * - Otherwise the release is populated (safe URL fallbacks applied) and
 *   `hasUpdate = compareSemver(version, currentVersion) > 0`.
 *
 * Pure: `lastCheckedAt` is left at 0; the network fetcher stamps it after a
 * successful response.
 */
export function parseGitHubReleasePayload(rawJson: string,
  currentVersion: string): AppUpdateState {
  const state: AppUpdateState = buildDefaultAppUpdateState(currentVersion);
  const text: string = rawJson.trim();
  if (text.length === 0) {
    state.status = UpdateCheckStatus.ERROR;
    state.errorMessage = MSG_EMPTY_BODY;
    return state;
  }
  let parsed: GitHubReleaseJson | null = null;
  try {
    parsed = JSON.parse(text) as GitHubReleaseJson;
  } catch (err) {
    state.status = UpdateCheckStatus.ERROR;
    state.errorMessage = MSG_PARSE_FAILED;
    return state;
  }
  if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    state.status = UpdateCheckStatus.ERROR;
    state.errorMessage = MSG_PARSE_FAILED;
    return state;
  }
  // Draft releases are not published; they must never surface as updates.
  if (parsed.draft === true) {
    state.status = UpdateCheckStatus.UP_TO_DATE;
    return state;
  }
  const tagName: string = readJsonString(parsed.tag_name).trim();
  if (tagName.length === 0) {
    state.status = UpdateCheckStatus.UP_TO_DATE;
    return state;
  }
  const version: string = normalizeVersionTag(tagName);
  const title: string = readJsonString(parsed.name).trim();
  const htmlUrlRaw: string = readJsonString(parsed.html_url).trim();
  const publishedAt: string = readJsonString(parsed.published_at).trim();
  const notes: string = readJsonString(parsed.body);
  const hap: HapAssetSelection = selectHapAsset(parsed.assets);
  const release: AppUpdateReleaseInfo = {
    tagName: tagName,
    version: version,
    title: title.length > 0 ? title : tagName,
    notes: notes,
    publishedAt: publishedAt,
    htmlUrl: isAllowedGitHubUrl(htmlUrlRaw) ? htmlUrlRaw : GITHUB_RELEASES_PAGE_URL,
    hapAssetName: hap.name,
    hapDownloadUrl: hap.downloadUrl,
    hapSizeBytes: hap.sizeBytes
  };
  state.release = release;
  state.hasUpdate = compareSemver(version, currentVersion) > 0;
  state.status = state.hasUpdate
    ? UpdateCheckStatus.AVAILABLE : UpdateCheckStatus.UP_TO_DATE;
  return state;
}

/**
 * Parses the repo-root `release.json` manifest (Tiers 1–2) into an
 * AppUpdateState.
 *
 * - Empty body / malformed JSON / non-object -> ERROR (never throws).
 * - A manifest without a usable tag AND without a version -> UP_TO_DATE with
 *   no release (fail safe: a shapeless manifest must never offer a download).
 * - `htmlUrl` and `hapDownloadUrl` are allowlisted; anything outside
 *   `https://github.com/` / `https://objects.githubusercontent.com/` is
 *   dropped (release page falls back to the known-good releases page, an
 *   unsafe asset URL is discarded entirely).
 * - `hasUpdate = compareSemver(version, currentVersion) > 0`.
 *
 * Pure: `lastCheckedAt` is left at 0; the network fetcher stamps it after a
 * successful response.
 */
export function parseReleaseManifestJson(rawJson: string,
  currentVersion: string): AppUpdateState {
  const state: AppUpdateState = buildDefaultAppUpdateState(currentVersion);
  const text: string = rawJson.trim();
  if (text.length === 0) {
    state.status = UpdateCheckStatus.ERROR;
    state.errorMessage = MSG_EMPTY_BODY;
    return state;
  }
  let parsed: ReleaseManifestJson | null = null;
  try {
    parsed = JSON.parse(text) as ReleaseManifestJson;
  } catch (err) {
    state.status = UpdateCheckStatus.ERROR;
    state.errorMessage = MSG_PARSE_FAILED;
    return state;
  }
  if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    state.status = UpdateCheckStatus.ERROR;
    state.errorMessage = MSG_PARSE_FAILED;
    return state;
  }
  const versionRaw: string = normalizeVersionTag(readJsonString(parsed.version));
  let tagName: string = readJsonString(parsed.tagName).trim();
  if (tagName.length === 0 && versionRaw.length > 0) {
    // Hand-maintained manifest: tolerate a missing tag by deriving it from the
    // declared version (the canonical GitHub tag convention is `v<version>`).
    tagName = 'v' + versionRaw;
  }
  if (tagName.length === 0) {
    state.status = UpdateCheckStatus.UP_TO_DATE;
    return state;
  }
  const version: string = versionRaw.length > 0
    ? versionRaw : normalizeVersionTag(tagName);
  const title: string = readJsonString(parsed.title).trim();
  const htmlUrlRaw: string = readJsonString(parsed.htmlUrl).trim();
  const publishedAt: string = readJsonString(parsed.publishedAt).trim();
  const notes: string = readJsonString(parsed.notes);
  const hapAssetNameRaw: string = readJsonString(parsed.hapAssetName).trim();
  const hapDownloadUrlRaw: string = readJsonString(parsed.hapDownloadUrl).trim();
  const hapDownloadUrl: string = isAllowedGitHubUrl(hapDownloadUrlRaw)
    ? hapDownloadUrlRaw : '';
  const release: AppUpdateReleaseInfo = {
    tagName: tagName,
    version: version,
    title: title.length > 0 ? title : tagName,
    notes: notes,
    publishedAt: publishedAt,
    htmlUrl: isAllowedGitHubUrl(htmlUrlRaw) ? htmlUrlRaw : GITHUB_RELEASES_PAGE_URL,
    hapAssetName: hapDownloadUrl.length > 0 ? hapAssetNameRaw : '',
    hapDownloadUrl: hapDownloadUrl,
    hapSizeBytes: hapDownloadUrl.length > 0 ? readJsonSize(parsed.hapSizeBytes) : 0
  };
  state.release = release;
  state.hasUpdate = compareSemver(version, currentVersion) > 0;
  state.status = state.hasUpdate
    ? UpdateCheckStatus.AVAILABLE : UpdateCheckStatus.UP_TO_DATE;
  return state;
}

/**
 * Parses the GitHub web-frontend JSON (Tier 4) into an AppUpdateState.
 *
 * `github.com/.../releases/latest` with `Accept: application/json` returns a
 * slim payload — `{"tag_name":"v1.0.0", "update_url":"/owner/repo/..."}` — and
 * carries ZERO REST API quota. It lists no notes, date or assets, so the
 * canonical release page and `.hap` URLs are built from the tag using the
 * repository's release naming convention (same as the Atom parser).
 *
 * - Empty body / malformed JSON / non-object -> ERROR (never throws).
 * - Missing tag -> UP_TO_DATE with no release (fail safe).
 */
export function parseGitHubWebLatestJson(rawJson: string,
  currentVersion: string): AppUpdateState {
  const state: AppUpdateState = buildDefaultAppUpdateState(currentVersion);
  const text: string = rawJson.trim();
  if (text.length === 0) {
    state.status = UpdateCheckStatus.ERROR;
    state.errorMessage = MSG_EMPTY_BODY;
    return state;
  }
  let parsed: GitHubReleaseJson | null = null;
  try {
    parsed = JSON.parse(text) as GitHubReleaseJson;
  } catch (err) {
    state.status = UpdateCheckStatus.ERROR;
    state.errorMessage = MSG_PARSE_FAILED;
    return state;
  }
  if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    state.status = UpdateCheckStatus.ERROR;
    state.errorMessage = MSG_PARSE_FAILED;
    return state;
  }
  const tagName: string = readJsonString(parsed.tag_name).trim();
  if (tagName.length === 0) {
    state.status = UpdateCheckStatus.UP_TO_DATE;
    return state;
  }
  const version: string = normalizeVersionTag(tagName);
  const title: string = readJsonString(parsed.name).trim();
  const hapAssetName: string = 'ArkWeb-ChatGPT-' + tagName + '-unsigned.hap';
  const release: AppUpdateReleaseInfo = {
    tagName: tagName,
    version: version,
    title: title.length > 0 ? title : tagName,
    notes: readJsonString(parsed.body),
    publishedAt: readJsonString(parsed.published_at).trim(),
    htmlUrl: 'https://github.com/' + GITHUB_UPDATE_REPO + '/releases/tag/' + tagName,
    hapAssetName: hapAssetName,
    hapDownloadUrl: 'https://github.com/' + GITHUB_UPDATE_REPO + '/releases/download/'
      + tagName + '/' + hapAssetName,
    hapSizeBytes: 0
  };
  state.release = release;
  state.hasUpdate = compareSemver(version, currentVersion) > 0;
  state.status = state.hasUpdate
    ? UpdateCheckStatus.AVAILABLE : UpdateCheckStatus.UP_TO_DATE;
  return state;
}

// --------------------------------------------------------------------------
// Atom feed parsing (`releases.atom` — zero API rate-limit quota)
// --------------------------------------------------------------------------

/** True for XML name characters after `<name` (`>`, `/`, whitespace). */
function isElementBoundary(ch: string): boolean {
  return ch === '>' || ch === '/' || ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r';
}

/**
 * Inner text of the FIRST `<name ...>...</name>` element ('' when absent).
 * Tolerates attributes on the open tag and never matches a longer sibling
 * name (`<entry` vs `<entries`).
 */
function extractFirstElementText(xml: string, name: string): string {
  const openPrefix: string = '<' + name;
  let searchFrom: number = 0;
  while (searchFrom < xml.length) {
    const open: number = xml.indexOf(openPrefix, searchFrom);
    if (open < 0) {
      return '';
    }
    const afterName: number = open + openPrefix.length;
    const boundary: string = afterName < xml.length ? xml.charAt(afterName) : '';
    if (!isElementBoundary(boundary)) {
      searchFrom = afterName;
      continue;
    }
    const tagEnd: number = xml.indexOf('>', afterName);
    if (tagEnd < 0) {
      return '';
    }
    // Self-closing (`<name .../>`) has no inner text.
    if (xml.charAt(tagEnd - 1) === '/') {
      return '';
    }
    const close: number = xml.indexOf('</' + name + '>', tagEnd + 1);
    if (close < 0) {
      return '';
    }
    return xml.substring(tagEnd + 1, close);
  }
  return '';
}

/** Value of one attribute inside an element's open-tag markup ('' if none). */
function extractAttribute(markup: string, attribute: string): string {
  const needle: string = attribute + '=';
  let searchFrom: number = 0;
  while (searchFrom < markup.length) {
    const idx: number = markup.indexOf(needle, searchFrom);
    if (idx < 0) {
      return '';
    }
    const before: string = idx > 0 ? markup.charAt(idx - 1) : ' ';
    if (before === ' ' || before === '\t' || before === '\n' || before === '\r') {
      let valueStart: number = idx + needle.length;
      const quote: string = valueStart < markup.length ? markup.charAt(valueStart) : '';
      if (quote === '"' || quote === '\'') {
        valueStart++;
        const valueEnd: number = markup.indexOf(quote, valueStart);
        if (valueEnd >= 0) {
          return markup.substring(valueStart, valueEnd);
        }
      }
    }
    searchFrom = idx + needle.length;
  }
  return '';
}

/**
 * Decodes the HTML entities GitHub puts in Atom titles/content. `&amp;` is
 * decoded LAST so an escaped literal (`&amp;lt;`) cannot turn into a tag.
 */
function decodeHtmlEntities(text: string): string {
  let out: string = text;
  out = out.split('&lt;').join('<');
  out = out.split('&gt;').join('>');
  out = out.split('&quot;').join('"');
  out = out.split('&#39;').join('\'');
  out = out.split('&apos;').join('\'');
  out = out.split('&nbsp;').join(' ');
  out = out.split('&amp;').join('&');
  return out;
}

/**
 * Converts the Atom `<content type="html">` body into clean plain text:
 * entities decoded, `<br>` / `</p>` / `</li>` to newlines, `<li>` to `- `,
 * every remaining tag stripped, CRLF normalized and 3+ blank lines collapsed.
 *
 * GitHub escapes its HTML into the XML, so common punctuation arrives
 * DOUBLE-escaped (`&amp;quot;`). The entity pass therefore runs once before
 * the tag conversion (to expose the real `<p>` / `<li>` markup) and once
 * after it (to decode the HTML-layer entities left in the text).
 */
function atomHtmlToNotes(raw: string): string {
  let text: string = decodeHtmlEntities(raw);
  // Defensive: some feeds wrap the body in CDATA instead of escaping it.
  const cdataStart: number = text.indexOf('<![CDATA[');
  if (cdataStart >= 0) {
    const cdataEnd: number = text.indexOf(']]>', cdataStart);
    text = cdataEnd > cdataStart
      ? text.substring(cdataStart + 9, cdataEnd) : text.substring(cdataStart + 9);
  }
  text = text.replace(/<br\s*\/?>/gi, '\n');
  text = text.replace(/<\/p>/gi, '\n');
  text = text.replace(/<\/li>/gi, '\n');
  text = text.replace(/<li[^>]*>/gi, '- ');
  text = text.replace(/<[^>]*>/g, '');
  text = decodeHtmlEntities(text);
  text = text.split('\r\n').join('\n').split('\r').join('\n');
  text = text.replace(/\n{3,}/g, '\n\n');
  return text.trim();
}

/**
 * Release tag from one Atom `<entry>`:
 *  1. the first `<link ... href=".../releases/tag/<tag>"/>`;
 *  2. else the `<id>` (`tag:github.com,2008:Repository/<id>/<tag>`).
 * Returns '' when neither carries a tag.
 */
function extractAtomTag(entry: string): string {
  const marker: string = '/releases/tag/';
  let searchFrom: number = 0;
  while (searchFrom < entry.length) {
    const linkOpen: number = entry.indexOf('<link', searchFrom);
    if (linkOpen < 0) {
      break;
    }
    const linkEnd: number = entry.indexOf('>', linkOpen);
    if (linkEnd < 0) {
      break;
    }
    const href: string = extractAttribute(entry.substring(linkOpen, linkEnd + 1), 'href');
    const at: number = href.indexOf(marker);
    if (at >= 0) {
      let tag: string = href.substring(at + marker.length);
      const query: number = tag.indexOf('?');
      if (query >= 0) {
        tag = tag.substring(0, query);
      }
      const hash: number = tag.indexOf('#');
      if (hash >= 0) {
        tag = tag.substring(0, hash);
      }
      tag = tag.trim();
      if (tag.length > 0) {
        return tag;
      }
    }
    searchFrom = linkEnd + 1;
  }
  const id: string = decodeHtmlEntities(extractFirstElementText(entry, 'id')).trim();
  const slash: number = id.lastIndexOf('/');
  if (slash >= 0) {
    return id.substring(slash + 1).trim();
  }
  return '';
}

/**
 * Parses the FIRST `<entry>` of `releases.atom` into an AppUpdateState.
 *
 * ZERO API rate limit: `github.com/.../releases.atom` is a public feed, so a
 * shared proxy exit IP that exhausted the REST budget can still check for
 * updates. The feed does not list release assets, so the canonical `.hap`
 * URL is built from the repository's release naming convention.
 *
 * - Empty body / non-feed XML -> ERROR (never throws).
 * - A valid feed with no `<entry>` (nothing published) -> UP_TO_DATE.
 * - An entry without a usable tag -> UP_TO_DATE (fail safe, like the JSON
 *   parser's missing-tag path).
 */
export function parseGitHubReleasesAtom(rawXml: string,
  currentVersion: string): AppUpdateState {
  const state: AppUpdateState = buildDefaultAppUpdateState(currentVersion);
  const xml: string = rawXml.trim();
  if (xml.length === 0) {
    state.status = UpdateCheckStatus.ERROR;
    state.errorMessage = MSG_EMPTY_BODY;
    return state;
  }
  if (xml.indexOf('<feed') < 0) {
    state.status = UpdateCheckStatus.ERROR;
    state.errorMessage = MSG_PARSE_FAILED;
    return state;
  }
  const entry: string = extractFirstElementText(xml, 'entry');
  if (entry.trim().length === 0) {
    // Valid feed, no published release yet: nothing to update to.
    state.status = UpdateCheckStatus.UP_TO_DATE;
    return state;
  }
  const tagName: string = extractAtomTag(entry);
  if (tagName.length === 0) {
    state.status = UpdateCheckStatus.UP_TO_DATE;
    return state;
  }
  const version: string = normalizeVersionTag(tagName);
  const titleRaw: string = decodeHtmlEntities(extractFirstElementText(entry, 'title')).trim();
  const updated: string = extractFirstElementText(entry, 'updated').trim();
  const notes: string = atomHtmlToNotes(extractFirstElementText(entry, 'content'));
  const hapAssetName: string = 'ArkWeb-ChatGPT-' + tagName + '-unsigned.hap';
  const release: AppUpdateReleaseInfo = {
    tagName: tagName,
    version: version,
    title: titleRaw.length > 0 ? titleRaw : tagName,
    notes: notes,
    publishedAt: updated,
    htmlUrl: 'https://github.com/' + GITHUB_UPDATE_REPO + '/releases/tag/' + tagName,
    hapAssetName: hapAssetName,
    hapDownloadUrl: 'https://github.com/' + GITHUB_UPDATE_REPO + '/releases/download/'
      + tagName + '/' + hapAssetName,
    hapSizeBytes: 0
  };
  state.release = release;
  state.hasUpdate = compareSemver(version, currentVersion) > 0;
  state.status = state.hasUpdate
    ? UpdateCheckStatus.AVAILABLE : UpdateCheckStatus.UP_TO_DATE;
  return state;
}

// --------------------------------------------------------------------------
// Network fetcher
// --------------------------------------------------------------------------

/** Invalid/non-positive timeouts fall back to the 10 s default; values above
 * the hard cap are clamped to UPDATE_CHECK_MAX_TIMEOUT_MS. */
export function sanitizeTimeoutMs(timeoutMs: number): number {
  if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
    return UPDATE_CHECK_TIMEOUT_MS;
  }
  return Math.min(UPDATE_CHECK_MAX_TIMEOUT_MS, Math.max(1, Math.floor(timeoutMs)));
}

/** ERROR state with a friendly, user-facing Chinese message. */
function buildErrorState(currentVersion: string, message: string): AppUpdateState {
  const state: AppUpdateState = buildDefaultAppUpdateState(currentVersion);
  state.status = UpdateCheckStatus.ERROR;
  state.errorMessage = message;
  return state;
}

/** Successful "nothing published / nothing newer" state. */
function buildUpToDateState(currentVersion: string, nowMs: number): AppUpdateState {
  const state: AppUpdateState = buildDefaultAppUpdateState(currentVersion);
  state.status = UpdateCheckStatus.UP_TO_DATE;
  state.lastCheckedAt = nowMs;
  return state;
}

/** Response body as text; non-string payloads are re-serialized safely.
 * Oversized bodies are discarded (empty) so parsers never process them. */
export function readResponseBody(result: string | Object | ArrayBuffer): string {
  let body: string = '';
  if (typeof result === 'string') {
    body = result;
  } else if (typeof result === 'object' && result !== null) {
    body = JSON.stringify(result);
  }
  if (body.length > UPDATE_RESPONSE_MAX_BYTES) {
    return '';
  }
  return body;
}

/** Outcome of ONE HTTP text request (transport failure included, never thrown). */
interface HttpTextOutcome {
  /** False only for a transport-level failure (timeout / offline / DNS). */
  transportOk: boolean;
  statusCode: number;
  body: string;
}

/** Resolves update-check egress without ever falling back to direct traffic. */
export function resolveUpdateProxySetting(proxyRequired: boolean, proxyPort: number,
  gateOpen: boolean): boolean | connection.HttpProxy | null {
  const validPort: boolean = Number.isInteger(proxyPort) && proxyPort > 0 && proxyPort <= 65535;
  if (!gateOpen || (proxyRequired && !validPort)) {
    return null;
  }
  if (!validPort) { return false; }
  return {
    host: '127.0.0.1',
    port: proxyPort,
    exclusionList: []
  };
}

/**
 * One bounded HTTP GET returning text. Never rejects: a transport failure is
 * reported as `transportOk: false, statusCode: 0`. `destroy()` can never mask
 * the outcome already computed.
 */
async function requestText(url: string, accept: string,
  proxySetting: boolean | connection.HttpProxy,
  timeout: number): Promise<HttpTextOutcome> {
  let client: http.HttpRequest | null = null;
  try {
    client = http.createHttp();
    const response = await client.request(url, {
      method: http.RequestMethod.GET,
      header: {
        'Accept': accept,
        'User-Agent': 'ArkWeb-ChatGPT'
      },
      connectTimeout: timeout,
      readTimeout: timeout,
      maxLimit: UPDATE_RESPONSE_MAX_BYTES,
      expectDataType: http.HttpDataType.STRING,
      usingCache: false,
      usingProxy: proxySetting,
      reuseConnections: false
    });
    const outcome: HttpTextOutcome = {
      transportOk: true,
      statusCode: response.responseCode,
      body: readResponseBody(response.result)
    };
    return outcome;
  } catch (err) {
    const failed: HttpTextOutcome = {
      transportOk: false,
      statusCode: 0,
      body: ''
    };
    return failed;
  } finally {
    if (client !== null) {
      try {
        client.destroy();
      } catch (err) {
        // destroy() must never mask the state already computed above.
      }
    }
  }
}

/**
 * One entry of the four-tier update chain. `isManifest` picks the manifest
 * parser (Tiers 1–2), otherwise the standard GitHub-release parser is used.
 */
interface UpdateSource {
  url: string;
  accept: string;
  isManifest: boolean;
}

/** Outcome of walking the whole chain (first usable answer wins). */
interface ChainOutcome {
  /** Non-null when a source produced UP_TO_DATE or AVAILABLE. */
  state: AppUpdateState | null;
  /** True when any source was rate-limited (403/429). */
  rateLimited: boolean;
  /** True when at least one source answered with a transport failure. */
  sawTransportFailure: boolean;
  /** True when at least one source answered HTTP 200 with an unparsable body. */
  sawUnparsableBody: boolean;
  /** True when at least one source answered HTTP 404 (no release published). */
  sawNotFound: boolean;
  /** Last non-zero HTTP status seen, for the generic error message. */
  lastStatusCode: number;
}

/**
 * Ordered source list for the zero-rate-limit chain:
 *  1. jsDelivr CDN manifest (CN-direct friendly)
 *  2. Fastly jsDelivr manifest (second edge)
 *  3. `releases.atom` public feed
 *  4. GitHub web-frontend JSON (`Accept: application/json`)
 *  5. Standard REST API fallback
 */
function buildUpdateSources(): Array<UpdateSource> {
  const sources: Array<UpdateSource> = [];
  const manifest: UpdateSource = {
    url: GITHUB_MANIFEST_JSDELIVR_URL,
    accept: 'application/json',
    isManifest: true
  };
  sources.push(manifest);
  const fastly: UpdateSource = {
    url: GITHUB_MANIFEST_FASTLY_URL,
    accept: 'application/json',
    isManifest: true
  };
  sources.push(fastly);
  const atom: UpdateSource = {
    url: GITHUB_RELEASES_ATOM_URL,
    accept: 'application/atom+xml, application/xml;q=0.9, */*;q=0.8',
    isManifest: false
  };
  sources.push(atom);
  const web: UpdateSource = {
    url: GITHUB_WEB_LATEST_URL,
    accept: 'application/json',
    isManifest: false
  };
  sources.push(web);
  const rest: UpdateSource = {
    url: GITHUB_LATEST_RELEASE_API,
    accept: 'application/vnd.github+json',
    isManifest: false
  };
  sources.push(rest);
  return sources;
}

/** Picks the parser matching one source and normalizes an ERROR result. */
function parseSourceBody(source: UpdateSource, body: string,
  currentVersion: string): AppUpdateState {
  if (source.isManifest) {
    return parseReleaseManifestJson(body, currentVersion);
  }
  if (source.url === GITHUB_RELEASES_ATOM_URL) {
    return parseGitHubReleasesAtom(body, currentVersion);
  }
  if (source.url === GITHUB_WEB_LATEST_URL) {
    return parseGitHubWebLatestJson(body, currentVersion);
  }
  return parseGitHubReleasePayload(body, currentVersion);
}

/**
 * Walks the four-tier chain, returning the FIRST source that yields a usable
 * state (UP_TO_DATE or AVAILABLE). `state === null` means every source failed.
 *
 * A 404 does NOT short-circuit: the CDN manifest may simply not be published
 * yet while the GitHub release exists, so the chain keeps walking. A 404 is
 * only honored as "nothing published" after every source has failed.
 */
async function runUpdateChain(currentVersion: string,
  proxySetting: boolean | connection.HttpProxy, timeout: number): Promise<ChainOutcome> {
  const outcome: ChainOutcome = {
    state: null,
    rateLimited: false,
    sawTransportFailure: false,
    sawUnparsableBody: false,
    sawNotFound: false,
    lastStatusCode: 0
  };
  const sources: Array<UpdateSource> = buildUpdateSources();
  for (let i = 0; i < sources.length; i++) {
    const source: UpdateSource = sources[i];
    const result: HttpTextOutcome = await requestText(source.url, source.accept,
      proxySetting, timeout);
    if (!result.transportOk) {
      outcome.sawTransportFailure = true;
      continue;
    }
    const statusCode: number = result.statusCode;
    if (statusCode === 404) {
      // Not authoritative on its own: a CDN manifest may lag the GitHub
      // release. Remember it and keep walking; honor it only if all fail.
      outcome.sawNotFound = true;
      outcome.lastStatusCode = 404;
      continue;
    }
    if (statusCode !== 200) {
      if (statusCode === 403 || statusCode === 429) {
        outcome.rateLimited = true;
      }
      if (statusCode > 0) {
        outcome.lastStatusCode = statusCode;
      }
      continue;
    }
    const state: AppUpdateState = parseSourceBody(source, result.body, currentVersion);
    if (state.status === UpdateCheckStatus.ERROR) {
      outcome.sawUnparsableBody = true;
      continue;
    }
    state.lastCheckedAt = Date.now();
    outcome.state = state;
    return outcome;
  }
  return outcome;
}

/**
 * Fetches the latest GitHub release and resolves to the resulting state.
 *
 * Uses `127.0.0.1:<proxyPort>` only for a required proxy with an open gate.
 * Intentional DIRECT mode uses `usingProxy: false`; an unready required proxy
 * returns an error before any HTTP handle is created.
 *
 * Sources are tried in order (see `buildUpdateSources`), and the FIRST one to
 * return a usable UP_TO_DATE or AVAILABLE state wins (with `lastCheckedAt`
 * stamped). This keeps the checker working in DIRECT mode from Mainland China
 * (jsDelivr) and behind shared proxy exit IPs that already exhausted the
 * 60 req/h REST quota (Atom / web JSON). ERROR is returned ONLY when every
 * source fails. Never rejects:
 *  - 404 on every reachable tier -> UP_TO_DATE (no release published yet);
 *  - 403/429 on every tier -> ERROR 'GitHub API 请求受限，请稍后重试';
 *  - transport failure on every tier -> ERROR '网络连接失败，请检查网络后重试';
 *  - unparsable body on every tier -> ERROR from the parser.
 *
 * `lastCheckedAt` is stamped ONLY on a successful exchange, so a failed check
 * does not suppress the next silent retry for 24 hours.
 */
export async function fetchLatestGitHubRelease(currentVersion: string,
  proxyPort: number = 0,
  proxyRequired: boolean = false,
  gateOpen: boolean = false,
  timeoutMs: number = UPDATE_CHECK_TIMEOUT_MS): Promise<AppUpdateState> {
  const timeout: number = sanitizeTimeoutMs(timeoutMs);
  const proxySetting: boolean | connection.HttpProxy | null =
    resolveUpdateProxySetting(proxyRequired, proxyPort, gateOpen);
  if (proxySetting === null) {
    return buildErrorState(currentVersion, '代理未就绪，已跳过更新检查');
  }

  const outcome: ChainOutcome = await runUpdateChain(currentVersion, proxySetting, timeout);
  if (outcome.state !== null) {
    return outcome.state;
  }

  // Every tier failed. A 404 anywhere means "no release published yet" — the
  // REST API / web tier are authoritative, so prefer UP_TO_DATE over an error.
  if (outcome.sawNotFound) {
    return buildUpToDateState(currentVersion, Date.now());
  }
  // Surface the most actionable error.
  if (outcome.rateLimited) {
    return buildErrorState(currentVersion, MSG_RATE_LIMITED);
  }
  if (outcome.sawUnparsableBody && outcome.lastStatusCode === 0) {
    return buildErrorState(currentVersion, MSG_PARSE_FAILED);
  }
  if (outcome.sawTransportFailure && outcome.lastStatusCode === 0) {
    return buildErrorState(currentVersion, MSG_NETWORK_FAILED);
  }
  if (outcome.lastStatusCode === 0) {
    return buildErrorState(currentVersion, MSG_NETWORK_FAILED);
  }
  return buildErrorState(currentVersion,
    '检查更新失败，请稍后重试（HTTP ' + outcome.lastStatusCode.toString() + '）');
}
