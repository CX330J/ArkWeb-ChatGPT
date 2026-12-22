/**
 * NodeExplorerView.ets — OpenWrt WinUI Card node explorer, ported cleanly to
 * mobile ArkUI for Tab 2.
 *
 * Port of `_refs/analysis-openwrt.md` §3.9.2 (WinUiNodeCard MainWindow):
 *   - CountryFilter ComboBox  → single-row horizontal region pill strip
 *   - CardSort ComboBox       → full-width segmented bar (推荐/延迟/纯净度/稳定性)
 *   - AvailableOnly CheckBox  → 仅看可用 switch in the compact title row
 *   - search box              → TextInput over name / region / protocol
 * The region strip scrolls sideways on one row — zero wrapping, zero orphans.
 *
 * Performance (Round 3A):
 *   - Filtering / sorting runs ONLY when a watched input actually changes
 *     (100ms debounced search included), never inside a scroll frame.
 *   - `filterAndSortNodes` pre-builds one O(1) purity Map instead of a linear
 *     scan inside every comparator (was O(N² log N)).
 *   - Bounded, paginated state windows keep the primary and timed-out rows small.
 *     Structural changes replace the paginated state windows; probes patch observed rows.
 *   - Region pills are keyed by selection state so a tap repaints the two
 *     affected chips instantly; the sort SegmentedBar keeps its own
 *     optimistic highlight.
 *
 * Performance (Iteration 24B):
 *   - Region-pill counts come from ONE O(N) bucket tally with a bounded
 *     region-code memo, not ten full pool scans.
 *   - Row keys exclude the global 地区 / 仅看可用 filter, so surviving rows are
 *     reused (not torn down) on a filter tap; observable row fields keep
 *     链式池 / 池外 badges accurate.
 *   - `nodes` / `activeNodeName` / `purityEntries` updates coalesce into one
 *     deferred rebuild; the active ` | ` label is split once per change and
 *     the region badge is computed once per row.
 *   - Tapping a row paints the green selection optimistically on the tap
 *     frame, then yields to the host echo (2s safety revert).
 */

import { curves } from '@kit.ArkUI';
import { DropdownLabel, DropdownChevron } from './ProxyUiWidgets';
import {
  ProxyNode
} from '../../contracts/ProxyContracts';
import {
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  formatDelayText,
  isProxyUiDark
} from './ProxyUiModels';
import {
  activeNodeMatchKeys,
  buildNodeRowSnapshotKey,
  buildNodeRowVisualFor,
  compareNodeNames,
  computeBucketCountsSinglePass,
  effectiveRegionCode,
  isNodeMatchingActive,
  NODE_REGION_MEMO_CAP,
  NodeRowPartition,
  NodeRowVisual,
  nodeMatchesActiveKeys,
  nodeMatchesListFilter,
  partitionNodeRows
} from './NodeListModel';
import {
  DROPDOWN_ANIM_MS,
  dropdownExpandTransition,
  SPACE_MD,
  RADIUS_SM,
  CARD_BORDER,
  CARD_GAP,
  CONTROL_RADIUS,
  FIELD_HEIGHT,
  FIELD_PLACEHOLDER,
  TITLE_SECTION,
  TITLE_ROW,
  BODY,
  BUTTON_COMPACT,
  CAPTION,
  BADGE,
  BUTTON_COMPACT_HEIGHT,
  BUTTON_COMPACT_RADIUS,
  COMPACT_INSETS,
  WEIGHT_REGULAR,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI
} from '../theme/DesignTokens';
import {
  animateAt120Hz,
  DisplaySync120HzBooster,
  FRAME_BOOST_SCROLL_COALESCE_MS,
  FRAME_BOOST_SCROLL_MS,
  shouldAllowScrollBoost
} from '../../core/performance/FrameRateHelper';
import { APP_FOREGROUND_KEY } from '../../core/notifications/NotificationModels';
/** A stable observable row survives speed-test and selection publications. */
@Observed
class NodeExplorerRowModel {
  // nodeName is the unique list key. Only sourceName goes to the controller.
  nodeName: string = '';
  sourceName: string = '';

  static identity(node: ProxyNode, duplicates: Set<string> | undefined, timedOut: boolean): string {
    if (!duplicates?.has(node.name)) {
      return node.name.startsWith('$') ? '$' + node.name : node.name;
    }
    return '$' + JSON.stringify([node.name, node.airport, node.type, node.server, node.port.toString(),
      timedOut ? 'timeout' : 'primary']);
  }

  delayMs: number = -1;
  pinging: boolean = false;
  flagPrefix: string = '';
  badgeText: string = '';
  badgePill: boolean = false;
  displayName: string = '';
  subTag: string = '';
  delayText: string = '';
  active: boolean = false;
  purity: number = -1;
  showPoolBadges: boolean = false;
  eligible: boolean = false;
}

@Component
struct NodeExplorerLazyRow {
  @ObjectLink model: NodeExplorerRowModel;
  @Prop darkMode: boolean = false;
  onSelect: () => void = () => {};
  onPing: () => void = () => {};

