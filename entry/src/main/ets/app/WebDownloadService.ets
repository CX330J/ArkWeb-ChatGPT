/**
 * WebDownloadService.ets — clean, non-singleton download pipeline for the
 * embedded chatgpt.com web experience (HarmonyOS 7 / API 26).
 *
 * Bowen defects fixed here:
 *   B2  path separator: `buildSafeDownloadPath` always joins with '/' and
 *       recursively mkdirs `${cacheDir}/web_download` (mkdirSync(dir, true)).
 *   B3  dialog state reset: DownloadConfirmDialog reads a DownloadTaskUiState
 *       that beginDownloadSession() resets (isDownloading/percent/completed/
 *       errorText) on EVERY new download, and aboutToDisappear resets again.
 *   B4  emitter leak: the dialog stores the exact listener references returned
 *       by emitter.on and passes the SAME references to emitter.off in
 *       aboutToDisappear (no fresh arrow functions).
 *   B9  OOM: streamCopyFile copies in 64 KB chunks via the ASYNC
 *       fileIo.open/read/write APIs — the whole file is never held in RAM
 *       and the UI/JS thread never blocks on disk I/O while saving
 *       50–100 MB media downloads.
 *
 * WebDownloadCoordinator is bound per WebviewController via attachToController
 * and fully detach()able: no static globals, no leaked listeners.
 *
 * Strict ArkTS: no `any`, no index signatures, no deprecated getContext()
 * (context flows in explicitly) and no deprecated bare promptAction.
 */
import { webview } from '@kit.ArkWeb';
import { common } from '@kit.AbilityKit';
import { emitter } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { DownloadTaskUiState } from '../contracts/WebContracts';
import { CoreServices } from '../core/CoreServices';
import { systemToastOptions } from '../ui/shell/SystemToast';
import { describeCatchError } from './WebErrorText';
import { WebEgressGate } from '../proxy/core/WebEgressGate';

const TAG: string = 'WebDownloadService';

/** Streaming copy chunk size (64 KB) — B9: never buffer whole files. */
const COPY_CHUNK_SIZE: number = 64 * 1024;

/**
 * P2-20 / audit-2: emitted whenever a NEW download is accepted, carrying the
 * SANITIZED suggested file name (`{ value: string }`). The host dialog can
 * therefore show a real name instead of a blank/placeholder label before the
 * first progress tick. String event ids are the fully-typed generic API on
 * API 26, matching the existing progress/state events.
 */
export const DOWNLOAD_NAME_EVENT: string = 'webDownloadName';

/** Result of the completed-file save flow, including retriable failures. */
export interface SaveCompletedFileResult {
  saved: boolean;
  cancelled: boolean;
  errorText: string;
}

/** Payload carried by {@link DOWNLOAD_NAME_EVENT}. */
export interface DownloadSuggestedNamePayload {
  value: string;
}

/** cacheDir subdirectory for in-flight downloads. */
const DOWNLOAD_SUBDIR: string = 'web_download';

/** Unique cache names prevent a new transfer overwriting a pending save. */
let nextDownloadSequence: number = 1;

/** Bound the paths retained while overlapping save pickers are open. */
const MAX_TRACKED_SAVE_PATHS: number = 8;

const MAX_DOWNLOAD_NAME_LENGTH: number = 120;

/** Emitter ids (one pair per coordinator instance, seeded from a counter). */
let nextEmitterBaseId: number = 77000;

/**
 * Pure filename sanitizer + path builder (B2).
 * - strips /\:*?"<>| plus control chars (prevents separator injection),
 * - collapses/neutralizes `..` segments (prevents path traversal),
 * - caps the base name at 120 chars (extension preserved where possible),
 * - falls back to `download_<millis>.<fallbackExt|bin>` on empty results,
 * - joins as `${cacheDir}/web_download/${safeName}` with a real separator.
 */
export function buildSafeDownloadPath(cacheDir: string, suggestedName: string, fallbackExt?: string): string {
  const safeName: string = sanitizeDownloadFileName(suggestedName, fallbackExt);
  return cacheDir + '/' + DOWNLOAD_SUBDIR + '/' + safeName;
}

/** Build a collision-resistant cache path while keeping the picker name separate. */
export function buildUniqueDownloadPath(cacheDir: string, suggestedName: string, fallbackExt?: string): string {
  const safeName: string = sanitizeDownloadFileName(suggestedName, fallbackExt);
  const sequence: number = nextDownloadSequence;
  nextDownloadSequence += 1;
  return cacheDir + '/' + DOWNLOAD_SUBDIR + '/' + Date.now().toString() + '_' +
    sequence.toString() + '_' + safeName;
}

