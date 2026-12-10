/**
 * WebContracts.ets — Phase 0 locked shared contracts (web host UI state).
 *
 * Minimal state model for the ArkWeb host page (Phase 2 wires the real
 * <Web> component against these types).
 */

/** Load state of the web view, published to the UI. */
export interface WebLoadState {
  currentUrl: string;
  title: string;
  progress: number;
  isLoading: boolean;
  canGoBack: boolean;
  canGoForward: boolean;
  hasError: boolean;
  errorDescription: string;
}

/** Imperative navigation commands the UI can issue to the web host. */
export enum WebNavCommand {
  RELOAD = 'reload',
  BACK = 'back',
  FORWARD = 'forward',
  HOME = 'home',
  /** Open the fingerprint self-test page in a new tab/window. */
  OPEN_FP_TEST = 'open_fp_test'
}

/** Download progress card state shown in the web host UI. */
export interface DownloadTaskUiState {
  visible: boolean;
  fileName: string;
  mimeType: string;
  totalBytes: number;
  receivedBytes: number;
  percent: number;
  isDownloading: boolean;
  completed: boolean;
  errorText: string;
}
