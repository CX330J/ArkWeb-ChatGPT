/**
 * ChainedProxyCard.ets — plain-language OpenWrt `dialer-proxy` chained exit.
 *
 * Radical simplification for normal users — four-step hierarchy:
 *   1. `链式出口` master switch + the plain-language dual-mode contract
 *      (ON = strict 2-hop, OFF = standard Clash subscription mode).
 *   2. '落地代理' opens when the chain is enabled or being set up.
 *      A successful save returns the editor to its one-line summary.
 *   3. `中转方式` (auto pool vs one pinned node), the `链路检测` attribution
 *      pill and equal-width save/probe buttons.
 *   4. The default-collapsed `高级设置` drawer (容灾池大小 60 / 连续故障阈值 /
 *      切换冷却时间 / 机场域名直连 / 拒绝海外 QUIC / 严格协议门控 /
 *      跳过证书验证).
 *
 * Every surface is a sibling HarmonyOS 7 card (unified CARD_RADIUS 14 /
 * padding 12 / CARD_BORDER 0.5 hairline) — no nested bordered card-in-card
 * boxes.
 *
 * The full backend engine is untouched: ProxyMode CHAINED ↔ STANDARD,
 * landing exit editor (HTTP / SOCKS5 / VLESS / Trojan), transit pool,
 * QUIC gate, airport-domain bypass and 1-hop/2-hop attribution all still
 * flow through the same @Prop / callback contract.
 */

import { curves } from '@kit.ArkUI';
import {
  ChainAdvancedConfig,
  HopAttributionResult,
  HopAttributionStatus,
  LandingExitConfig,
  LandingProtocol,
  ProxyNode,
  TransitSelectionMode
} from '../../contracts/ProxyContracts';
import {
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  formatHopAttributionDetail,
  attributionColor,
  isProxyUiDark,
  parseQuickLandingPreview,
  quickDraftIsComplete,
  quickImportSuccessMessage,
  QuickLandingDraft
} from '../proxy/ProxyUiModels';
import {
  FilterChip,
  SegmentedBar,
  SegmentOption,
  ToggleRow,
  NumberFieldRow,
  ErrorBanner
} from '../proxy/ProxyUiWidgets';
import { HUKS_PAYLOAD_PREFIX } from '../../core/security/HuksVault';
import { stripLegacyLandingPrefix } from '../../proxy/chain/ChainModel';
import {
  SPACE_MD,
  RADIUS_SM,
  CARD_RADIUS,
  CARD_BORDER,
  CARD_PADDING,
  CARD_GAP,
  CONTROL_RADIUS,
  FIELD_HEIGHT,
  FIELD_PLACEHOLDER,
  SEGMENT_BAR_HEIGHT,
  TITLE_SECTION,
  BODY,
  BUTTON_PRIMARY,
  BUTTON_COMPACT,
  CAPTION,
  BADGE,
  BUTTON_PRIMARY_HEIGHT,
  BUTTON_PRIMARY_RADIUS,
  BUTTON_COMPACT_HEIGHT,
  BUTTON_COMPACT_RADIUS,
  PRIMARY_INSETS,
  COMPACT_INSETS,
  WEIGHT_REGULAR,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI
} from '../theme/DesignTokens';
import { animateAt120Hz, FRAME_RATE_120HZ } from '../../core/performance/FrameRateHelper';

/** Local probe feedback auto-clears after this window (ms). */
const PROBING_TIMEOUT_MS: number = 8000;

/** 120 Hz interpolation window for the landing editor / expert drawer. */
const DRAWER_ANIM_MS: number = 180;

/** Hard cap on rendered transit candidates (search narrows the rest). */
const TRANSIT_PICKER_LIMIT: number = 80;

/**
 * Protocol segments in display order. `LandingProtocol` has no SS member and
 * the chain builder has no Shadowsocks landing branch, so SS is not offered
 * (showing it would silently emit the wrong mihomo proxy type).
 */
const PROTOCOL_SEGMENTS: Array<SegmentOption> = [
  new SegmentOption('http', 'HTTP'),
  new SegmentOption('socks5', 'SOCKS5'),
  new SegmentOption('vless', 'VLESS'),
  new SegmentOption('trojan', 'Trojan')
];

/** Transit-selection segments (auto pool vs one pinned node). */
const TRANSIT_SEGMENTS: Array<SegmentOption> = [
  new SegmentOption('auto', '自动优选'),
  new SegmentOption('pinned', '指定节点')
];

/** Maps a protocol segment value back to the typed enum. */
function toLandingProtocol(value: string): LandingProtocol {
  if (value === 'http') {
    return LandingProtocol.HTTP;
  }
  if (value === 'vless') {
    return LandingProtocol.VLESS;
  }
  if (value === 'trojan') {
    return LandingProtocol.TROJAN;
  }
  return LandingProtocol.SOCKS5;
}

/** True when the landing protocol exposes a username field. */
function protocolHasUsername(protocol: LandingProtocol): boolean {
  return protocol === LandingProtocol.HTTP || protocol === LandingProtocol.SOCKS5;
}

/** True when the landing protocol exposes an SNI field. */
function protocolHasSni(protocol: LandingProtocol): boolean {
  return protocol === LandingProtocol.VLESS || protocol === LandingProtocol.TROJAN;
}

/** Short badge label for a landing protocol. */
export function landingProtocolLabel(protocol: LandingProtocol): string {
  if (protocol === LandingProtocol.SOCKS5) {
    return 'SOCKS5';
  }
  if (protocol === LandingProtocol.VLESS) {
    return 'VLESS';
  }
  if (protocol === LandingProtocol.TROJAN) {
    return 'Trojan';
  }
  return 'HTTP';
}

/**
 * Secret state of a persisted landing, strictly protocol-aware:
 * 0 = no secret configured, 1 = plaintext draft not yet persisted,
 * 2 = HUKS envelope (`huks1:` prefix) persisted by saveChainConfig.
 *
 * VLESS authenticates with the UUID (`uuidOrSecretEncrypted`); HTTP /
 * SOCKS5 / Trojan authenticate with `passwordEncrypted`. A stale value in
 * the other slot must never claim a secret exists for the active protocol.
 */
export function landingSecretStateOf(
  protocol: LandingProtocol,
  passwordEncrypted: string,
  uuidOrSecretEncrypted: string
): number {
  const primary: string = protocol === LandingProtocol.VLESS
    ? uuidOrSecretEncrypted : passwordEncrypted;
  if (primary.startsWith(HUKS_PAYLOAD_PREFIX)) {
    return 2;
  }
  if (primary.length > 0) {
    return 1;
  }
  return 0;
}