  build() {
    Row({ space: 8 }) {
      // Left/centre: region badge + name + sub-tags + right-side chips.
      // This whole area is the "select node" target. It is a SEPARATE sibling
      // of the 测 button, so tapping 测 can never bubble into onSelectNode.
      Row({ space: 10 }) {
        Column({ space: 3 }) {
          Row({ space: 6 }) {
            // A node name that already carries its flag (e.g. `🇯🇵AWS日本09`)
            // must not get a second, separate flag badge in front of it.
            if (this.model.flagPrefix.length > 0) {
              Text(this.model.flagPrefix)
                .fontSize(TITLE_ROW)
                .fontWeight(WEIGHT_MEDIUM)
            } else if (this.model.badgeText.length > 0) {
              // Known region: flag emoji. TW always renders as a compact pill
              // because the CN ROM font paints the raw 🇹🇼 pair as a blank.
              if (this.model.badgePill) {
                Text(this.model.badgeText)
                  .fontSize(BADGE)
                  .fontWeight(WEIGHT_MEDIUM)
                  .fontColor(ProxyUiColors.textSecondary(this.darkMode))
                  .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
                  .borderRadius(RADIUS_SM)
                  .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                  .maxLines(1)
              } else {
                Text(this.model.badgeText)
                  .fontSize(TITLE_ROW)
                  .fontWeight(WEIGHT_MEDIUM)
                  .maxLines(1)
              }
            }
            Text(this.model.displayName)
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              // The active node reads bolder; its green frame carries the
              // selection so no checkmark glyph eats horizontal space.
              // Out-of-pool rows keep the SAME primary ink as pool members:
              // `池外` is informational only, never a disabled / warned state,
              // and every row stays fully selectable + speed-testable.
              .fontColor(ProxyUiColors.text(this.darkMode))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')

          Row({ space: 6 }) {
            if (this.model.active) {
              Text('当前')
                .fontSize(BADGE)
                .fontWeight(WEIGHT_MEDIUM)
                .fontColor(ProxyUiColors.success(this.darkMode))
                // The active row itself is successSoft; the badge uses the
                // card surface so it still reads as a distinct chip.
                .backgroundColor(ProxyUiColors.card(this.darkMode))
                .borderRadius(RADIUS_SM)
                .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                .maxLines(1)
                .accessibilityText('当前出口节点')
            }
            if (this.model.showPoolBadges) {
              Text(this.model.eligible ? '池内' : '池外')
                .fontSize(BADGE)
                .fontWeight(WEIGHT_MEDIUM)
                .fontColor(this.model.eligible
                  ? ProxyUiColors.success(this.darkMode)
                  : ProxyUiColors.textTertiary(this.darkMode))
                .backgroundColor(this.model.eligible
                  ? ProxyUiColors.successSoft(this.darkMode)
                  : ProxyUiColors.chipRest(this.darkMode))
                .borderRadius(RADIUS_SM)
                .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                .maxLines(1)
                .accessibilityText(this.model.eligible
                  ? '属于当前链式节点池' : '不在当前链式节点池')
            }
            Text(this.model.subTag)
              .fontSize(CAPTION)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(ProxyUiColors.textTertiary(this.darkMode))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        // Right: purity chip + semantic latency pill. The active row is
        // marked by the green frame AND the `当前` badge (no checkmark glyph).
        Column({ space: 3 }) {
          if (this.model.purity >= 0) {
            // Honest label: this is the composite score, not a purity figure.
            Text('评分 ' + this.model.purity.toString())
              .fontSize(BADGE)
              .fontWeight(WEIGHT_MEDIUM)
              .maxLines(1)
              .fontColor(this.model.purity >= 70
                ? ProxyUiColors.success(this.darkMode) : ProxyUiColors.warn(this.darkMode))
              .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
              .borderRadius(8)
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          }

          // Semantic latency pill: green <250ms, amber 250–600ms, red >600ms,
          // neutral untested / timeout (never a flat gray "unknown" chip for a
          // measured fast node).
          Row({ space: 4 }) {
            Circle()
              .width(6)
              .height(6)
              .fill(latencyPillDot(this.model.delayMs, this.darkMode))
            Text(this.model.delayText)
              .fontSize(BADGE)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(latencyPillInk(this.model.delayMs, this.darkMode))
              .maxLines(1)
          }
          .padding({ left: 7, right: 8, top: 3, bottom: 3 })
          .borderRadius(8)
          .backgroundColor(latencyPillBackground(this.model.delayMs, this.darkMode))
          .alignItems(VerticalAlign.Center)
          .accessibilityText('延迟 ' + this.model.delayText)
        }
        .alignItems(HorizontalAlign.End)
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Center)
      // Press feedback lands on touch-down; the green frame follows on the
      // same tap frame via the @State active-node rebuild.
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .onClick(() => this.onSelect())
      .accessibilityText('节点 ' + this.model.sourceName + '，延迟 ' + this.model.delayText
        + (this.model.active ? '，当前出口，点按查看' : '，点按选择'))

      // Right-most: dedicated speed-test button. Always visible — including on
      // the active node — so the user can re-probe the current exit.
      Button(this.model.pinging ? '…' : '测', { type: ButtonType.Normal })
        .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
        .fontSize(BUTTON_COMPACT)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.primary(this.darkMode))
        .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
        .width(40)
        .constraintSize({ minWidth: 40 })
        // Keep the row compact while the tap target reaches 44vp.
        .height(BUTTON_COMPACT_HEIGHT)
        .borderRadius(BUTTON_COMPACT_RADIUS)
        .padding(COMPACT_INSETS)
        .responseRegion({ x: -2, y: -6, width: 44, height: 44 })
        .enabled(!this.model.pinging)
        .stateEffect(true)
        .onClick(() => this.onPing())
        .accessibilityText('测速节点 ' + this.model.sourceName
          + (this.model.pinging ? '，测速中' : ''))
    }
    .width('100%')
    .constraintSize({ minHeight: 54 })
    .padding({ left: 12, right: 8, top: 9, bottom: 9 })
    .alignItems(VerticalAlign.Center)
    // Active selection is a crisp green frame + soft green tint ONLY — the
    // old checkmark glyph was redundant and stole horizontal space.
    .backgroundColor(this.model.active
      ? ProxyUiColors.successSoft(this.darkMode) : ProxyUiColors.field(this.darkMode))
    .border({
      width: this.model.active ? 1 : CARD_BORDER,
      color: this.model.active
        ? ProxyUiColors.success(this.darkMode) : ProxyUiColors.divider(this.darkMode)
    })
    .borderRadius(CONTROL_RADIUS)
  }
}

/** Flat purity entry the host passes down (Map is not @Prop-friendly). */
export interface NodePurityEntry {
  nodeName: string;
  compositeScore: number;
}

/** Country filter buckets mirroring the WinUI CountryFilter ComboBox. */
class CountryBucket {
  readonly key: string;
  readonly label: string;
  readonly matchCode: string;
  readonly count: number;

  constructor(key: string, label: string, matchCode: string, count: number = 0) {
    this.key = key;
    this.label = label;
    this.matchCode = matchCode;
    this.count = count;
  }
}

/** Sort selector values, mirroring CardSort in MainWindow.xaml. */
export enum NodeSortMode {
  SCORE = 'score',
  DELAY = 'delay',
  IPURE = 'ipure',
  IPCECE = 'ipcece',
  CURRENT = 'current',
  NAME = 'name'
}

/** Maps a segment value back to the typed sort enum (kept for hosts/tests). */
export function toNodeSortMode(value: string): NodeSortMode {
  if (value === NodeSortMode.DELAY) {
    return NodeSortMode.DELAY;
  }
  if (value === NodeSortMode.IPURE) {
    return NodeSortMode.IPURE;
  }
  if (value === NodeSortMode.IPCECE) {
    return NodeSortMode.IPCECE;
  }
  return NodeSortMode.SCORE;
}

/** Match the subscription parser cap, including nodes beyond the first page. */
export const NODE_LIST_MAX_COUNT: number = 5000;

const NODE_REBUILD_DEBOUNCE_MS: number = 16;

export const NODE_PAGE_INITIAL: number = 40;

/** Rows appended per "展开更多节点" tap. */
export const NODE_PAGE_STEP: number = 60;

/** Search debounce so filtering never competes with a 120Hz scroll frame. */
const SEARCH_DEBOUNCE_MS: number = 100;

/** Safety window before an un-echoed optimistic selection is retired (ms). */
const OPTIMISTIC_ACTIVE_TIMEOUT_MS: number = 2000;

/** 120 Hz interpolation windows for chips and collapsible drawers. */
const CHIP_ANIM_MS: number = 140;

/** Separator for the rebuild-input filter key. */
const FILTER_KEY_SEP: string = String.fromCharCode(0);

/**
 * FNV-1a 32-bit fold used for cheap rebuild-input fingerprints. Purely a
 * change detector (never an identity), so hash collisions can only cause an
 * extra rebuild, never a stale list.
 */
function mixHash32(hash: number, value: number): number {
  return Math.imul(hash ^ (value | 0), 16777619) >>> 0;
}

/** Folds a string into the running 32-bit fingerprint. */
function mixHashString(hash: number, value: string): number {
  let next: number = mixHash32(hash, value.length);
  for (let i = 0; i < value.length; i++) {
    next = mixHash32(next, value.charCodeAt(i));
  }
  return next;
}

/** Fingerprint of node filter/row metadata, detecting in-place mutations. */
function nodeDelayAliveFingerprint(nodes: Array<ProxyNode>): number {
  let hash: number = 2166136261;
  hash = mixHash32(hash, nodes.length);
  for (let i = 0; i < nodes.length; i++) {
    const node: ProxyNode = nodes[i];
    hash = mixHashString(hash, node.name);
    hash = mixHashString(hash, node.airport);
    hash = mixHashString(hash, node.server);
    hash = mixHashString(hash, node.type);
    hash = mixHash32(hash, node.port);
    hash = mixHashString(hash, node.regionCode);
    hash = mixHashString(hash, node.regionLabel);
    hash = mixHash32(hash, node.regionTier);
    hash = mixHashString(hash, node.multiplier === undefined ? '' : node.multiplier.toString());
    hash = mixHashString(hash, node.ispTag === undefined ? '' : node.ispTag);
    hash = mixHash32(hash, node.isNativeTag ? 1 : 0);
    hash = mixHash32(hash, node.delayMs);
    hash = mixHash32(hash, node.alive ? 1 : 0);
  }
  return hash;
}

/** Fingerprint of purity entries, detecting in-place snapshot mutations. */
function purityEntriesFingerprint(entries: Array<NodePurityEntry>): number {
  let hash: number = 2166136261;
  hash = mixHash32(hash, entries.length);
  for (let i = 0; i < entries.length; i++) {
    const entry: NodePurityEntry = entries[i];
    hash = mixHashString(hash, entry.nodeName);
    hash = mixHash32(hash, entry.compositeScore);
  }
  return hash;
}

/** Fingerprint of chained-pool names, detecting in-place array mutations. */
function namesFingerprint(names: Array<string>): number {
  let hash: number = 2166136261;
  hash = mixHash32(hash, names.length);
  for (let i = 0; i < names.length; i++) {
    hash = mixHashString(hash, names[i]);
  }
  return hash;
}

/**
 * Builds the O(1) purity lookup once per rebuild. Duplicate node names keep
 * the last entry; the host emits one entry per node.
 */
export function buildPurityScoreMap(entries: Array<NodePurityEntry>): Map<string, number> {
  const map: Map<string, number> = new Map<string, number>();
  for (let i = 0; i < entries.length; i++) {
    const entry: NodePurityEntry = entries[i];
    map.set(entry.nodeName, entry.compositeScore);
  }
  return map;
}

/** Purity chip value for a node, or -1 when no snapshot exists. */
function purityScoreOf(purityByName: Map<string, number>, nodeName: string): number {
  const score: number | undefined = purityByName.get(nodeName);
  if (score === undefined) {
    return -1;
  }
  return score;
}

/** Composite score key: purity snapshot if present, else inverse delay. */
function sortScoreKey(node: ProxyNode, purityByName: Map<string, number>): number {
  const score: number | undefined = purityByName.get(node.name);
  if (score !== undefined) {
    return score;
  }
  if (node.delayMs > 0) {
    return Math.max(0, 100 - Math.floor(node.delayMs / 10));
  }
  return 0;
}

/** Delay sort key: unmeasured last, timeouts last-but-one. */
function sortDelayKey(node: ProxyNode): number {
  if (node.delayMs < 0) {
    return 999999;
  }
  if (node.delayMs === 0) {
    return 999998;
  }
  return node.delayMs;
}

/**
 * Active-row matcher — re-exported from `NodeListModel` so the view and the
 * unit suite share ONE implementation (the pure helper is directly testable
 * without the ArkUI component graph).
 *
 * P2-17: ChainBuilder allows a node LABEL to contain the ` | ` delimiter, so
 * the plain row name can itself be multi-segment (`🇯🇵AWS-JP10 | ISP-Recommended`).
 * The helper strips the first two `role | airport` fields and compares the
 * FULL remainder (plus exact / ` | `-suffix boundaries), so the live row is
 * highlighted and the `当前` sort hoists it without prefix false positives.
 */
export { isNodeMatchingActive, nodeBadgePrefix } from './NodeListModel';

/**
 * Sorts in place following MainWindow.xaml.cs semantics:
 *   ipure  → purity desc (missing = -1), then name
 *   ipcece → purity desc (missing = -1), then name
 *   current→ current node first, then delay desc
 *   name   → name asc
 *   score  → composite (purity snapshot if present, else inverse delay) desc
 */
function applyNodeSort(rows: Array<ProxyNode>, sortMode: NodeSortMode,
  purityByName: Map<string, number>, activeNodeName: string): void {
  if (sortMode === NodeSortMode.NAME) {
    rows.sort((a: ProxyNode, b: ProxyNode) => compareNodeNames(a.name, b.name));
    return;
  }
  if (sortMode === NodeSortMode.DELAY) {
    rows.sort((a: ProxyNode, b: ProxyNode) => sortDelayKey(a) - sortDelayKey(b));
    return;
  }
  if (sortMode === NodeSortMode.CURRENT) {
    const activeKeys: Array<string> = activeNodeMatchKeys(activeNodeName);
    rows.sort((a: ProxyNode, b: ProxyNode) => {
      const aActive: number = nodeMatchesActiveKeys(a.name, activeKeys) ? 1 : 0;
      const bActive: number = nodeMatchesActiveKeys(b.name, activeKeys) ? 1 : 0;
      if (aActive !== bActive) {
        return bActive - aActive;
      }
      return b.delayMs - a.delayMs;
    });
    return;
  }
  if (sortMode === NodeSortMode.IPURE || sortMode === NodeSortMode.IPCECE) {
    rows.sort((a: ProxyNode, b: ProxyNode) => {
      const diff: number = purityScoreOf(purityByName, b.name)
        - purityScoreOf(purityByName, a.name);
      if (diff !== 0) {
        return diff;
      }
      return compareNodeNames(a.name, b.name);
    });
    return;
  }
  // SCORE: composite (purity snapshot if present, else inverse delay).
  rows.sort((a: ProxyNode, b: ProxyNode) => {
    const diff: number = sortScoreKey(b, purityByName) - sortScoreKey(a, purityByName);
    if (diff !== 0) {
      return diff;
    }
    return compareNodeNames(a.name, b.name);
  });
}

/**
 * Pure, unit-testable filter + sort used by the view and the data source.
 * Builds the purity Map ONCE before sorting (O(N + P + N log N)), applies the
 * WinUI filter predicate (country AND availability AND search containment),
 * then caps the result at `maxCount` (default 5000).
 *
 * Callers that already own a purity lookup (the view rebuilds one per
 * snapshot for its row chips) pass it as `prebuiltPurityByName` so the map is
 * NOT rebuilt a second time per filter/refresh. The result is identical
 * either way — the prebuilt map is only a reuse optimisation.
 */
export function filterAndSortNodes(
  nodes: Array<ProxyNode>,
  purityEntries: Array<NodePurityEntry>,
  countryKey: string,
  searchText: string,
  availableOnly: boolean,
  sortMode: NodeSortMode = NodeSortMode.DELAY,
  activeNodeName: string = '',
  maxCount: number = NODE_LIST_MAX_COUNT,
  prebuiltPurityByName?: Map<string, number>
): Array<ProxyNode> {
  const purityByName: Map<string, number> = prebuiltPurityByName === undefined
    ? buildPurityScoreMap(purityEntries) : prebuiltPurityByName;
  const result: Array<ProxyNode> = [];
  for (let i = 0; i < nodes.length; i++) {
    const node: ProxyNode = nodes[i];
    // Shared predicate: effective region code (never ''), alias-aware search
    // (LAX / 东京 / 狮城), and 3-state availability (only delayMs > 0).
    if (!nodeMatchesListFilter(node, countryKey, searchText, availableOnly)) {
      continue;
    }
    result.push(node);
  }
  applyNodeSort(result, sortMode, purityByName, activeNodeName);
  if (maxCount >= 0 && result.length > maxCount) {
    return result.slice(0, maxCount);
  }
  return result;
}

/** Limit the published window independently of the full filtered result set. */
export function sliceVisibleWindow(all: Array<ProxyNode>, count: number): Array<ProxyNode> {
  if (count <= 0 || all.length === 0) {
    return [];
  }
  return all.slice(0, count);
}

/** Stable model references let @ObjectLink handle value-only updates. */
export class NodeExplorerDataSource implements IDataSource {
  private data: Array<NodeExplorerRowModel> = [];
  private listeners: Array<DataChangeListener> = [];

  totalCount(): number {
    return this.data.length;
  }

  getData(index: number): NodeExplorerRowModel {
    if (this.data.length === 0) {
      return new NodeExplorerRowModel();
    }
    let safeIndex: number = Number.isFinite(index) ? Math.floor(index) : 0;
    if (safeIndex < 0) {
      safeIndex = 0;
    } else if (safeIndex >= this.data.length) {
      safeIndex = this.data.length - 1;
    }
    return this.data[safeIndex];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const index: number = this.listeners.indexOf(listener);
    if (index >= 0) {
      this.listeners.splice(index, 1);
    }
  }

  snapshot(): Array<NodeExplorerRowModel> {
    return this.data;
  }

  replaceAll(next: Array<NodeExplorerRowModel>): void {
    const before: number = this.data.length;
    const shared: number = Math.min(next.length, before);
    let prefix: number = 0;
    while (prefix < shared && this.data[prefix] === next[prefix]) { prefix++; }
    if (prefix === shared && next.length === before) { return; }
    this.data = next.slice();
    for (const listener of this.listeners.slice()) {
      if (prefix === shared && next.length === before + 1) {
        listener.onDataAdd(before);
      } else if (prefix === shared && next.length === before - 1) {
        listener.onDataDelete(shared);
      } else {
        listener.onDataReloaded();
      }
    }
  }
}

export function nodePoolSummary(nodes: Array<ProxyNode>, names: Array<string>, chained: boolean): string {
  const members: Set<string> = new Set<string>();
  if (chained) {
    for (const name of names) { members.add(name); }
  }
  let available: number = 0;
  for (const node of nodes) {
    if (Number.isFinite(node.delayMs) && node.delayMs > 0 && (members.size === 0 || members.has(node.name))) {
      available++;
    }
  }
  if (members.size > 0) { return '池内 ' + members.size + ' · 可用 ' + available; }
  return available > 0 ? '已测可用 ' + available : '暂无可用测速结果';
}

@Component
export struct NodeExplorerView {
  // ---- data ---------------------------------------------------------------
  // Data updates preserve the current paginated window; only filter changes
  // reset it (a live delay refresh must never yank the user back to row 40).
  // All three feed ONE rebuild: a host publish that flips them together must
  // coalesce into one deferred rebuild, not up to three synchronous passes.
  @Prop @Watch('scheduleNodesRebuild') nodes: Array<ProxyNode> = [];
  @Prop @Watch('scheduleDataRebuild') activeNodeName: string = '';
  @Prop @Watch('schedulePurityRebuild') purityEntries: Array<NodePurityEntry> = [];
  /** Name of the node whose single-node probe is in flight ('' = none). */
  @Prop @Watch('scheduleDataRebuild') pingingNodeName: string = '';
  /**
   * Live chained-pool membership (exact node names). When non-empty and
   * `isChainedMode` is true, eligible rows get a `链式池` badge and the rest
   * a subtle `池外` marker. Optional — existing hosts compile unchanged.
   */
  @Prop @Watch('scheduleChainedEligibleRebuild') chainedEligibleNames: Array<string> = [];
  @Prop @Watch('scheduleDataRebuild') isChainedMode: boolean = false;
  /**
   * Resolved landing exit name (chained mode only). Shown beside the mode
   * badge so `落地出口` is always visible; ignored in standard mode.
   */
  @Prop landingDisplayName: string = '';
  /** True while a batch speed test runs (gates the recovery CTA label). */
  @Prop @Watch('scheduleDataRebuild') batchTesting: boolean = false;
  /** True while the host-owned vertical node Scroll is moving. */
  @Prop @Watch('onScrollActiveChanged') scrollActive: boolean = false;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  @StorageProp(APP_FOREGROUND_KEY) @Watch('onAppForegroundChanged')
  private appForeground: boolean = true;

  // ---- callbacks ----------------------------------------------------------
  onSelectNode: (nodeName: string) => void = () => {};
  onPingNode: (nodeName: string) => void = () => {};
  /**
   * Empty-state recovery: one tap asks the host to re-run the screening /
   * batch speed test. Optional no-op default keeps hosts compiling unchanged.
   */
  onRequestAutoScreen: () => void = () => {};

  // ---- filter state -------------------------------------------------------
  @State searchText: string = '';
  @State @Watch('onFilterChanged') debouncedSearch: string = '';
  @State @Watch('onFilterChanged') countryKey: string = 'all';
  @State private expanded: boolean = false;
  @State @Watch('onFilterChanged') availableOnly: boolean = false;
  /** Row count after filtering, mirrored from the data source for the empty state. */
  private summaryNodes: Array<ProxyNode> | null = null;
  private summaryMembers: Array<string> | null = null;
  private summaryChained: boolean = false;
  private summaryValue: string = '';
  @State resultCount: number = 0;
  @State private dataReady: boolean = false;
  /** Number of primary rows currently rendered (grows by NODE_PAGE_STEP). */
  @State visibleCount: number = NODE_PAGE_INITIAL;
  @State private visibleRowsState: Array<NodeExplorerRowModel> = [];
  @State private visibleTimedOutRowsState: Array<NodeExplorerRowModel> = [];
  private duplicateNames: Set<string> = new Set<string>();
  private locatePending: boolean = false;
  private primaryRowsAll: Array<ProxyNode> = [];
  @State timedOutRows: Array<ProxyNode> = [];

  /** Timed-out drawer expanded? Collapsed by default = calm, short list. */
  @State showTimedOut: boolean = false;
  /** Rendered timed-out window while expanded (bounded for 50+ timeouts). */
  @State timedOutVisibleCount: number = NODE_PAGE_INITIAL;
  /** Region pills with LIVE counts, rebuilt with every filter change. */
  @State bucketRows: Array<CountryBucket> = [];

  /**
   * Optimistic node selection. Tapping a row paints its green frame + bold ink
   * on the VERY NEXT FRAME (0ms perceived latency) instead of waiting for the
   * host echo; a 2s safety timer retires it if the host rejects/ignores.
   */
  @State private pendingActiveName: string = '';
  /** Safety timeout that retires the optimistic selection (ms handle). */
  private pendingActiveTimer: number = -1;

  /** O(1) purity lookup for row chips, rebuilt alongside the row snapshot. */
  private purityByName: Map<string, number> = new Map<string, number>();
  /** Last purityEntries array the lookup was built from (identity reuse). */
  private purityEntriesSource: Array<NodePurityEntry> | null = null;
  /** Content fingerprint of the purity snapshot (detects in-place edits). */
  private purityEntriesFingerprintValue: number = -1;
  /** O(1) chained-pool membership for row keys / badges. */
  private chainedEligibleSet: Set<string> = new Set<string>();
  private chainedEligibleSource: Array<string> | null = null;
  /** Content fingerprint of the chained-pool name list (in-place edits). */
  private chainedEligibleFingerprint: number = -1;
  private searchDebounceTimer: number = -1;
  private rebuildTimer: number = -1;
  /** True while a coalesced rebuild timer is pending. */
  private rebuildScheduled: boolean = false;
  /** True when the queued rebuild was triggered by a filter change. */
  private pendingWindowReset: boolean = false;
  /** Monotonic lifecycle epoch guarding timers / microtasks / animations. */
  private lifecycleEpoch: number = 0;
  /** True after unmount — queued microtasks / timers must not mutate state. */
  private disposed: boolean = false;
  /**
   * Bounded effective-region memo for the bucket tally. Keys are
   * `name + NUL + server` (deterministic), so entries are only dropped for
   * memory hygiene when the pool changes shape or the cap is reached.
   */
  private regionMemo: Map<string, string> = new Map<string, string>();
  private regionMemoPoolSize: number = -1;
  private regionMemoLeadKey: string = '';
  /** Trimmed ` | ` segments of the active node label, split ONCE per change. */
  private activeSegments: Array<string> = [];
  private activeSegmentsSource: string = '';
  /** Cached rebuild inputs so no-op watch bursts never re-filter/re-sort. */
  private cachedNodesSource: Array<ProxyNode> | null = null;
  private cachedNodesLength: number = -1;
  private cachedNodesFingerprint: number = -1;
  private nodesFingerprintDirty: boolean = true;
  private purityFingerprintDirty: boolean = true;
  private chainedFingerprintDirty: boolean = true;
  private cachedFilterKey: string = '';
  /** Row-key snapshot of the last published windows (element-wise equality). */
  private visibleRowsKeys: Array<string> = [];
  /** Stable row-model identities, separate from live visual/status keys. */
  private visibleRowsIdentityKeys: Array<string> = [];
  private rowModels: Map<string, NodeExplorerRowModel> = new Map<string, NodeExplorerRowModel>();
  private visibleTimedOutRowsKeys: Array<string> = [];
  private visibleTimedOutRowsIdentityKeys: Array<string> = [];
  /** Live node changes wait for scroll idle before changing order/filtering. */
  private pendingStructuralRebuild: boolean = false;
  private scrollBooster: DisplaySync120HzBooster = new DisplaySync120HzBooster();

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch++;
    this.rebuildScheduled = false;
    this.pendingWindowReset = false;
    this.pendingStructuralRebuild = false;
    if (this.scrollBooster.isDisposed()) {
      this.scrollBooster = new DisplaySync120HzBooster();
    }
    this.nodesFingerprintDirty = true;
    this.purityFingerprintDirty = true;
    this.chainedFingerprintDirty = true;
    this.dataReady = false;
    this.scheduleRebuild(true);
  }

  aboutToDisappear(): void {
    this.scrollBooster.dispose();
    this.disposed = true;
    this.lifecycleEpoch++;
    this.rebuildScheduled = false;
    this.clearRebuildTimer();
    this.pendingWindowReset = false;
    this.pendingStructuralRebuild = false;
    this.clearSearchDebounce();
    this.clearPendingActiveTimer();
    this.releaseCaches();
  }

  /** Deterministically drops every cache/map owned by the view. */
  private releaseCaches(): void {
    this.rowModels.clear();
    this.duplicateNames = new Set<string>();
    this.locatePending = false;
    this.timedOutRows = [];
    this.dataReady = false;
    this.visibleRowsState = [];
    this.visibleTimedOutRowsState = [];
    this.pendingActiveName = '';
    this.purityByName.clear();
    this.purityEntriesSource = null;
    this.purityEntriesFingerprintValue = -1;
    this.chainedEligibleSet.clear();
    this.chainedEligibleSource = null;
    this.chainedEligibleFingerprint = -1;
    this.regionMemo.clear();
    this.regionMemoPoolSize = -1;
    this.regionMemoLeadKey = '';
    this.activeSegments = [];
    this.activeSegmentsSource = '';
    this.primaryRowsAll = [];
    this.cachedNodesSource = null;
    this.cachedNodesLength = -1;
    this.cachedNodesFingerprint = -1;
    this.cachedFilterKey = '';
    this.visibleRowsKeys = [];
    this.visibleRowsIdentityKeys = [];
    this.visibleTimedOutRowsKeys = [];
    this.visibleTimedOutRowsIdentityKeys = [];
  }

  private clearSearchDebounce(): void {
    if (this.searchDebounceTimer !== -1) {
      clearTimeout(this.searchDebounceTimer);
      this.searchDebounceTimer = -1;
    }
  }

  private clearRebuildTimer(): void {
    if (this.rebuildTimer !== -1) {
      clearTimeout(this.rebuildTimer);
      this.rebuildTimer = -1;
    }
  }

  private scheduleSearchDebounce(value: string): void {
    this.clearSearchDebounce();
    if (this.disposed) {
      return;
    }
    const epoch: number = this.lifecycleEpoch;
    this.searchDebounceTimer = setTimeout(() => {
      if (this.disposed || epoch !== this.lifecycleEpoch) {
        return;
      }
      this.searchDebounceTimer = -1;
      if (this.debouncedSearch !== value) {
        this.debouncedSearch = value;
      }
    }, SEARCH_DEBOUNCE_MS);
  }

  /** Filter/search/sort changed → rebuild and restart from the first page. */
  private onFilterChanged(): void {
    this.scheduleRebuild(true);
  }

  /**
   * Node data / active node / purity snapshot changed → rebuild but KEEP the
   * user's expanded window (clamped only when the result set shrank below
   * it), so live delay refreshes never collapse the list under the finger.
   *
   * Coalesced through ONE deferred task: a single host publish typically flips
   * `nodes`, `activeNodeName` and `purityEntries` together, and @Watch runs
   * per prop — queueing the rebuild collapses that burst into one pass
   * instead of up to three. Filter changes share the same queue so a burst
   * touching both propagates exactly once.
   */
  private scheduleDataRebuild(): void {
    this.scheduleRebuild(false);
  }

  private scheduleNodesRebuild(): void {
    this.nodesFingerprintDirty = true;
    this.scheduleDataRebuild();
  }

  private schedulePurityRebuild(): void {
    this.purityFingerprintDirty = true;
    this.scheduleDataRebuild();
  }

  private scheduleChainedEligibleRebuild(): void {
    this.chainedFingerprintDirty = true;
    this.scheduleDataRebuild();
  }

  private onAppForegroundChanged(): void {
    if (!shouldAllowScrollBoost(this.appForeground, 1)) {
      this.scrollBooster.stop();
    }
  }

  /** Drain one deferred structural pass when the host Scroll becomes idle. */
  private onScrollActiveChanged(): void {
    if (this.disposed || this.scrollActive || !this.pendingStructuralRebuild) {
      return;
    }
    this.pendingStructuralRebuild = false;
    this.scheduleRebuild(false);
  }

  private scheduleRebuild(resetWindow: boolean): void {
    if (this.disposed) {
      return;
    }
    if (resetWindow) {
      this.pendingWindowReset = true;
    }

    if (this.rebuildScheduled) {
      return;
    }
    this.rebuildScheduled = true;
    const epoch: number = this.lifecycleEpoch;
    this.rebuildTimer = setTimeout((): void => {
      if (this.disposed || epoch !== this.lifecycleEpoch) {
        return;
      }
      this.rebuildTimer = -1;
      this.rebuildScheduled = false;
      const reset: boolean = this.pendingWindowReset;
      this.pendingWindowReset = false;
      this.rebuildDataSource(reset);
    }, NODE_REBUILD_DEBOUNCE_MS);
  }

  /**
   * Single rebuild path: filters + sorts OFF the scroll frame, swaps the
   * data source snapshot, refreshes the purity chip lookup and either resets
   * or preserves the paginated window. Inputs are cached so a redundant
   * watch firing skips the O(N log N) pass, while an in-place delay/alive
   * mutation to filter or visible metadata is still detected by the content
   * fingerprint.
   */
  private rebuildDataSource(resetWindow: boolean): void {
    if (this.disposed) {
      return;
    }

    if (this.cachedNodesSource !== null && (this.batchTesting || this.pingingNodeName.length > 0)) {
      this.refreshActiveSegments();
      this.refreshPurityLookup();
      this.refreshChainedEligibleSet();
      this.patchVisibleRowModelsFromLatest();
      this.pendingStructuralRebuild = true;
      this.pendingWindowReset = this.pendingWindowReset || resetWindow;
      return;
    }

    // Host echo lands first: retire an optimistic selection it has confirmed.
    this.reconcilePendingActive();
    // Cache the active-name split once for this rebuild so isRowActive (up to
    // 6 calls per row) never re-splits the composite `|` label.
    this.refreshActiveSegments();
    this.refreshRegionMemoForPool();
    // Build the purity lookup ONCE per purity snapshot (and refresh it when
    // the entries are mutated in place) for both sort and row chips.
    this.refreshPurityLookup();
    this.refreshChainedEligibleSet();
    const filterKey: string = this.rebuildFilterKey();
    const sameNodesReference: boolean = this.cachedNodesSource === this.nodes;
    let nodesFingerprint: number = this.cachedNodesFingerprint;
    let nodesChanged: boolean = !sameNodesReference
      || this.cachedNodesLength !== this.nodes.length;
    if (!sameNodesReference || this.nodesFingerprintDirty) {
      nodesFingerprint = nodeDelayAliveFingerprint(this.nodes);
      nodesChanged = nodesChanged || this.cachedNodesFingerprint !== nodesFingerprint;
    }
    const filterChanged: boolean = this.cachedFilterKey !== filterKey;
    if (nodesChanged || filterChanged) {
      if (this.scrollActive && !resetWindow) {
        // Keep row order and the ForEach array stable under the user's finger.
        // Only the already-mounted @Observed rows receive fresh status/latency
        // fields; the filter/sort pass drains once the host Scroll is idle.
        this.patchVisibleRowModelsFromLatest();
        this.pendingStructuralRebuild = true;
        return;
      }
      this.pendingStructuralRebuild = false;
      if (nodesChanged) {
        const seen: Set<string> = new Set<string>();
        this.duplicateNames.clear();
        for (const node of this.nodes) {
          if (seen.has(node.name)) { this.duplicateNames.add(node.name); }
          seen.add(node.name);
        }
      }
      this.cachedNodesSource = this.nodes;
      this.cachedNodesLength = this.nodes.length;
      this.cachedNodesFingerprint = nodesFingerprint;
      this.cachedFilterKey = filterKey;
      const rows: Array<ProxyNode> = filterAndSortNodes(this.nodes, this.purityEntries,
        this.countryKey, this.debouncedSearch, this.availableOnly, NodeSortMode.DELAY,
        this.activeNodeName, NODE_LIST_MAX_COUNT, this.purityByName);
      const partition: NodeRowPartition = partitionNodeRows(rows, this.availableOnly);
      this.primaryRowsAll = partition.primaryRows;
      if (!this.nodeArraysEqual(this.timedOutRows, partition.timedOutRows)) {
        this.timedOutRows = partition.timedOutRows;
      }
      if (this.resultCount !== partition.primaryRows.length) {
        this.resultCount = partition.primaryRows.length;
      }
      this.rebuildBuckets();
      if (resetWindow) {
        if (this.visibleCount !== NODE_PAGE_INITIAL) {
          this.visibleCount = NODE_PAGE_INITIAL;
        }
        if (this.timedOutVisibleCount !== NODE_PAGE_INITIAL) {
          this.timedOutVisibleCount = NODE_PAGE_INITIAL;
        }
      } else {
        if (this.visibleCount > partition.primaryRows.length) {
          // Keep at least one page so a later data arrival still renders rows.
          const nextVisible: number = Math.max(NODE_PAGE_INITIAL, partition.primaryRows.length);
          if (this.visibleCount !== nextVisible) {
            this.visibleCount = nextVisible;
          }
        }
        if (this.timedOutVisibleCount > partition.timedOutRows.length) {
          const nextTimedOut: number = Math.max(NODE_PAGE_INITIAL, partition.timedOutRows.length);
          if (this.timedOutVisibleCount !== nextTimedOut) {
            this.timedOutVisibleCount = nextTimedOut;
          }
        }
      }
    } else if (resetWindow) {
      if (this.visibleCount !== NODE_PAGE_INITIAL) {
        this.visibleCount = NODE_PAGE_INITIAL;
      }
      if (this.timedOutVisibleCount !== NODE_PAGE_INITIAL) {
        this.timedOutVisibleCount = NODE_PAGE_INITIAL;
      }
    }
    this.nodesFingerprintDirty = false;
    this.publishVisibleWindows();
    this.dataReady = true;
    if (this.locatePending) { this.revealActiveRow(); }
  }


  private rebuildFilterKey(): string {
    return this.countryKey + FILTER_KEY_SEP + this.debouncedSearch + FILTER_KEY_SEP
      + (this.availableOnly ? '1' : '0');
  }

  /** Element-wise node array comparison used to skip no-op state writes. */
  private nodeArraysEqual(a: Array<ProxyNode>, b: Array<ProxyNode>): boolean {
    if (a.length !== b.length) {
      return false;
    }
    for (let i = 0; i < a.length; i++) {
      const left: ProxyNode = a[i];
      const right: ProxyNode = b[i];
      if (left.name !== right.name || left.delayMs !== right.delayMs
        || left.alive !== right.alive || left.airport !== right.airport || left.type !== right.type
        || left.server !== right.server || left.port !== right.port
        || left.regionCode !== right.regionCode || left.regionLabel !== right.regionLabel
        || left.regionTier !== right.regionTier || left.multiplier !== right.multiplier
        || left.ispTag !== right.ispTag || left.isNativeTag !== right.isNativeTag) {
        return false;
      }
    }
    return true;
  }

  /** Update only changed windows. A latency change can also move a row between lists. */
  private publishVisibleWindows(): void {
    const nextPrimary: Array<ProxyNode> = sliceVisibleWindow(this.primaryRowsAll, this.visibleCount);
    const nextPrimaryIdentities: Array<string> = this.windowRowIdentities(nextPrimary, false);
    const nextPrimaryKeys: Array<string> = this.windowRowKeys(nextPrimary, '', nextPrimaryIdentities);
    const nextPrimaryIdentityKeys: Array<string> = this.windowModelKeys('', nextPrimaryIdentities);
    let structuralChanged: boolean = false;
    this.visibleRowsKeys = nextPrimaryKeys;
    if (!this.windowKeysEqual(this.visibleRowsIdentityKeys, nextPrimaryIdentityKeys)) {
      structuralChanged = true;
      this.visibleRowsIdentityKeys = nextPrimaryIdentityKeys;
      this.visibleRowsKeys = nextPrimaryKeys;
      this.visibleRowsState = this.updateRowModels(nextPrimary, nextPrimaryIdentities);
    } else {
      this.patchRowModelsInPlace(this.visibleRowsState, nextPrimary, nextPrimaryIdentities);
    }
    const nextTimedOut: Array<ProxyNode> = sliceVisibleWindow(this.timedOutRows,
      this.timedOutVisibleCount);
    const nextTimedOutIdentities: Array<string> = this.windowRowIdentities(nextTimedOut, true);
    const nextTimedOutKeys: Array<string> = this.windowRowKeys(nextTimedOut, 't_', nextTimedOutIdentities);
    const nextTimedOutIdentityKeys: Array<string> = this.windowModelKeys('t_', nextTimedOutIdentities);
    this.visibleTimedOutRowsKeys = nextTimedOutKeys;
    if (!this.windowKeysEqual(this.visibleTimedOutRowsIdentityKeys, nextTimedOutIdentityKeys)) {
      structuralChanged = true;
      this.visibleTimedOutRowsIdentityKeys = nextTimedOutIdentityKeys;
      this.visibleTimedOutRowsKeys = nextTimedOutKeys;
      this.visibleTimedOutRowsState = this.updateRowModels(nextTimedOut, nextTimedOutIdentities);
    } else {
      this.patchRowModelsInPlace(this.visibleTimedOutRowsState, nextTimedOut, nextTimedOutIdentities);
    }
    if (!structuralChanged) { return; }
    const retained: Set<string> = new Set<string>();
    const visibleRows: Array<NodeExplorerRowModel> = this.visibleRowsState;
    const visibleTimedOutRows: Array<NodeExplorerRowModel> = this.visibleTimedOutRowsState;
    for (const row of visibleRows) { retained.add(row.nodeName); }
    for (const row of visibleTimedOutRows) { retained.add(row.nodeName); }
    this.rowModels.forEach((_model: NodeExplorerRowModel, name: string): void => {
      if (!retained.has(name)) { this.rowModels.delete(name); }
    });
  }

  /** Patch the mounted windows without assigning a new @State array. */
  private patchRowModelsInPlace(models: Array<NodeExplorerRowModel>,
    rows: Array<ProxyNode>, identities: Array<string>): void {
    const count: number = Math.min(models.length, rows.length, identities.length);
    for (let i = 0; i < count; i++) {
      this.updateRowModel(models[i], rows[i], models[i].nodeName);
    }
  }

  /**
   * During a vertical fling, refresh only mounted row objects from the newest
   * node snapshot. The old filtered/sorted windows remain the stable order;
   * the deferred pass rebuilds them after scroll stop.
   */
  private patchVisibleRowModelsFromLatest(): void {
    const latestByName: Map<string, Array<ProxyNode>> = new Map<string, Array<ProxyNode>>();
    for (const node of this.nodes) {
      let matching: Array<ProxyNode> | undefined = latestByName.get(node.name);
      if (matching === undefined) {
        matching = [];
        latestByName.set(node.name, matching);
      }
      matching.push(node);
    }
    this.patchVisibleRowModelWindow(this.visibleRowsState, this.primaryRowsAll,
      this.visibleCount, latestByName);
    this.patchVisibleRowModelWindow(this.visibleTimedOutRowsState, this.timedOutRows,
      this.timedOutVisibleCount, latestByName);
  }

  private patchVisibleRowModelWindow(models: Array<NodeExplorerRowModel>,
    rows: Array<ProxyNode>, visibleCount: number,
    latestByName: Map<string, Array<ProxyNode>>): void {
    const visibleRows: Array<ProxyNode> = sliceVisibleWindow(rows, visibleCount);
    const occurrences: Map<string, number> = new Map<string, number>();
    const count: number = Math.min(models.length, visibleRows.length);
    for (let i = 0; i < count; i++) {
      const previous: ProxyNode = visibleRows[i];
      const ordinal: number = occurrences.get(previous.name) ?? 0;
      occurrences.set(previous.name, ordinal + 1);
      const matching: Array<ProxyNode> | undefined = latestByName.get(previous.name);
      if (matching === undefined || matching.length === 0) {
        continue;
      }
      const latest: ProxyNode = matching[Math.min(ordinal, matching.length - 1)];
      this.updateRowModel(models[i], latest, models[i].nodeName);
    }
  }

  private updateRowModel(model: NodeExplorerRowModel, node: ProxyNode, key: string): void {
    const visual: NodeRowVisual = this.rowVisualFor(node);
    if (model.nodeName !== key) { model.nodeName = key; }
    if (model.sourceName !== node.name) { model.sourceName = node.name; }
    if (model.delayMs !== node.delayMs) { model.delayMs = node.delayMs; }
    const pinging: boolean = this.pingingNodeName === node.name;
    if (model.pinging !== pinging) { model.pinging = pinging; }
    if (model.flagPrefix !== visual.flagPrefix) { model.flagPrefix = visual.flagPrefix; }
    if (model.badgeText !== visual.badge.text) { model.badgeText = visual.badge.text; }
    if (model.badgePill !== visual.badge.pill) { model.badgePill = visual.badge.pill; }
    if (model.displayName !== visual.displayName) { model.displayName = visual.displayName; }
    if (model.subTag !== visual.subTag) { model.subTag = visual.subTag; }
    if (model.delayText !== visual.delayText) { model.delayText = visual.delayText; }
    if (model.active !== visual.active) { model.active = visual.active; }
    if (model.purity !== visual.purity) { model.purity = visual.purity; }
    if (model.showPoolBadges !== visual.showPoolBadges) { model.showPoolBadges = visual.showPoolBadges; }
    if (model.eligible !== visual.eligible) { model.eligible = visual.eligible; }
  }

  private updateRowModels(rows: Array<ProxyNode>, identities: Array<string>): Array<NodeExplorerRowModel> {
    const occurrences: Map<string, number> = new Map<string, number>();
    const out: Array<NodeExplorerRowModel> = [];
    for (let i = 0; i < rows.length; i++) {
      const node: ProxyNode = rows[i];
      const base: string = identities[i];
      const ordinal: number = occurrences.get(base) ?? 0;
      occurrences.set(base, ordinal + 1);
      const key: string = ordinal === 0 ? base : '$#' + ordinal.toString() + ':' + base;
      let model: NodeExplorerRowModel | undefined = this.rowModels.get(key);
      if (model === undefined) {
        model = new NodeExplorerRowModel();
        this.rowModels.set(key, model);
      }
      this.updateRowModel(model, node, key);
      out.push(model);
    }
    return out;
  }

  private windowRowIdentities(rows: Array<ProxyNode>, timedOut: boolean): Array<string> {
    const identities: Array<string> = [];
    for (let i = 0; i < rows.length; i++) {
      identities.push(NodeExplorerRowModel.identity(rows[i], this.duplicateNames, timedOut));
    }
    return identities;
  }

  private windowRowKeys(rows: Array<ProxyNode>, prefix: string, identities: Array<string>): Array<string> {
    const keys: Array<string> = [];
    for (let i = 0; i < rows.length; i++) {
      const node: ProxyNode = rows[i];
      const identity: string = identities[i];
      keys.push(prefix + buildNodeRowSnapshotKey(identity, node.delayMs, node.alive,
        this.isRowActive(node.name), this.pingingNodeName === node.name,
        this.purityFor(node.name), this.poolMarkFor(node.name), node.regionCode, node.type,
        node.multiplier === undefined ? 0 : node.multiplier,
        node.ispTag === undefined ? '' : node.ispTag, node.isNativeTag));
    }
    return keys;
  }

  private windowKeysEqual(a: Array<string>, b: Array<string>): boolean {
    if (a.length !== b.length) {
      return false;
    }
    for (let i = 0; i < a.length; i++) {
      if (a[i] !== b[i]) {
        return false;
      }
    }
    return true;
  }

  private windowModelKeys(prefix: string, identities: Array<string>): Array<string> {
    const keys: Array<string> = [];
    const occurrences: Map<string, number> = new Map<string, number>();
    for (const identity of identities) {
      const ordinal: number = occurrences.get(identity) ?? 0;
      occurrences.set(identity, ordinal + 1);
      const key: string = ordinal === 0 ? identity : '$#' + ordinal.toString() + ':' + identity;
      keys.push(prefix + key);
    }
    return keys;
  }

  /** Safe lookup for a tally that is always seeded but typed optional. */
  private bucketCount(counts: Map<string, number>, key: string): number {
    const value: number | undefined = counts.get(key);
    return value === undefined ? 0 : value;
  }

  /**
   * Rebuilds the region pills with LIVE counts from ONE O(N) scan. Counts
   * honour the current search + 仅看可用 state but ignore the selected country
   * (so every pill shows what tapping it would yield). 英国 / 德国 appear only
   * when > 0.
   */
  private rebuildBuckets(): void {
    const counts: Map<string, number> = computeBucketCountsSinglePass(
      this.nodes, this.debouncedSearch, this.availableOnly, this.regionMemo);
    const buckets: Array<CountryBucket> = [];
    buckets.push(new CountryBucket('all', '全部', '', this.bucketCount(counts, 'all')));
    buckets.push(new CountryBucket('HK', '香港', 'HK', this.bucketCount(counts, 'HK')));
    buckets.push(new CountryBucket('TW', '台湾', 'TW', this.bucketCount(counts, 'TW')));
    buckets.push(new CountryBucket('JP', '日本', 'JP', this.bucketCount(counts, 'JP')));
    buckets.push(new CountryBucket('SG', '新加坡', 'SG', this.bucketCount(counts, 'SG')));
    buckets.push(new CountryBucket('KR', '韩国', 'KR', this.bucketCount(counts, 'KR')));
    buckets.push(new CountryBucket('US', '美国', 'US', this.bucketCount(counts, 'US')));
    const gbCount: number = this.bucketCount(counts, 'GB');
    if (gbCount > 0 || this.countryKey === 'GB') {
      buckets.push(new CountryBucket('GB', '英国', 'GB', gbCount));
    }
    const deCount: number = this.bucketCount(counts, 'DE');
    if (deCount > 0 || this.countryKey === 'DE') {
      buckets.push(new CountryBucket('DE', '德国', 'DE', deCount));
    }
    buckets.push(new CountryBucket('other', '其他', '', this.bucketCount(counts, 'other')));
    // Skip the @State write when every pill key/count is unchanged: a live
    // delay refresh that does not move any bucket must not repaint the strip.
    if (!this.bucketsEqual(this.bucketRows, buckets)) {
      this.bucketRows = buckets;
    }
  }

  /** True when two bucket arrays would render identical pills. */
  private bucketsEqual(a: Array<CountryBucket>, b: Array<CountryBucket>): boolean {
    if (a.length !== b.length) {
      return false;
    }
    for (let i = 0; i < a.length; i++) {
      if (a[i].key !== b[i].key || a[i].label !== b[i].label
        || a[i].matchCode !== b[i].matchCode || a[i].count !== b[i].count) {
        return false;
      }
    }
    return true;
  }

  private locateActive(): void {
    this.locatePending = true;
    this.showAllNodes();
    this.scheduleRebuild(true);
  }

  private revealActiveRow(): void {
    this.locatePending = false;
    const active: string = this.activeNodeName;
    const keys: Array<string> = activeNodeMatchKeys(active);
    let index: number = this.primaryRowsAll.findIndex((node: ProxyNode) => nodeMatchesActiveKeys(node.name, keys));
    const timedOut: boolean = index < 0;
    if (timedOut) {
      index = this.timedOutRows.findIndex((node: ProxyNode) => nodeMatchesActiveKeys(node.name, keys));
      if (index < 0) { return; }
      this.showTimedOut = true;
      this.timedOutVisibleCount = Math.max(this.timedOutVisibleCount, index + 1);
    } else {
      this.visibleCount = Math.max(this.visibleCount, index + 1);
    }
    this.publishVisibleWindows();
    const epoch: number = this.lifecycleEpoch;
    const visibleRows: Array<NodeExplorerRowModel> = timedOut
      ? this.visibleTimedOutRowsState : this.visibleRowsState;
    if (index >= visibleRows.length || !isNodeMatchingActive(visibleRows[index].sourceName, active)) {
      return;
    }
  }

  /** Grows the rendered window by NODE_PAGE_STEP rows (capped at resultCount). */
  private expandVisibleRows(): void {
    const next: number = this.visibleCount + NODE_PAGE_STEP;
    const nextCount: number = next > this.resultCount ? this.resultCount : next;
    if (nextCount === this.visibleCount) {
      return;
    }
    this.animateGuarded(DROPDOWN_ANIM_MS, (): void => {
      this.visibleCount = nextCount;
      this.publishVisibleWindows();
    });
  }

  /** Grows the expanded timed-out drawer window (bounded like the main list). */
  private expandTimedOutRows(): void {
    const next: number = this.timedOutVisibleCount + NODE_PAGE_STEP;
    const nextCount: number = next > this.timedOutRows.length
      ? this.timedOutRows.length : next;
    if (nextCount === this.timedOutVisibleCount) {
      return;
    }
    this.animateGuarded(DROPDOWN_ANIM_MS, (): void => {
      this.timedOutVisibleCount = nextCount;
      this.publishVisibleWindows();
    });
  }

  /** Purity chip value for a node, or -1 when no snapshot exists. */
  private purityFor(nodeName: string): number {
    return purityScoreOf(this.purityByName, nodeName);
  }

  /** Rebuilds the cached purity lookup when the snapshot changes (incl. in place). */
  private refreshPurityLookup(): void {
    const sameReference: boolean = this.purityEntriesSource === this.purityEntries;
    if (sameReference && !this.purityFingerprintDirty) {
      return;
    }
    const fingerprint: number = purityEntriesFingerprint(this.purityEntries);
    if (sameReference
      && this.purityEntriesFingerprintValue === fingerprint) {
      this.purityFingerprintDirty = false;
      return;
    }
    this.purityEntriesSource = this.purityEntries;
    this.purityEntriesFingerprintValue = fingerprint;
    this.purityByName = buildPurityScoreMap(this.purityEntries);
    this.purityFingerprintDirty = false;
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

  private clearPendingActiveTimer(): void {
    if (this.pendingActiveTimer !== -1) {
      clearTimeout(this.pendingActiveTimer);
      this.pendingActiveTimer = -1;
    }
  }

  /**
   * Host echo confirmed the optimistic pick → drop the local copy (the real
   * `activeNodeName` now paints the same row). A mismatch is left to the 2s
   * safety timer so a slow publish never flickers the selection off.
   */
  private reconcilePendingActive(): void {
    if (this.pendingActiveName.length === 0) {
      return;
    }
    if (!isNodeMatchingActive(this.pendingActiveName, this.activeNodeName)) {
      return;
    }
    this.clearPendingActiveTimer();
    this.pendingActiveName = '';
  }

  /**
   * Split the active node label into its exact-match keys ONCE per active-name
   * change. `isRowActive` is consulted up to 6× per row, so re-deriving the
   * composite `|` variants per call was pure waste.
   *
   * P2-17: a node LABEL may itself contain ` | `, so the cached key set
   * includes the FULL `role | airport | <fullLabel>` remainder and every
   * ` | `-boundary suffix — never a bare single-segment split — otherwise a
   * row named `🇯🇵AWS-JP10 | ISP-Recommended` (two segments) never matches.
   */
  private refreshActiveSegments(): void {
    if (this.activeSegmentsSource === this.activeNodeName) {
      return;
    }
    this.activeSegmentsSource = this.activeNodeName;
    this.activeSegments = activeNodeMatchKeys(this.activeNodeName);
  }

  /**
   * Drop the region memo when the pool snapshot changes shape (or the cap is
   * hit). Keys are deterministic, so this is bounded-memory hygiene only — a
   * stale entry can never change a count.
   */
  private refreshRegionMemoForPool(): void {
    const size: number = this.nodes.length;
    const lead: string = size === 0
      ? '' : this.nodes[0].name + ':' + this.nodes[size - 1].name;
    if (size !== this.regionMemoPoolSize || lead !== this.regionMemoLeadKey
      || this.regionMemo.size >= NODE_REGION_MEMO_CAP) {
      this.regionMemo.clear();
      this.regionMemoPoolSize = size;
      this.regionMemoLeadKey = lead;
    }
  }

  /**
   * Row tap: paint the optimistic selection FIRST (tap frame), arm the safety
   * revert, then ask the host to switch.
   */
  private selectNode(nodeName: string): void {
    const trimmed: string = nodeName.trim();
    if (!this.isRowActive(trimmed)) {
      if (this.pendingActiveName !== trimmed) {
        this.pendingActiveName = trimmed;
        this.publishVisibleWindows();
      }
      this.clearPendingActiveTimer();
      if (!this.disposed) {
        const epoch: number = this.lifecycleEpoch;
        this.pendingActiveTimer = setTimeout((): void => {
          if (this.disposed || epoch !== this.lifecycleEpoch) {
            return;
          }
          this.pendingActiveTimer = -1;
          if (this.pendingActiveName.length > 0) {
            this.pendingActiveName = '';
            this.publishVisibleWindows();
          }
        }, OPTIMISTIC_ACTIVE_TIMEOUT_MS);
      }
    }
    this.onSelectNode(nodeName);
  }

  /**
   * True when this row is the live exit (plain or chained composite name) or
   * an optimistic pick awaiting the host echo. Uses the pre-split segment
   * cache instead of re-splitting `activeNodeName` on every call.
   */
  private isRowActive(nodeName: string): boolean {
    const node: string = nodeName.trim();
    if (node.length === 0) {
      return false;
    }
    // Between a prop publish and the coalesced rebuild, fall back to the live
    // matcher so the selection never lags one frame behind the host echo.
    if (this.activeSegmentsSource !== this.activeNodeName) {
      return isNodeMatchingActive(nodeName, this.activeNodeName)
        || (this.pendingActiveName.length > 0 && node === this.pendingActiveName);
    }
    if (nodeMatchesActiveKeys(node, this.activeSegments)) {
      return true;
    }
    return this.pendingActiveName.length > 0 && node === this.pendingActiveName;
  }

  // The standby kernel drops its live membership on idle teardown. Keep
  // displaying valid measurements without granting cached nodes live status.
  private poolSummary(): string {
    const nodes: Array<ProxyNode> = this.nodes;
    const members: Array<string> = this.chainedEligibleNames;
    const chained: boolean = this.isChainedMode;
    if (this.summaryNodes !== nodes || this.summaryMembers !== members || this.summaryChained !== chained) {
      this.summaryNodes = nodes;
      this.summaryMembers = members;
      this.summaryChained = chained;
      this.summaryValue = nodePoolSummary(nodes, members, chained);
    }
    return this.summaryValue;
  }

  /** True when the chained-pool badges are meaningful for this snapshot. */
  private showPoolBadges(): boolean {
    return this.isChainedMode && this.chainedEligibleNames.length > 0;
  }

  /** Refreshes the O(1) pool-membership Set when names change (incl. in place). */
  private refreshChainedEligibleSet(): void {
    const sameReference: boolean = this.chainedEligibleSource === this.chainedEligibleNames;
    if (sameReference && !this.chainedFingerprintDirty) {
      return;
    }
    const fingerprint: number = namesFingerprint(this.chainedEligibleNames);
    if (sameReference
      && this.chainedEligibleFingerprint === fingerprint) {
      this.chainedFingerprintDirty = false;
      return;
    }
    this.chainedEligibleSource = this.chainedEligibleNames;
    this.chainedEligibleFingerprint = fingerprint;
    const next: Set<string> = new Set<string>();
    for (let i = 0; i < this.chainedEligibleNames.length; i++) {
      next.add(this.chainedEligibleNames[i]);
    }
    this.chainedEligibleSet = next;
    this.chainedFingerprintDirty = false;
  }

  /** O(1) fast path used during row rendering; rebuilds only on ref change. */
  private ensureChainedEligibleSet(): void {
    if (this.chainedEligibleSource === this.chainedEligibleNames) {
      return;
    }
    this.refreshChainedEligibleSet();
  }

  /** True when the node belongs to the live chained exit pool. */
  private isChainedEligible(nodeName: string): boolean {
    this.ensureChainedEligibleSet();
    return this.chainedEligibleSet.has(nodeName);
  }

  /**
   * Row-key pool bit: `-` when badges are hidden, `e` (链式池) / `o` (池外)
   * otherwise. Keeping it in the key repaints badge state after every pool
   * rebuild without folding in the global country / availability filters.
   */
  private poolMarkFor(nodeName: string): string {
    if (!this.showPoolBadges()) {
      return '-';
    }
    return this.isChainedEligible(nodeName) ? 'e' : 'o';
  }

  /**
   * Leading region badge for a row. Raw subscription nodes carry an EMPTY
   * `regionCode`, so `日本高速1` / `台湾家宽4-Netflix` used to fall back to a
   * generic 🌍. The badge now derives the region from the node name (flag
   * emoji, or a compact `TW` pill where the CN ROM font has no glyph).
   */
  private rowVisualFor(node: ProxyNode): NodeRowVisual {
    // Effective code: raw subscription rows often carry '' before parsing /
    // merge enrichment, and a mis-bucketed row must never fall back to 🌍.
    // The memo is shared with the bucket tally (cleared on pool shape change).
    const regionCode: string = effectiveRegionCode(node, this.regionMemo);
    return buildNodeRowVisualFor(node, this.isRowActive(node.name),
      this.purityFor(node.name), this.poolMarkFor(node.name), regionCode);
  }

  @Builder
  regionPill(bucket: CountryBucket) {
    Text(bucket.label + ' ' + bucket.count.toString())
      .fontSize(BUTTON_COMPACT)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(this.countryKey === bucket.key ? '#FFFFFF'
        : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(this.countryKey === bucket.key
        ? ProxyUiColors.chipSelected(this.darkMode) : ProxyUiColors.chipRest(this.darkMode))
      .maxLines(1)
      .textAlign(TextAlign.Center)
      // 32vp visual, 38vp vertical touch band (the strip below is 38vp).
      .height(BUTTON_COMPACT_HEIGHT)
      .borderRadius(BUTTON_COMPACT_RADIUS)
      .padding(COMPACT_INSETS)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .responseRegion({ x: 0, y: -3, width: '100%', height: 38 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
      .accessibilityText('地区筛选 ' + bucket.label
        + (this.countryKey === bucket.key ? '，已选中' : '，未选中'))
      .onClick(() => {
        if (bucket.key === this.countryKey) {
          return;
        }
        this.animateGuarded(CHIP_ANIM_MS, (): void => {
          if (bucket.key !== this.countryKey) {
            this.countryKey = bucket.key;
          }
        });
      })
  }

  /** Empty-state title: "all timed out" reads differently from "no rows". */
  private emptyStateTitle(): string {
    if (this.availableOnly || this.timedOutRows.length > 0) {
      return '暂无可用节点';
    }
    return '暂无节点';
  }

  /** One calm line explaining WHY the list is empty. */
  private emptyStateHint(): string {
    if (this.availableOnly) {
      return '当前仅显示已测速可用节点，可能尚未测速';
    }
    if (this.timedOutRows.length > 0) {
      return '当前筛选结果均为超时节点，可重新筛查测速';
    }
    return '请添加或启用可用订阅';
  }

  /**
   * Recovery action: drop every list filter so the full pool is visible
   * again. `availableOnly` is always cleared (the literal contract) and the
   * search / region pills are reset too, so the button is never a no-op in
   * the all-timed-out or no-search-match empty states.
   */
  private showAllNodes(): void {
    this.clearSearchDebounce();
    this.animateGuarded(CHIP_ANIM_MS, (): void => {
      if (this.searchText.length > 0) {
        this.searchText = '';
      }
      if (this.debouncedSearch.length > 0) {
        this.debouncedSearch = '';
      }
      if (this.countryKey !== 'all') {
        this.countryKey = 'all';
      }
      if (this.availableOnly) {
        this.availableOnly = false;
      }
    });
  }

  /**
   * Actionable empty state — replaces the dead-end `暂无节点` /
   * `暂无可用节点` captions. `显示全部节点` flips 仅看可用 off; the other CTA
   * asks the host to run the screening / batch speed test.
   */
  @Builder
  emptyRecovery() {
    Column({ space: 8 }) {
      Text(this.emptyStateTitle())
        .fontSize(TITLE_ROW)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.textSecondary(this.darkMode))
        .width('100%')
        .textAlign(TextAlign.Center)
      Text(this.emptyStateHint())
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(ProxyUiColors.textTertiary(this.darkMode))
        .maxLines(2)
        .width('100%')
        .textAlign(TextAlign.Center)
      Row({ space: 8 }) {
        if (this.nodes.length > 0) {
          Button('显示全部节点', { type: ButtonType.Normal })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .fontSize(BUTTON_COMPACT)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(ProxyUiColors.primary(this.darkMode))
            .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
            .layoutWeight(1)
            .stateEffect(true)
            .height(BUTTON_COMPACT_HEIGHT)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .padding(COMPACT_INSETS)
            .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
            .onClick(() => this.showAllNodes())
            .accessibilityText('显示全部节点，清除筛选')
        }
        Button(this.nodes.length === 0 ? '管理订阅' : (this.batchTesting ? '测速中…' : '立即筛查测速'), { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_COMPACT)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.primary(this.darkMode))
          .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
          .layoutWeight(1)
          .enabled(!this.batchTesting)
          .stateEffect(true)
          .height(BUTTON_COMPACT_HEIGHT)
          .borderRadius(BUTTON_COMPACT_RADIUS)
          .padding(COMPACT_INSETS)
          .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
          .onClick(() => this.onRequestAutoScreen())
          .accessibilityText(this.nodes.length === 0 ? '打开订阅管理' :
            (this.batchTesting ? '正在筛查测速' : '立即筛查测速'))
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: 8, right: 8, top: 18, bottom: 14 })
    .alignItems(HorizontalAlign.Center)
  }

  /**
   * Compact node card (~54vp). Height is driven by padding + minHeight only:
   * a `.height('100%')` anywhere inside would resolve against the unbounded
   * parent Scroll viewport and inflate every row to full-screen height.
   *
   * Visual hierarchy: node name (14fp) → subtitle badges/tags (11fp) →
   * semantic latency pill (tinted, never a flat gray chip) + compact 测.
   */
  build() {
    Column({ space: 0 }) {
      Row({ space: 8 }) {
        Text('节点列表')
          .fontSize(TITLE_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .maxLines(1)
        Text(this.nodes.length.toString())
          .fontSize(BADGE)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
          .borderRadius(8)
          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
          .maxLines(1)
        Text(this.poolSummary())
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.textTertiary(this.darkMode))
          .maxLines(1)
          .textAlign(TextAlign.End)
          .layoutWeight(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        DropdownLabel({ isOpen: this.expanded, closedLabel: '展开',
          ink: ProxyUiColors.primary(this.darkMode) })
      }
      .width('100%')
      .constraintSize({ minHeight: 36 })
      .alignItems(VerticalAlign.Center)
      // Press feedback lands on touch-down; the drawer flips on the same tap
      // frame inside the 120 Hz animator (same recipe as 自动优选巡检).
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .onClick(() => {
        this.animateGuarded(DROPDOWN_ANIM_MS, (): void => {
          this.expanded = !this.expanded;
        });
      })
      .accessibilityText((this.expanded ? '收起' : '展开') + '节点列表，共' + this.nodes.length.toString() + '个节点')
      if (this.expanded) {
        this.explorerContent()
      }
    }
    .width('100%')
  }

  @Builder
  explorerContent() {
    Column({ space: CARD_GAP }) {
      // Subtle hairline separating the always-visible header from the
      // expanded toolbar/list body.
      Divider()
        .color(ProxyUiColors.divider(this.darkMode))
        .strokeWidth(CARD_BORDER)
        .width('100%')

      Row({ space: 8 }) {
        Text('筛选后 ' + this.resultCount.toString())
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .maxLines(1)
          .layoutWeight(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        // Compact availability pill: label + switch read as ONE control so the
        // toolbar keeps a clean, breathable right edge.
        Row({ space: 2 }) {
          Text('仅看可用')
            .fontSize(BUTTON_COMPACT)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(this.availableOnly ? ProxyUiColors.primary(this.darkMode)
              : ProxyUiColors.textSecondary(this.darkMode))
            // Generous tap target: the whole label toggles, not just the switch.
            // Label-only control: guarantee the 36vp minimum touch band.
            .height(BUTTON_COMPACT_HEIGHT)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .padding(COMPACT_INSETS)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.Center)
            .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
            .onClick(() => {
              this.animateGuarded(CHIP_ANIM_MS, (): void => {
                this.availableOnly = !this.availableOnly;
              });
            })
            .accessibilityText('仅看可用' + (this.availableOnly ? '，当前开启' : '，当前关闭'))
          Toggle({ type: ToggleType.Switch, isOn: this.availableOnly })
            // Native Switch is 36x20vp; extend to the 36vp touch band.
            .responseRegion({ x: 0, y: -8, width: 36, height: 36 })
            .accessibilityText('仅看可用开关' + (this.availableOnly ? '，当前开启' : '，当前关闭'))
            .onChange((on: boolean) => {
              // Echo guard: a snapshot re-render may deliver the same value back.
              if (on !== this.availableOnly) {
                this.animateGuarded(CHIP_ANIM_MS, (): void => {
                  if (on !== this.availableOnly) {
                    this.availableOnly = on;
                  }
                });
              }
            })
        }
        .constraintSize({ minHeight: BUTTON_COMPACT_HEIGHT })
        .padding({ left: 4, right: 3 })
        .borderRadius(BUTTON_COMPACT_RADIUS)
        .backgroundColor(this.availableOnly ? ProxyUiColors.primarySoft(this.darkMode)
          : ProxyUiColors.chipRest(this.darkMode))
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .constraintSize({ minHeight: 38 })
      .alignItems(VerticalAlign.Center)

      // Search box (WinUI: name/id/slot containment). The text echoes
      // immediately; filtering follows the debounce via debouncedSearch.
      Row({ space: 6 }) {
        TextInput({ placeholder: '搜索节点名 / 地区 / 协议...', text: this.searchText })
          .fontSize(BODY)
          .fontWeight(WEIGHT_REGULAR)
          .layoutWeight(1)
          .backgroundColor(ProxyUiColors.field(this.darkMode))
          .fontColor(ProxyUiColors.text(this.darkMode))
          .placeholderFont(FIELD_PLACEHOLDER)
          .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
          .borderRadius(CONTROL_RADIUS)
          .height(FIELD_HEIGHT)
          .padding({ left: SPACE_MD, right: SPACE_MD })
          .accessibilityText('搜索节点')
          .onChange((value: string) => {
            this.searchText = value;
            this.scheduleSearchDebounce(value);
          })
        if (this.activeNodeName.length > 0 && this.searchText.length === 0) {
          Button('定位当前节点', { type: ButtonType.Normal })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .fontSize(BUTTON_COMPACT)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(ProxyUiColors.primary(this.darkMode))
            .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .height(BUTTON_COMPACT_HEIGHT)
            .padding(COMPACT_INSETS)
            .onClick(() => this.locateActive())
            .accessibilityText('定位当前节点')
        }
        if (this.searchText.length > 0) {
          Button('✕', { type: ButtonType.Normal })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .fontSize(BUTTON_COMPACT)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(ProxyUiColors.textSecondary(this.darkMode))
            .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
            .width(BUTTON_COMPACT_HEIGHT)
            .height(BUTTON_COMPACT_HEIGHT)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .padding(COMPACT_INSETS)
            .responseRegion({ x: -6, y: -6, width: 44, height: 44 })
            .stateEffect(true)
            .onClick(() => {
              // Clear instantly — no debounce delay for an explicit reset.
              this.clearSearchDebounce();
              if (this.searchText.length > 0) {
                this.searchText = '';
              }
              if (this.debouncedSearch.length > 0) {
                this.debouncedSearch = '';
              }
            })
            .accessibilityText('清空搜索')
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // Country filter: ONE horizontal row — pills scroll sideways, never wrap.
      // Selection-aware keys repaint the affected chips on tap.
      Scroll() {
        Row({ space: 6 }) {
          ForEach(this.bucketRows, (bucket: CountryBucket) => {
            this.regionPill(bucket)
          }, (bucket: CountryBucket) =>
            bucket.key + '_' + bucket.count.toString()
              + (this.countryKey === bucket.key ? '_on' : '_off'))
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      // Pin the pre-API-12 crisp 0.6 fling profile for this one-row chip
      // strip (API 26 defaults to 0.75).
      .friction(0.6)
      .align(Alignment.Start)
      // 38vp strip = the pills' minimum touch band, zero layout shift.
      .height(38)
      .width('100%')
      .onDidScroll(() => {
        if (shouldAllowScrollBoost(this.appForeground, 1)) {
          this.scrollBooster.coalescedBoostFor(FRAME_BOOST_SCROLL_MS,
            FRAME_BOOST_SCROLL_COALESCE_MS);
        }
      })
      .onScrollStop(() => this.scrollBooster.stop())

      // Alive rows are latency-first; timed-out rows live in the drawer below.
      // Render the paginated windows directly inside the host vertical Scroll.
      if (!this.dataReady) {
        Text('正在加载节点…')
          .fontSize(BODY)
          .fontWeight(WEIGHT_REGULAR)
          .width('100%')
          .height(48)
          .textAlign(TextAlign.Center)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
      } else if (this.resultCount === 0 && this.timedOutRows.length === 0) {
        // Dead-end captions are gone: the user always gets a way out.
        this.emptyRecovery()
      } else {
        Column({ space: 6 }) {
          if (this.resultCount === 0) {
            // Every filtered row timed out — keep the drawer below, but offer
            // `立即筛查测速` instead of a dead-end caption.
            this.emptyRecovery()
          }

          if (this.resultCount > 0) {
            Column({ space: 6 }) {
              ForEach(this.visibleRowsState, (model: NodeExplorerRowModel) => {
                NodeExplorerLazyRow({
                  model: model, darkMode: this.darkMode,
                  onSelect: () => this.selectNode(model.sourceName),
                  onPing: () => this.onPingNode(model.sourceName)
                })
              }, (model: NodeExplorerRowModel) => model.nodeName)
            }
            .width('100%')
          }

          if (this.visibleCount < this.resultCount) {
            Button('展开更多节点 (' + this.visibleCount.toString() + ' / '
              + this.resultCount.toString() + ')', { type: ButtonType.Normal })
              .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
              .fontSize(BUTTON_COMPACT)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.primary(this.darkMode))
              .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
              .width('100%')
              .stateEffect(true)
              .height(BUTTON_COMPACT_HEIGHT)
              .borderRadius(BUTTON_COMPACT_RADIUS)
              .padding(COMPACT_INSETS)
              .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
              .onClick(() => this.expandVisibleRows())
              .accessibilityText('展开更多节点，已显示 ' + this.visibleCount.toString()
                + ' 个，共 ' + this.resultCount.toString() + ' 个')
          }

          // Timed-out drawer: collapsed by default so 50 dead nodes never
          // push the usable list off the first screen.
          if (!this.availableOnly && this.timedOutRows.length > 0) {
            Row({ space: 6 }) {
              Text(this.showTimedOut
                ? '收起超时节点'
                : '已收起 ' + this.timedOutRows.length.toString() + ' 个超时节点')
                .fontSize(TITLE_ROW)
                .fontWeight(WEIGHT_MEDIUM)
                .fontColor(ProxyUiColors.textSecondary(this.darkMode))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
              DropdownChevron({ isOpen: this.showTimedOut, ink: ProxyUiColors.textSecondary(this.darkMode) })
            }
            .width('100%')
            .height(36)
            .padding({ left: SPACE_MD, right: SPACE_MD })
            .borderRadius(CONTROL_RADIUS)
            .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
            .alignItems(VerticalAlign.Center)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
            .onClick(() => {
              this.animateGuarded(DROPDOWN_ANIM_MS, (): void => {
                this.showTimedOut = !this.showTimedOut;
              });
            })
            .accessibilityText(this.showTimedOut
              ? '收起超时节点' : '展开 ' + this.timedOutRows.length.toString() + ' 个超时节点')

            if (this.showTimedOut) {
              Column({ space: 6 }) {
                ForEach(this.visibleTimedOutRowsState, (model: NodeExplorerRowModel) => {
                  NodeExplorerLazyRow({
                    model: model, darkMode: this.darkMode,
                    onSelect: () => this.selectNode(model.sourceName),
                    onPing: () => this.onPingNode(model.sourceName)
                  })
                }, (model: NodeExplorerRowModel) => 't_' + model.nodeName)

                if (this.timedOutVisibleCount < this.timedOutRows.length) {
                  Button('展开更多超时节点 (' + this.timedOutVisibleCount.toString() + ' / '
                    + this.timedOutRows.length.toString() + ')', { type: ButtonType.Normal })
                    .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                    .fontSize(BUTTON_COMPACT)
                    .fontWeight(WEIGHT_MEDIUM)
                    .fontColor(ProxyUiColors.textSecondary(this.darkMode))
                    .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
                    .width('100%')
                    .stateEffect(true)
                    .height(BUTTON_COMPACT_HEIGHT)
                    .borderRadius(BUTTON_COMPACT_RADIUS)
                    .padding(COMPACT_INSETS)
                    .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
                    .onClick(() => this.expandTimedOutRows())
                    .accessibilityText('展开更多超时节点，已显示 '
                      + this.timedOutVisibleCount.toString() + ' 个，共 '
                      + this.timedOutRows.length.toString() + ' 个')
                }
              }
              .width('100%')
              .clip(true)
              .transition(dropdownExpandTransition())
            }
          }
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding({ top: 2 })
    .alignItems(HorizontalAlign.Start)
    .clip(true)
    .transition(dropdownExpandTransition())
  }
}

/**
 * Semantic latency pill ink: green `<250ms`, amber `250–600ms`, red `>600ms`.
 * Untested (`<0`) and timeout (`0`) are neutral: they carry no speed signal.
 */
function latencyPillInk(delayMs: number, dark: boolean): string {
  if (delayMs <= 0) {
    return ProxyUiColors.textTertiary(dark);
  }
  if (delayMs < 250) {
    return ProxyUiColors.success(dark);
  }
  if (delayMs <= 600) {
    return ProxyUiColors.warn(dark);
  }
  return ProxyUiColors.danger(dark);
}

/** Soft tinted background matching the semantic latency ink. */
function latencyPillBackground(delayMs: number, dark: boolean): string {
  if (delayMs <= 0) {
    return ProxyUiColors.chipRest(dark);
  }
  if (delayMs < 250) {
    return ProxyUiColors.successSoft(dark);
  }
  if (delayMs <= 600) {
    return ProxyUiColors.warnSoft(dark);
  }
  return ProxyUiColors.dangerSoft(dark);
}

/** Leading status dot ink: neutral for untested/timeout, semantic otherwise. */
function latencyPillDot(delayMs: number, dark: boolean): string {
  if (delayMs <= 0) {
    return ProxyUiColors.neutralDot(dark);
  }
  return latencyPillInk(delayMs, dark);
}