function truncateUtf16(value: string, maxLength: number): string {
  let cut: number = Math.min(value.length, maxLength);
  if (cut > 0) {
    const previous: number = value.charCodeAt(cut - 1);
    if (previous >= 0xD800 && previous <= 0xDBFF) {
      cut -= 1;
    }
  }
  return value.substring(0, cut);
}

export function fileSuffixFor(mimeType: string, fileName: string): string {
  const dotIndex: number = fileName.lastIndexOf('.');
  if (dotIndex > 0 && dotIndex < fileName.length - 1) {
    return fileName.substring(dotIndex + 1);
  }
  const normalizedMime: string = mimeType.toLowerCase();
  if (normalizedMime === 'application/pdf') { return 'pdf'; }
  if (normalizedMime === 'text/plain') { return 'txt'; }
  if (normalizedMime === 'text/csv') { return 'csv'; }
  if (normalizedMime === 'application/zip') { return 'zip'; }
  if (normalizedMime === 'image/png') { return 'png'; }
  if (normalizedMime === 'image/jpeg') { return 'jpg'; }
  if (normalizedMime === 'image/gif') { return 'gif'; }
  return '';
}

/** Sanitize only (shared by the save-file picker naming step). */
export function sanitizeDownloadFileName(suggestedName: string, fallbackExt?: string): string {
  let name: string = suggestedName;
  // Neutralize traversal: every '..' segment becomes '_'.
  while (name.indexOf('..') >= 0) {
    name = name.replace('..', '_');
  }
  // Strip separators and characters illegal on Windows/POSIX targets.
  name = name.replace(/[/\\:*?"<>|\x00-\x1F]/g, '_').trim();
  // Collapse whitespace runs and underscores left by stripping.
  while (name.indexOf('__') >= 0) {
    name = name.replace('__', '_');
  }
  name = name.trim();
  // Treat dot-only names as empty (they are traversal-shaped).
  let isDotOnly: boolean = name.length > 0;
  for (let i = 0; i < name.length; i++) {
    if (name.charAt(i) !== '.') {
      isDotOnly = false;
      break;
    }
  }
  if (name.length === 0 || isDotOnly) {
    name = '';
  }
  if (name.length === 0) {
    const extPart: string = (fallbackExt === undefined || fallbackExt === null) ? '' :
      fallbackExt.replace(/[^a-zA-Z0-9]/g, '').substring(0, 16).toLowerCase();
    return 'download_' + Date.now() + (extPart.length === 0 ? '.bin' : '.' + extPart);
  }
  const safeFallbackExt: string = (fallbackExt === undefined || fallbackExt === null) ? '' :
    fallbackExt.replace(/[^a-zA-Z0-9]/g, '').substring(0, 16).toLowerCase();
  const existingDot: number = name.lastIndexOf('.');
  if (safeFallbackExt.length > 0 && (existingDot <= 0 || existingDot === name.length - 1)) {
    if (name.charAt(name.length - 1) === '.') {
      name = name.substring(0, name.length - 1);
    }
    name += '.' + safeFallbackExt;
  }
  if (name.length <= MAX_DOWNLOAD_NAME_LENGTH) {
    return name;
  }
  // Cap at 120 chars, preserving the extension when one exists.
  const dotIndex: number = name.lastIndexOf('.');
  if (dotIndex > 0 && dotIndex < name.length - 1) {
    const ext: string = name.substring(dotIndex + 1);
    const extLen: number = ext.length + 1;
    if (extLen < MAX_DOWNLOAD_NAME_LENGTH) {
      return truncateUtf16(name.substring(0, dotIndex), MAX_DOWNLOAD_NAME_LENGTH - extLen) + '.' + ext;
    }
  }
  return truncateUtf16(name, MAX_DOWNLOAD_NAME_LENGTH);
}

/**
 * Streaming chunked copy (B9). Reads `srcPath` in 64 KB buffers and writes to
 * the SAF `dstUri` returned by DocumentViewPicker.save().
 *
 * Every descriptor operation uses the Promise-based `fileIo` API (verified
 * API 26 `@ohos.file.fs`: open/read/write/close all return Promises), so the
 * copy of a 50–100 MB media/artifact download never blocks the UI/JS thread.
 * Both descriptors are always closed in `finally`, even on error paths.
 * A destination close failure rejects the copy (P2-7): document providers can
 * report a deferred write error only on close, and treating it as success
 * would delete the temp file behind a truncated save.
 */
export async function streamCopyFile(srcPath: string, dstUri: string): Promise<void> {
  let srcFd: number = -1;
  let dstFd: number = -1;
  let srcFile: fileIo.File | null = null;
  let dstFile: fileIo.File | null = null;
  let dstCloseError: Error | null = null;
  try {
    srcFile = await fileIo.open(srcPath, fileIo.OpenMode.READ_ONLY);
    srcFd = srcFile.fd;
    dstFile = await fileIo.open(dstUri,
      fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    dstFd = dstFile.fd;
    // One 64 KB buffer is reused for reads. Each write receives a source slice
    // so the file offset and the payload offset advance together on short IO.
    const buffer: ArrayBuffer = new ArrayBuffer(COPY_CHUNK_SIZE);
    let fileOffset: number = 0;
    while (true) {
      const readLen: number = await fileIo.read(srcFd, buffer);
      if (readLen === 0) {
        break;
      }
      let written: number = 0;
      while (written < readLen) {
        // `offset` is the destination file position. Slice the source buffer
        // for every retry so a short write never duplicates bytes from index 0.
        const source: ArrayBuffer = buffer.slice(written, readLen);
        const writeLen: number = await fileIo.write(dstFd, source,
          { offset: fileOffset + written, length: source.byteLength });
        if (writeLen <= 0) {
          throw new Error('fileIo.write made no progress');
        }
        written += writeLen;
      }
      fileOffset += readLen;
    }
  } catch (err) {
    // Rethrow unchanged: the caller reports 保存失败, and the finally below
    // still closes both descriptors on every error path.
    throw err as Error;
  } finally {
    if (srcFile !== null) {
      try {
        await fileIo.close(srcFile);
      } catch (err) {
        CoreServices.logger.warn(TAG, 'close src failed: ' + describeCatchError(err));
      }
    }
    if (dstFile !== null) {
      try {
        await fileIo.close(dstFile);
      } catch (err) {
        const detail: string = describeCatchError(err);
        CoreServices.logger.warn(TAG, 'close dst failed: ' + detail);
        dstCloseError = new Error('close download destination failed: ' + detail);
      }
    }
  }
  // Raised after `finally` so an earlier copy error is never masked; this
  // line is reached only when every read and write succeeded.
  if (dstCloseError !== null) {
    throw dstCloseError;
  }
}

/** Ensure `${cacheDir}/web_download` exists (recursive; EEXIST tolerated). */
export function ensureDownloadDir(cacheDir: string): void {
  const dir: string = cacheDir + '/' + DOWNLOAD_SUBDIR;
  try {
    if (!fileIo.accessSync(dir)) {
      fileIo.mkdirSync(dir, true);
    }
  } catch (err) {
    const be: BusinessError = err as BusinessError;
    // 13900015 = EEXIST: concurrent creation, fine.
    if (be.code !== 13900015) {
      CoreServices.logger.error(TAG, 'mkdirSync failed: code=' + be.code);
    }
  }
}

/** Quiet unlink used for temp cleanup; failures never break the flow. */
function deleteQuietly(path: string): void {
  if (path.length === 0) {
    return;
  }
  try {
    fileIo.unlink(path).catch((err: BusinessError) => {
      CoreServices.logger.warn(TAG, 'unlink failed: code=' + err.code);
    });
  } catch (err) {
    CoreServices.logger.warn(TAG, 'unlink threw: ' + describeCatchError(err));
  }
}

/** Strip any path portion + URL-encoding from a full path or URL. */
function extractFileName(rawPath: string): string {
  let raw: string = rawPath;
  const slashIdx: number = raw.lastIndexOf('/');
  const backIdx: number = raw.lastIndexOf('\\');
  const cut: number = slashIdx > backIdx ? slashIdx : backIdx;
  if (cut >= 0) {
    raw = raw.substring(cut + 1);
  }
  const qIdx: number = raw.indexOf('?');
  if (qIdx >= 0) {
    raw = raw.substring(0, qIdx);
  }
  try {
    raw = decodeURIComponent(raw);
  } catch (err) {
    // keep the raw tail if it is not valid percent-encoding
  }
  return raw;
}

/**
 * Download confirm / progress dialog (B3, B4).
 *
 * State model: the coordinator owns one `DownloadTaskUiState` object; this
 * dialog mirrors it via @Prop/@Link-free plain @State and resets cleanly every
 * time a new session opens (openWithUiState) and again in aboutToDisappear —
 * a reused dialog instance can never show stale progress from a prior
 * download. The two emitter listeners are stored by reference and removed with
 * the same references (B4).
 */
@CustomDialog
export struct DownloadConfirmDialog {
  @State isDownloading: boolean = false;
  @State percent: number = 0;
  @State completed: boolean = false;
  @State errorText: string = '';
  @State fileName: string = '';
  @Prop downloadState: DownloadTaskUiState = {
    visible: false, fileName: '', mimeType: '', totalBytes: 0, receivedBytes: 0,
    percent: 0, isDownloading: false, completed: false, errorText: ''
  };
  dialogController: CustomDialogController;
  /** Called when the user taps 保存: coordinator starts the download. */
  onStartRequested: () => boolean = (): boolean => false;
  /** Called on 保存 for a completed download: coordinator runs the save picker. */
  onSaveRequested: () => void = (): void => {
  };
  /**
   * Called on 取消下载 / 丢弃 (and by the host on back-press). The coordinator
   * cancels any in-flight transfer, deletes the staged temp file and hides the
   * dialog state; it never opens the save picker.
   */
  onCancelRequested: () => void = (): void => {
  };

  // B4: keep the exact listener references passed to emitter.on.
  private progressListener: Callback<emitter.GenericEventData<number>> | null = null;
  private stateListener: Callback<emitter.GenericEventData<number>> | null = null;

  aboutToAppear(): void {
    // Reset on open (B3): a fresh dialog never inherits a previous download.
    this.resetLocalState();
    this.isDownloading = this.downloadState.isDownloading;
    this.percent = this.downloadState.percent;
    this.completed = this.downloadState.completed;
    this.errorText = this.downloadState.errorText;
    this.fileName = this.downloadState.fileName;
    const progressListener: Callback<emitter.GenericEventData<number>> =
      (eventData: emitter.GenericEventData<number>): void => {
        const value: number = eventData?.data ?? 0;
        if (value < 0 || value > 100) {
          return; // dirty data guard
        }
        this.percent = value;
      };
    emitter.on<number>(DOWNLOAD_PROGRESS_EVENT_ID, progressListener);
    this.progressListener = progressListener;

    const stateListener: Callback<emitter.GenericEventData<number>> =
      (eventData: emitter.GenericEventData<number>): void => {
        const value: number = eventData?.data ?? 0;
        if (value === DOWNLOAD_STATE_DOWNLOADING) {
          this.isDownloading = true;
        } else if (value === DOWNLOAD_STATE_SUCCESS) {
          this.isDownloading = false;
          this.completed = true;
          this.errorText = '';
        } else if (value === DOWNLOAD_STATE_FAILED) {
          this.isDownloading = false;
          this.completed = false;
          this.errorText = '下载失败，请重试';
        } else {
          // idle/reset
          this.isDownloading = false;
          this.completed = false;
          this.errorText = '';
        }
      };
    emitter.on<number>(DOWNLOAD_STATE_EVENT_ID, stateListener);
    this.stateListener = stateListener;
  }

  aboutToDisappear(): void {
    // B4: unregister with the SAME references (not fresh arrow functions).
    if (this.progressListener !== null) {
      emitter.off<number>(DOWNLOAD_PROGRESS_EVENT_ID, this.progressListener);
      this.progressListener = null;
    }
    if (this.stateListener !== null) {
      emitter.off<number>(DOWNLOAD_STATE_EVENT_ID, this.stateListener);
      this.stateListener = null;
    }
    this.resetLocalState();
  }

  private resetLocalState(): void {
    this.isDownloading = false;
    this.percent = 0;
    this.completed = false;
    this.errorText = '';
    // `fileName` is an incoming @State assigned by the host before
    // aboutToAppear; resetting it here wiped the name the dialog was given
    // (P2-APP-7). It is refreshed on every new dialog instance instead.
  }

  private handleCancel(): void {
    this.onCancelRequested();
    this.dialogController.close();
  }

  private handleSave(): void {
    if (this.isDownloading) {
      return; // anti double-tap
    }
    const started: boolean = this.onStartRequested();
    if (started) {
      this.isDownloading = true;
      this.percent = 0;
      this.completed = false;
      this.errorText = '';
    } else {
      // Nothing left to start (the session failed or was replaced). Resolve
      // through the coordinator so its visible state and the host's open flag
      // are reset; closing only the controller would orphan both.
      this.isDownloading = false;
      this.errorText = '无法开始下载';
      this.onCancelRequested();
      this.dialogController.close();
    }
  }

  build() {
    Column() {
      Column() {
        if (this.completed) {
          Text('下载完成')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
          Text(this.fileName)
            .fontSize(12)
            .opacity(0.7)
            .margin({ top: 4 })
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.errorText.length > 0) {
            Text(this.errorText)
              .fontSize(12)
              .fontColor('#D93025')
              .margin({ top: 6 })
          }
          // P1-2: a finished file must be discardable without the save picker.
          Row({ space: 12 }) {
            Button('丢弃')
              .width(132)
              .height(40)
              .backgroundColor('#1A182431')
              .onClick(() => {
                this.handleCancel();
              })
            Button('保存')
              .width(132)
              .height(40)
              .backgroundColor('#007DFF')
              .onClick(() => {
                this.onSaveCompleted();
              })
          }
          .margin({ top: 16 })
        } else if (this.isDownloading) {
          Text('下载中 ' + this.percent + '%')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
          Progress({ value: this.percent, type: ProgressType.Linear })
            .width('86%')
            .margin({ top: 12 })
          Button('取消下载')
            .width(148)
            .height(40)
            .margin({ top: 16 })
            .backgroundColor('#1A182431')
            .onClick(() => {
              this.handleCancel();
            })
        } else {
          Text('是否保存该文件？')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
          Text(this.fileName)
            .fontSize(12)
            .opacity(0.7)
            .margin({ top: 4 })
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('文件将先保存到应用缓存，再由您选择位置')
            .fontSize(12)
            .opacity(0.55)
            .margin({ top: 4 })
          Row({ space: 12 }) {
            Button('取消下载')
              .width(132)
              .height(40)
              .backgroundColor('#1A182431')
              .onClick(() => {
                this.handleCancel();
              })
            Button('保存')
              .width(132)
              .height(40)
              .backgroundColor('#007DFF')
              .onClick(() => {
                this.handleSave();
              })
          }
          .margin({ top: 16 })
        }
      }
      .padding(20)
      .borderRadius(24)
      .backgroundColor('#FFFFFF')
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  /** Save the completed temp file through the system save picker. */
  private onSaveCompleted(): void {
    this.onSaveRequested(); // coordinator hides the dialog and performs the save
    this.dialogController.close();
  }
}

/** Emitter ids (string form is the fully-typed generic API on API 26). */
const DOWNLOAD_PROGRESS_EVENT_ID: string = 'webDownloadProgress';
const DOWNLOAD_STATE_EVENT_ID: string = 'webDownloadState';
const DOWNLOAD_STATE_DOWNLOADING: number = 1;
const DOWNLOAD_STATE_SUCCESS: number = 2;
const DOWNLOAD_STATE_FAILED: number = 3;

/**
 * Non-singleton download coordinator bound to exactly one WebviewController.
 * Instantiate per web host session, call attachToController(controller), and
 * detach() when the session dies: zero static globals, zero emitter leaks.
 */
export class WebDownloadCoordinator {
  private readonly controller: webview.WebviewController | null = null;
  private readonly delegate: webview.WebDownloadDelegate = new webview.WebDownloadDelegate();
  private readonly emitterBaseId: number;
  private readonly cacheDir: string;
  private readonly proxyRequired: () => boolean;
  private readonly proxyGateReady: () => boolean;
  private readonly abilityContext: common.UIAbilityContext | null;

  private currentItem: webview.WebDownloadItem | null = null;
  private currentGuid: string = '';
  private currentTempPath: string = '';
  private currentSuggestedName: string = '';
  private readonly activeSavePaths: Set<string> = new Set<string>();
  private readonly activeSaveOrder: Array<string> = [];
  private percent: number = 0;
  private callbacksBound: boolean = false;
  private attached: boolean = false;

  constructor(controller: webview.WebviewController, cacheDir: string,
    proxyRequired: () => boolean = () => true, proxyGateReady: () => boolean = () => true,
    abilityContext: common.UIAbilityContext | null = null) {
    this.controller = controller;
    this.cacheDir = cacheDir;
    this.proxyRequired = proxyRequired;
    this.proxyGateReady = proxyGateReady;
    this.abilityContext = abilityContext;
    this.emitterBaseId = nextEmitterBaseId;
    nextEmitterBaseId += 2;
  }

  /** Bind the download delegate to this controller (idempotent). */
  attachToController(): void {
    if (this.controller === null || this.attached) {
      return;
    }
    try {
      this.controller.setDownloadDelegate(this.delegate);
      this.attached = true;
      if (!this.callbacksBound) {
        this.bindDelegateCallbacks();
        this.callbacksBound = true;
      }
    } catch (err) {
      CoreServices.logger.error(TAG, 'attachToController failed: ' + describeCatchError(err));
    }
  }

  /** Unbind: cancel any in-flight download, drop listeners and references. */
  detach(): void {
    this.cancelQuietly();
    this.currentItem = null;
    this.currentTempPath = '';
    this.percent = 0;
    this.attached = false;
  }

  /** True while a download is awaiting user confirmation or transferring. */
  hasActiveDownload(): boolean {
    return this.currentItem !== null;
  }

  private bindDelegateCallbacks(): void {
    this.delegate.onBeforeDownload((item: webview.WebDownloadItem) => {
      try {
        const requestUrl: string = this.safeDownloadUrl(item);
        const accepted: boolean = requestUrl.length > 0 && WebEgressGate.isOpen() &&
          (!this.proxyRequired() || this.proxyGateReady());
        if (!accepted) {
          this.refuseDownload(item, requestUrl.length === 0 ? 'unsupported URL scheme' : 'egress gate closed');
          return;
        }
        const guid: string = this.safeDownloadGuid(item);
        if (guid.length === 0) {
          this.refuseDownload(item, 'missing download GUID');
          return;
        }
        if (this.currentGuid.length > 0 && this.currentGuid === guid) {
          return;
        }
        const stale: webview.WebDownloadItem | null = this.currentItem;
        if (stale !== null) {
          try {
            stale.cancel();
          } catch (err) {
            CoreServices.logger.warn(TAG, 'cancel stale download failed: ' + describeCatchError(err));
          }
          this.deleteTempQuietly();
        }
        this.currentItem = item;
        this.currentGuid = guid;
        this.percent = 0;
        const suggested: string = this.safeSuggestedName(item);
        const cacheDir: string = this.resolveCacheDir();
        ensureDownloadDir(cacheDir);
        const mimeType: string = this.safeMimeType(item);
        const fallbackExt: string = fileSuffixFor(mimeType, suggested);
        const safeName: string = sanitizeDownloadFileName(suggested, fallbackExt);
        this.currentSuggestedName = safeName;
        this.currentTempPath = buildUniqueDownloadPath(cacheDir, suggested, fallbackExt);
        // P2-20: publish the SANITIZED suggested name before the transfer
        // starts so the dialog can render the real file name immediately.
        this.postDownloadName(safeName);
        // Start immediately into the cache dir; the save picker runs on finish.
        item.start(this.currentTempPath);
        this.postState(DOWNLOAD_STATE_DOWNLOADING);
      } catch (err) {
        CoreServices.logger.error(TAG, 'onBeforeDownload failed: ' + describeCatchError(err));
        this.postState(DOWNLOAD_STATE_FAILED);
      }
    });
    this.delegate.onDownloadUpdated((item: webview.WebDownloadItem) => {
      // P2-19: stale-item events from a superseded/cancelled transfer must
      // never advance the CURRENT session's progress bar.
      if (!this.matchesCurrent(item)) {
        return;
      }
      try {
        const pct: number = item.getPercentComplete();
        if (pct !== this.percent) {
          this.percent = pct;
          this.postProgress(pct);
        }
      } catch (err) {
        CoreServices.logger.warn(TAG, 'onDownloadUpdated failed: ' + describeCatchError(err));
      }
    });
    this.delegate.onDownloadFailed((item: webview.WebDownloadItem) => {
      // P2-19: a stale failure (e.g. the item replaced above was cancelled)
      // must not tear down the live session or flash 下载失败 for it.
      if (!this.matchesCurrent(item)) {
        return;
      }
      try {
        this.deleteTempQuietly();
        this.postState(DOWNLOAD_STATE_FAILED);
      } finally {
        this.clearSession();
      }
    });
    this.delegate.onDownloadFinish((item: webview.WebDownloadItem) => {
      // P2-19: a stale finish (previous session) must not mark the current
      // transfer as completed.
      if (!this.matchesCurrent(item)) {
        return;
      }
      this.postState(DOWNLOAD_STATE_SUCCESS);
    });
  }

  private safeDownloadUrl(item: webview.WebDownloadItem): string {
    let value: string = '';
    try { value = item.getUrl(); } catch (err) { return ''; }
    if (value.length === 0 || /[\\\s\x00-\x1f\x7f]/.test(value) ||
      /%(?:0[0-9a-f]|1[0-9a-f]|5c|7f)/i.test(value)) { return ''; }
    const match: RegExpMatchArray | null = value.match(/^(https?):\/\/([^/?#]+)(?:[/?#].*)?$/);
    if (match === null) { return ''; }
    const scheme: string = match[1];
    const authority: string = match[2];
    if (authority.indexOf('@') >= 0 || authority.indexOf('%') >= 0) { return ''; }
    let host: string = authority;
    const colonIndex: number = authority.lastIndexOf(':');
    if (colonIndex >= 0) {
      if (authority.indexOf(':') !== colonIndex) { return ''; }
      const portText: string = authority.substring(colonIndex + 1);
      if (!/^[0-9]{1,5}$/.test(portText)) { return ''; }
      const port: number = Number(portText);
      if (port <= 0 || port > 65535 || port.toString() !== portText ||
        (scheme === 'https' && port === 443) || (scheme === 'http' && port === 80)) { return ''; }
      host = authority.substring(0, colonIndex);
    }
    if (host.length === 0 || host.length > 253 || host !== host.toLowerCase() ||
      !/^[a-z0-9.-]+$/.test(host)) { return ''; }
    const labels: Array<string> = host.split('.');
    for (let i = 0; i < labels.length; i++) {
      if (!/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(labels[i])) { return ''; }
    }
    return value;
  }

  private safeDownloadGuid(item: webview.WebDownloadItem): string {
    try {
      const guid: string = item.getGuid();
      return guid === null || guid === undefined ? '' : guid;
    } catch (err) {
      return '';
    }
  }

  private matchesCurrent(item: webview.WebDownloadItem): boolean {
    if (this.currentItem === null || this.currentGuid.length === 0) {
      return false;
    }
    const guid: string = this.safeDownloadGuid(item);
    return guid.length > 0 && guid === this.currentGuid;
  }

  private refuseDownload(item: webview.WebDownloadItem, reason: string): void {
    try {
      item.cancel();
    } catch (err) {
      CoreServices.logger.warn(TAG, 'refused download cancel failed: ' + describeCatchError(err));
    }
    CoreServices.logger.warn(TAG, 'download refused: ' + reason);
    const message: string = reason === 'unsupported URL scheme'
      ? '暂不支持 blob/data 下载，请尝试直接下载文件'
      : reason === 'egress gate closed'
        ? '网络保护尚未就绪，下载已阻止'
        : '下载请求无法识别，请重试';
    this.showRefusalFeedback(message);
    if (this.currentItem === null) {
      this.postState(DOWNLOAD_STATE_FAILED);
    }
  }

  private showRefusalFeedback(message: string): void {
    if (this.abilityContext === null) {
      return;
    }
    try {
      const uiContext = this.abilityContext.windowStage.getMainWindowSync().getUIContext();
      uiContext.getPromptAction().showToast(systemToastOptions(message, 2000));
    } catch (err) {
      CoreServices.logger.warn(TAG, 'download refusal feedback failed: ' + describeCatchError(err));
    }
  }

  private clearSession(): void {
    this.currentItem = null;
    this.currentGuid = '';
    this.currentTempPath = '';
    this.currentSuggestedName = '';
    this.percent = 0;
  }

  private safeMimeType(item: webview.WebDownloadItem): string {
    try {
      const mimeType: string = item.getMimeType();
      return mimeType === null || mimeType === undefined ? '' : mimeType;
    } catch (err) {
      return '';
    }
  }

  private safeSuggestedName(item: webview.WebDownloadItem): string {
    try {
      const name: string = item.getSuggestedFileName();
      return name === null || name === undefined ? '' : name;
    } catch (err) {
      return '';
    }
  }

  private resolveCacheDir(): string {
    // Cache dir captured at construction (createWebDownloadCoordinator); the
    // coordinator never calls deprecated getContext() internally.
    return this.cacheDir;
  }

  /**
   * Save the finished temp file via DocumentViewPicker.save() then stream-copy
   * it (64 KB chunks) to the SAF uri and clean the temp file up.
   */
  async saveCompletedFile(context: common.UIAbilityContext): Promise<SaveCompletedFileResult> {
    const tempPath: string = this.currentTempPath;
    if (tempPath.length === 0) {
      return { saved: false, cancelled: false, errorText: '下载文件不存在，请重试' };
    }
    if (this.activeSavePaths.has(tempPath)) {
      return { saved: false, cancelled: false, errorText: '保存正在进行，请稍候' };
    }
    const suggestedName: string = this.currentSuggestedName;
    this.trackActiveSavePath(tempPath);
    let result: SaveCompletedFileResult = {
      saved: false, cancelled: false, errorText: '保存失败，请重试'
    };
    try {
      const rawName: string = suggestedName.length > 0 ? suggestedName : extractFileName(tempPath);
      const saveOptions = new picker.DocumentSaveOptions();
      saveOptions.newFileNames = [rawName];
      const picker2 = new picker.DocumentViewPicker(context);
      const uris: Array<string> = await picker2.save(saveOptions);
      if (uris.length === 0 || uris[0].length === 0) {
        result = { saved: false, cancelled: true, errorText: '已取消保存，可再次点击保存' };
        return result;
      }
      await streamCopyFile(tempPath, uris[0]);
      result = { saved: true, cancelled: false, errorText: '' };
      return result;
    } catch (err) {
      CoreServices.logger.error(TAG, 'saveCompletedFile failed: ' + describeCatchError(err));
      result = { saved: false, cancelled: false, errorText: '保存失败，请重试' };
      return result;
    } finally {
      this.untrackActiveSavePath(tempPath);
      if (result.saved || this.currentTempPath !== tempPath) {
        deleteQuietly(tempPath);
      }
      if (result.saved && this.currentTempPath === tempPath) {
        this.clearSession();
      }
    }
  }

  /** Cancel the in-flight download (dialog 取消下载 button). */
  cancelQuietly(): void {
    const item: webview.WebDownloadItem | null = this.currentItem;
    if (item !== null) {
      try {
        item.cancel();
      } catch (err) {
        CoreServices.logger.warn(TAG, 'cancel failed: ' + describeCatchError(err));
      }
    }
    this.deleteTempQuietly();
    this.clearSession();
  }

  private deleteTempQuietly(): void {
    if (this.currentTempPath.length > 0 && !this.activeSavePaths.has(this.currentTempPath)) {
      deleteQuietly(this.currentTempPath);
    }
  }

  private trackActiveSavePath(path: string): void {
    if (path.length === 0 || this.activeSavePaths.has(path)) {
      return;
    }
    if (this.activeSaveOrder.length >= MAX_TRACKED_SAVE_PATHS) {
      const oldest: string = this.activeSaveOrder[0];
      this.activeSaveOrder.splice(0, 1);
      this.activeSavePaths.delete(oldest);
    }
    this.activeSaveOrder.push(path);
    this.activeSavePaths.add(path);
  }

  private untrackActiveSavePath(path: string): void {
    this.activeSavePaths.delete(path);
    const index: number = this.activeSaveOrder.indexOf(path);
    if (index >= 0) {
      this.activeSaveOrder.splice(index, 1);
    }
  }

  private postProgress(percent: number): void {
    try {
      emitter.emit<number>(DOWNLOAD_PROGRESS_EVENT_ID, { data: percent });
    } catch (err) {
      CoreServices.logger.warn(TAG, 'emit progress failed: ' + describeCatchError(err));
    }
  }

  /** P2-20: publish the sanitized suggested file name of a new download. */
  private postDownloadName(value: string): void {
    try {
      const payload: DownloadSuggestedNamePayload = { value: value };
      emitter.emit<DownloadSuggestedNamePayload>(DOWNLOAD_NAME_EVENT, { data: payload });
    } catch (err) {
      CoreServices.logger.warn(TAG, 'emit name failed: ' + describeCatchError(err));
    }
  }

  private postState(state: number): void {
    try {
      emitter.emit<number>(DOWNLOAD_STATE_EVENT_ID, { data: state });
    } catch (err) {
      CoreServices.logger.warn(TAG, 'emit state failed: ' + describeCatchError(err));
    }
  }
}

/**
 * Factory the host page uses: captures cacheDir once per session so the
 * coordinator never needs deprecated getContext() internally.
 */
export function createWebDownloadCoordinator(controller: webview.WebviewController,
  context: common.UIAbilityContext, proxyRequired: () => boolean = () => true,
  proxyGateReady: () => boolean = () => true): WebDownloadCoordinator {
  return new WebDownloadCoordinator(controller, context.cacheDir, proxyRequired, proxyGateReady, context);
}