/**
 * Parses `vless://uuid@host:port?...#name` and `trojan://secret@host:port`
 * share links. The shared quick parser only understands HTTP/SOCKS5.
 * Returns null for every other input.
 */
function parseExtendedLanding(raw: string): QuickLandingDraft | null {
  const input: string = raw.trim();
  const lower: string = input.toLowerCase();
  let protocol: LandingProtocol = LandingProtocol.VLESS;
  let rest: string = '';
  if (lower.indexOf('vless://') === 0) {
    protocol = LandingProtocol.VLESS;
    rest = input.substring('vless://'.length);
  } else if (lower.indexOf('trojan://') === 0) {
    protocol = LandingProtocol.TROJAN;
    rest = input.substring('trojan://'.length);
  } else {
    return null;
  }

  const hash: number = rest.indexOf('#');
  if (hash >= 0) {
    rest = rest.substring(0, hash);
  }

  let query: string = '';
  const question: number = rest.indexOf('?');
  if (question >= 0) {
    query = rest.substring(question + 1);
    rest = rest.substring(0, question);
  }

  const slash: number = rest.indexOf('/');
  if (slash >= 0) {
    rest = rest.substring(0, slash);
  }

  let secret: string = '';
  const at: number = rest.lastIndexOf('@');
  if (at >= 0) {
    secret = rest.substring(0, at);
    rest = rest.substring(at + 1);
  }

  const colon: number = rest.lastIndexOf(':');
  if (colon <= 0) {
    return null;
  }
  const server: string = rest.substring(0, colon).trim();
  const port: number = Number.parseInt(rest.substring(colon + 1).trim(), 10);
  if (server.length === 0 || isNaN(port) || port <= 0 || port > 65535) {
    return null;
  }

  let sni: string = '';
  const params: Array<string> = query.split('&');
  for (let i = 0; i < params.length; i++) {
    const pair: string = params[i];
    const eq: number = pair.indexOf('=');
    if (eq > 0) {
      const key: string = pair.substring(0, eq).toLowerCase();
      if (key === 'sni' || key === 'servername' || key === 'peer') {
        sni = pair.substring(eq + 1);
      }
    }
  }

  const draft: QuickLandingDraft = {
    protocol: protocol,
    // NEVER a synthesized `落地出口 <ip>` name: a blank name means "show the
    // server IP", which is resolved at render time.
    name: '',
    server: server,
    port: port,
    username: '',
    secret: secret,
    sni: sni
  };
  return draft;
}

/**
 * Editor-field snapshot a quick import must populate 1:1. Exported (pure) so
 * the unit suite can prove a pasted `host:port:user:pass` lands protocol,
 * server, port, username AND secret in the editor intact — the live E2E
 * regression was a silently dropped username that produced HTTP 503 on every
 * chain hop.
 */
export interface LandingEditorDraft {
  name: string;
  protocol: LandingProtocol;
  server: string;
  portText: string;
  username: string;
  secret: string;
  sni: string;
}

/** Map a parsed quick-import draft onto the editor working fields. */
export function quickDraftToEditor(draft: QuickLandingDraft): LandingEditorDraft {
  const editor: LandingEditorDraft = {
    name: draft.name,
    protocol: draft.protocol,
    server: draft.server,
    portText: draft.port.toString(),
    username: draft.username,
    secret: draft.secret,
    sni: draft.sni
  };
  return editor;
}

@Component
export struct ChainedProxyCard {
  // ---- data ---------------------------------------------------------------
  @Prop @Watch('onChainEnabledChanged') chainEnabled: boolean = false;
  @Prop @Watch('onConfigPropChanged') config: ChainAdvancedConfig = defaultChainConfig();
  @Prop @Watch('onAttributionPropChanged') attribution: HopAttributionResult = defaultAttribution();
  @Prop transitCandidates: Array<ProxyNode> = [];
  @Prop @Watch('onSavingPropChanged') saving: boolean = false;
  @Prop lastError: string = '';
  /**
   * True while the proxy kernel is RUNNING. A stopped proxy can never return
   * an attribution verdict, so tapping 链路检测 then must not latch the local
   * `probing` flag forever. Defaults true so existing hosts compile unchanged.
   */
  @Prop proxyRunning: boolean = true;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  // ---- callbacks ----------------------------------------------------------
  onChainToggle: (enabled: boolean) => void = () => {};
  onRunAttributionProbe: () => void = () => {};
  onConfigChange: (config: ChainAdvancedConfig) => void = () => {};
  /**
   * Optional first argument carries the freshly emitted config so a host can
   * persist EXACTLY what the user sees (never a stale coordinator draft).
   * Zero-argument callbacks remain assignable — the parameter is optional.
   */
  onSave: (config?: ChainAdvancedConfig) => void = () => {};

  // ---- quick import state -------------------------------------------------
  @State quickImportText: string = '';
  @State quickImportMessage: string = '';
  @State quickImportOk: boolean = false;

  // ---- landing editor working state (secrets masked, never echoed) --------
  @State editName: string = '';
  @State editProtocol: LandingProtocol = LandingProtocol.HTTP;
  @State editServer: string = '';
  @State editPortText: string = '8080';
  @State editUsername: string = '';
  @State editSecret: string = '';
  @State editSni: string = '';
  @State editSkipCertVerify: boolean = false;

  // ---- transit candidate picker ------------------------------------------
  @State private transitSearchText: string = '';

  /**
   * P2-2 memo for `visibleTransitCandidates()`: the picker body, its caption
   * condition and the caption text each call it during one build, and the
   * filter + sort walks the 200+ node pool every time. Cached keyed by the
   * exact (search text, candidates array reference) pair, so a rebuild with
   * unchanged inputs reuses the array instead of re-sorting it 3×.
   */
  private transitCacheSearch: string = '';
  private transitCacheSource: Array<ProxyNode> | null = null;
  private transitCacheResult: Array<ProxyNode> = [];

  // ---- collapsed expert drawer -------------------------------------------
  @State private advancedExpanded: boolean = false;

  @State private landingExpanded: boolean = false;
  @State private preparingChain: boolean = false;

  /**
   * True once the user touched any landing field. From then on an async
   * host config echo must NEVER clobber a field the user just cleared.
   */
  private landingUserEdited: boolean = false;

  /** Previous `saving` value, used to detect the true → false transition. */
  private wasSaving: boolean = false;

  /** True when the in-flight save came from the `保存配置` button. */
  private saveRequested: boolean = false;

  /**
   * Instant local "链路检测 in flight" flag. Set synchronously on tap and
   * cleared when a fresh attribution result lands (checkedAt changes) or
   * after PROBING_TIMEOUT_MS, so a stopped/failed probe can never leave the
   * button stuck on `检测中…`.
   */
  @State private probing: boolean = false;

  /** Safety timer for the local probing flag. */
  private probingTimer: number = -1;

  /** True after unmount — async microtasks must not mutate state. */
  private disposed: boolean = false;

  /** Monotonic lifecycle epoch guarding timers, microtasks and animations. */
  private lifecycleEpoch: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
    this.transitCacheSource = null;
    this.transitCacheResult = [];
    this.transitCacheSearch = '';
    this.setProbing(false);
    this.syncFromConfig(this.config);
    this.setLandingExpanded(this.chainEnabled && !this.hasLandingEndpoint());
    this.wasSaving = this.saving;
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
    this.clearProbingTimer();
    this.saveRequested = false;
    this.transitCacheSource = null;
    this.transitCacheResult = [];
    this.transitCacheSearch = '';
  }

  private clearProbingTimer(): void {
    if (this.probingTimer !== -1) {
      clearTimeout(this.probingTimer);
      this.probingTimer = -1;
    }
  }

  /** Equality-guarded rendered @State writes. */
  private setProbing(value: boolean): void {
    if (this.probing !== value) {
      this.probing = value;
    }
  }

  private setLandingExpanded(value: boolean): void {
    if (this.landingExpanded !== value) {
      this.landingExpanded = value;
    }
  }

  private setPreparingChain(value: boolean): void {
    if (this.preparingChain !== value) {
      this.preparingChain = value;
    }
  }

  private setAdvancedExpanded(value: boolean): void {
    if (this.advancedExpanded !== value) {
      this.advancedExpanded = value;
    }
  }

  private setQuickImportFeedback(ok: boolean, message: string): void {
    if (this.quickImportOk !== ok) {
      this.quickImportOk = ok;
    }
    if (this.quickImportMessage !== message) {
      this.quickImportMessage = message;
    }
  }

  /** Guarded 120 Hz animation helper: stale lanes never mutate state. */
  private animateGuarded(durationMs: number, action: () => void): void {
    if (this.disposed) {
      return;
    }
    const epoch: number = this.lifecycleEpoch;
    animateAt120Hz(this.getUIContext(), durationMs,
      curves.responsiveSpringMotion(0.3, 0.9), (): void => {
        if (this.disposed || epoch !== this.lifecycleEpoch) {
          return;
        }
        action();
      });
  }

  /**
   * Re-hydrates the editor when a persisted landing arrives from the host
   * (e.g. after reopening the tab) and the editor is still empty. A non-empty
   * `editServer` or any user edit means the user is already typing, so it is
   * never overwritten.
   */
  onConfigPropChanged(): void {
    if (this.disposed || this.landingUserEdited) {
      return;
    }
    if (this.editServer.length === 0 && this.config.landing.server.length > 0) {
      this.syncFromConfig(this.config);
    }
  }

  private hasLandingEndpoint(): boolean {
    const landing: LandingExitConfig = this.config.landing;
    return hasUsableLandingEndpoint(landing.server, landing.port);
  }

  onChainEnabledChanged(): void {
    if (this.disposed) {
      return;
    }
    this.setPreparingChain(false);
    if (!this.chainEnabled) {
      this.setLandingExpanded(false);
    } else if (!this.saveRequested) {
      this.setLandingExpanded(true);
    }
  }

  private toggleChain(on: boolean): void {
    if (on === (this.chainEnabled || this.preparingChain)) {
      return;
    }
    if (!on) {
      this.setLandingExpanded(false);
      if (this.preparingChain) {
        this.setPreparingChain(false);
        return;
      }
    } else if (!this.hasLandingEndpoint()) {
      this.setPreparingChain(true);
      this.setLandingExpanded(true);
      return;
    }
    this.onChainToggle(on);
  }

  /** A fresh attribution snapshot landed → the probe is no longer pending. */
  onAttributionPropChanged(): void {
    this.clearProbingTimer();
    this.setProbing(false);
  }

  /**
   * Collapse the landing editor once a `保存配置` save cleanly finishes.
   * Saves triggered elsewhere (e.g. the chain master toggle) leave the
   * editor's expanded state untouched. Deferred one
   * microtask because a single host publish flips `saving` and `lastError`
   * together, and @Watch runs per-prop in declaration order — `lastError`
   * must be settled before deciding the save succeeded.
   */
  onSavingPropChanged(): void {
    if (this.disposed) {
      return;
    }
    const finished: boolean = this.wasSaving && !this.saving;
    this.wasSaving = this.saving;
    if (!finished) {
      return;
    }
    const epoch: number = this.lifecycleEpoch;
    Promise.resolve().then((): void => {
      if (this.disposed || epoch !== this.lifecycleEpoch) {
        return;
      }
      const requested: boolean = this.saveRequested;
      this.saveRequested = false;
      if (requested && !this.saving && this.lastError.length === 0
        && this.config.landing.server.length > 0) {
        // P2-2: the plaintext secret was just persisted (encrypted). Drop the
        // draft from UI state and re-hydrate from the saved config so it can
        // never linger on screen or be silently re-encrypted as a VLESS UUID
        // after a later protocol switch.
        if (this.editSecret.length > 0) {
          this.editSecret = '';
        }
        this.landingUserEdited = false;
        this.syncFromConfig(this.config);
        this.setLandingExpanded(false);
      }
    });
  }

  /**
   * Fires the probe and shows instant local feedback on the same frame.
   * A stopped proxy is refused locally (with the flag reset) so the button
   * never latches on `检测中…`; a running probe auto-clears after 8s.
   */
  private runAttributionProbe(): void {
    if (this.disposed) {
      return;
    }
    if (!this.proxyRunning) {
      this.setProbing(false);
      return;
    }
    this.setProbing(true);
    this.clearProbingTimer();
    if (!this.disposed) {
      const epoch: number = this.lifecycleEpoch;
      this.probingTimer = setTimeout(() => {
        if (this.disposed || epoch !== this.lifecycleEpoch) {
          return;
        }
        this.probingTimer = -1;
        this.setProbing(false);
      }, PROBING_TIMEOUT_MS);
    }
    this.onRunAttributionProbe();
  }

  /** Copies contract config into the editor's working fields. */
  private syncFromConfig(config: ChainAdvancedConfig): void {
    // A legacy auto-generated `落地出口 <ip>` name is not a user choice: show
    // it as blank so the field reads as "use the server IP".
    const nextName: string = stripLegacyLandingPrefix(config.landing.name);
    if (this.editName !== nextName) {
      this.editName = nextName;
    }
    if (this.editProtocol !== config.landing.protocol) {
      this.editProtocol = config.landing.protocol;
    }
    if (this.editServer !== config.landing.server) {
      this.editServer = config.landing.server;
    }
    const nextPortText: string = config.landing.port.toString();
    if (this.editPortText !== nextPortText) {
      this.editPortText = nextPortText;
    }
    // A quick import (or any user edit) owns the credential fields. A stale
    // async prop publish after 解析 must NEVER blank the parsed username or
    // the typed secret — that silent drop produced HTTP 503 on every hop.
    if (!this.landingUserEdited || this.editUsername.length === 0) {
      if (this.editUsername !== config.landing.username) {
        this.editUsername = config.landing.username;
      }
    }
    if (this.editSni !== config.landing.sni) {
      this.editSni = config.landing.sni;
    }
    if (this.editSkipCertVerify !== config.landing.skipCertVerify) {
      this.editSkipCertVerify = config.landing.skipCertVerify;
    }
    if (!this.landingUserEdited && this.editSecret.length > 0) {
      // The encrypted secret is never decrypted into the editor; editing it
      // requires re-entry (masked input starts empty). A pending plaintext
      // draft is preserved.
      this.editSecret = '';
    }
  }

  /** Marks the landing editor as user-owned and drops stale import hints. */
  private noteLandingEdit(): void {
    this.landingUserEdited = true;
    if (this.quickImportMessage.length > 0) {
      this.quickImportMessage = '';
    }
  }

  /** Builds a config patch from current editor state and emits it. */
  private emitConfig(): ChainAdvancedConfig {
    // A blank landing name is the NORMAL case: it persists as '' and resolves
    // to the landing server IP at render time, so chains read
    // `203.0.113.7 | <airport> | <label>`. A genuine custom name
    // (`美国家宽` / `自建落地`) is kept verbatim. The legacy auto-generated
    // `落地出口` / `落地出口 <ip>` filler is stripped here so a saved old
    // config heals itself the next time it is saved.
    const trimmedName: string = stripLegacyLandingPrefix(this.editName);
    const landing: LandingExitConfig = {
      enabled: true,
      name: trimmedName,
      protocol: this.editProtocol,
      server: this.editServer,
      port: parsePortOr(this.editPortText, this.config.landing.port),
      // TRIM the username: a pasted `host:port:user:pass` may carry stray
      // whitespace, and an untrimmed value silently fails HTTP basic auth
      // (the live E2E 503). Usernames never contain meaningful edge spaces.
      username: this.editUsername.trim(),
      passwordEncrypted: this.editSecret.length > 0 ? this.editSecret
        : this.config.landing.passwordEncrypted,
      uuidOrSecretEncrypted: this.editSecret.length > 0 ? this.editSecret
        : this.config.landing.uuidOrSecretEncrypted,
      sni: this.editSni,
      skipCertVerify: this.editSkipCertVerify
    };
    const next: ChainAdvancedConfig = {
      enabled: this.config.enabled,
      transitMode: this.config.transitMode,
      pinnedTransitNode: this.config.pinnedTransitNode,
      landing: landing,
      probeTransitSeparately: this.config.probeTransitSeparately,
      consecutiveFailThreshold: this.config.consecutiveFailThreshold,
      switchCooldownSeconds: this.config.switchCooldownSeconds,
      fallbackPoolSize: this.config.fallbackPoolSize,
      maxSlotsPerSharedHost: this.config.maxSlotsPerSharedHost,
      strictProtocolGate: this.config.strictProtocolGate,
      rejectOverseasQuic: this.config.rejectOverseasQuic,
      bypassAirportDomains: this.config.bypassAirportDomains
    };
    this.onConfigChange(next);
    return next;
  }

  /** Flushes the editor into the host draft, then saves exactly that draft. */
  private saveNow(): void {
    // A focused numeric field commits on blur; blur it now so a value typed
    // <600ms before tapping 保存配置 is not left behind in the draft field.
    try {
      this.getUIContext().getFocusController().clearFocus();
    } catch (err) {
      // No focused field — nothing to flush.
    }
    const next: ChainAdvancedConfig = this.emitConfig();
    if (this.preparingChain) {
      if (!hasUsableLandingEndpoint(next.landing.server, next.landing.port)) {
        return;
      }
      // The runtime only enables the chain once there is a usable endpoint.
      next.enabled = true;
    }
    this.saveRequested = true;
    this.onSave(next);
  }

  /** Applies a quick-import draft to the editor fields (1:1, never partial). */
  private applyQuickDraft(draft: QuickLandingDraft): void {
    const editor: LandingEditorDraft = quickDraftToEditor(draft);
    if (this.editName !== editor.name) {
      this.editName = editor.name;
    }
    if (this.editProtocol !== editor.protocol) {
      this.editProtocol = editor.protocol;
    }
    if (this.editServer !== editor.server) {
      this.editServer = editor.server;
    }
    if (this.editPortText !== editor.portText) {
      this.editPortText = editor.portText;
    }
    if (this.editUsername !== editor.username) {
      this.editUsername = editor.username;
    }
    if (this.editSecret !== editor.secret) {
      this.editSecret = editor.secret;
    }
    if (this.editSni !== editor.sni) {
      this.editSni = editor.sni;
    }
    // From this instant the editor owns the credential fields: a stale async
    // config echo must not re-sync and blank them.
    this.landingUserEdited = true;
  }

  private runQuickImport(): void {
    let draft: QuickLandingDraft | null = parseQuickLandingPreview(this.quickImportText);
    if (draft === null) {
      draft = parseExtendedLanding(this.quickImportText);
    }
    if (draft === null) {
      this.setQuickImportFeedback(false, '无法解析');
      return;
    }
    if (!quickDraftIsComplete(draft)) {
      this.setQuickImportFeedback(false, '缺少服务器或端口');
      return;
    }
    this.applyQuickDraft(draft);
    // Push the parsed landing into the host draft immediately: 保存配置 reads
    // the coordinator's config, so without this emit the freshly imported
    // server would be lost and the stale empty landing would be persisted.
    this.emitConfig();
    // Spell out the parsed username so a dropped credential is visible
    // immediately instead of surfacing as a 503 on the first chain hop.
    this.setQuickImportFeedback(true, quickImportSuccessMessage(draft));
    if (this.quickImportText.length > 0) {
      this.quickImportText = '';
    }
  }

  /** Secret state of the persisted landing (0 none / 1 draft / 2 encrypted). */
  private landingSecretState(): number {
    return landingSecretStateOf(this.config.landing.protocol,
      this.config.landing.passwordEncrypted, this.config.landing.uuidOrSecretEncrypted);
  }

  /** `server:port` of the persisted landing (the collapsed summary line). */
  private landingAddressText(): string {
    return this.config.landing.server + ':' + this.config.landing.port.toString();
  }

  private toggleLandingEditor(): void {
    // Visual flip on the tap frame inside the 120 Hz animator.
    this.animateGuarded(DRAWER_ANIM_MS, (): void => {
      this.setLandingExpanded(!this.landingExpanded);
    });
  }

  private setTransitMode(mode: TransitSelectionMode): void {
    if (this.config.transitMode !== mode) {
      this.config.transitMode = mode;
      this.emitConfig();
    }
  }

  private hasAttributionResult(): boolean {
    return this.attribution.checkedAt > 0
      || this.attribution.status !== HopAttributionStatus.UNKNOWN;
  }

  private attributionPillText(): string {
    return formatHopAttributionDetail(this.attribution);
  }

  /**
   * Search-filtered, NEAR-first transit candidates (max 80 rendered).
   * Copies before sorting so the host-owned @Prop array is never mutated.
   * Memoized on (search text, candidates reference): repeated calls inside
   * one build reuse the exact cached array (P2-2).
   */
  private visibleTransitCandidates(): Array<ProxyNode> {
    const search: string = this.transitSearchText.trim().toLowerCase();
    if (this.transitCacheSource === this.transitCandidates
      && this.transitCacheSearch === search) {
      return this.transitCacheResult;
    }
    const filtered: Array<ProxyNode> = [];
    for (let i = 0; i < this.transitCandidates.length; i++) {
      const node: ProxyNode = this.transitCandidates[i];
      if (search.length > 0 && node.name.toLowerCase().indexOf(search) < 0) {
        continue;
      }
      filtered.push(node);
    }
    filtered.sort((a: ProxyNode, b: ProxyNode): number => {
      if (a.regionTier !== b.regionTier) {
        return a.regionTier - b.regionTier;
      }
      const aDelay: number = a.delayMs > 0 ? a.delayMs : 999999;
      const bDelay: number = b.delayMs > 0 ? b.delayMs : 999999;
      return aDelay - bDelay;
    });
    const visible: Array<ProxyNode> = filtered.slice(0, TRANSIT_PICKER_LIMIT);
    this.transitCacheSearch = search;
    this.transitCacheSource = this.transitCandidates;
    this.transitCacheResult = visible;
    return visible;
  }

  /** Caption for the candidate picker ('' when everything is visible). */
  private transitPickerCaption(): string {
    const visible: number = this.visibleTransitCandidates().length;
    if (this.transitSearchText.trim().length === 0
      && visible >= this.transitCandidates.length) {
      return '';
    }
    return '显示 ' + visible.toString() + ' / ' + this.transitCandidates.length.toString()
      + ' 个候选 · 按近距离排序';
  }

  /**
   * Compact one-line landing summary: protocol badge + `server:port` +
   * encryption tag on the left, 修改 ▾ / 收起 ▴ on the right.
   */
  @Builder
  landingSummaryRow() {
    Row({ space: 6 }) {
      Text(landingProtocolLabel(this.config.landing.protocol))
        .fontSize(BADGE)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.primary(this.darkMode))
        .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
        .borderRadius(RADIUS_SM)
        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
        .maxLines(1)
        .accessibilityText('协议 ' + landingProtocolLabel(this.config.landing.protocol))

      Text(this.landingAddressText())
        .fontSize(BODY)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(ProxyUiColors.text(this.darkMode))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      if (this.landingSecretState() === 2) {
        Text('密钥已加密')
          .fontSize(BADGE)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.success(this.darkMode))
          .backgroundColor(ProxyUiColors.successSoft(this.darkMode))
          .borderRadius(RADIUS_SM)
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .maxLines(1)
          .accessibilityText('密钥已加密')
      } else if (this.landingSecretState() === 1) {
        Text('待保存加密')
          .fontSize(BADGE)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.warn(this.darkMode))
          .backgroundColor(ProxyUiColors.warnSoft(this.darkMode))
          .borderRadius(RADIUS_SM)
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .maxLines(1)
          .accessibilityText('密钥待保存加密')
      }

      Text(this.landingExpanded ? '收起 ▴' : '修改 ▾')
        .fontSize(BUTTON_COMPACT)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.primary(this.darkMode))
        .height(BUTTON_COMPACT_HEIGHT)
        .borderRadius(BUTTON_COMPACT_RADIUS)
        .padding(COMPACT_INSETS)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Center)
        .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
        .onClick(() => this.toggleLandingEditor())
        .accessibilityText(this.landingExpanded ? '收起落地代理编辑' : '修改落地代理配置')
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  /** Editable landing fields (shown inline inside card 1 when expanded). */
  @Builder
  landingForm() {
    Column({ space: 8 }) {
      Row({ space: 6 }) {
        TextInput({ placeholder: '粘贴代理链接 socks5:// / http:// / vless://',
          text: this.quickImportText })
          .fontSize(BODY)
          .fontWeight(WEIGHT_REGULAR)
          .layoutWeight(1)
          .backgroundColor(ProxyUiColors.field(this.darkMode))
          .fontColor(ProxyUiColors.text(this.darkMode))
          .borderRadius(CONTROL_RADIUS)
          .height(FIELD_HEIGHT)
          .padding({ left: SPACE_MD, right: SPACE_MD })
          .placeholderFont(FIELD_PLACEHOLDER)
          .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
          .accessibilityText('粘贴代理链接')
          .onChange((value: string) => {
            if (this.quickImportText !== value) {
              this.quickImportText = value;
            }
            if (this.quickImportMessage.length > 0) {
              this.quickImportMessage = '';
            }
          })
        Button('解析', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_COMPACT)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor('#FFFFFF')
          .backgroundColor(ProxyUiColors.chipSelected(this.darkMode))
          .constraintSize({ minWidth: 52 })
          .height(BUTTON_COMPACT_HEIGHT)
          .borderRadius(BUTTON_COMPACT_RADIUS)
          .padding(COMPACT_INSETS)
          .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .accessibilityText('解析代理链接')
          .onClick(() => this.runQuickImport())
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.quickImportMessage.length > 0) {
        Text(this.quickImportMessage)
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.quickImportOk ? ProxyUiColors.success(this.darkMode)
            : ProxyUiColors.danger(this.darkMode))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }

      // Landing name is a free-form user label, NEVER a hardcoded brand: it
      // is stamped into every generated chain (`<name> | airport | node`) and
      // the hero pill (`链式 · <name>`). Leaving it blank is the normal case:
      // the bare landing server IP is used instead, so nobody has to see a
      // `落地出口` filler in their chain names.
      TextInput({ placeholder: '自定义名称（选填，留空默认显示 IP）', text: this.editName })
        .fontSize(BODY)
        .fontWeight(WEIGHT_REGULAR)
        .backgroundColor(ProxyUiColors.field(this.darkMode))
        .fontColor(ProxyUiColors.text(this.darkMode))
        .borderRadius(CONTROL_RADIUS)
        .height(FIELD_HEIGHT)
        .padding({ left: SPACE_MD, right: SPACE_MD })
        .placeholderFont(FIELD_PLACEHOLDER)
        .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
        .accessibilityText('落地代理名称')
        .onChange((value: string) => {
          if (this.editName !== value) {
            this.noteLandingEdit();
            this.editName = value;
          }
        })

      SegmentedBar({
        options: PROTOCOL_SEGMENTS,
        selectedValue: this.editProtocol,
        barHeight: SEGMENT_BAR_HEIGHT,
        segmentFontSize: BUTTON_COMPACT,
        onSelect: (value: string) => {
          const next: LandingProtocol = toLandingProtocol(value);
          if (this.editProtocol !== next) {
            this.noteLandingEdit();
            this.editProtocol = next;
          }
        }
      })

      TextInput({ placeholder: '服务器', text: this.editServer })
        .fontSize(BODY)
        .fontWeight(WEIGHT_REGULAR)
        .backgroundColor(ProxyUiColors.field(this.darkMode))
        .fontColor(ProxyUiColors.text(this.darkMode))
        .borderRadius(CONTROL_RADIUS)
        .height(FIELD_HEIGHT)
        .padding({ left: SPACE_MD, right: SPACE_MD })
        .placeholderFont(FIELD_PLACEHOLDER)
        .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
        .accessibilityText('落地代理服务器')
        .onChange((value: string) => {
          if (this.editServer !== value) {
            this.noteLandingEdit();
            this.editServer = value;
          }
        })

      TextInput({ placeholder: '端口', text: this.editPortText })
        .type(InputType.Number)
        .fontSize(BODY)
        .fontWeight(WEIGHT_REGULAR)
        .backgroundColor(ProxyUiColors.field(this.darkMode))
        .fontColor(ProxyUiColors.text(this.darkMode))
        .borderRadius(CONTROL_RADIUS)
        .height(FIELD_HEIGHT)
        .padding({ left: SPACE_MD, right: SPACE_MD })
        .placeholderFont(FIELD_PLACEHOLDER)
        .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
        .accessibilityText('落地代理端口')
        .onChange((value: string) => {
          if (this.editPortText !== value) {
            this.noteLandingEdit();
            this.editPortText = value;
          }
        })

      if (protocolHasUsername(this.editProtocol)) {
        TextInput({ placeholder: '用户名', text: this.editUsername })
          .fontSize(BODY)
          .fontWeight(WEIGHT_REGULAR)
          .backgroundColor(ProxyUiColors.field(this.darkMode))
          .fontColor(ProxyUiColors.text(this.darkMode))
          .borderRadius(CONTROL_RADIUS)
          .height(FIELD_HEIGHT)
          .padding({ left: SPACE_MD, right: SPACE_MD })
          .placeholderFont(FIELD_PLACEHOLDER)
          .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
          .accessibilityText('落地代理用户名')
          .onChange((value: string) => {
            if (this.editUsername !== value) {
              this.noteLandingEdit();
              this.editUsername = value;
            }
          })
      }

      TextInput({ placeholder: '密码 / UUID', text: this.editSecret })
        .type(InputType.Password)
        .fontSize(BODY)
        .fontWeight(WEIGHT_REGULAR)
        .backgroundColor(ProxyUiColors.field(this.darkMode))
        .fontColor(ProxyUiColors.text(this.darkMode))
        .borderRadius(CONTROL_RADIUS)
        .height(FIELD_HEIGHT)
        .padding({ left: SPACE_MD, right: SPACE_MD })
        .placeholderFont(FIELD_PLACEHOLDER)
        .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
        .accessibilityText('落地代理密码或 UUID')
        .onChange((value: string) => {
          if (this.editSecret !== value) {
            this.noteLandingEdit();
            this.editSecret = value;
          }
        })

      if (protocolHasSni(this.editProtocol)) {
        TextInput({ placeholder: 'SNI', text: this.editSni })
          .fontSize(BODY)
          .fontWeight(WEIGHT_REGULAR)
          .backgroundColor(ProxyUiColors.field(this.darkMode))
          .fontColor(ProxyUiColors.text(this.darkMode))
          .borderRadius(CONTROL_RADIUS)
          .height(FIELD_HEIGHT)
          .padding({ left: SPACE_MD, right: SPACE_MD })
          .placeholderFont(FIELD_PLACEHOLDER)
          .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
          .accessibilityText('落地代理 SNI')
          .onChange((value: string) => {
            if (this.editSni !== value) {
              this.noteLandingEdit();
              this.editSni = value;
            }
          })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .transition(TransitionEffect.OPACITY.animation({
      duration: DRAWER_ANIM_MS,
      curve: curves.responsiveSpringMotion(0.3, 0.9),
      expectedFrameRateRange: FRAME_RATE_120HZ
    }))
  }

  /** Landing section inside card 1: summary header + inline editor. */
  @Builder
  landingSection() {
    Column({ space: CARD_GAP }) {
      Text('落地代理')
        .fontSize(TITLE_SECTION)
        .fontWeight(WEIGHT_SEMI)
        .fontColor(ProxyUiColors.text(this.darkMode))

      if (this.config.landing.server.length > 0) {
        this.landingSummaryRow()
      }

      if (this.landingExpanded || this.config.landing.server.length === 0) {
        this.landingForm()
      }

      if (this.preparingChain) {
        Button(this.saving ? '保存中…' : '保存并启用链式出口', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.saving ? ProxyUiColors.textSecondary(this.darkMode) : '#FFFFFF')
          .backgroundColor(this.saving ? ProxyUiColors.divider(this.darkMode)
            : ProxyUiColors.chipSelected(this.darkMode))
          .width('100%')
          .enabled(!this.saving && this.editServer.trim().length > 0)
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .accessibilityText(this.saving ? '正在保存落地代理配置' : '保存并启用链式出口')
          .onClick(() => this.saveNow())
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /** Card 2: transit selection + probe pill + actions + advanced drawer. */
  @Builder
  transitActionCard() {
    Column({ space: CARD_GAP }) {
      Text('中转方式')
        .fontSize(TITLE_SECTION)
        .fontWeight(WEIGHT_SEMI)
        .fontColor(ProxyUiColors.text(this.darkMode))

      SegmentedBar({
        options: TRANSIT_SEGMENTS,
        selectedValue: this.config.transitMode === TransitSelectionMode.SINGLE_NODE
          ? 'pinned' : 'auto',
        barHeight: SEGMENT_BAR_HEIGHT,
        segmentFontSize: BUTTON_COMPACT,
        onSelect: (value: string) => {
          this.setTransitMode(value === 'pinned'
            ? TransitSelectionMode.SINGLE_NODE : TransitSelectionMode.AUTO_FALLBACK_POOL);
        }
      })

      if (this.config.transitMode === TransitSelectionMode.SINGLE_NODE) {
        if (this.transitCandidates.length === 0) {
          Text('暂无可用节点')
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(ProxyUiColors.textTertiary(this.darkMode))
            .width('100%')
        } else {
          TextInput({ placeholder: '搜索中转节点…', text: this.transitSearchText })
            .fontSize(BODY)
            .fontWeight(WEIGHT_REGULAR)
            .backgroundColor(ProxyUiColors.field(this.darkMode))
            .fontColor(ProxyUiColors.text(this.darkMode))
            .borderRadius(CONTROL_RADIUS)
            .height(FIELD_HEIGHT)
            .padding({ left: SPACE_MD, right: SPACE_MD })
            .placeholderFont(FIELD_PLACEHOLDER)
            .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
            .accessibilityText('搜索中转节点')
            .onChange((value: string) => {
              if (this.transitSearchText !== value) {
                this.transitSearchText = value;
              }
            })

          Scroll() {
            Row({ space: 6 }) {
              ForEach(this.visibleTransitCandidates(), (node: ProxyNode) => {
                FilterChip({
                  label: node.name,
                  selected: this.config.pinnedTransitNode === node.name,
                  onChipClick: () => {
                    this.config.pinnedTransitNode = node.name;
                    this.emitConfig();
                  }
                })
              }, (node: ProxyNode) => node.name
                + (this.config.pinnedTransitNode === node.name ? '_p' : '_i'))
            }
          }
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .width('100%')

          if (this.transitPickerCaption().length > 0) {
            Text(this.transitPickerCaption())
              .fontSize(CAPTION)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(ProxyUiColors.textTertiary(this.darkMode))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
          }
        }
      }

      if (this.hasAttributionResult()) {
        // GUARANTEED one line: the verdict glyph carries the meaning, so the
        // pill never wraps into a second, visually jarring row.
        Text(this.attributionPillText())
          .fontSize(BADGE)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(attributionColor(this.attribution.status, this.darkMode))
          .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
          .borderRadius(8)
          .padding({ left: 9, right: 9, top: 4, bottom: 4 })
          .width('100%')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }

      if (!this.proxyRunning) {
        Text('代理未运行，启动后才能检测链路')
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.textTertiary(this.darkMode))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }

      Row({ space: 8 }) {
        Button(this.saving ? '保存中…' : '保存配置', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.saving ? ProxyUiColors.textSecondary(this.darkMode) : '#FFFFFF')
          .backgroundColor(this.saving ? ProxyUiColors.divider(this.darkMode)
            : ProxyUiColors.chipSelected(this.darkMode))
          .layoutWeight(1)
          .enabled(!this.saving)
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .accessibilityText(this.saving ? '正在保存链式代理配置' : '保存链式代理配置')
          .onClick(() => this.saveNow())

        Button(this.probing ? '检测中…' : '链路检测', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.probing || !this.proxyRunning
            ? ProxyUiColors.textTertiary(this.darkMode)
            : ProxyUiColors.primary(this.darkMode))
          .backgroundColor(this.probing || !this.proxyRunning
            ? ProxyUiColors.field(this.darkMode)
            : ProxyUiColors.primarySoft(this.darkMode))
          .layoutWeight(1)
          .enabled(!this.probing && this.proxyRunning)
          .stateEffect(true)
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .accessibilityText(this.probing ? '链路检测中'
            : (this.proxyRunning ? '开始链路检测' : '代理未运行，无法检测链路'))
          .onClick(() => this.runAttributionProbe())
      }
      .width('100%')

      Divider()
        .color(ProxyUiColors.divider(this.darkMode))
        .strokeWidth(CARD_BORDER)

      Row() {
        Text(this.advancedExpanded ? '高级设置 ▴' : '高级设置 ▾')
          .fontSize(BUTTON_COMPACT)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.primary(this.darkMode))
          .height(BUTTON_COMPACT_HEIGHT)
          .borderRadius(BUTTON_COMPACT_RADIUS)
          .padding(COMPACT_INSETS)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
        Blank()
      }
      .width('100%')
      .constraintSize({ minHeight: 40 })
      .alignItems(VerticalAlign.Center)
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .onClick(() => {
        this.animateGuarded(DRAWER_ANIM_MS, (): void => {
          this.setAdvancedExpanded(!this.advancedExpanded);
        });
      })
      .accessibilityText(this.advancedExpanded ? '收起高级设置' : '展开高级设置')

      if (this.advancedExpanded) {
        Column({ space: CARD_GAP }) {
          ToggleRow({
            label: '严格协议门控',
            isOn: this.config.strictProtocolGate,
            onToggle: (on: boolean) => {
              this.config.strictProtocolGate = on;
              this.emitConfig();
            }
          })

          ToggleRow({
            label: '跳过证书验证',
            isOn: this.editSkipCertVerify,
            onToggle: (on: boolean) => {
              if (this.editSkipCertVerify !== on) {
                this.noteLandingEdit();
                this.editSkipCertVerify = on;
              }
            }
          })

          ToggleRow({
            label: '拒绝海外 QUIC',
            isOn: this.config.rejectOverseasQuic,
            onToggle: (on: boolean) => {
              this.config.rejectOverseasQuic = on;
              this.emitConfig();
            }
          })

          ToggleRow({
            label: '机场域名直连',
            isOn: this.config.bypassAirportDomains,
            onToggle: (on: boolean) => {
              this.config.bypassAirportDomains = on;
              this.emitConfig();
            }
          })

          NumberFieldRow({
            label: '容灾池大小',
            fieldValue: this.config.fallbackPoolSize.toString(),
            onFieldChange: (value: string) => {
              this.config.fallbackPoolSize = clampInt(value, 4, 80, 60);
              this.emitConfig();
            }
          })

          NumberFieldRow({
            label: '连续故障阈值',
            fieldValue: this.config.consecutiveFailThreshold.toString(),
            onFieldChange: (value: string) => {
              this.config.consecutiveFailThreshold = clampInt(value, 1, 5, 3);
              this.emitConfig();
            }
          })

          NumberFieldRow({
            label: '切换冷却时间',
            fieldValue: this.config.switchCooldownSeconds.toString(),
            onFieldChange: (value: string) => {
              this.config.switchCooldownSeconds = clampInt(value, 60, 3600, 180);
              this.emitConfig();
            }
          })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .transition(TransitionEffect.OPACITY.animation({
          duration: DRAWER_ANIM_MS,
          curve: curves.responsiveSpringMotion(0.3, 0.9),
          expectedFrameRateRange: FRAME_RATE_120HZ
        }))
      }
    }
    .width('100%')
    .padding(CARD_PADDING)
    .backgroundColor(ProxyUiColors.card(this.darkMode))
    .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
    .borderRadius(CARD_RADIUS)
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Column({ space: CARD_GAP }) {
      // Card 1 — master switch + the dual-mode contract.
      Column({ space: CARD_GAP }) {
        Row({ space: 10 }) {
          Text('链式出口')
            .fontSize(TITLE_SECTION)
            .fontWeight(WEIGHT_SEMI)
            .fontColor(ProxyUiColors.text(this.darkMode))
            .layoutWeight(1)

          Toggle({ type: ToggleType.Switch, isOn: this.chainEnabled || this.preparingChain })
            .enabled(!this.saving)
            // Native Switch is 36x20vp; extend to the 36vp touch band.
            .responseRegion({ x: 0, y: -8, width: 36, height: 36 })
            .accessibilityText('链式出口总开关'
              + (this.preparingChain ? '，等待配置' : (this.chainEnabled ? '，当前开启' : '，当前关闭'))
              + (this.saving ? '，配置保存中' : ''))
            .onChange((on: boolean) => { this.toggleChain(on); })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (this.chainEnabled
          && (this.config.landing.server.length === 0 || this.config.landing.port <= 0)) {
          Text('⚠ 请先填写落地代理服务器与端口，否则链式出口无法连接')
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(ProxyUiColors.warn(this.darkMode))
            .backgroundColor(ProxyUiColors.warnSoft(this.darkMode))
            .borderRadius(8)
            .padding({ left: 9, right: 9, top: 5, bottom: 5 })
            .width('100%')
            .maxLines(2)
            .accessibilityText('警告，落地代理服务器或端口为空')
        }
      }
      .width('100%')
      .padding(CARD_PADDING)
      .backgroundColor(ProxyUiColors.card(this.darkMode))
      .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
      .borderRadius(CARD_RADIUS)
      .alignItems(HorizontalAlign.Start)
      .accessibilityText('链式出口设置卡片')

      if (this.chainEnabled || this.preparingChain) {
        Column() {
          this.landingSection()
        }
        .width('100%')
        .padding(CARD_PADDING)
        .backgroundColor(ProxyUiColors.card(this.darkMode))
        .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
        .borderRadius(CARD_RADIUS)
        .alignItems(HorizontalAlign.Start)
        .accessibilityText('落地代理设置卡片')
      }

      if (this.lastError.length > 0) {
        ErrorBanner({ message: this.lastError })
      }

      // Card 3 — transit selection, probe verdict, actions, advanced drawer.
      if (this.chainEnabled) {
        this.transitActionCard()
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

/** True when a landing server/port pair is usable for persistence. */
function hasUsableLandingEndpoint(server: string, port: number): boolean {
  return server.trim().length > 0 && port > 0 && port <= 65535;
}

/** Parses a port string, falling back on invalid input. */
function parsePortOr(text: string, fallback: number): number {
  const parsed: number = Number.parseInt(text.trim(), 10);
  if (isNaN(parsed) || parsed <= 0 || parsed > 65535) {
    return fallback;
  }
  return parsed;
}

/** Clamp-parse an int field with fallback. */
function clampInt(text: string, min: number, max: number, fallback: number): number {
  const parsed: number = Number.parseInt(text.trim(), 10);
  if (isNaN(parsed)) {
    return fallback;
  }
  if (parsed < min) {
    return min;
  }
  if (parsed > max) {
    return max;
  }
  return parsed;
}

/** Default chain config keeps the @Prop initializer type-clean. */
export function defaultChainConfig(): ChainAdvancedConfig {
  const landing: LandingExitConfig = {
    enabled: false,
    name: '',
    protocol: LandingProtocol.HTTP,
    server: '',
    port: 8080,
    username: '',
    passwordEncrypted: '',
    uuidOrSecretEncrypted: '',
    sni: '',
    skipCertVerify: false
  };
  const config: ChainAdvancedConfig = {
    enabled: false,
    transitMode: TransitSelectionMode.AUTO_FALLBACK_POOL,
    pinnedTransitNode: '',
    landing: landing,
    probeTransitSeparately: true,
    consecutiveFailThreshold: 3,
    switchCooldownSeconds: 180,
    fallbackPoolSize: 60,
    maxSlotsPerSharedHost: 4,
    strictProtocolGate: true,
    rejectOverseasQuic: true,
    bypassAirportDomains: true
  };
  return config;
}

/** Default attribution keeps the @Prop initializer type-clean. */
export function defaultAttribution(): HopAttributionResult {
  const attribution: HopAttributionResult = {
    status: HopAttributionStatus.UNKNOWN,
    chainDelayMs: -1,
    frontDelayMs: -1,
    overheadMs: -1,
    activeChainName: '',
    activeFrontName: '',
    checkedAt: 0
  };
  return attribution;
}
